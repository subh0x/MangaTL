import Foundation

/// Locates the converted models produced by `tools/export_models.py`.
/// Search order: `$MANGATL_MODELS`, `~/Library/Application Support/MangaTL/models`, `./models`.
public enum ModelStore {
    public enum File: String, CaseIterable, Sendable {
        case detector = "detect/detector-v4-s_int8.onnx"
        case baberuVision = "ocr/baberu/vision_int4.onnx"
        case baberuPrefill = "ocr/baberu/decoder_prefill_int8.onnx"
        case baberuStep = "ocr/baberu/decoder_step_int8.onnx"
        case baberuVocab = "ocr/baberu/vocab.json"
        case inpainter = "inpaint/aot.onnx"
        // Optional: the manga translator (`export_models.py --with-manga-translator`).
        case mangaEncoder = "translate/fumeto/encoder.int8.onnx"
        case mangaDecoder = "translate/fumeto/decoder.int8.onnx"
        case mangaSourceVocab = "translate/fumeto/enc-vocab.json"
        case mangaTargetVocab = "translate/fumeto/dec-vocab.json"

        static let mangaTranslator: [File] = [.mangaEncoder, .mangaDecoder, .mangaSourceVocab, .mangaTargetVocab]
        /// The pipeline needs every other file; these are only used when chosen.
        var isOptional: Bool { Self.mangaTranslator.contains(self) }
    }

    public static var candidates: [URL] {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["MANGATL_MODELS"] { dirs.append(URL(fileURLWithPath: env)) }
        dirs.append(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MangaTL/models"))
        dirs.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("models"))
        return dirs
    }

    /// The first directory holding every required model file, if any.
    public static var root: URL? {
        candidates.first { dir in
            File.allCases.allSatisfy { $0.isOptional || FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.rawValue).path) }
        }
    }

    public static func url(_ file: File) throws -> URL {
        guard let root else { throw PipelineError.modelsMissing(candidates.map(\.path)) }
        let url = root.appendingPathComponent(file.rawValue)
        if file.isOptional, !FileManager.default.fileExists(atPath: url.path) { throw PipelineError.mangaTranslatorMissing }
        return url
    }

    /// Whether the optional manga translator was installed next to the required models.
    public static var hasMangaTranslator: Bool {
        guard let root else { return false }
        return File.mangaTranslator.allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.rawValue).path) }
    }
}

public enum PipelineError: Error, LocalizedError {
    case modelsMissing([String])
    case model(String)
    case translationUnavailable(String)
    case mangaTranslatorMissing
    case intelligenceUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .modelsMissing(let paths):
            "OCR models not found. Run tools/export_models.py, then copy models/ to one of: \(paths.joined(separator: ", "))"
        case .model(let message): "Model error: \(message)"
        case .translationUnavailable(let lang):
            "The \(lang) → English language pack isn't installed. Download it in System Settings › General › Language & Region › Translation Languages."
        case .mangaTranslatorMissing:
            "The manga translation model isn't installed. Run tools/export_models.py --with-manga-translator, or choose another model in Translate › Translation Model."
        case .intelligenceUnavailable(let reason): reason
        }
    }
}
