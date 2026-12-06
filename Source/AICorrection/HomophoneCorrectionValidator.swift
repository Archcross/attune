// Copyright (c) 2026 and onwards The ArchCross Attune Authors.
//
// Permission is hereby granted, free of charge, to any person
// obtaining a copy of this software and associated documentation
// files (the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice shall be
// included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
// EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
// OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.

import Foundation
import NaturalLanguage

/// 組字區單一位置供驗證器檢查的模型。
struct HomophonePosition: Equatable, Sendable {
    let gridIndex: Int
    let reading: String
    let currentValue: String
    let isOverridden: Bool
    let isUserSelected: Bool
    let isSingleCodePointPerReading: Bool
    var isUserPhrase: Bool = false
    var nodeRange: Range<Int>?
}

/// 擷取出的待校正片段（不包含觸發校正的句讀標點本身）。
struct HomophoneSegment: Equatable, Sendable {
    let positions: [HomophonePosition]

    var text: String {
        positions.map(\.currentValue).joined()
    }

    var readings: [String] {
        positions.map(\.reading)
    }
}

/// 以組字格線與現用詞庫核對模型提出的修改。
enum HomophoneCorrectionValidator {
    /// 觸發校正的句讀標點。
    static let triggerPunctuations: Set<String> = ["，", "。", "？", "！", "；", "："]

    /// 中英文可校正位置的標點觸發門檻。
    static let minimumSegmentLength = 2

    /// 停頓觸發需要四個可校正位置，或至少三個字母的英文詞。
    static let minimumIdleSegmentLength = 4

    /// 判斷指定位置是否為可參與校正的一般注音字元（排除標點、英數符號、空白與非單字元節點）。
    static func isCorrectableBopomofoPosition(_ position: HomophonePosition) -> Bool {
        !position.reading.isEmpty
            && !position.reading.hasPrefix("_")
            && position.reading != " "
            && position.isSingleCodePointPerReading
            && position.currentValue.count == 1
    }

    static let maximumSegmentLength = 64

    static func extractSegmentBeforePunctuation(
        positions: [HomophonePosition],
        punctuationGridIndex: Int,
        alreadyCorrectedUpTo: Int
    ) -> HomophoneSegment? {
        guard positions.indices.contains(punctuationGridIndex),
            triggerPunctuations.contains(positions[punctuationGridIndex].currentValue)
        else { return nil }
        return extractSegment(positions, end: punctuationGridIndex,
                              lowerBound: alreadyCorrectedUpTo, minimumLength: minimumSegmentLength)
    }

    static func extractTrailingSegment(
        positions: [HomophonePosition],
        alreadyCorrectedUpTo: Int,
        minimumLength: Int = minimumIdleSegmentLength
    ) -> HomophoneSegment? {
        extractSegment(positions, end: positions.count,
                       lowerBound: alreadyCorrectedUpTo, minimumLength: minimumLength)
    }

    private static func extractSegment(
        _ positions: [HomophonePosition], end: Int, lowerBound: Int, minimumLength: Int
    ) -> HomophoneSegment? {
        let bound = max(0, lowerBound)
        guard bound < end else { return nil }
        let lastPunctuation = positions[bound..<end].lastIndex {
            triggerPunctuations.contains($0.currentValue)
        }
        let start = lastPunctuation.map { $0 + 1 } ?? bound
        let slice = positions[start..<end]
        let correctable = slice.filter {
            (isCorrectableBopomofoPosition($0) && isHan($0.currentValue)) || isEnglishPosition($0)
        }
        let hasEnglishWord = slice.indices.dropFirst(2).contains { index in
            slice[(index - 2)...index].allSatisfy(isEnglishPosition)
        }
        guard slice.count <= maximumSegmentLength,
            correctable.count >= minimumLength || hasEnglishWord,
            correctable.contains(where: { !$0.isUserSelected && !$0.isUserPhrase && !$0.isOverridden })
        else { return nil }
        return HomophoneSegment(positions: Array(slice))
    }

}

