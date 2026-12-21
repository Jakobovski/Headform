import AVFoundation

/// Speaks capture guidance ("Bring the phone closer", "Turn left") so you
/// don't need to read the screen while turning your head.
@MainActor
final class VoiceGuide: ObservableObject {
    private let synthesizer = AVSpeechSynthesizer()
    private var lastSpoken: String?
    private var lastTime = Date.distantPast
    private var pending: String?
    private var timer: Timer?
    /// Minimum gap between phrases, so instructions don't pile up.
    /// Measured from the start of the last phrase, so it covers speaking
    /// time (about 2 s) plus a comfortable pause.
    private let minimumGap: TimeInterval = 5.5

    /// The most natural English voice installed: Premium, then Enhanced, then
    /// the default. Premium voices are free downloads in Settings ›
    /// Accessibility › Spoken Content › Voices › English.
    let voice: AVSpeechSynthesisVoice? = VoiceGuide.bestVoice()
    var hasHighQualityVoice: Bool { (voice?.quality ?? .default) != .default }

    static func bestVoice() -> AVSpeechSynthesisVoice? {
        let language = Locale.preferredLanguages.first ?? "en-US"
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            var score = 0
            switch v.quality {
            case .premium: score += 100
            case .enhanced: score += 50
            default: break
            }
            if v.language == language { score += 10 }
            if v.language == "en-US" { score += 5 }
            // Novelty and eloquence voices sound robotic.
            if v.voiceTraits.contains(.isNoveltyVoice) { score -= 200 }
            if v.identifier.contains("eloquence") { score -= 150 }
            return score
        }
        return english.max { rank($0) < rank($1) } ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    init() {
        // Speak even with the ringer switch on silent, ducking other audio.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    func say(_ text: String) {
        guard text != lastSpoken else { pending = nil; return }
        pending = text
        let wait = minimumGap - Date().timeIntervalSince(lastTime)
        if wait <= 0 && !synthesizer.isSpeaking {
            flush()
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: max(wait, 0.5), repeats: false) { [weak self] _ in
                Task { @MainActor in
                    self?.timer = nil
                    self?.flush()
                }
            }
        }
    }

    func stop() {
        pending = nil
        timer?.invalidate()
        timer = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func flush() {
        guard let text = pending else { return }
        if synthesizer.isSpeaking {
            say(text)
            return
        }
        pending = nil
        lastSpoken = text
        lastTime = Date()
        try? AVAudioSession.sharedInstance().setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.96
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.05
        synthesizer.speak(utterance)
    }
}
