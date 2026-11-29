import Foundation

/// fumetodev's FumetoTranslate (`fumetotranslate-manga-ja-translator`): a ModernBERT-ja encoder and a
/// 4-layer decoder trained on manga pages, Japanese → English only. Ported from the model's reference
/// `run.py` (page mode).
///
/// A page is encoded once as `<s> line <sep> line … </s>`, so each line is translated with the rest
/// of the page in view: who is speaking, what "that" refers to. Every line and beam of a window
/// decodes in one batch. Like Baberu, all windows are encoded first and the encoder (~340 MB) is
/// released before the decoder (~90 MB) loads.
enum MangaTranslator {
    static let layers = 4, heads = 12, headDim = 64
    static let bos = 1, eos = 2, sep = 4
    /// Page tokens the encoder reads at once, and the most kept from one line (meta.json).
    static let windowTokens = 256, maxLineTokens = 126
    /// `rel` tells the decoder how far (in lines, clipped) each page token is from the line it writes.
    static let relMax = 5
    static let beamWidth = 4, maxLength = 128

    static let crossNames = (0..<layers).flatMap { ["cross_k\($0)", "cross_v\($0)"] }
    static let selfNames = (0..<layers).flatMap { ["self_k\($0)", "self_v\($0)"] }
    static let newNames = (0..<layers).flatMap { ["new_k\($0)", "new_v\($0)"] }

