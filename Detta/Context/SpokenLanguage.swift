import Foundation

/// The languages offered for transcription. Whisper takes exactly one, or none at all.
struct SpokenLanguage: Identifiable, Hashable {
    var code: String
    var name: String

    var id: String { code }

    static let supported: [SpokenLanguage] = [
        SpokenLanguage(code: "it", name: "Italian"),
        SpokenLanguage(code: "en", name: "English"),
        SpokenLanguage(code: "es", name: "Spanish"),
        SpokenLanguage(code: "ca", name: "Catalan"),
        SpokenLanguage(code: "fr", name: "French"),
        SpokenLanguage(code: "de", name: "German"),
        SpokenLanguage(code: "pt", name: "Portuguese"),
    ]
}
