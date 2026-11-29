import Foundation
import FoundationModels

/// Translates a whole page in one request with Apple Intelligence's on-device model, so speakers,
/// omitted subjects and references carry across lines. The model runs in a system process, outside
/// MangaTL's memory; its 4K-token context easily holds one page.
enum IntelligenceTranslator {
    @Generable
    struct Page {
        @Guide(description: "One entry for every numbered source line, in the same order")
        var lines: [Line]
    }

    @Generable
    struct Line {
        @Guide(description: "The number of the source line")
        var number: Int
        @Guide(description: "The English translation of that line")
        var english: String
    }

    static let instructions = """
        You translate manga into English for a scanlation team. You get one page's text, numbered in reading order; \
        each number is one speech balloon, caption or sound effect. Use the whole page to work out who is speaking and \
        what each line refers to. Write natural, concise English that fits in a balloon and keeps each speaker's tone: \
        casual stays casual, shouts stay emphatic, polite stays polite. Keep names as they are and keep honorifics \
        such as -san, -kun and -chan. Translate sound effects as short English sound effects. Translate every line, \
        add no notes, and fix obvious misreadings only when the meaning is clear.
        """

    /// Content-transformation guardrails: translating fiction (fights, threats) is the task.
    static var model: SystemLanguageModel { SystemLanguageModel(guardrails: .permissiveContentTransformations) }

    static var unavailableReason: String? {
        switch model.availability {
        case .available: nil
        case .unavailable(.deviceNotEligible): "Not Supported on This Mac"
        case .unavailable(.appleIntelligenceNotEnabled): "Turn On in System Settings"
        case .unavailable(.modelNotReady): "Downloading"
        case .unavailable: "Unavailable"
        }
    }

    static func translate(_ lines: [String], from language: SourceLanguage) async throws -> [String] {
        switch model.availability {
        case .available: break
        case .unavailable(.appleIntelligenceNotEnabled):
            throw PipelineError.intelligenceUnavailable("Apple Intelligence is turned off. Turn it on in System Settings › Apple Intelligence & Siri, or choose another model in Translate › Translation Model.")
        case .unavailable(.modelNotReady):
            throw PipelineError.intelligenceUnavailable("Apple Intelligence is still downloading its model. Try again later, or choose another model in Translate › Translation Model.")
        case .unavailable:
            throw PipelineError.intelligenceUnavailable("Apple Intelligence isn't available on this Mac. Choose another model in Translate › Translation Model.")
        }
        let name = Locale(identifier: "en").localizedString(forIdentifier: language.rawValue) ?? language.rawValue
        let prompt = "Translate this \(name) manga page into English.\n\n"
            + lines.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
        let session = LanguageModelSession(model: model, instructions: instructions)
        let page: Page
        do {
            page = try await session.respond(to: prompt, generating: Page.self, options: GenerationOptions(sampling: .greedy)).content
        } catch LanguageModelSession.GenerationError.guardrailViolation, LanguageModelSession.GenerationError.refusal {
            throw PipelineError.intelligenceUnavailable("Apple Intelligence declined to translate this page. Translate it with another model (Translate › Translation Model).")
        }
        let byNumber = Dictionary(page.lines.map { ($0.number, $0.english) }, uniquingKeysWith: { first, _ in first })
        let out = lines.indices.compactMap { byNumber[$0 + 1] }
        // A missing line would leave a balloon erased but empty; better to fail and offer Retry.
        guard out.count == lines.count else {
            throw PipelineError.model("Apple Intelligence skipped \(lines.count - out.count) of the page's \(lines.count) lines. Translate the page again.")
        }
        return out
    }
}
