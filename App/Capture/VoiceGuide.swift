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
    private let minimumGap: TimeInterval = 2.5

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
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        synthesizer.speak(utterance)
    }
}
