import AVFoundation

/// Speaks capture guidance ("Bring the phone closer", "Turn left") so you
/// don't need to read the screen while turning your head.
@MainActor
final class VoiceGuide: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var lastSpoken: String?
    /// When the last phrase finished playing.
    private var lastEnd = Date.distantPast
    private var pending: String?
    private var timer: Timer?
    /// Silence between the end of one phrase and the start of the next.
    private let pauseAfterPhrase: TimeInterval = 2.0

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

    override init() {
        super.init()
        synthesizer.delegate = self
        // Speak even with the ringer switch on silent, ducking other audio.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    func say(_ text: String) {
        guard text != lastSpoken else { pending = nil; return }
        // Only the latest pending phrase is spoken.
        pending = text
        if synthesizer.isSpeaking { return }   // didFinish schedules the next one
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard pending != nil, timer == nil else { return }
        let wait = pauseAfterPhrase - Date().timeIntervalSince(lastEnd)
        if wait <= 0 { flush(); return }
        timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.timer = nil
                self?.flush()
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.lastEnd = Date()
            self.scheduleFlush()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.lastEnd = Date() }
    }

    func stop() {
        pending = nil
        timer?.invalidate()
        timer = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func flush() {
        guard let text = pending else { return }
        if synthesizer.isSpeaking { return }   // didFinish will retry
        pending = nil
        lastSpoken = text
        try? AVAudioSession.sharedInstance().setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.96
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.05
        synthesizer.speak(utterance)
    }
}