struct HomophoneReplacement: Equatable, Sendable {
    struct Node: Equatable, Sendable {
        let readings: [String]
        let value: String
    }

    let startIndex: Int
    let originalReadings: [String]
    let originalValues: [String]
    let nodes: [Node]

    var endIndex: Int { startIndex + originalValues.count }
    var delta: Int { nodes.reduce(0) { $0 + $1.readings.count } - originalValues.count }
}

struct HomophoneCorrectionPlan: Equatable, Sendable {
    enum Tier: Equatable, Sendable {
        case automatic
        case suggestion
    }

    let tier: Tier
    let replacements: [HomophoneReplacement]
    let correctedText: String

    func remap(_ index: Int) -> Int {
        index + replacements.filter { $0.endIndex <= index }.reduce(0) { $0 + $1.delta }
    }
}

extension HomophoneCorrectionValidator {
    private enum TokenKind: Equatable {
        case han, english, literal
    }

    private struct Token {
        let text: String
        let kind: TokenKind
        let positions: Range<Int>
        var protected = false
    }

    private struct SegmentEdit {
        let original: Range<Int>
        let corrected: Range<Int>
    }

    private static let protectedPatterns: [NSRegularExpression] = [
        #"(?i)(?:[a-z][a-z0-9+.-]*://|www\.)[a-z0-9._~:/?#\[\]@!$&'()*+,;=%-]+"#,
        #"(?i)[a-z0-9._%+-]+@[a-z0-9.-]+(?:\.[a-z]+)?"#,
        #"`[^`]*`|[A-Za-z0-9]+(?:[._/\\:#@-][A-Za-z0-9]+)+|[#@_]\w+|[a-z][A-Z][A-Za-z]*"#,
        #"[A-Za-z]+[0-9][A-Za-z0-9]*|[0-9]+[A-Za-z][A-Za-z0-9]*"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let latinText = try! NSRegularExpression(
        pattern: #"[\p{Latin}\p{M}]+(?:[ \t]+[\p{Latin}\p{M}]+)*"#)

    private static func foreignWordRanges(in text: String) -> [NSRange] {
        latinText.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).compactMap {
            guard let range = Range($0.range, in: text) else { return nil }
            let fragment = text[range]
            if fragment.unicodeScalars.contains(where: { !$0.isASCII }) { return $0.range }
            guard fragment.split(whereSeparator: \.isWhitespace).count >= 3 else { return nil }
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(fragment))
            if let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
                language != .english, confidence >= 0.85
            {
                return $0.range
            }
            return nil
        }
    }

    private static func isHan(_ text: String) -> Bool {
        text.range(of: #"^\p{Han}$"#, options: .regularExpression) != nil
    }

    private static func asciiLetter(_ text: String) -> UInt8? {
        let folded = text.folding(options: [.widthInsensitive], locale: nil)
        guard let byte = folded.utf8.first, folded.utf8.count == 1,
            (65...90).contains(byte) || (97...122).contains(byte)
        else { return nil }
        return byte
    }

    static func isEnglishPosition(_ position: HomophonePosition) -> Bool {
        position.reading.hasPrefix("_letter_") && asciiLetter(position.currentValue) != nil
    }

    private static func tokenize(
        _ values: [String], kindAt: (Int, String) -> TokenKind
    ) -> [Token] {
        var tokens: [Token] = []
        var index = 0
        while index < values.count {
            let kind = kindAt(index, values[index])
            var end = index + 1
            if kind == .english {
                while end < values.count, kindAt(end, values[end]) == .english {
                    end += 1
                }
            }
            tokens.append(Token(text: values[index..<end].joined(), kind: kind, positions: index..<end))
            index = end
        }
        return tokens
    }

    private static func protectedTokens(_ positions: [HomophonePosition]) -> [Token] {
        let values = positions.map(\.currentValue)
        var tokens = tokenize(values) { index, value in
            if isCorrectableBopomofoPosition(positions[index]), isHan(value) {
                return .han
            }
            return isEnglishPosition(positions[index]) ? .english : .literal
        }
        let original = values.joined()
        let folded = original.folding(options: [.widthInsensitive], locale: nil)
        let protectedRanges = protectedPatterns.flatMap {
            $0.matches(in: folded, range: NSRange(location: 0, length: folded.utf16.count)).map(\.range)
        } + foreignWordRanges(in: folded)
        let hasKana = original.range(of: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#, options: .regularExpression) != nil
        var offset = 0
        for index in tokens.indices {
            let token = tokens[index]
            let length = token.text.folding(options: [.widthInsensitive], locale: nil).utf16.count
            let range = NSRange(location: offset, length: length)
            offset += length
            tokens[index].protected = token.kind == .literal || (hasKana && token.kind == .han)
                || protectedRanges.contains { NSIntersectionRange($0, range).length > 0 }
                || positions[token.positions].contains { $0.isUserSelected || $0.isOverridden || $0.isUserPhrase }
        }
        return tokens
    }

    /// 尋找唯一的最少編輯對齊。英文字以整詞對齊，符號與其他語言只能原樣保留。
    private static func uniqueEdits(from old: [Token], to new: [Token]) -> [SegmentEdit]? {
        enum Step { case match, swap, delete, insert }
        struct Cell {
            var cost: Int = Int.max
            var paths: Int = 0
            var step: Step?
        }
        let width = new.count + 1
        var table = Array(repeating: Cell(), count: (old.count + 1) * width)
        table[0] = Cell(cost: 0, paths: 1, step: nil)
        for i in 0...old.count {
            for j in 0...new.count {
                let index = i * width + j
                func consider(_ previous: Cell, cost: Int, step: Step) {
                    guard previous.paths > 0 else { return }
                    let score = previous.cost + cost
                    if score < table[index].cost {
                        table[index] = Cell(cost: score, paths: previous.paths, step: step)
                    } else if score == table[index].cost {
                        table[index].paths = 2
                    }
                }
                if i > 0, j > 0 {
                    let a = old[i - 1], b = new[j - 1]
                    let previous = table[index - width - 1]
                    if a.text == b.text {
                        consider(previous, cost: 0, step: .match)
                    } else if a.kind == b.kind, a.kind != .literal {
                        // 手選中文字若遭模型替換，只保留原字。網址等英文字串須完整相符。
                        if !a.protected || a.kind == .han {
                            consider(previous, cost: 1, step: .swap)
                        }
                    }
                }
                if i > 0, old[i - 1].kind == .han, !old[i - 1].protected {
                    consider(table[index - width], cost: 1, step: .delete)
                }
                if j > 0, new[j - 1].kind == .han {
                    consider(table[index - 1], cost: 1, step: .insert)
                }
            }
        }
        guard let final = table.last, final.paths == 1 else { return nil }
        var i = old.count, j = new.count
        var edits: [SegmentEdit] = []
        var end: (Int, Int)?
        func finishEdit() {
            if let end {
                edits.append(SegmentEdit(original: i..<end.0, corrected: j..<end.1))
            }
            end = nil
        }
        while let step = table[i * width + j].step {
            switch step {
            case .match:
                finishEdit()
                i -= 1
                j -= 1
            case .swap where old[i - 1].protected || old[i - 1].kind == .english:
                finishEdit()
                i -= 1
                j -= 1
                if !old[i].protected {
                    edits.append(SegmentEdit(original: i..<(i + 1), corrected: j..<(j + 1)))
                }
            case .swap, .delete, .insert:
                if end == nil { end = (i, j) }
                if step != .insert { i -= 1 }
                if step != .delete { j -= 1 }
            }
        }
        finishEdit()
        return edits.reversed()
    }

    private static func englishNodes(original: String, corrected: String) -> [HomophoneReplacement.Node]? {
        let originalLetters = original.compactMap { asciiLetter(String($0)) }
        let correctedLetters = corrected.compactMap { asciiLetter(String($0)) }
        let source = originalLetters.map { $0 | 32 }
        let target = correctedLetters.map { $0 | 32 }
        let limit = max(1, source.count / 3)
        guard source.count >= 2, target.count >= 2, source != target,
            abs(source.count - target.count) <= limit
        else { return nil }

        // 拼字保留原詞的字寬與大小寫，單次相鄰轉置算一次拼字修正。
        var distance = (0...target.count).map { $0 }
        var previousRow = distance
        for i in source.indices {
            var row = [i + 1]
            for j in target.indices {
                let substitution = distance[j] + (source[i] == target[j] ? 0 : 1)
                var cost = min(substitution, distance[j + 1] + 1, row[j] + 1)
                if i > 0, j > 0, source[i] == target[j - 1], source[i - 1] == target[j] {
                    cost = min(cost, previousRow[j - 1] + 1)
                }
                row.append(cost)
            }
            previousRow = distance
            distance = row
        }
        guard distance[target.count] <= limit else { return nil }
        let sourceCharacters = Array(original)
        let allUppercase = originalLetters.allSatisfy { $0 < 97 }
        let titleCase = originalLetters.first.map { $0 < 97 } == true
            && originalLetters.dropFirst().allSatisfy { $0 >= 97 }
        return target.enumerated().map { index, lower in
            let sourceIndex = min(index, originalLetters.count - 1)
            let uppercase = allUppercase || (titleCase ? index == 0 : originalLetters[sourceIndex] < 97)
            let styled = uppercase ? lower - 32 : lower
            let fullWidth = sourceCharacters[sourceIndex].unicodeScalars.first.map { $0.value >= 0xFF00 } == true
            let scalar = UnicodeScalar(Int(styled) + (fullWidth ? 0xFEE0 : 0))!
            return HomophoneReplacement.Node(
                readings: ["_letter_" + String(UnicodeScalar(lower - 32))], value: String(scalar))
        }
    }

    /// 只對詞表無收錄且只有一種合法相鄰轉置的英文詞提出建議。
    static func spellingPlan(
        segment: HomophoneSegment, containsWord: (String) -> Bool
    ) -> HomophoneCorrectionPlan? {
        let positions = segment.positions
        guard let first = positions.first, positions.count <= maximumSegmentLength else { return nil }
        var replacements: [HomophoneReplacement] = []
        var revisedValues = positions.map(\.currentValue)
        for token in protectedTokens(positions) where token.kind == .english && !token.protected {
            let source = positions[token.positions]
            guard token.positions.count >= 3, source.allSatisfy({ position in
                guard let letter = asciiLetter(position.currentValue) else { return false }
                return position.isSingleCodePointPerReading
                    && position.reading == "_letter_" + String(UnicodeScalar((letter | 32) - 32))
            }) else { continue }
            let word = token.text.folding(options: [.widthInsensitive], locale: nil).lowercased()
            guard !containsWord(word), !containsWord(word.capitalized), !containsWord(word.uppercased()),
                let candidate = uniqueTransposition(of: word, containsWord: containsWord),
                let nodes = englishNodes(original: token.text, corrected: candidate)
            else { continue }
            replacements.append(HomophoneReplacement(
                startIndex: first.gridIndex + token.positions.lowerBound,
                originalReadings: source.map(\.reading), originalValues: source.map(\.currentValue),
                nodes: nodes))
            revisedValues.replaceSubrange(token.positions, with: nodes.map(\.value))
        }
        guard !replacements.isEmpty else { return nil }
        return HomophoneCorrectionPlan(
            tier: .suggestion, replacements: replacements, correctedText: revisedValues.joined())
    }

    private static func uniqueTransposition(
        of word: String, containsWord: (String) -> Bool
    ) -> String? {
        var letters = Array(word.utf8)
        var candidate: String?
        for index in letters.indices.dropLast() where letters[index] != letters[index + 1] {
            letters.swapAt(index, index + 1)
            let transposed = String(decoding: letters, as: UTF8.self)
            letters.swapAt(index, index + 1)
            if containsWord(transposed) {
                guard candidate == nil else { return nil }
                candidate = transposed
            }
        }
        return candidate
    }

    private static let fuzzyPairs: Set<Set<Character>> = [
        ["ㄓ", "ㄗ"], ["ㄔ", "ㄘ"], ["ㄕ", "ㄙ"], ["ㄣ", "ㄥ"], ["ㄢ", "ㄤ"],
        ["ㄋ", "ㄌ"], ["ㄈ", "ㄏ"],
    ]
    private static let tones: Set<Character> = ["ˊ", "ˇ", "ˋ", "˙"]
    private static let physicalKeyRows = ["1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./"]
        .map(Array.init)

    static func areNearReadings(
        _ old: String, _ new: String, standardKeys: (String) -> String?
    ) -> Bool {
        if old == new { return true }
        let oldBase = old.filter { !tones.contains($0) }
        let newBase = new.filter { !tones.contains($0) }
        if oldBase == newBase { return true }

        let differences = zip(old, new).filter { $0 != $1 }
        guard old.count == new.count, differences.count == 1, let pair = differences.first else {
            return false
        }
        if fuzzyPairs.contains([pair.0, pair.1]) { return true }

        guard let oldKeys = standardKeys(old), let newKeys = standardKeys(new),
            oldKeys.count == newKeys.count
        else { return false }
        let keys = zip(oldKeys, newKeys).filter { $0 != $1 }
        guard keys.count == 1, let (keyA, keyB) = keys.first else { return false }
        func point(_ key: Character) -> (row: Int, x: Int)? {
            for (row, characters) in physicalKeyRows.enumerated() {
                if let column = characters.firstIndex(of: key) {
                    // 各列在 ANSI 鍵盤上有橫向錯位，座標以四分之一鍵寬為單位。
                    return (row, column * 4 + [0, 2, 3, 5][row])
                }
            }
            return nil
        }
        guard let a = point(keyA), let b = point(keyB) else { return false }
        let vertical = abs(a.row - b.row)
        return vertical <= 1 && abs(a.x - b.x) <= (vertical == 0 ? 4 : 3)
    }

    static func plan(
        segment: HomophoneSegment,
        correctedText: String,
        candidateReadings: (String, [String]) -> [[String]],
        candidateValues: (String) -> Set<String>,
        standardKeys: (String) -> String?
    ) -> HomophoneCorrectionPlan? {
        let positions = segment.positions
        let corrected = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !positions.isEmpty, positions.count <= maximumSegmentLength,
            corrected.count <= maximumSegmentLength, corrected != segment.text,
            !corrected.contains(where: \.isNewline)
        else { return nil }

        let old = protectedTokens(positions)
        let new = tokenize(corrected.map(String.init)) { _, value in
            if isHan(value) { return .han }
            return asciiLetter(value) != nil ? .english : .literal
        }
        guard let edits = uniqueEdits(from: old, to: new), !edits.isEmpty,
            edits.reduce(0, { $0 + max($1.original.count, $1.corrected.count) }) <= 8
        else { return nil }

        func makeNodes(_ values: [String], readings: [String]) -> [HomophoneReplacement.Node]? {
            if values.isEmpty { return [] }
            let value = values.joined()
            func near(_ candidate: [String]) -> Bool {
                candidate.count == readings.count
                    && zip(readings, candidate).allSatisfy { areNearReadings($0, $1, standardKeys: standardKeys) }
            }
            func allowed(_ candidate: [String]) -> Bool {
                candidate.count == values.count && candidate.allSatisfy {
                    !$0.isEmpty && $0.allSatisfy { ("ㄅ"..."ㄩ").contains($0) || tones.contains($0) }
                }
            }
            if values.count <= 8 {
                let options = candidateReadings(value, readings).filter(allowed)
                if let selected = options.first(where: near) ?? options.first {
                    return [HomophoneReplacement.Node(readings: selected, value: value)]
                }
            }
            guard values.count > 1 else { return nil }
            var nodes: [HomophoneReplacement.Node] = []
            for (index, character) in values.enumerated() {
                let previous = values.count == readings.count ? [readings[index]] : []
                guard let node = makeNodes([character], readings: previous)?.first else { return nil }
                nodes.append(node)
            }
            return nodes
        }

        func gridRange(for edit: SegmentEdit) -> Range<Int> {
            let start = edit.original.lowerBound < old.count
                ? old[edit.original.lowerBound].positions.lowerBound : positions.count
            let end = edit.original.last.map { old[$0].positions.upperBound } ?? start
            return start..<end
        }

        let startIndex = positions[0].gridIndex
        let ranges = edits.map(gridRange(for:))
        func expandedPhrase(
            at index: Int, revised: [String]
        ) -> (Range<Int>, HomophoneReplacement.Node)? {
            let range = ranges[index]
            guard !range.isEmpty, revised.count == range.count,
                let originalNode = positions[range.lowerBound].nodeRange, originalNode.count > range.count
            else { return nil }
            let full = (originalNode.lowerBound - startIndex)..<(originalNode.upperBound - startIndex)
            guard full.lowerBound >= 0, full.upperBound <= positions.count,
                full.lowerBound <= range.lowerBound, range.upperBound <= full.upperBound
            else { return nil }

            for (otherIndex, other) in ranges.enumerated() where otherIndex != index {
                if other.isEmpty {
                    if other.lowerBound > full.lowerBound && other.lowerBound < full.upperBound { return nil }
                } else if full.overlaps(other) {
                    return nil
                }
            }
            guard old.filter({ full.overlaps($0.positions) }).allSatisfy({ $0.kind == .han && !$0.protected })
            else { return nil }

            let readings = positions[full].map(\.reading)
            let values = positions[full].map(\.currentValue)
            let prefix = range.lowerBound - full.lowerBound
            let suffix = full.upperBound - range.upperBound
            let corrected = values.prefix(prefix).joined() + revised.joined() + values.suffix(suffix).joined()
            let candidates = candidateReadings(corrected, readings).filter {
                $0.count == full.count && $0.prefix(prefix) == readings.prefix(prefix)
                    && $0.suffix(suffix) == readings.suffix(suffix)
            }
            let near = candidates.first { candidate in
                zip(readings, candidate).allSatisfy { areNearReadings($0, $1, standardKeys: standardKeys) }
            }
            guard let selected = near ?? candidates.first else { return nil }
            return (full, HomophoneReplacement.Node(readings: selected, value: corrected))
        }

        var replacements: [HomophoneReplacement] = []
        var needsConsent = false
        for (editIndex, edit) in edits.enumerated() {
            var range = ranges[editIndex]
            // 保護段落邊緣與非一對一格線，避免把插入項目放進無法定位的位置。
            if range.isEmpty {
                let neighbors = [edit.original.lowerBound - 1, edit.original.lowerBound]
                    .filter { old.indices.contains($0) }
                guard neighbors.contains(where: { old[$0].kind == .han && !old[$0].protected }),
                    !neighbors.contains(where: { tokenIndex in
                        positions[old[tokenIndex].positions].contains { !$0.isSingleCodePointPerReading }
                    })
                else { return nil }
            }
            var readings = positions[range].map(\.reading)
            let revised = new[edit.corrected]
            var nodes: [HomophoneReplacement.Node]
            if old[edit.original].contains(where: { $0.kind == .english })
                || revised.contains(where: { $0.kind == .english })
            {
                // 英文字只可對應自己的原詞。
                guard edit.original.count == 1, revised.count == 1,
                    let oldWord = old[edit.original].first, let newWord = revised.first,
                    oldWord.kind == .english, newWord.kind == .english,
                    let spelling = englishNodes(original: oldWord.text, corrected: newWord.text)
                else { return nil }
                nodes = spelling
                needsConsent = true
            } else {
                let values = revised.map(\.text)
                if let (expandedRange, phrase) = expandedPhrase(at: editIndex, revised: values) {
                    range = expandedRange
                    readings = positions[range].map(\.reading)
                    nodes = [phrase]
                } else {
                    guard let result = makeNodes(values, readings: readings) else { return nil }
                    nodes = result
                }
                let newReadings = nodes.flatMap(\.readings)
                if newReadings.count != readings.count || !zip(readings, newReadings).allSatisfy({
                    areNearReadings($0, $1, standardKeys: standardKeys)
                }) {
                    needsConsent = true
                }
            }
            let index = startIndex + range.lowerBound
            if let insertion = replacements.last, insertion.startIndex == index,
                insertion.originalValues.isEmpty
            {
                replacements.removeLast()
                nodes = insertion.nodes + nodes
            }
            replacements.append(HomophoneReplacement(
                startIndex: index, originalReadings: readings,
                originalValues: positions[range].map(\.currentValue), nodes: nodes))
        }

        replacements.sort { $0.startIndex < $1.startIndex }
        var revisedValues = positions.map(\.currentValue)
        var revisedReadings = positions.map(\.reading)
        for replacement in replacements.reversed() {
            let range = (replacement.startIndex - startIndex)..<(replacement.endIndex - startIndex)
            revisedValues.replaceSubrange(range, with: replacement.nodes.flatMap { $0.value.map(String.init) })
            revisedReadings.replaceSubrange(range, with: replacement.nodes.flatMap(\.readings))
        }
        if !needsConsent {
            needsConsent = replacements.contains { replacement in
                let range = (replacement.startIndex - startIndex)..<(replacement.endIndex - startIndex)
                return !range.allSatisfy { index in
                    if positions[index].currentValue == revisedValues[index] { return true }
                    return hasLexicalSupport(at: index, original: positions, revisedValues: revisedValues,
                                      revisedReadings: revisedReadings, candidateValues: candidateValues)
                }
            }
        }
        return HomophoneCorrectionPlan(tier: needsConsent ? .suggestion : .automatic,
                                       replacements: replacements, correctedText: revisedValues.joined())
    }

    private static func hasLexicalSupport(
        at index: Int, original: [HomophonePosition], revisedValues: [String],
        revisedReadings: [String], candidateValues: (String) -> Set<String>
    ) -> Bool {
        for start in max(0, index - 3)...index {
            for end in (index + 1)...min(revisedValues.count, start + 4) where end - start >= 2 {
                let range = start..<end
                guard revisedValues[range].allSatisfy(isHan) else { continue }
                let corrected = revisedValues[range].joined()
                let readings = revisedReadings[range].joined(separator: "-")
                if candidateValues(readings).contains(corrected),
                    !candidateValues(original[range].map(\.reading).joined(separator: "-"))
                        .contains(original[range].map(\.currentValue).joined())
                {
                    return true
                }
            }
        }
        // 「在做」和「再做」皆有收錄，句尾的重複次數可佐證「再」。
        guard index > 0, index + 1 < original.count,
            original[index].currentValue == "在", revisedValues[index] == "再",
            ["想", "要", "請", "會", "能", "得", "就", "先"].contains(revisedValues[index - 1]),
            ["做", "試", "等", "去", "來", "說", "看", "問"].contains(revisedValues[index + 1])
        else { return false }
        return ["一次", "一遍", "一回", "一下"].contains(revisedValues.dropFirst(index + 2).joined())
    }
}
