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
    /// 使用者曾在同樣的前文選過這個詞。
    var isLearned: Bool = false
    var nodeRange: Range<Int>?
}

/// 擷取出的待校正組字片段。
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
    private static let triggerPunctuations: Set<String> = ["，", "。", "？", "！", "；", "："]
    private static let punctuationPairs = [
        ",": "，", ".": "。", "?": "？", "!": "！", ";": "；", ":": "：",
    ]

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

    static func isCorrectionBoundary(_ positions: [HomophonePosition], at index: Int) -> Bool {
        let position = positions[index]
        if triggerPunctuations.contains(position.currentValue) { return true }
        guard position.reading.hasPrefix("_half_punctuation_"),
            punctuationPairs[position.currentValue] != nil
        else { return false }

        // 半形句讀也可能是網址、識別碼或程式碼的一部分。
        let folded = positions.map(\.currentValue).joined().folding(options: [.widthInsensitive], locale: nil)
        let leadingText = positions[..<index].map(\.currentValue).joined()
            .folding(options: [.widthInsensitive], locale: nil)
        let offset = leadingText.utf16.count
        let range = NSRange(location: 0, length: folded.utf16.count)
        return !protectedPatterns.contains { pattern in
            pattern.matches(in: folded, range: range).contains { NSLocationInRange(offset, $0.range) }
        }
    }

    static func extractSegmentBeforePunctuation(
        positions: [HomophonePosition],
        punctuationGridIndex: Int,
        alreadyCorrectedUpTo: Int,
        protectedTerms: [String] = []
    ) -> HomophoneSegment? {
        guard positions.indices.contains(punctuationGridIndex),
            isCorrectionBoundary(positions, at: punctuationGridIndex)
        else { return nil }
        return extractSegment(positions, start: clauseStart(positions, end: punctuationGridIndex, lowerBound: alreadyCorrectedUpTo),
                              end: punctuationGridIndex, minimumLength: minimumSegmentLength,
                              limit: maximumSegmentLength - 1, protectedTerms: protectedTerms)
    }

    static func extractTrailingSegment(
        positions: [HomophonePosition],
        alreadyCorrectedUpTo: Int,
        minimumLength: Int = minimumIdleSegmentLength,
        protectedTerms: [String] = []
    ) -> HomophoneSegment? {
        extractSegment(positions, start: clauseStart(positions, end: positions.count, lowerBound: alreadyCorrectedUpTo),
                       end: positions.count, minimumLength: minimumLength,
                       limit: maximumSegmentLength, protectedTerms: protectedTerms)
    }

    /// 模式 C 手動觸發時跨標點擷取整個組字區；若超過上限則對齊尾端完整格線節點。
    static func extractManualSegment(
        positions: [HomophonePosition],
        protectedTerms: [String] = []
    ) -> HomophoneSegment? {
        extractSegment(positions, start: 0, end: positions.count,
                       minimumLength: minimumSegmentLength,
                       limit: maximumSegmentLength, protectedTerms: protectedTerms)
    }

    /// 擷取待校正句段之前的唯讀前文脈絡，幫助模型判斷跨句語意。
    static func extractPrecedingContext(
        positions: [HomophonePosition],
        before segmentStartIndex: Int,
        maxLength: Int = 24
    ) -> String {
        guard maxLength > 0 else { return "" }
        let prefixText = positions
            .prefix { $0.gridIndex < segmentStartIndex }
            .map(\.currentValue)
            .joined()
        guard !prefixText.isEmpty else { return "" }
        return String(prefixText.suffix(maxLength).drop(while: \.isWhitespace))
    }

    private static let sentenceEndings: Set<String> = ["。", "！", "？", ".", "!", "?"]

    /// 「錢，花在哪裡」的「錢」單獨一個字無從判斷，和後面的句子一起檢查。
    private static func clauseStart(
        _ positions: [HomophonePosition], end: Int, lowerBound: Int
    ) -> Int {
        let start = lastBoundaryStart(positions, end: end, lowerBound: lowerBound)
        guard start >= 2, start < end, isCorrectionBoundary(positions, at: start - 1),
            !sentenceEndings.contains(positions[start - 1].currentValue),
            isCorrectableBopomofoPosition(positions[start - 2]),
            start == 2 || isCorrectionBoundary(positions, at: start - 3)
        else { return start }
        return start - 2
    }

    private static func lastBoundaryStart(
        _ positions: [HomophonePosition], end: Int, lowerBound: Int
    ) -> Int {
        let bound = max(0, lowerBound)
        guard bound < end else { return bound }
        let lastPunctuation = (bound..<end).reversed().first {
            isCorrectionBoundary(positions, at: $0)
        }
        return lastPunctuation.map { $0 + 1 } ?? bound
    }

    private static func extractSegment(
        _ positions: [HomophonePosition], start initialStart: Int, end: Int, minimumLength: Int,
        limit: Int, protectedTerms: [String]
    ) -> HomophoneSegment? {
        guard initialStart < end else { return nil }
        var start = initialStart
        if end - start > limit {
            // 長組字取靠近游標的範圍，從可編輯的完整詞或格線節點開始。
            let tokens = protectedTokens(Array(positions[start..<end]), protectedTerms: protectedTerms)
            let firstAllowed = end - limit
            guard let token = tokens.first(where: { token in
                let index = start + token.positions.lowerBound
                let position = positions[index]
                return index >= firstAllowed && token.kind != .literal && token.kind != .whitespace
                    && !token.protected
                    && (position.nodeRange?.lowerBound ?? position.gridIndex) == position.gridIndex
            }) else { return nil }
            start += token.positions.lowerBound
        }
        let slice = Array(positions[start..<end])
        let correctable = slice.filter {
            (isCorrectableBopomofoPosition($0) && isHan($0.currentValue)) || isEnglishPosition($0)
        }
        let hasEnglishWord = slice.indices.dropFirst(2).contains { index in
            slice[(index - 2)...index].allSatisfy(isEnglishPosition)
        }
        let sliceTokens = protectedTokens(slice, protectedTerms: protectedTerms)
        let hasEditableToken = sliceTokens.contains { token in
            (token.kind == .han || token.kind == .english) && !token.protected
        }
        guard (correctable.count >= minimumLength || hasEnglishWord), hasEditableToken,
            correctable.contains(where: { !$0.isUserSelected && !$0.isUserPhrase && !$0.isOverridden })
        else { return nil }
        return HomophoneSegment(positions: slice)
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
    var addedPositions: Int { nodes.reduce(0) { $0 + $1.readings.count } - originalReadings.count }
}

