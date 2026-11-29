import Foundation
import Translation

/// Translates a page's text to English with the project's engine. Apple Translation keeps one
/// session per source language for 60 s and then drops it so `translationd` can exit and free its
/// memory; the manga model opens its ONNX sessions per call, like the other model stages.
public actor Translator {
    public static let shared = Translator()
    private static let english = Locale.Language(identifier: "en")
    private var session: (language: SourceLanguage, session: TranslationSession)?
    private var lastUse = Date.distantPast

    /// `texts` are one page's blocks in reading order: engines that read the whole page use the
    /// other lines as context. Blank texts translate to "".
    public func translate(_ texts: [String], from language: SourceLanguage, using engine: TranslationEngine) async throws -> [String] {
        let indices = texts.indices.filter { !texts[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !indices.isEmpty else { return texts.map { _ in "" } }
        let prepared = indices.map { Self.prepare(texts[$0], language) }
        let translated: [String] = switch engine.supports(language) ? engine : .appleTranslation {
        case .appleTranslation: try await appleTranslation(prepared, from: language)
        case .mangaModel: try MangaTranslator.translate(prepared)
        case .appleIntelligence: try await IntelligenceTranslator.translate(prepared, from: language)
        }
        var out = texts.map { _ in "" }
        for (index, text) in zip(indices, translated) { out[index] = text }
        return out
    }

    /// Why `engine` can't translate right now (shown next to it in the model menu), or nil.
    public static func unavailableReason(_ engine: TranslationEngine) -> String? {
        switch engine {
        case .appleTranslation: nil
        case .mangaModel: ModelStore.hasMangaTranslator ? nil : "Not Installed"
        case .appleIntelligence: IntelligenceTranslator.unavailableReason
        }
    }

    public static func isInstalled(_ language: SourceLanguage) async -> Bool {
        await LanguageAvailability().status(from: Locale.Language(identifier: language.rawValue), to: english) == .installed
    }

    private func appleTranslation(_ texts: [String], from language: SourceLanguage) async throws -> [String] {
        let session = try await session(for: language)
        let requests = texts.indices.map { TranslationSession.Request(sourceText: texts[$0], clientIdentifier: String($0)) }
        // TranslationSession isn't Sendable; this actor is its only user, one call at a time.
        nonisolated(unsafe) let unchecked = session
        let responses = try await unchecked.translations(from: requests)
        var out = texts.map { _ in "" }
        for response in responses {
            if let id = response.clientIdentifier.flatMap(Int.init) { out[id] = response.targetText }
        }
        lastUse = Date()
        scheduleRelease()
        return out
    }

    private func session(for language: SourceLanguage) async throws -> TranslationSession {
        if let session, session.language == language { return session.session }
        guard await Self.isInstalled(language) else { throw PipelineError.translationUnavailable(language.displayName) }
        let new = TranslationSession(installedSource: Locale.Language(identifier: language.rawValue), target: Self.english)
        session = (language, new)
        return new
    }

    private func scheduleRelease() {
        Task {
            try? await Task.sleep(for: .seconds(61))
            if Date().timeIntervalSince(lastUse) >= 60 { session = nil }
        }
    }

    /// OCR keeps manga line breaks; CJK needs them removed, Latin text needs them as spaces.
    static func prepare(_ text: String, _ language: SourceLanguage) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return language.usesMangaOCR ? lines.joined() : lines.joined(separator: " ")
    }
}