    /// One English string per line ("" for blank lines). `lines` are one page's blocks in reading order.
    static func translate(_ lines: [String]) throws -> [String] {
        var out = lines.map { _ in "" }
        let keep = lines.indices.filter { !lines[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !keep.isEmpty else { return out }
        let tokenizer = try SourceTokenizer.load()
        let body = keep.map { Array(tokenizer.encode(lines[$0]).prefix(maxLineTokens)) }
        let memories = try OnnxModel.withSession(.mangaEncoder) { encoder in
            try windows(body.map(\.count), budget: windowTokens).map { try Memory(encoding: $0, of: body, with: encoder) }
        }
        try Task.checkCancellation()
        let vocab = try TargetVocab.load()
        try OnnxModel.withSession(.mangaDecoder) { decoder in
            for memory in memories {
                for (line, tokens) in zip(memory.decoded, try beamSearch(memory, decoder)) { out[keep[line]] = vocab.decode(tokens) }
                try Task.checkCancellation()
            }
        }
        return out
    }

    /// A window of whole lines that fits the encoder: `lines` are encoded, `decoded` are translated
    /// from it. A page longer than `budget` is cut into consecutive runs of about half the budget,
    /// each widened with neighbouring lines for context.
    struct Window: Equatable {
        var lines: Range<Int>
        var decoded: Range<Int>
    }

    static func windows(_ lengths: [Int], budget: Int) -> [Window] {
        let n = lengths.count
        let cost = lengths.map { $0 + 1 }   // each line ends with <sep> or </s>
        if 1 + cost.reduce(0, +) <= budget { return [Window(lines: 0..<n, decoded: 0..<n)] }
        var out: [Window] = []
        var i = 0
        while i < n {
            var j = i, used = 0
            while j < n, j == i || used + cost[j] <= budget / 2 {
                used += cost[j]
                j += 1
            }
            var lo = i, hi = j, total = used + 1
            var grew = true
            while grew {
                grew = false
                if hi < n, total + cost[hi] <= budget { total += cost[hi]; hi += 1; grew = true }
                if lo > 0, total + cost[lo - 1] <= budget { total += cost[lo - 1]; lo -= 1; grew = true }
            }
            out.append(Window(lines: lo..<hi, decoded: i..<j))
            i = j
        }
        return out
    }

    /// The encoder's output for one window, plus each decoded line's `rel` row.
    struct Memory {
        let decoded: Range<Int>
        /// `mem_bias`, `cross_k{i}` and `cross_v{i}`, shared by every row of the decoder batch.
        let outputs: [String: OnnxModel.Value]
        let rels: [[Int64]]

        init(encoding window: Window, of body: [[Int]], with encoder: OnnxModel.Session) throws {
            var ids = [bos], line = [0]
            for j in window.lines {
                ids += body[j] + [j < window.lines.upperBound - 1 ? sep : eos]
                line += Array(repeating: j - window.lines.lowerBound, count: body[j].count + 1)
            }
            outputs = try encoder.run(["input_ids": try OnnxModel.tensor(ids, shape: [1, ids.count]),
                                       "attention_mask": try OnnxModel.tensor(ids.map { _ in 1 }, shape: [1, ids.count])],
                                      outputs: ["mem_bias"] + crossNames)
            decoded = window.decoded
            rels = window.decoded.map { target in
                let d = target - window.lines.lowerBound
                return line.map { Int64(min(relMax, max(-relMax, $0 - d)) + relMax) }
            }
        }
    }

    /// Beam search with length-normalised scores; every line keeps its own `beamWidth` beams and
    /// stops once its best finished hypothesis can't be beaten.
    static func beamSearch(_ memory: Memory, _ decoder: OnnxModel.Session) throws -> [[Int]] {
        let n = memory.rels.count, width = memory.rels[0].count
        var beams: [[[Int]]] = Array(repeating: [[]], count: n)
        var scores: [[Float]] = Array(repeating: [0], count: n)
        var finished: [[(score: Float, tokens: [Int])]] = Array(repeating: [], count: n)
        var alive = Array(0..<n)
        var cache = try selfNames.map { _ in try OnnxModel.tensor([Float](), shape: [n, heads, 0, headDim]) }
        var tokens = Array(repeating: bos, count: n)
        var rel = memory.rels.flatMap { $0 }

        for step in 0..<maxLength {
            var feed = memory.outputs
            feed["token"] = try OnnxModel.tensor(tokens, shape: [tokens.count, 1])
            feed["pos"] = try OnnxModel.tensor([step], shape: [1])
            feed["rel"] = try OnnxModel.tensor(rel, shape: [tokens.count, width])
            for (name, value) in zip(selfNames, cache) { feed[name] = value }
            let out = try decoder.run(feed, outputs: ["logits"] + newNames)
            let logits = try OnnxModel.floats(out["logits"]!)
            let vocab = logits.count / tokens.count

            var gather: [Int] = [], nextAlive: [Int] = [], nextTokens: [Int] = [], nextRel: [Int64] = []
            var row = 0
            for line in alive {
                // The 2k best (beam, token) extensions by total log-probability, best first.
                var top: [(score: Float, beam: Int, token: Int)] = []
                for beam in beams[line].indices {
                    let base = scores[line][beam] - logSumExp(logits[(row + beam) * vocab ..< (row + beam + 1) * vocab])
                    for token in 0..<vocab {
                        let score = base + logits[(row + beam) * vocab + token]
                        guard top.count < 2 * beamWidth || score > top[top.count - 1].score else { continue }
                        let at = top.firstIndex { $0.score < score } ?? top.count
                        top.insert((score, beam, token), at: at)
                        if top.count > 2 * beamWidth { top.removeLast() }
                    }
                }
                var kept: [[Int]] = [], keptScores: [Float] = [], sources: [Int] = []
                for candidate in top {
                    let prefix = beams[line][candidate.beam]
                    if candidate.token == eos {
                        finished[line].append((candidate.score / Float(prefix.count + 1), prefix))
                    } else {
                        kept.append(prefix + [candidate.token])
                        keptScores.append(candidate.score)
                        sources.append(row + candidate.beam)
                    }
                    if kept.count == beamWidth { break }
                }
                let bestFinished = finished[line].map(\.score).max() ?? -.infinity
                let done = finished[line].count >= beamWidth && bestFinished >= keptScores.max()! / Float(step + 1)
                row += beams[line].count
                beams[line] = kept
                scores[line] = keptScores
                if !done {
                    nextAlive.append(line)
                    gather += sources
                    nextTokens += kept.map { $0.last! }
                    for _ in kept { nextRel += memory.rels[line] }
                }
            }
            alive = nextAlive
            if alive.isEmpty { break }
            // The self-attention caches follow the surviving beams.
            cache = try newNames.map { try rows(gather, of: out[$0]!) }
            tokens = nextTokens
            rel = nextRel
        }
        return (0..<n).map { line in
            if let best = finished[line].max(by: { $0.score < $1.score }) { return best.tokens }
            return beams[line][scores[line].indices.max { scores[line][$0] < scores[line][$1] }!]
        }
    }

    private static func logSumExp(_ values: ArraySlice<Float>) -> Float {
        let peak = values.max()!
        return peak + log(values.reduce(0) { $0 + exp($1 - peak) })
    }

    /// The batch rows `indices` of a `[B, …]` float tensor, as a new `[indices.count, …]` tensor.
    private static func rows(_ indices: [Int], of value: OnnxModel.Value) throws -> OnnxModel.Value {
        var shape = value.shape
        let floats = try OnnxModel.floats(value)
        let stride = floats.count / max(1, shape[0])
        var picked: [Float] = []
        picked.reserveCapacity(indices.count * stride)
        for i in indices { picked += floats[i * stride ..< (i + 1) * stride] }
        shape[0] = indices.count
        return try OnnxModel.tensor(picked, shape: shape)
    }

    /// The Japanese side: a SentencePiece Unigram model with byte fallback, as Hugging Face
    /// `tokenizers` runs it (no normaliser; spaces become ▁; added tokens such as rare kanji are
    /// matched first, longest first). Loaded per page, so its ~100k pieces aren't kept resident.
    struct SourceTokenizer {
        let pieces: [String: (id: Int, score: Float)]
        let longestPiece: Int
        let added: [String: Int]
        let longestAdded: Int
        let unk: Int
        let unkScore: Float
        /// Ids of the `<0x00>`…`<0xFF>` pieces.
        let bytes: [Int]?

        static func load() throws -> SourceTokenizer {
            let data = try Data(contentsOf: try ModelStore.url(.mangaSourceVocab))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let vocab = json["vocab"] as? [[Any]] else { throw PipelineError.model("enc-vocab.json is malformed") }
            return SourceTokenizer(vocab: vocab.compactMap { entry in
                guard entry.count == 2, let piece = entry[0] as? String, let score = entry[1] as? NSNumber else { return nil }
                return (piece, score.floatValue)
            }, added: json["added"] as? [String: Int] ?? [:], unk: json["unk_id"] as? Int ?? 0)
        }

        init(vocab: [(piece: String, score: Float)], added: [String: Int], unk: Int) {
            var pieces: [String: (id: Int, score: Float)] = [:]
            pieces.reserveCapacity(vocab.count)
            for (id, entry) in vocab.enumerated() where pieces[entry.piece] == nil { pieces[entry.piece] = (id, entry.score) }
            self.pieces = pieces
            longestPiece = vocab.map(\.piece.unicodeScalars.count).max() ?? 1
            self.added = added
            longestAdded = added.keys.map(\.unicodeScalars.count).max() ?? 0
            self.unk = unk
            unkScore = (vocab.map(\.score).min() ?? 0) - 10
            let byteIDs = (0..<256).map { pieces[String(format: "<0x%02X>", $0)]?.id }
            bytes = byteIDs.contains(nil) ? nil : byteIDs.map { $0! }
        }

        func encode(_ text: String) -> [Int] {
            let scalars = Array(text.unicodeScalars)
            var ids: [Int] = []
            var start = 0, i = 0
            while i < scalars.count {
                if let (id, length) = addedToken(in: scalars, at: i) {
                    ids += unigram(scalars[start..<i])
                    ids.append(id)
                    i += length
                    start = i
                } else {
                    i += 1
                }
            }
            return ids + unigram(scalars[start...])
        }

        private func addedToken(in scalars: [Unicode.Scalar], at i: Int) -> (Int, Int)? {
            for length in stride(from: min(longestAdded, scalars.count - i), through: 1, by: -1) {
                if let id = added[Self.string(scalars[i..<i + length])] { return (id, length) }
            }
            return nil
        }

        /// Viterbi over pieces; an uncovered character costs `unkScore` and is then spelled out as bytes.
        private func unigram(_ segment: ArraySlice<Unicode.Scalar>) -> [Int] {
            let text = segment.map { $0 == " " ? "\u{2581}" : $0 }
            guard !text.isEmpty else { return [] }
            var best = [Float](repeating: -.infinity, count: text.count + 1)
            var from = [(start: Int, id: Int)](repeating: (0, 0), count: text.count + 1)
            best[0] = 0
            for i in text.indices where best[i] > -.infinity {
                var coversCharacter = false
                for length in 1...min(longestPiece, text.count - i) {
                    guard let piece = pieces[Self.string(text[i..<i + length])] else { continue }
                    if length == 1 { coversCharacter = true }
                    if best[i] + piece.score > best[i + length] {
                        best[i + length] = best[i] + piece.score
                        from[i + length] = (i, piece.id)
                    }
                }
                if !coversCharacter, best[i] + unkScore > best[i + 1] {
                    best[i + 1] = best[i] + unkScore
                    from[i + 1] = (i, unk)
                }
            }
            var path: [(range: Range<Int>, id: Int)] = []
            var end = text.count
            while end > 0 {
                path.append((from[end].start..<end, from[end].id))
                end = from[end].start
            }
            return path.reversed().flatMap { step -> [Int] in
                guard step.id == unk, let bytes else { return [step.id] }
                return Self.string(text[step.range]).utf8.map { bytes[Int($0)] }
            }
        }

        private static func string(_ scalars: some Sequence<Unicode.Scalar>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars)
            return String(view)
        }
    }

    /// The English side: SentencePiece pieces; ▁ is a space and `<0xNN>` pieces are UTF-8 bytes.
    struct TargetVocab {
        let pieces: [String]

        static func load() throws -> TargetVocab {
            struct File: Decodable { let pieces: [String] }
            return TargetVocab(pieces: try JSONDecoder().decode(File.self, from: Data(contentsOf: try ModelStore.url(.mangaTargetVocab))).pieces)
        }

        func decode(_ ids: [Int]) -> String {
            var bytes: [UInt8] = []
            for id in ids where id > 3 && id < pieces.count {   // 0…3: <pad> <s> </s> <unk>
                let piece = pieces[id]
                if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"), let byte = UInt8(piece.dropFirst(3).prefix(2), radix: 16) {
                    bytes.append(byte)
                } else {
                    bytes += piece.replacingOccurrences(of: "\u{2581}", with: " ").utf8
                }
            }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }
}