struct HomophoneCorrectionPlan: Equatable, Sendable {
    enum Tier: Equatable, Sendable {
        case automatic
        case suggestion
    }

    let tier: Tier
    let replacements: [HomophoneReplacement]
    let correctedText: String

    var requiringConsent: HomophoneCorrectionPlan {
        HomophoneCorrectionPlan(tier: .suggestion, replacements: replacements, correctedText: correctedText)
    }

    /// 原文中會被改掉的位置。補字沒有對應的原文，標示它後面的字。
    var markedIndices: [Int] {
        replacements.flatMap { edit -> [Int] in
            let characters = edit.nodes.flatMap { $0.value.map(String.init) }
            guard characters.count == edit.originalValues.count else {
                return Array(edit.startIndex..<max(edit.endIndex, edit.startIndex + 1))
            }
            return characters.indices.filter { characters[$0] != edit.originalValues[$0] }
                .map { edit.startIndex + $0 }
        }
    }

    var hasInsertion: Bool { replacements.contains { $0.addedPositions > 0 } }

    func remap(_ index: Int) -> Int {
        index + replacements.filter { $0.endIndex <= index }.reduce(0) { $0 + $1.addedPositions }
    }
}

extension HomophoneCorrectionValidator {
    private enum TokenKind: Equatable {
        case han, english, punctuation, whitespace, literal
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

