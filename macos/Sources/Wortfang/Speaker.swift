import AVFoundation
import WortfangCore

/// Reads a word aloud with a macOS voice for the language being learned.
enum Speaker {
    struct Voice: Hashable {
        let id: String
        let name: String
    }

    private static let synth = AVSpeechSynthesizer()

    private static func installed(_ lang: String) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix(lang.lowercased()) && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { $0.quality.rawValue != $1.quality.rawValue ? $0.quality.rawValue > $1.quality.rawValue : $0.name < $1.name }
    }

    /// Best voices first. Names carry the region and quality, since one language often has several voices called alike.
    static func voices(for lang: String) -> [Voice] {
        installed(lang).map { v in
            let region = Locale(identifier: "en").localizedString(forRegionCode: String(v.language.split(separator: "-").last ?? "")) ?? v.language
            let quality = v.quality == .premium ? ", premium" : v.quality == .enhanced ? ", enhanced" : ""
            return Voice(id: v.identifier, name: "\(v.name) (\(region)\(quality))")
        }
    }

    static func speak(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let voices = installed(App.settings.sourceLang)
        guard let voice = voices.first(where: { $0.identifier == App.settings.voice }) ?? voices.first else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        synth.stopSpeaking(at: .immediate)
        synth.speak(utterance)
    }
}
