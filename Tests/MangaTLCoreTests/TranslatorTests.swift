import Foundation
import Testing
@testable import MangaTLCore

struct TranslationEngineTests {
    @Test func unchosenModelIsTheMangaModelWhenInstalled() throws {
        let json = #"{"language":"ja","rightToLeft":true,"style":{}}"#
        let settings = try JSONDecoder().decode(ProjectSettings.self, from: Data(json.utf8))
        #expect(settings.translator == nil)
        #expect(settings.engine == (ModelStore.hasMangaTranslator ? .mangaModel : .appleTranslation))

        var chosen = settings
        chosen.translator = .appleTranslation
        let roundTrip = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(chosen))
        #expect(roundTrip.engine == .appleTranslation, "an explicit choice is kept")
    }

    @Test func mangaModelOnlyReadsJapanese() {
        #expect(TranslationEngine.mangaModel.supports(.japanese))
        #expect(!TranslationEngine.mangaModel.supports(.korean))
        #expect(SourceLanguage.allCases.allSatisfy { TranslationEngine.appleIntelligence.supports($0) })
    }

    @Test func shortPageIsOneWindow() {
        #expect(MangaTranslator.windows([5, 3, 8], budget: 256) == [.init(lines: 0..<3, decoded: 0..<3)])
    }

    @Test func longPageIsSplitWithContext() {
        let lengths = [40, 60, 30, 90, 20, 50, 70, 10, 80, 45]
        let windows = MangaTranslator.windows(lengths, budget: 256)
        // Every line is translated exactly once, in order…
        #expect(windows.flatMap { Array($0.decoded) } == Array(lengths.indices))
        for window in windows {
            // …from a window that fits the encoder and contains the lines being translated.
            #expect(1 + window.lines.reduce(0) { $0 + lengths[$1] + 1 } <= 256)
            #expect(window.lines.contains(window.decoded.lowerBound) && window.lines.contains(window.decoded.upperBound - 1))
        }
        #expect(windows.contains { $0.lines.count > $0.decoded.count }, "windows are widened with neighbouring lines")
    }
}

/// Needs `models/translate/fumeto` (`tools/export_models.py --with-manga-translator`); skipped otherwise.
@Suite(.serialized, .enabled(if: ModelStore.hasMangaTranslator))
struct MangaTranslatorTests {
    /// Ids from Hugging Face `tokenizers` with the model's `tokenizer.json`.
    @Test(arguments: [
        ("あれ、ミキは？", [4809, 275, 56815, 302, 368]),
        ("えー、一緒に帰る約束してたのに！", [28897, 275, 3044, 17104, 14115, 472, 27908, 328]),
        ("……", [1759]),
        // Added tokens (rare kanji), a space, an ideographic space and full-width Latin.
        ("儂は妾を知らぬ 　hello ＡＢＣ", [102406, 302, 102407, 315, 76707, 271, 332, 15407, 271, 3511, 63809]),
        // Characters outside the vocabulary are spelled out as UTF-8 bytes.
        ("𠮷野家🍜です", [255, 175, 189, 198, 1603, 1387, 255, 174, 156, 171, 355]),
        ("ドドドド", [1180, 1180, 1180, 1180]),
    ])
    func tokenizesLikeHuggingFace(text: String, ids: [Int]) throws {
        #expect(try MangaTranslator.SourceTokenizer.load().encode(text) == ids)
    }

    /// Ids and text from `sentencepiece` with the model's `decoder-spm.model`.
    @Test func decodesLikeSentencePiece() throws {
        let ids = [901, 15727, 822, 15730, 15717, 5385, 15737, 265, 15730, 15725, 15750, 13468, 15785, 8088, 15710, 244, 163, 145, 160]
        #expect(try MangaTranslator.TargetVocab.load().decode([1] + ids + [2]) == "Huh, where's Miki? I'm—fine… café 🍜")
    }

    /// The page-mode example from the model card.
    @Test func translatesAPageWithContext() async throws {
        let page = ["あれ、ミキは？", "先に帰ったよ", "", "えー、一緒に帰る約束してたのに！"]
        let baseline = MemoryFootprint.megabytes()
        let start = Date()
        let (english, peak) = try await PipelineTests.peakFootprint {
            try await Translator.shared.translate(page, from: .japanese, using: .mangaModel)
        }
        print("manga model: \(english) in \(Int(Date().timeIntervalSince(start) * 1000)) ms, peak +\(Int(peak - baseline)) MB")
        #expect(english == ["Huh, where's Miki?", "She went home first.", "", "Ehh, we promised to go home together!"])
        #expect(peak - baseline < 500, "encoder and decoder are never resident together")
    }

    /// ⌘T on a translated page: only the text changes; boxes, styles and layers are kept.
    @Test func retranslatingAPageKeepsItsCleanUpAndEdits() async throws {
        let store = ProjectStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("mangatl-\(UUID().uuidString)"))
        var block = TextBlock(textRect: .zero, layoutRect: .zero, shape: .ellipse, sourceText: "あれ、ミキは？", translation: "old")
        block.onDark = true
        var manual = TextBlock(textRect: .zero, layoutRect: .zero, shape: .rectangle, sourceText: "", translation: "Typed by hand")
        manual.role = .sfx
        let layers = [ImageLayer(name: "Text Clean-up", rect: .zero, kind: .cleanup), ImageLayer(name: "Mine", rect: .zero)]
        try store.save(PageDoc(blocks: [block, manual], workingSize: CGSize(width: 100, height: 100), layers: layers), page: "p")
        var settings = ProjectSettings()
        settings.translator = .mangaModel

        let doc = try #require(try await PagePipeline.shared.retranslate("p", settings: settings, store: store))
        #expect(doc.blocks.map(\.translation) == ["Huh, where's Miki?", "Typed by hand"])
        #expect(doc.blocks[0].onDark == true && doc.blocks[1].role == .sfx)
        #expect(doc.layers.map(\.id) == layers.map(\.id))
        #expect(store.loadPage("p") == doc, "saved")

        try store.save(PageDoc(workingSize: CGSize(width: 100, height: 100)), page: "empty")
        #expect(try await PagePipeline.shared.retranslate("empty", settings: settings, store: store) == nil, "no text: translate from scratch")
    }

    @Test func otherLanguagesFallBackToAppleTranslation() async throws {
        guard await Translator.isInstalled(.french) else { return }
        let english = try await Translator.shared.translate(["Bonjour !"], from: .french, using: .mangaModel)
        #expect(english.first?.isEmpty == false)
    }
}

@Suite(.enabled(if: IntelligenceTranslator.unavailableReason == nil))
struct IntelligenceTranslatorTests {
    @Test func translatesEveryLineOfAPage() async throws {
        let page = ["あれ、ミキは？", "先に帰ったよ", "えー、一緒に帰る約束してたのに！"]
        let english = try await Translator.shared.translate(page, from: .japanese, using: .appleIntelligence)
        print("apple intelligence: \(english)")
        #expect(english.count == page.count)
        #expect(english.allSatisfy { !$0.isEmpty })
    }
}