    /// 指定 `sc=` 只比對字元本身的文字系統。省略時「。」「、」「「」等共用標點也會被視為漢字。
    private static func isHan(_ text: String) -> Bool {
        text.range(of: #"^\p{sc=Han}$"#, options: .regularExpression) != nil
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

    private static func protectedTermRanges(in folded: String, terms: [String]) -> [NSRange] {
        guard !terms.isEmpty, !folded.isEmpty else { return [] }
        var ranges: [NSRange] = []
        for rawTerm in terms {
            let query = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.widthInsensitive], locale: nil)
            guard !query.isEmpty else { continue }
            var searchStart = folded.startIndex
            while searchStart < folded.endIndex,
                let found = folded.range(of: query, options: [.literal], range: searchStart..<folded.endIndex)
            {
                ranges.append(NSRange(found, in: folded))
                searchStart = found.upperBound
            }
        }
        return ranges
    }

    private static func protectedTokens(
        _ positions: [HomophonePosition], protectedTerms: [String] = []
    ) -> [Token] {
        let values = positions.map(\.currentValue)
        var tokens = tokenize(values) { index, value in
            if isCorrectableBopomofoPosition(positions[index]), isHan(value) {
                return .han
            }
            if isEnglishPosition(positions[index]) { return .english }
            if positions[index].isSingleCodePointPerReading,
                positions[index].reading.contains("_punctuation"),
                punctuationPairs[value] != nil || triggerPunctuations.contains(value)
            {
                return .punctuation
            }
            return value.allSatisfy(\.isWhitespace) ? .whitespace : .literal
        }
        let original = values.joined()
        let folded = original.folding(options: [.widthInsensitive], locale: nil)
        let protectedRanges = protectedPatterns.flatMap {
            $0.matches(in: folded, range: NSRange(location: 0, length: folded.utf16.count)).map(\.range)
        } + foreignWordRanges(in: folded) + protectedTermRanges(in: folded, terms: protectedTerms)
        let hasKana = original.range(of: #"[\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Hangul}]"#, options: .regularExpression) != nil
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

    private static let meaningMarkers = Set("不沒無未非勿別莫甭否零一二三四五六七八九十百千萬億兩")
    private static let maximumMissingHanCharacters = 2
    private static let oppositeCharacters: Set<Set<String>> = [
        ["買", "賣"], ["開", "關"], ["上", "下"], ["左", "右"], ["進", "退"],
        ["升", "降"], ["增", "減"], ["漲", "跌"], ["收", "付"], ["得", "失"],
    ]
    private static let englishNegations: Set<String> = [
        "cannot", "neither", "never", "no", "none", "nor", "not", "without",
    ]

    private static func changesMeaning(_ source: String, _ target: String) -> Bool {
        !meaningMarkers.isDisjoint(with: source) || !meaningMarkers.isDisjoint(with: target)
            || oppositeCharacters.contains([source, target])
    }

    /// 等長的兩段文字是否改動否定詞、數字或相反詞。
    static func changesMeaning(from original: String, to corrected: String) -> Bool {
        zip(original, corrected).contains { $0 != $1 && changesMeaning(String($0), String($1)) }
    }

    /// 標示片段中可由模型更動的中文字位置。
    static func editableHanPositions(
        in segment: HomophoneSegment, protectedTerms: [String] = []
    ) -> [Bool] {
        var result = Array(repeating: false, count: segment.positions.count)
        for token in protectedTokens(segment.positions, protectedTerms: protectedTerms)
        where token.kind == .han && !token.protected {
            for index in token.positions { result[index] = true }
        }
        return result
    }

    /// 英文逐詞、中文及標點逐字對齊。所有空白原位保留。
    private static func alignedEdits(
        from old: [Token], to new: [Token], allowsMeaningChange: Bool = false
    ) -> [SegmentEdit]? {
        guard old.count == new.count else { return nil }
        var edits: [SegmentEdit] = []
        for (index, pair) in zip(old, new).enumerated() {
            let (source, target) = pair
            if source.text == target.text { continue }
            guard source.kind == target.kind else { return nil }
            switch source.kind {
            case .han:
                if source.protected { continue }
                guard allowsMeaningChange || !changesMeaning(source.text, target.text)
                else { return nil }
                if let previous = edits.last, previous.original.upperBound == index,
                    old[index - 1].kind == .han,
                    old[index - 1].positions.upperBound == source.positions.lowerBound
                {
                    edits[edits.count - 1] = SegmentEdit(
                        original: previous.original.lowerBound..<(index + 1),
                        corrected: previous.corrected.lowerBound..<(index + 1))
                    continue
                }
            case .english:
                let a = source.text.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
                let b = target.text.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
                if a == b { continue }
                guard !source.protected, a.count == b.count,
                    !englishNegations.contains(a), !englishNegations.contains(b)
                else { return nil }
            case .punctuation:
                let a = punctuationPairs[source.text] ?? source.text
                let b = punctuationPairs[target.text] ?? target.text
                // 逗號與句號的差別在於話是否說完，由使用者決定。
                if a == b || Set([a, b]) == ["，", "。"] { continue }
                guard !source.protected else { return nil }
            case .whitespace, .literal:
                return nil
            }
            edits.append(SegmentEdit(original: index..<(index + 1), corrected: index..<(index + 1)))
        }
        return edits
    }

    private static func englishNodes(original: String, corrected: String) -> [HomophoneReplacement.Node]? {
        let originalLetters = original.compactMap { asciiLetter(String($0)) }
        let correctedLetters = corrected.compactMap { asciiLetter(String($0)) }
        let source = originalLetters.map { $0 | 32 }
        let target = correctedLetters.map { $0 | 32 }
        let limit = max(1, source.count / 3)
        guard source.count >= 2, target.count == source.count, source != target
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
        let canonicalKeyLabels: Set<String> = [
            "Backspace", "CapsLock", "Control", "Delete", "Enter", "Escape", "Option",
            "Return", "Shift", "Space", "Tab",
        ]
        let titleCase = originalLetters.first.map { $0 < 97 } == true
            && originalLetters.dropFirst().allSatisfy { $0 >= 97 }
        let useKeyLabelCase = originalLetters.allSatisfy { $0 >= 97 }
            && canonicalKeyLabels.contains(corrected)
        return target.enumerated().map { index, lower in
            let uppercase = useKeyLabelCase ? correctedLetters[index] < 97
                : allUppercase || (titleCase ? index == 0 : originalLetters[index] < 97)
            let styled = uppercase ? lower - 32 : lower
            let fullWidth = sourceCharacters[index].unicodeScalars.first.map { $0.value >= 0xFF00 } == true
            let scalar = UnicodeScalar(Int(styled) + (fullWidth ? 0xFEE0 : 0))!
            return HomophoneReplacement.Node(
                readings: ["_letter_" + String(UnicodeScalar(lower - 32))], value: String(scalar))
        }
    }

    /// 提示只涵蓋格線上可編輯的英文詞。實際拼法由模型依完整片段選擇。
    static func editableEnglishWords(
        in segment: HomophoneSegment, protectedTerms: [String] = []
    ) -> [String] {
        protectedTokens(segment.positions, protectedTerms: protectedTerms).compactMap { token in
            guard token.kind == .english, !token.protected, token.positions.count >= 3
            else { return nil }
            return token.text.folding(options: [.widthInsensitive], locale: nil)
        }
    }

    private static let fuzzyPairs: Set<Set<Character>> = [
        ["ㄓ", "ㄗ"], ["ㄔ", "ㄘ"], ["ㄕ", "ㄙ"], ["ㄣ", "ㄥ"], ["ㄢ", "ㄤ"],
        ["ㄋ", "ㄌ"], ["ㄈ", "ㄏ"], ["ㄛ", "ㄡ"], ["ㄝ", "ㄟ"], ["ㄧ", "ㄩ"],
    ]
    private static let tones: Set<Character> = ["ˊ", "ˇ", "ˋ", "˙"]
    private static let physicalKeyRows = ["1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./"]
        .map(Array.init)

    static func areNearReadings(
        _ old: String, _ new: String, standardKeys: (String) -> String?
    ) -> Bool {
        if old == new { return true }
        let oldTone = old.first { tones.contains($0) }
        let newTone = new.first { tones.contains($0) }
        let oldBase = old.filter { !tones.contains($0) }
        let newBase = new.filter { !tones.contains($0) }
        if oldBase == newBase { return true }

        // 納入同聲調下漏打或誤多打 1 個聲母／介音的輸入失誤（例如 ㄐㄧˋ ↔ ㄐㄧㄡˋ、ㄨㄣˋ ↔ ㄏㄨㄣˋ）。
        if oldTone == newTone, abs(oldBase.count - newBase.count) == 1,
            min(oldBase.count, newBase.count) >= 1
        {
            let shorter = Array(oldBase.count < newBase.count ? oldBase : newBase)
            let longer = Array(oldBase.count < newBase.count ? newBase : oldBase)
            var shortIndex = 0
            for ch in longer where shortIndex < shorter.count && ch == shorter[shortIndex] {
                shortIndex += 1
            }
            if shortIndex == shorter.count { return true }
        }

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

    private static func tokenPair(
        segment: HomophoneSegment, correctedText: String, protectedTerms: [String] = []
    ) -> (old: [Token], new: [Token])? {
        let positions = segment.positions
        let corrected = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !positions.isEmpty, positions.count <= maximumSegmentLength,
            corrected.count <= maximumSegmentLength * 2, corrected != segment.text,
            !corrected.contains(where: \.isNewline)
        else { return nil }

        let old = protectedTokens(positions, protectedTerms: protectedTerms)
            .filter { $0.kind != .whitespace }
        var new = tokenize(corrected.map(String.init)) { _, value in
            if isHan(value) { return .han }
            if value.allSatisfy(\.isWhitespace) { return .whitespace }
            if punctuationPairs[value] != nil || triggerPunctuations.contains(value) { return .punctuation }
            return asciiLetter(value) != nil ? .english : .literal
        }.filter { $0.kind != .whitespace }
        // 模型偶爾自行收尾或省略句讀。沿用使用者原有的句末邊界。
        if let last = old.last, last.kind == .punctuation, new.last?.kind != .punctuation {
            new.append(last)
        } else if old.last?.kind != .punctuation, new.last?.kind == .punctuation {
            new.removeLast()
        }
        return (old, new)
    }

    static func plan(
        segment: HomophoneSegment,
        correctedText: String,
        protectedTerms: [String] = [],
        allowsMeaningChange: Bool = false,
        candidateReadings: (String, [String]) -> [[String]],
        candidateValues: (String) -> Set<String>,
        standardKeys: (String) -> String?
    ) -> HomophoneCorrectionPlan? {
        guard
            let (old, new) = tokenPair(
                segment: segment, correctedText: correctedText, protectedTerms: protectedTerms)
        else { return nil }
        if old.count == new.count {
            return replacementPlan(segment: segment, old: old, new: new, insertion: nil,
                                   allowsMeaningChange: allowsMeaningChange,
                                   candidateReadings: candidateReadings, candidateValues: candidateValues,
                                   standardKeys: standardKeys)
        }
        if let gap = uniqueMissingHanRange(from: old, to: new),
            let insertion = missingHanReplacement(at: gap, old: old, new: new, positions: segment.positions,
                                                  candidateReadings: candidateReadings, candidateValues: candidateValues)
        {
            var projected = new
            projected.removeSubrange(gap)
            if let plan = replacementPlan(segment: segment, old: old, new: projected, insertion: insertion,
                                          candidateReadings: candidateReadings, candidateValues: candidateValues,
                                          standardKeys: standardKeys) {
                return plan
            }
        }
        return spellingPlan(segment: segment, old: old, new: new)
    }

    /// 允許一處連續缺漏。先找最少更動的對齊，再驗證該位置，避免用詞庫猜測位置。
    private static func uniqueMissingHanRange(from old: [Token], to new: [Token]) -> Range<Int>? {
        let extraCount = new.count - old.count
        guard (1...maximumMissingHanCharacters).contains(extraCount) else { return nil }
        var best: Range<Int>?
        var fewestChanges = Int.max
        for start in 0...old.count {
            let gap = start..<(start + extraCount)
            guard new[gap].allSatisfy({ $0.kind == .han }) else { continue }
            let aligned = new[..<gap.lowerBound] + new[gap.upperBound...]
            let pairs = zip(old, aligned)
            guard pairs.allSatisfy({ $0.kind == $1.kind }) else { continue }
            let changes = pairs.filter { $0.text != $1.text }.count
            if changes < fewestChanges {
                best = gap
                fewestChanges = changes
            } else if changes == fewestChanges {
                best = nil
            }
        }
        return best
    }

    private static func missingHanReplacement(
        at gap: Range<Int>, old: [Token], new: [Token], positions: [HomophonePosition],
        candidateReadings: (String, [String]) -> [[String]], candidateValues: (String) -> Set<String>
    ) -> HomophoneReplacement? {
        guard gap.lowerBound > 0, gap.lowerBound < old.count else { return nil }
        let left = old[gap.lowerBound - 1]
        let right = old[gap.lowerBound]
        let missing = new[gap].map(\.text)
        guard left.kind == .han, right.kind == .han, !left.protected, !right.protected,
            left.text == new[gap.lowerBound - 1].text, right.text == new[gap.upperBound].text,
            left.positions.upperBound == right.positions.lowerBound,
            missing.allSatisfy({ meaningMarkers.isDisjoint(with: $0) })
        else { return nil }

        let before = positions[left.positions.lowerBound]
        let after = positions[right.positions.lowerBound]
        let originalReadings = [before.reading, after.reading].joined(separator: "-")
        guard !candidateValues(originalReadings).contains(left.text + right.text) else { return nil }

        // 漏字與至少一側原字須組成詞庫中的詞，並保留該側原有讀音。
        let insertedText = missing.joined()
        var readingOptions: Set<[String]> = []
        for (prefix, suffix) in [([before], [after]), ([before], []), ([], [after])] {
            let leading = prefix.map(\.reading)
            let trailing = suffix.map(\.reading)
            let value = prefix.map(\.currentValue).joined() + insertedText + suffix.map(\.currentValue).joined()
            for reading in candidateReadings(value, []) where
                reading.count == leading.count + missing.count + trailing.count
                    && reading.prefix(leading.count) == leading[...]
                    && reading.suffix(trailing.count) == trailing[...]
            {
                let inserted = Array(reading.dropFirst(leading.count).prefix(missing.count))
                if zip(inserted, missing).allSatisfy({ candidateValues($0).contains($1) }) {
                    readingOptions.insert(inserted)
                }
            }
        }
        guard readingOptions.count == 1, let readings = readingOptions.first else { return nil }
        let nodes = zip(readings, missing).map { HomophoneReplacement.Node(readings: [$0], value: $1) }
        return HomophoneReplacement(startIndex: after.gridIndex, originalReadings: [], originalValues: [], nodes: nodes)
    }

    static func spellingPlan(
        segment: HomophoneSegment, correctedText: String, protectedTerms: [String] = []
    ) -> HomophoneCorrectionPlan? {
        guard
            let (old, new) = tokenPair(
                segment: segment, correctedText: correctedText, protectedTerms: protectedTerms)
        else { return nil }
        return spellingPlan(segment: segment, old: old, new: new)
    }

    /// 漏字無法安全採納時，只保留順序與鄰字仍可獨立對齊的英文拼字更正。
    private static func spellingPlan(segment: HomophoneSegment, old: [Token], new: [Token]) -> HomophoneCorrectionPlan? {
        guard new.count > old.count else { return nil }
        let source = old.indices.filter { old[$0].kind != .han }
        let target = new.indices.filter { new[$0].kind != .han }
        guard source.count == target.count,
            zip(source, target).allSatisfy({ old[$0].kind == new[$1].kind
                && (old[$0].kind == .english || old[$0].text == new[$1].text) })
        else { return nil }
        let replacements = zip(source, target).compactMap { i, j -> HomophoneReplacement? in
            let word = old[i]
            guard word.kind == .english,
                [-1, 1].contains(where: { offset in
                    old.indices.contains(i + offset) && new.indices.contains(j + offset)
                        && old[i + offset].text == new[j + offset].text
                }),
                let edits = alignedEdits(from: [word], to: [new[j]]), !edits.isEmpty,
                let nodes = englishNodes(original: word.text, corrected: new[j].text)
            else { return nil }
            let original = segment.positions[word.positions]
            return HomophoneReplacement(startIndex: original[original.startIndex].gridIndex,
                                        originalReadings: original.map(\.reading),
                                        originalValues: original.map(\.currentValue), nodes: nodes)
        }
        guard !replacements.isEmpty, replacements.count <= 8 else { return nil }
        return makePlan(segment: segment, replacements: replacements, tier: .suggestion)
    }

    private static func replacementPlan(
        segment: HomophoneSegment, old: [Token], new: [Token], insertion: HomophoneReplacement?,
        allowsMeaningChange: Bool = false,
        candidateReadings: (String, [String]) -> [[String]], candidateValues: (String) -> Set<String>,
        standardKeys: (String) -> String?
    ) -> HomophoneCorrectionPlan? {
        let positions = segment.positions
        guard let edits = alignedEdits(from: old, to: new, allowsMeaningChange: allowsMeaningChange),
            insertion != nil || !edits.isEmpty,
            edits.reduce(insertion?.addedPositions ?? 0, { $0 + $1.original.count }) <= 8
        else { return nil }

        func makeNodes(_ values: [String], readings: [String]) -> [HomophoneReplacement.Node]? {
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
                guard let node = makeNodes([character], readings: [readings[index]])?.first else { return nil }
                nodes.append(node)
            }
            return nodes
        }

        func gridRange(for edit: SegmentEdit) -> Range<Int> {
            old[edit.original.lowerBound].positions.lowerBound..<old[edit.original.upperBound - 1].positions.upperBound
        }

        let startIndex = positions[0].gridIndex
        let ranges = edits.map(gridRange(for:))
        func expandedPhrase(
            at index: Int, revised: [String]
        ) -> (Range<Int>, HomophoneReplacement.Node)? {
            let range = ranges[index]
            guard let originalNode = positions[range.lowerBound].nodeRange, originalNode.count > range.count
            else { return nil }
            let full = (originalNode.lowerBound - startIndex)..<(originalNode.upperBound - startIndex)
            guard full.lowerBound >= 0, full.upperBound <= positions.count,
                full.lowerBound <= range.lowerBound, range.upperBound <= full.upperBound
            else { return nil }

            guard !ranges.enumerated().contains(where: { $0.offset != index && full.overlaps($0.element) }),
                old.filter({ full.overlaps($0.positions) }).allSatisfy({ $0.kind == .han && !$0.protected })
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

        struct PlannedEdit {
            let replacement: HomophoneReplacement
            let crossReadingPosition: Int?
        }

        var plannedEdits: [PlannedEdit] = []
        var needsConsent = insertion != nil
        for (editIndex, edit) in edits.enumerated() {
            var range = ranges[editIndex]
            var readings = positions[range].map(\.reading)
            let revised = new[edit.corrected]
            var nodes: [HomophoneReplacement.Node]
            var crossReadingPosition: Int?
            let source = old[edit.original.lowerBound]
            switch source.kind {
            case .english:
                guard let spelling = englishNodes(original: source.text, corrected: revised[revised.startIndex].text)
                else { continue }
                nodes = spelling
            case .punctuation:
                let target = revised[revised.startIndex].text
                let fullWidth = punctuationPairs[target] ?? target
                let value = punctuationPairs[source.text] == nil ? fullWidth
                    : (punctuationPairs.first { $0.value == fullWidth }?.key ?? target)
                guard let reading = candidateReadings(value, readings).first(where: {
                    $0.count == 1 && $0[0].contains("_punctuation")
                }) else { continue }
                nodes = [.init(readings: reading, value: value)]
            case .han:
                let values = revised.map(\.text)
                if let (expandedRange, phrase) = expandedPhrase(at: editIndex, revised: values) {
                    range = expandedRange
                    readings = positions[range].map(\.reading)
                    nodes = [phrase]
                } else {
                    guard let result = makeNodes(values, readings: readings) else { continue }
                    nodes = result
                }
                let newReadings = nodes.flatMap(\.readings)
                let near = zip(readings, newReadings).allSatisfy {
                    areNearReadings($0, $1, standardKeys: standardKeys)
                }
                // 連續替換多個字時須有讀音支持，避免把同樣長度的改寫當作錯字。
                guard near || edit.original.count == 1 else { continue }
                if !near {
                    crossReadingPosition = old[edit.original.lowerBound].positions.lowerBound
                }
            case .whitespace, .literal:
                continue
            }
            let index = startIndex + range.lowerBound
            let replacement = HomophoneReplacement(
                startIndex: index, originalReadings: readings,
                originalValues: positions[range].map(\.currentValue), nodes: nodes)
            plannedEdits.append(PlannedEdit(replacement: replacement, crossReadingPosition: crossReadingPosition))
        }

        func applyPlannedEdits(_ items: [PlannedEdit]) -> (values: [String], readings: [String]) {
            var values = positions.map(\.currentValue)
            var readings = positions.map(\.reading)
            for item in items.reversed() {
                let replacement = item.replacement
                let range = (replacement.startIndex - startIndex)..<(replacement.endIndex - startIndex)
                values.replaceSubrange(range, with: replacement.nodes.flatMap { $0.value.map(String.init) })
                readings.replaceSubrange(range, with: replacement.nodes.flatMap(\.readings))
            }
            return (values, readings)
        }

        plannedEdits.sort { $0.replacement.startIndex < $1.replacement.startIndex }
        var projected = applyPlannedEdits(plannedEdits)
        // 只剃除未獲詞庫支持的跨讀音項，保留同句內其餘有效修正。
        let filteredEdits = plannedEdits.filter { item in
            guard let crossPos = item.crossReadingPosition else { return true }
            return hasLexicalSupport(
                at: crossPos, original: positions, revisedValues: projected.values,
                revisedReadings: projected.readings, candidateValues: candidateValues)
        }
        if filteredEdits.count != plannedEdits.count {
            projected = applyPlannedEdits(filteredEdits)
        }

        var replacements = filteredEdits.map(\.replacement)
        if filteredEdits.contains(where: { item in
            item.crossReadingPosition != nil
                || item.replacement.nodes.contains { $0.readings.first?.hasPrefix("_letter_") == true || $0.readings.first?.contains("_punctuation") == true }
        }) {
            needsConsent = true
        }
        if !needsConsent {
            needsConsent = replacements.contains { replacement in
                let range = (replacement.startIndex - startIndex)..<(replacement.endIndex - startIndex)
                return !range.allSatisfy { index in
                    if positions[index].currentValue == projected.values[index] { return true }
                    return hasLexicalSupport(at: index, original: positions, revisedValues: projected.values,
                                      revisedReadings: projected.readings, candidateValues: candidateValues)
                }
            }
        }
        if let insertion,
            !replacements.contains(where: { ($0.startIndex..<$0.endIndex).contains(insertion.startIndex) })
        {
            replacements.append(insertion)
            replacements.sort { $0.startIndex < $1.startIndex }
        }
        guard !replacements.isEmpty else { return nil }
        return makePlan(segment: segment, replacements: replacements, tier: needsConsent ? .suggestion : .automatic)
    }

    private static func makePlan(
        segment: HomophoneSegment, replacements: [HomophoneReplacement], tier: HomophoneCorrectionPlan.Tier
    ) -> HomophoneCorrectionPlan {
        let start = segment.positions[0].gridIndex
        var values = segment.positions.map(\.currentValue)
        for replacement in replacements.reversed() {
            values.replaceSubrange((replacement.startIndex - start)..<(replacement.endIndex - start),
                                   with: replacement.nodes.map(\.value))
        }
        return HomophoneCorrectionPlan(tier: tier, replacements: replacements, correctedText: values.joined())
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
                let originalReadings = original[range].map(\.reading).joined(separator: "-")
                let originalText = original[range].map(\.currentValue).joined()
                if corrected != originalText, candidateValues(readings).contains(corrected) {
                    if readings == originalReadings
                        || !candidateValues(originalReadings).contains(originalText)
                    {
                        return true
                    }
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
