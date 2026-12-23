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
import Testing
import Carbon
import Cocoa

@testable import Attune

private final class MockHomophoneModel: HomophoneCorrectionModel, @unchecked Sendable {
    let availability: HomophoneModelAvailability
    private let lock = NSLock()
    private var handler: @Sendable (HomophoneCorrectionRequest) async throws -> String
    private(set) var recordedRequests: [HomophoneCorrectionRequest] = []
    private(set) var prewarmCount: Int = 0

    init(
        availability: HomophoneModelAvailability = .available,
        handler: @escaping @Sendable (HomophoneCorrectionRequest) async throws -> String = {
            $0.text
        }
    ) {
        self.availability = availability
        self.handler = handler
    }

    func prewarm() {
        lock.lock()
        prewarmCount += 1
        lock.unlock()
    }

    func correct(_ request: HomophoneCorrectionRequest) async throws -> String {
        let currentHandler = lock.withLock {
            recordedRequests.append(request)
            return handler
        }
        return try await currentHandler(request)
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.count
    }
}

private final class MockSelectionModel: HomophoneCorrectionModel, @unchecked Sendable {
    let availability = HomophoneModelAvailability.available
    private let lock = NSLock()
    private let choices: [String?]
    private let rewrite: @Sendable (String) -> String
    private var lists: [[String]] = []
    private var rewritten: [String] = []

    init(choices: [String?], rewrite: @escaping @Sendable (String) -> String = { $0 }) {
        self.choices = choices
        self.rewrite = rewrite
    }

    var recordedLists: [[String]] { lock.withLock { lists } }
    var rewrittenTexts: [String] { lock.withLock { rewritten } }

    func prewarm() {}

    func correct(_ request: HomophoneCorrectionRequest) async throws -> String {
        lock.withLock { rewritten.append(request.text) }
        return rewrite(request.text)
    }

    func chooseSentence(from sentences: [String]) async throws -> Int? {
        let choice: String? = lock.withLock {
            lists.append(sentences)
            return choices.indices.contains(lists.count - 1) ? choices[lists.count - 1] : nil
        }
        return choice.flatMap(sentences.firstIndex)
    }
}

@MainActor
private final class MockHomophoneEngine: HomophoneCorrectionEngine {
    var isBopomofoMode: Bool = true
    var isReadingBufferEmpty: Bool = true
    var currentCursorIndex: Int = 0
    var snapshots: [HomophonePositionSnapshot] = []
    var dictionary: [String: Set<String>] = [:]
    var appliedReplacements: [[HomophoneReplacement]] = []
    var shouldFailApply: Bool = false
    var shouldRejectInsertionPreview: Bool = false

    func gridPositionSnapshots() -> [HomophonePositionSnapshot] {
        snapshots
    }

    func validCandidateValues(forReading reading: String) -> Set<String> {
        dictionary[reading] ?? []
    }

    func candidateReadings(for value: String, originalReadings: [String]) -> [[String]] {
        let original = originalReadings.joined(separator: "-")
        return dictionary.keys.sorted { lhs, rhs in
            if lhs == original { return rhs != original }
            if rhs == original { return false }
            return lhs < rhs
        }.filter { dictionary[$0]?.contains(value) == true }
            .map { $0.components(separatedBy: "-") }
    }

    func standardKeys(for reading: String) -> String? { nil }

    func applyAIReplacements(_ replacements: [HomophoneReplacement], previewOnly: Bool) -> Bool {
        guard !shouldFailApply else { return false }
        if previewOnly {
            return !shouldRejectInsertionPreview || !replacements.contains { $0.addedPositions > 0 }
        }
        appliedReplacements.append(replacements)
        var entries = snapshots.map { ($0.reading, $0.currentValue, $0.isOverridden) }
        for edit in replacements.reversed() {
            entries.replaceSubrange(edit.startIndex..<edit.endIndex, with: zip(
                edit.nodes.flatMap(\.readings), edit.nodes.flatMap { $0.value.map(String.init) }
            ).map { ($0, $1, true) })
        }
        snapshots = entries.enumerated().map { index, entry in
            HomophonePositionSnapshot(
                gridIndex: index, reading: entry.0, currentValue: entry.1, isOverridden: entry.2,
                nodeStartIndex: index, nodeSpanningLength: 1, nodeReading: entry.0,
                nodeValue: entry.1, isSingleCodePointPerReading: true)
        }
        return true
    }

    func buildInputtingState() -> InputState.Inputting? {
        let buffer = snapshots.map(\.currentValue).joined()
        return InputState.Inputting(composingBuffer: buffer, cursorIndex: UInt(currentCursorIndex))
    }

    func append(reading: String, value: String, nodeStart: Int? = nil, spanLen: Int = 1) {
        let index = snapshots.count
        snapshots.append(
            HomophonePositionSnapshot(
                gridIndex: index,
                reading: reading,
                currentValue: value,
                isOverridden: false,
                nodeStartIndex: nodeStart ?? index,
                nodeSpanningLength: spanLen,
                nodeReading: reading,
                nodeValue: value,
                isSingleCodePointPerReading: true))
        currentCursorIndex = snapshots.count
    }
}

/// 測試機忙碌時，結果可能比固定的等待時間晚出現。等到條件成立，最多五秒。
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("AI 同音字校正測試", .serialized)
final class HomophoneCorrectionTests {

    private func makePositions(_ items: [(String, String, Bool)]) -> [HomophonePosition] {
        items.enumerated().map { index, item in
            HomophonePosition(
                gridIndex: index,
                reading: item.0,
                currentValue: item.1,
                isOverridden: item.2,
                isUserSelected: item.2,
                isSingleCodePointPerReading: true)
        }
    }

    // MARK: - 驗證器測試

    @MainActor
    private func makePlan(
        _ positions: [HomophonePosition], corrected: String, dictionary: [String: Set<String>],
        standardKeys: (String) -> String? = { _ in nil }
    ) -> HomophoneCorrectionPlan? {
        let engine = MockHomophoneEngine()
        engine.dictionary = dictionary
        return HomophoneCorrectionValidator.plan(
            segment: HomophoneSegment(positions: positions), correctedText: corrected,
            candidateReadings: engine.candidateReadings,
            candidateValues: engine.validCandidateValues, standardKeys: standardKeys)
    }

    @Test("聲調、單一模糊音與標準大千相鄰鍵須有詞彙支持才自動校正")
    @MainActor
    func testNearReadingsWithLexicalSupport() {
        let tone = makePositions([("ㄊㄧㄢ", "天", false), ("ㄑㄧˇ", "起", false)])
        let tonePlan = makePlan(tone, corrected: "天氣",
                                dictionary: ["ㄑㄧˋ": ["氣"], "ㄊㄧㄢ-ㄑㄧˋ": ["天氣"]])
        #expect(tonePlan?.tier == .automatic)
        #expect(tonePlan?.replacements.first?.nodes.first?.readings == ["ㄑㄧˋ"])

        let fuzzy = makePositions([("ㄗㄨㄟˋ", "罪", false), ("ㄌㄨㄛˋ", "落", false)])
        #expect(makePlan(fuzzy, corrected: "墜落",
                         dictionary: ["ㄓㄨㄟˋ": ["墜"], "ㄓㄨㄟˋ-ㄌㄨㄛˋ": ["墜落"]])?.tier == .automatic)
        #expect(makePlan(fuzzy, corrected: "墜落", dictionary: ["ㄓㄨㄟˋ": ["墜"]])?.tier == .suggestion)

        let neighbor = makePositions([("ㄑㄧㄥˊ", "情", false), ("ㄉㄨㄥˋ", "動", false)])
        let dictionary: [String: Set<String>] = ["ㄒㄧㄥˊ": ["行"], "ㄒㄧㄥˊ-ㄉㄨㄥˋ": ["行動"]]
        let keys = ["ㄑㄧㄥˊ": "fu/6", "ㄒㄧㄥˊ": "vu/6"]
        #expect(makePlan(neighbor, corrected: "行動", dictionary: dictionary,
                         standardKeys: { keys[$0] })?.tier == .automatic)
        #expect(makePlan(neighbor, corrected: "行動", dictionary: dictionary)?.tier == .suggestion)
        #expect(!HomophoneCorrectionValidator.areNearReadings("ㄣˊ", "ㄥˋ", standardKeys: { _ in nil }))
    }

    @Test("多字詞可保留周邊字的讀音並直接採用完整詞庫候選")
    @MainActor
    func testPlanUsesWholePhraseBeforeSplitting() {
        var input = makePositions([("ㄧ", "一", false), ("ㄑㄧˇ", "起", false)])
        input[0].nodeRange = 0..<2
        input[1].nodeRange = 0..<2
        let plan = makePlan(input, corrected: "一期", dictionary: ["ㄧ-ㄑㄧ": ["一期"]])
        #expect(plan?.tier == .automatic)
        #expect(plan?.replacements.first?.originalValues == ["一", "起"])
        #expect(plan?.replacements.first?.nodes == [.init(readings: ["ㄧ", "ㄑㄧ"], value: "一期")])
    }

    @Test("跨讀音須採納，刪字、句首擴寫、改變否定或缺少詞庫候選時放棄")
    @MainActor
    func testSemanticChangesAndAmbiguousAlignment() {
        let input = makePositions([("ㄎㄞ", "開", false), ("ㄇㄣˊ", "門", false)])
        let dictionary: [String: Set<String>] = [
            "ㄉㄚˇ": ["打"], "ㄎㄞ": ["開"], "ㄕㄨ": ["書"], "ㄉㄚˇ-ㄎㄞ": ["打開"], "ㄎㄞ-ㄕㄨ": ["開書"],
        ]
        #expect(makePlan(input, corrected: "開書", dictionary: dictionary)?.tier == .suggestion)
        #expect(makePlan(input, corrected: "開書", dictionary: dictionary.merging(
            ["ㄎㄞ-ㄇㄣˊ": ["開門"]], uniquingKeysWith: { _, new in new })) == nil)
        #expect(makePlan(input, corrected: "打開門", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "開", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "打開", dictionary: dictionary) == nil)
        let negated = makePositions([("ㄅㄨˋ", "不", false), ("ㄒㄧㄤˇ", "想", false)])
        #expect(makePlan(negated, corrected: "很想", dictionary: ["ㄏㄣˇ": ["很"]]) == nil)
        #expect(makePlan(input, corrected: "不門", dictionary: ["ㄅㄨˋ": ["不"]]) == nil)
        let sale = makePositions([("ㄇㄞˋ", "賣", false), ("ㄕㄨ", "書", false)])
        #expect(makePlan(sale, corrected: "買書",
                         dictionary: ["ㄇㄞˇ": ["買"], "ㄇㄞˇ-ㄕㄨ": ["買書"]]) == nil)
        #expect(makePlan(input, corrected: "開齉", dictionary: dictionary) == nil)
        let repeated = makePositions([("ㄎㄞ", "開", false), ("ㄎㄞ", "開", false)])
        #expect(makePlan(repeated, corrected: "開", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "開門。", dictionary: dictionary) == nil)
    }

    @Test("詞中明顯漏字可加入建議，格式、手選字與原有位置受到保護")
    @MainActor
    func testMissingHanNeedsUniqueGapAndLexicalSupport() {
        let input = makePositions([("ㄈㄣˋ", "份", false), ("ㄐㄧㄢˋ", "件", false),
                                   ("_space", " ", false), ("ㄏㄠˇ", "好", true)])
        let dictionary: [String: Set<String>] = ["ㄨㄣˊ": ["文"], "ㄨㄣˊ-ㄐㄧㄢˋ": ["文件"]]
        let plan = makePlan(input, corrected: "份文件好", dictionary: dictionary)
        #expect(plan?.tier == .suggestion)
        #expect(plan?.correctedText == "份文件 好")
        #expect(plan?.replacements == [HomophoneReplacement(
            startIndex: 1, originalReadings: [], originalValues: [],
            nodes: [.init(readings: ["ㄨㄣˊ"], value: "文")])])
        #expect(plan?.remap(0) == 0)
        #expect(plan?.remap(3) == 4)
        #expect(plan?.remap(4) == 5)
        #expect(makePlan(input, corrected: "份文件好", dictionary: ["ㄨㄣˊ": ["文"]]) == nil)
        #expect(makePlan(input, corrected: "份很件好", dictionary: ["ㄏㄣˇ": ["很"]]) == nil)
        #expect(makePlan(input, corrected: "份文文件好", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "份份件好", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "份文不件好", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "份文好", dictionary: dictionary) == nil)

        var selected = input
        selected[1] = HomophonePosition(gridIndex: 1, reading: "ㄐㄧㄢˋ", currentValue: "件",
                                        isOverridden: false, isUserSelected: true, isSingleCodePointPerReading: true)
        #expect(makePlan(selected, corrected: "份文件好", dictionary: dictionary) == nil)
        var userPhrase = input
        userPhrase[1].isUserPhrase = true
        #expect(makePlan(userPhrase, corrected: "份文件好", dictionary: dictionary) == nil)
        let insideCode = makePositions([("_literal", "`", false), ("ㄈㄣˋ", "份", false),
                                        ("ㄐㄧㄢˋ", "件", false), ("_literal", "`", false)])
        #expect(makePlan(insideCode, corrected: "`份文件`", dictionary: dictionary) == nil)

        let twoCharacters = makePositions([("ㄈㄣˋ", "份", false), ("ㄅㄧㄠˇ", "表", false)])
        let registry: [String: Set<String>] = [
            "ㄉㄥ": ["登"], "ㄐㄧˋ": ["記"], "ㄉㄥ-ㄐㄧˋ-ㄅㄧㄠˇ": ["登記表"],
        ]
        #expect(makePlan(twoCharacters, corrected: "份登記表", dictionary: registry)?.correctedText == "份登記表")
    }

    @Test("不安全或無法唯一定位的漏字仍保留可獨立驗證的英文拼字")
    @MainActor
    func testMissingHanDoesNotBlockIndependentSpelling() {
        let input = makePositions([("ㄧㄠˋ", "要", false), ("ㄢˋ", "按", false),
                                   ("_letter_A", "a", false), ("_letter_N", "n", false),
                                   ("_letter_T", "t", false), ("_letter_E", "e", false),
                                   ("_letter_R", "r", false), ("_punctuation_!", "！", false)])
        let dictionary: [String: Set<String>] = ["ㄗㄞˋ": ["再"], "ㄗㄞˋ-ㄢˋ": ["再按"]]
        let plan = makePlan(input, corrected: "要再按 Enter！", dictionary: dictionary)
        #expect(plan?.tier == .suggestion)
        #expect(plan?.correctedText == "要再按Enter！")
        #expect(plan?.replacements.count == 2)
        for response in ["要要按Enter！", "要很按Enter！", "要不按Enter！", "要再按Enter"] {
            let result = makePlan(input, corrected: response, dictionary: [:])
            #expect(result?.tier == .suggestion)
            #expect(result?.correctedText == "要按Enter！")
            #expect(result?.hasInsertion == false)
        }
        #expect(makePlan(input, corrected: "要Enter！", dictionary: dictionary) == nil)

        let url = makePositions([("ㄧㄠˋ", "要", false), ("ㄢˋ", "按", false)] + "www.anter.com".map {
            ($0.isLetter ? "_letter_" + $0.uppercased() : "_literal", String($0), false)
        })
        #expect(makePlan(url, corrected: "要再按www.enter.com", dictionary: [:]) == nil)
    }

    @Test("中英校正保留大小寫、字寬與文字長度")
    @MainActor
    func testMixedLanguageSpellingAndStyle() {
        let input = makePositions([
            ("ㄨㄣˊ", "文", false), ("ㄐㄧㄢˋ", "見", false),
            ("_letter_T", "Ｔ", false), ("_letter_E", "Ｅ", false), ("_letter_H", "Ｈ", false),
        ])
        let dictionary: [String: Set<String>] = ["ㄐㄧㄢˋ": ["件"], "ㄨㄣˊ-ㄐㄧㄢˋ": ["文件"]]
        let plan = makePlan(input, corrected: "文件the", dictionary: dictionary)
        #expect(plan?.tier == .suggestion)
        #expect(plan?.correctedText == "文件ＴＨＥ")
        #expect(plan?.replacements.last?.nodes.map(\.readings) == [["_letter_T"], ["_letter_H"], ["_letter_E"]])

        let spelled = makePositions([("_letter_P", "P", false), ("_letter_L", "l", false), ("_letter_Y", "y", false)])
        #expect(makePlan(spelled, corrected: "play", dictionary: [:]) == nil)
        #expect(makePlan(spelled, corrected: "py", dictionary: [:]) == nil)
        #expect(HomophoneCorrectionValidator.extractTrailingSegment(
            positions: spelled, alreadyCorrectedUpTo: 0)?.text == "Ply")
    }

    @Test("只將可編輯英文詞提供給模型當作拼寫提示")
    func testEditableSpellingHints() {
        func words(_ text: String, protectWord: Bool = false) -> [String] {
            let positions = makePositions(text.map { character in
                let value = String(character)
                let letter = value.folding(options: [.widthInsensitive], locale: nil).uppercased()
                return (character.isLetter ? "_letter_" + letter : "_literal", value, protectWord)
            })
            return HomophoneCorrectionValidator.editableEnglishWords(in: HomophoneSegment(positions: positions))
        }
        #expect(words("想吃Ａｐｐｅｌ") == ["Appel"])
        for protected in ["www.appel.com", "`appel`", "foo_appel", "appel@example.com", "appel123", "déjà appel"] {
            #expect(words(protected).isEmpty)
        }
        #expect(words("appel", protectWord: true).isEmpty)
    }

    @Test("標點可以原位替換，字寬保留且須先確認")
    @MainActor
    func testPunctuationReplacement() {
        let input = makePositions([("ㄏㄠˇ", "好", false), ("ㄇㄚ˙", "嗎", false),
                                   ("_half_punctuation_Standard_>", ".", false)])
        let dictionary: [String: Set<String>] = ["_half_punctuation_?": ["?"]]
        let plan = makePlan(input, corrected: "好嗎？", dictionary: dictionary)
        #expect(plan?.tier == .suggestion)
        #expect(plan?.correctedText == "好嗎?")
        #expect(makePlan(input, corrected: "好嗎？？", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "好嗎", dictionary: dictionary) == nil)
        #expect(makePlan(input, corrected: "好嗎。", dictionary: dictionary) == nil)
    }

    @Test("保護使用者詞、網址、代碼、日文與符號")
    @MainActor
    func testProtectedTextAndUserPhrases() {
        var input = makePositions([("ㄨㄣˊ", "文", false), ("ㄐㄧㄢˋ", "見", false)])
        input[1].isUserPhrase = true
        #expect(makePlan(input, corrected: "文件", dictionary: ["ㄐㄧㄢˋ": ["件"]]) == nil)
        input[1].isUserPhrase = false
        let japanese = makePositions([("ㄨㄣˊ", "文", false), ("ㄐㄧㄢˋ", "見", false),
                                      ("_other", "の", false)])
        #expect(makePlan(japanese, corrected: "文件の", dictionary: ["ㄐㄧㄢˋ": ["件"]]) == nil)

        for (original, revised) in [
            ("www.teh.com", "www.the.com"), ("`teh`", "`the`"), ("foo_teh", "foo_the"),
            ("teh@a.com", "the@a.com"), ("teh123", "the123"),
        ] {
            let positions = makePositions(original.map { char in
                let reading = char.isLetter ? "_letter_" + char.uppercased() : "_literal"
                return (reading, String(char), false)
            })
            #expect(makePlan(positions, corrected: revised, dictionary: [:]) == nil)
        }
    }

    @Test("擷取句讀標點片段時應正確切段並排除長度不足與已校正區域")
    func testSegmentExtractionRespectsPunctuationAndBounds() {
        let positions = makePositions([
            ("ㄗㄞˋ", "在", false),
            ("ㄐㄧㄢˋ", "見", false),
            ("_punctuation_Standard_<", "，", false),
            ("ㄋㄧˇ", "你", false),
            ("_punctuation_Standard_>", "。", false),
            ("ㄏㄠˇ", "好", false),
            ("ㄇㄚ˙", "嗎", false),
            ("_punctuation_Standard_?", "？", false),
        ])

        let first = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
            positions: positions, punctuationGridIndex: 2, alreadyCorrectedUpTo: 0)
        #expect(first?.text == "在見")
        #expect(first?.positions.map(\.gridIndex) == [0, 1])

        // 只有 1 個字（你），不足最小長度 2。
        let shortSegment = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
            positions: positions, punctuationGridIndex: 4, alreadyCorrectedUpTo: 3)
        #expect(shortSegment == nil)

        // 第二個標點只擷取上次校正之後的新區段。
        let third = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
            positions: positions, punctuationGridIndex: 7, alreadyCorrectedUpTo: 5)
        #expect(third?.text == "好嗎")
        #expect(third?.positions.map(\.gridIndex) == [5, 6])

        // 已校正過的區間不重複提取。
        let duplicate = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
            positions: positions, punctuationGridIndex: 2, alreadyCorrectedUpTo: 3)
        #expect(duplicate == nil)
    }

    @Test("前一個子句只有一個字時，和後面的句子一起檢查")
    func testSingleCharacterClauseJoinsNext() {
        let positions = makePositions([
            ("ㄔㄚˊ", "查", false),
            ("_punctuation_Standard_<", "，", false),
            ("ㄈㄤˋ", "放", false),
            ("ㄗㄞˋ", "在", false),
            ("ㄓㄨㄛ", "桌", false),
            ("ㄕㄤˋ", "上", false),
            ("_punctuation_Standard_<", "，", false),
            ("ㄍㄨㄛˋ", "過", false),
            ("ㄌㄞˊ", "來", false),
            ("ㄋㄚˊ", "拿", false),
            ("ㄅㄟ", "杯", false),
        ])
        func trailing(_ count: Int) -> String? {
            HomophoneCorrectionValidator.extractTrailingSegment(
                positions: Array(positions.prefix(count)), alreadyCorrectedUpTo: 0)?.text
        }
        #expect(trailing(6) == "查，放在桌上")
        #expect(
            HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
                positions: positions, punctuationGridIndex: 6, alreadyCorrectedUpTo: 2)?.text
                == "查，放在桌上")
        // 前一個子句超過一個字時，各自檢查。
        #expect(trailing(11) == "過來拿杯")
    }

    @Test("擷取停頓校正尾端片段時應遵循最短 4 字、只取標點之後與手動選字保護")
    func testTrailingSegmentExtractionForIdleCorrection() {
        // 長度不足 4 字不擷取。
        let shortPositions = makePositions([
            ("ㄨㄛˇ", "我", false),
            ("ㄇㄧㄥˊ", "明", false),
            ("ㄊㄧㄢ", "天", false),
        ])
        #expect(
            HomophoneCorrectionValidator.extractTrailingSegment(
                positions: shortPositions, alreadyCorrectedUpTo: 0) == nil)

        // 前段含標點時只取標點之後、長度 >= 4 的純注音片段。
        let mixedPositions = makePositions([
            ("ㄋㄧˇ", "你", false),
            ("ㄏㄠˇ", "好", false),
            ("_punctuation_Standard_<", "，", false),
            ("ㄨㄛˇ", "我", false),
            ("ㄒㄧㄤˇ", "想", false),
            ("ㄗㄞˋ", "在", false),
            ("ㄗㄨㄛˋ", "做", false),
        ])
        let trailing = HomophoneCorrectionValidator.extractTrailingSegment(
            positions: mixedPositions, alreadyCorrectedUpTo: 3)
        #expect(trailing?.text == "我想在做")
        #expect(trailing?.positions.map(\.gridIndex) == [3, 4, 5, 6])

        // 全為使用者手動選字時不擷取。
        let allSelectedPositions = makePositions([
            ("ㄨㄛˇ", "我", true),
            ("ㄒㄧㄤˇ", "想", true),
            ("ㄗㄞˋ", "在", true),
            ("ㄗㄨㄛˋ", "做", true),
        ])
        #expect(
            HomophoneCorrectionValidator.extractTrailingSegment(
                positions: allSelectedPositions, alreadyCorrectedUpTo: 0) == nil)
    }

    // MARK: - 協調器測試（Mock Model + Mock Engine）

    @Test("輸入句讀標點後於背景非阻塞套用校正並保留游標與後續輸入")
    @MainActor
    func testCoordinatorAppliesCorrectionAfterTypingContinues() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
            "ㄋㄧˇ": ["你", "擬"],
        ]

        let model = MockHomophoneModel { request in
            #expect(request.text == "在件，")
            try? await Task.sleep(nanoseconds: 30_000_000)
            return "再見，"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }

        // 輸入逗號觸發背景校正。
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        var appliedStates: [InputState.Inputting] = []
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }

        // 在背景校正進行中，使用者繼續輸入「你」也不會阻塞。
        engine.append(reading: "ㄋㄧˇ", value: "你")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }

        try? await Task.sleep(nanoseconds: 120_000_000)
        await waitUntil {
            (model.requestCount == 1)
                && (appliedStates.count == 1)
                && (appliedStates.first?.composingBuffer == "再見，你")
                && (appliedStates.first?.cursorIndex == 4)
        }

        #expect(model.requestCount == 1)
        #expect(appliedStates.count == 1)
        #expect(appliedStates.first?.composingBuffer == "再見，你")
        #expect(appliedStates.first?.cursorIndex == 4)
    }

    @Test("模型回傳時若使用者正拼下一個注音，應暫存結果並於該字組字完成後立即套用")
    @MainActor
    func testCoordinatorDefersResultWhileReadingBufferNonEmptyAndAppliesAfterNextSyllable() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
            "ㄋㄧˇ": ["你", "擬"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 30_000_000)
            return "再見，"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")

        var appliedStates: [InputState.Inputting] = []
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }

        // 模擬使用者在標點後立即開始輸入下一個字的注音（尚未按聲調，reading buffer 非空）。
        engine.isReadingBufferEmpty = false
        try? await Task.sleep(nanoseconds: 80_000_000)

        // 拼字途中不可打斷或立刻覆寫。
        #expect(appliedStates.isEmpty)

        // 模擬該字按完聲調進入組字區，應立刻補套用暫存的校正結果。
        engine.isReadingBufferEmpty = true
        engine.append(reading: "ㄋㄧˇ", value: "你")
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }

        #expect(appliedStates.count == 1)
        #expect(appliedStates.first?.composingBuffer == "再見，你")
        #expect(appliedStates.first?.cursorIndex == 4)
    }

    @Test("模型逾時時應放棄套用且不阻塞")
    @MainActor
    func testCoordinatorDropsResultOnTimeout() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
        ]

        let model = MockHomophoneModel { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
                    continuation.resume(returning: "再見，")
                }
            }
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 40_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")

        var appliedCount = 0
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in
            appliedCount += 1
        }

        try? await Task.sleep(nanoseconds: 320_000_000)
        await waitUntil { engine.snapshots.map(\.currentValue).joined() == "在件，" }

        #expect(appliedCount == 0)
        #expect(engine.appliedReplacements.isEmpty)
        #expect(engine.snapshots.map(\.currentValue).joined() == "在件，")
    }

    @Test("送出或重設時立即取消未完成請求且不套用")
    @MainActor
    func testCoordinatorCancelsPendingRequestOnReset() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return "再見，"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")

        var appliedCount = 0
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in
            appliedCount += 1
        }

        // 使用者按 Enter 送出組字，立即重設協調器。
        coordinator.reset()
        try? await Task.sleep(nanoseconds: 140_000_000)

        #expect(appliedCount == 0)
        #expect(engine.appliedReplacements.isEmpty)
    }

    @Test("等待模型回覆期間若原區間注音被改動應丟棄過期結果")
    @MainActor
    func testCoordinatorDiscardsStaleResultWhenSegmentEdited() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
            "ㄇㄚ˙": ["嗎", "媽"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 60_000_000)
            return "再見，"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")

        var appliedCount = 0
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in
            appliedCount += 1
        }

        // 在等候期間把第 2 個字的注音改掉。
        engine.snapshots[1] = HomophonePositionSnapshot(
            gridIndex: 1,
            reading: "ㄇㄚ˙",
            currentValue: "嗎",
            isOverridden: false,
            nodeStartIndex: 1,
            nodeSpanningLength: 1,
            nodeReading: "ㄇㄚ˙",
            nodeValue: "嗎",
            isSingleCodePointPerReading: true)
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }

        try? await Task.sleep(nanoseconds: 120_000_000)

        #expect(appliedCount == 0)
        #expect(engine.appliedReplacements.isEmpty)
    }

    @Test("使用者手動選過的字不得被後續 AI 校正覆蓋")
    @MainActor
    func testCoordinatorProtectsUserSelectedCharacters() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
        ]

        let model = MockHomophoneModel { _ in
            "再見，"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            isEnabledProvider: { true })

        engine.append(reading: "ㄗㄞˋ", value: "在")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        // 模擬使用者手動選定「在」
        coordinator.markUserSelected(atActualCursorIndex: 0)

        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")

        var appliedStates: [InputState.Inputting] = []
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }

        try? await Task.sleep(nanoseconds: 50_000_000)
        await waitUntil {
            (appliedStates.count == 1)
                && (appliedStates.first?.composingBuffer == "在見，")
                && (engine.appliedReplacements.first?.map(\.startIndex) == [1])
                && (engine.appliedReplacements.first?.flatMap(\.nodes).map(\.value) == ["見"])
        }

        #expect(appliedStates.count == 1)
        #expect(appliedStates.first?.composingBuffer == "在見，")
        #expect(engine.appliedReplacements.first?.map(\.startIndex) == [1])
        #expect(engine.appliedReplacements.first?.flatMap(\.nodes).map(\.value) == ["見"])
    }

    @Test("開關關閉、模型不可用或純注音模式下不觸發校正")
    @MainActor
    func testCoordinatorSkipsWhenDisabledUnavailableOrPlainMode() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見", "在見"],
        ]
        engine.append(reading: "ㄗㄞˋ", value: "在")
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")

        // 1. 開關關閉
        let model1 = MockHomophoneModel { _ in "再見，" }
        let disabledCoordinator = HomophoneCorrectionCoordinator(
            model: model1, engine: engine, isEnabledProvider: { false })
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        disabledCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(model1.requestCount == 0)

        // 2. 模型不可用
        engine.snapshots.removeLast()
        let unavailableModel = MockHomophoneModel(availability: .deviceNotEligible) { _ in "再見，" }
        let unavailableCoordinator = HomophoneCorrectionCoordinator(
            model: unavailableModel, engine: engine, isEnabledProvider: { true })
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        unavailableCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(unavailableModel.requestCount == 0)

        // 3. 純注音模式
        engine.snapshots.removeLast()
        engine.isBopomofoMode = false
        let model3 = MockHomophoneModel { _ in "再見，" }
        let plainCoordinator = HomophoneCorrectionCoordinator(
            model: model3, engine: engine, isEnabledProvider: { true })
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        plainCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(model3.requestCount == 0)
    }

    @Test("不輸入標點時打滿 4 字並停頓應自動校正")
    @MainActor
    func testCoordinatorTriggersIdleCorrectionAfterBriefPause() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄨㄛˇ": ["我"],
            "ㄒㄧㄤˇ": ["想"],
            "ㄗㄞˋ": ["在", "再"],
            "ㄗㄨㄛˋ": ["做", "作"],
            "ㄗㄞˋ-ㄗㄨㄛˋ": ["再做"],
        ]

        let model = MockHomophoneModel { request in
            #expect(request.text == "我想在做")
            return "我想再做"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            idleDebounceNanoseconds: 50_000_000,
            isEnabledProvider: { true })

        var appliedStates: [InputState.Inputting] = []
        let inputs: [(String, String)] = [
            ("ㄨㄛˇ", "我"),
            ("ㄒㄧㄤˇ", "想"),
            ("ㄗㄞˋ", "在"),
            ("ㄗㄨㄛˋ", "做"),
        ]
        for (reading, value) in inputs {
            engine.append(reading: reading, value: value)
            coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
                appliedStates.append(newState)
            }
        }

        try? await Task.sleep(nanoseconds: 120_000_000)
        await waitUntil {
            (model.requestCount == 1)
                && (appliedStates.count == 1)
                && (appliedStates.first?.composingBuffer == "我想再做")
        }

        #expect(model.requestCount == 1)
        #expect(appliedStates.count == 1)
        #expect(appliedStates.first?.composingBuffer == "我想再做")
    }

    @Test("停頓倒數期間繼續打字應重置計時並帶入完整句子")
    @MainActor
    func testCoordinatorResetsIdleDebounceWhenTypingContinues() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄨㄛˇ": ["我"],
            "ㄒㄧㄤˇ": ["想"],
            "ㄗㄞˋ": ["在", "再"],
            "ㄗㄨㄛˋ": ["做"],
            "ㄧ": ["一"],
            "ㄘˋ": ["次"],
        ]

        let model = MockHomophoneModel { request in
            #expect(request.text == "我想在做一次")
            return "我想再做一次"
        }

        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            idleDebounceNanoseconds: 80_000_000,
            isEnabledProvider: { true })

        var appliedStates: [InputState.Inputting] = []
        let firstFour = [("ㄨㄛˇ", "我"), ("ㄒㄧㄤˇ", "想"), ("ㄗㄞˋ", "在"), ("ㄗㄨㄛˋ", "做")]
        for (reading, value) in firstFour {
            engine.append(reading: reading, value: value)
            coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
                appliedStates.append(newState)
            }
        }

        // 在 80ms 到期前（40ms 時）繼續輸入第 5、6 字，應重置停頓計時器。
        try? await Task.sleep(nanoseconds: 40_000_000)
        #expect(model.requestCount == 0)

        engine.append(reading: "ㄧ", value: "一")
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }
        engine.append(reading: "ㄘˋ", value: "次")
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }

        try? await Task.sleep(nanoseconds: 140_000_000)
        await waitUntil {
            (model.requestCount == 1)
                && (appliedStates.count == 1)
                && (appliedStates.first?.composingBuffer == "我想再做一次")
        }

        #expect(model.requestCount == 1)
        #expect(appliedStates.count == 1)
        #expect(appliedStates.first?.composingBuffer == "我想再做一次")
    }

    @Test("停頓倒數期間按 Enter 送出或開始拼下一個注音應取消不發送模型")
    @MainActor
    func testCoordinatorCancelsIdleDebounceOnResetOrPendingReadingBuffer() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄨㄛˇ": ["我"],
            "ㄒㄧㄤˇ": ["想"],
            "ㄗㄞˋ": ["在", "再"],
            "ㄗㄨㄛˋ": ["做"],
        ]

        let model = MockHomophoneModel { _ in "我想再做" }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            idleDebounceNanoseconds: 50_000_000,
            isEnabledProvider: { true })

        for (reading, value) in [("ㄨㄛˇ", "我"), ("ㄒㄧㄤˇ", "想"), ("ㄗㄞˋ", "在"), ("ㄗㄨㄛˋ", "做")] {
            engine.append(reading: reading, value: value)
            coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        }
        // 模擬開始拼下一個字的注音（reading buffer 非空），應取消倒數。
        engine.isReadingBufferEmpty = false
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 90_000_000)
        #expect(model.requestCount == 0)

        // 恢復為組字完成後重新觸發倒數，接著立即 reset()（模擬 Enter 送出）。
        engine.isReadingBufferEmpty = true
        engine.append(reading: "ㄧ", value: "一")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        coordinator.reset()
        try? await Task.sleep(nanoseconds: 90_000_000)
        #expect(model.requestCount == 0)
    }

    @Test("停頓已校正完成後緊接輸入句讀標點不重複呼叫模型")
    @MainActor
    func testCoordinatorSkipsDuplicatePunctuationCallAfterIdleCorrection() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄨㄛˇ": ["我"],
            "ㄒㄧㄤˇ": ["想"],
            "ㄗㄞˋ": ["在", "再"],
            "ㄗㄨㄛˋ": ["做"],
            "ㄗㄞˋ-ㄗㄨㄛˋ": ["再做"],
        ]

        let model = MockHomophoneModel { _ in "我想再做" }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
            idleDebounceNanoseconds: 50_000_000,
            isEnabledProvider: { true })

        var appliedStates: [InputState.Inputting] = []
        for (reading, value) in [("ㄨㄛˇ", "我"), ("ㄒㄧㄤˇ", "想"), ("ㄗㄞˋ", "在"), ("ㄗㄨㄛˋ", "做")] {
            engine.append(reading: reading, value: value)
            coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
                appliedStates.append(newState)
            }
        }

        try? await Task.sleep(nanoseconds: 120_000_000)
        await waitUntil {
            (model.requestCount == 1)
                && (appliedStates.last?.composingBuffer == "我想再做")
        }
        #expect(model.requestCount == 1)
        #expect(appliedStates.last?.composingBuffer == "我想再做")

        // 停頓校正完緊接著補打逗號，內容完全相同時不應再次送出請求。
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await waitUntil { model.requestCount == 1 }
        #expect(model.requestCount == 1)
    }

    @Test("第二級建議可採納、首次 Esc 關閉，普通 Return、Tab 與 Shift Return 交還既有流程")
    @MainActor
    func testSuggestionKeyRules() async {
        let keys: [(Int, NSEvent.ModifierFlags, Bool, Bool)] = [
            (kVK_Return, .option, true, true),
            (kVK_Escape, [], true, false),
            (kVK_Return, [], false, false),
            (kVK_Return, .shift, false, false),
            (kVK_Tab, [], false, false),
            (kVK_Tab, .shift, false, false),
            (kVK_Return, [.option, .control], false, false),
        ]
        for (key, modifiers, handled, accepted) in keys {
            let engine = MockHomophoneEngine()
            engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
            let model = MockHomophoneModel { _ in "開書，" }
            var displayed: String?
            var dismissals = 0
            var applied: String?
            let coordinator = HomophoneCorrectionCoordinator(
                model: model, engine: engine, isEnabledProvider: { true },
                onSuggestionDismissed: { dismissals += 1 })
            engine.append(reading: "ㄎㄞ", value: "開")
            engine.append(reading: "ㄇㄣˊ", value: "門")
            coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            engine.append(reading: "_punctuation", value: "，")
            coordinator.handleCompositionUpdated(
                isInputtingState: true, onSuggestion: { displayed = $0; return true }
            ) { applied = $0.composingBuffer }
            try? await Task.sleep(nanoseconds: 40_000_000)
            await waitUntil {
                (displayed == "開書，")
                    && (engine.snapshots.map(\.currentValue).joined() == "開門，")
            }
            #expect(displayed == "開書，")
            #expect(engine.snapshots.map(\.currentValue).joined() == "開門，")
            #expect(coordinator.handleSuggestionKey(
                AICorrectionSuggestionKeyAction(keyCode: UInt16(key), modifierFlags: modifiers)) == handled)
            #expect(applied == (accepted ? "開書，" : nil))
            #expect(dismissals == 1)
            #expect(!coordinator.handleSuggestionKey(
                AICorrectionSuggestionKeyAction(keyCode: UInt16(kVK_Escape), modifierFlags: [])))
        }
    }

    @Test("單按 Option 採納時仍須通過原欄位與組字狀態檢查", arguments: [false, true])
    @MainActor
    func testOptionTapSuggestionGuards(switchField: Bool) async {
        let engine = MockHomophoneEngine()
        engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
        let model = MockHomophoneModel { _ in "開書，" }
        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: engine, isEnabledProvider: { true },
            onSuggestionDismissed: { detector.cancel() })
        var activeField = true
        var displayed = false
        var applied: String?
        engine.append(reading: "ㄎㄞ", value: "開")
        engine.append(reading: "ㄇㄣˊ", value: "門")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation", value: "，")
        coordinator.handleCompositionUpdated(
            isInputtingState: true, canApply: { activeField },
            onSuggestion: { _ in
                displayed = true
                return true
            },
            onApply: { applied = $0.composingBuffer })
        try? await Task.sleep(for: .milliseconds(40))
        await waitUntil { displayed }
        #expect(displayed)

        let keyCode = UInt16(kVK_Option)
        let down = detector.handleFlagsChanged(
            keyCode: keyCode, modifierFlags: .option, timestamp: 1, canBeginTap: displayed)
        #expect(!down)
        activeField = !switchField
        let tapped = detector.handleFlagsChanged(
            keyCode: keyCode, modifierFlags: [], timestamp: 1.2)
        #expect(tapped && coordinator.handleSuggestionKey(.accept) == !switchField)
        #expect(applied == (switchField ? nil : "開書，"))
        #expect(engine.snapshots.map(\.currentValue).joined() == (switchField ? "開門，" : "開書，"))
    }

    @Test("晚到的建議在繼續打字後仍會出現，原文改變或切欄位後失效")
    @MainActor
    func testLateSuggestionSurvivesTyping() async {
        for change in 0..<4 {
            let engine = MockHomophoneEngine()
            engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
            let model = MockHomophoneModel { _ in
                try await Task.sleep(nanoseconds: 35_000_000)
                return "開書，"
            }
            let coordinator = HomophoneCorrectionCoordinator(
                model: model, engine: engine, isEnabledProvider: { true })
            var activeField = true
            var suggestions = 0
            engine.append(reading: "ㄎㄞ", value: "開")
            engine.append(reading: "ㄇㄣˊ", value: "門")
            coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            engine.append(reading: "_punctuation", value: "，")
            coordinator.handleCompositionUpdated(
                isInputtingState: true, canApply: { activeField },
                onSuggestion: { _ in suggestions += 1; return true }
            ) { _ in Issue.record("建議未經採納不應套用") }

            switch change {
            case 0:
                coordinator.beginInput()
                engine.isReadingBufferEmpty = false
                coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            case 1:
                coordinator.beginInput()
                engine.append(reading: "ㄚ", value: "阿")
                coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            case 2:
                engine.snapshots.removeLast(2)
                coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            default:
                activeField = false
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            await waitUntil { (suggestions > 0) == (change < 2) }
            #expect((suggestions > 0) == (change < 2))
            #expect(engine.appliedReplacements.isEmpty)
        }
    }

    @Test("含漏字的格線預覽若失敗，仍可採納可安全重建的英文拼字")
    @MainActor
    func testInsertionPreviewFallsBackToSpelling() async throws {
        let engine = MockHomophoneEngine()
        engine.shouldRejectInsertionPreview = true
        engine.dictionary = ["ㄗㄞˋ": ["再"], "ㄗㄞˋ-ㄢˋ": ["再按"]]
        engine.append(reading: "ㄧㄠˋ", value: "要")
        engine.append(reading: "ㄢˋ", value: "按")
        for letter in "anter" {
            engine.append(reading: "_letter_" + letter.uppercased(), value: String(letter))
        }
        let coordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { _ in "要再按Enter！" }, engine: engine, isEnabledProvider: { true })
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_!", value: "！")
        var suggestion: String?
        coordinator.handleCompositionUpdated(
            isInputtingState: true, onSuggestion: { suggestion = $0; return true }
        ) { _ in }
        try await Task.sleep(for: .milliseconds(40))
        await waitUntil {
            (suggestion == "要按Enter！")
                && (engine.snapshots.map(\.currentValue).joined() == "要按anter！")
        }
        #expect(suggestion == "要按Enter！")
        #expect(engine.snapshots.map(\.currentValue).joined() == "要按anter！")
        #expect(coordinator.handleSuggestionKey(.accept))
        #expect(engine.snapshots.map(\.currentValue).joined() == "要按Enter！")
    }

    @Test("模型必須依句意選擇拼法，照錄、翻譯及逾期均保留原字")
    @MainActor
    func testModelSpellingDecision() async {
        let fixtures: [(String, String, String?, Bool, Bool)] = [
            ("吃appel", "吃apple，", "吃apple，", false, false),
            ("吃appel", "吃蘋果，", nil, false, false),
            ("按下anter", "按下anter，", nil, false, false),
            ("按下anter", "按enter，", nil, false, false),
            ("吃appel", "吃apple，", nil, true, false),
            ("吃appel", "吃apple，", nil, false, true),
        ]
        for (text, response, expected, stale, previewFails) in fixtures {
            let engine = MockHomophoneEngine()
            engine.shouldFailApply = previewFails
            let model = MockHomophoneModel { _ in response }
            let coordinator = HomophoneCorrectionCoordinator(
                model: model, engine: engine, isEnabledProvider: { true })
            var displayed: String?
            var applied: String?
            for character in text {
                let reading = character.isASCII ? "_letter_" + character.uppercased() : "ㄔ"
                engine.append(reading: reading, value: String(character))
            }
            coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            engine.append(reading: "_punctuation", value: "，")
            coordinator.handleCompositionUpdated(
                isInputtingState: true, onSuggestion: { displayed = $0; return true }
            ) { applied = $0.composingBuffer }
            if stale { coordinator.cancelPendingCorrection() }
            try? await Task.sleep(for: .milliseconds(60))
            await waitUntil {
                (model.requestCount == 1)
                    && (displayed == expected)
                    && (engine.snapshots.map(\.currentValue).joined() == text + "，")
            }

            #expect(model.requestCount == 1)
            #expect(displayed == expected)
            #expect(engine.snapshots.map(\.currentValue).joined() == text + "，")
            #expect(coordinator.handleSuggestionKey(.accept) == (expected != nil))
            #expect(applied == expected)
        }
    }

    @Test("長組字尾句停頓仍可修正錯字，原有大小寫與空白保留")
    @MainActor
    func testLongCompositionCorrection() async throws {
        let prefix = "應該是先ai修正詞彙跟意思，才校正單字錯誤？這裡看怎麼處理，優先先後順序？還是?"
        let end = " ai應該不會範這種錯才對"
        let engine = MockHomophoneEngine()
        engine.dictionary = ["ㄈㄢˋ": ["犯"]]
        let model = MockHomophoneModel { request in
            #expect(request.text == end)
            return "AI 應該不會犯這種錯才對"
        }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: engine, idleDebounceNanoseconds: 10_000_000,
            isEnabledProvider: { true })
        for character in prefix + end {
            let reading = switch character {
            case "?": "_half_punctuation_?"
            case "a", "i": "_letter_" + character.uppercased()
            case " ": " "
            case "範": "ㄈㄢˋ"
            default: "ㄕ"
            }
            engine.append(reading: reading, value: String(character))
        }
        var suggestion: String?
        var applied: String?
        coordinator.handleCompositionUpdated(
            isInputtingState: true, onSuggestion: { suggestion = $0; return true }
        ) { applied = $0.composingBuffer }
        try await Task.sleep(for: .milliseconds(65))
        await waitUntil { suggestion == " ai應該不會犯這種錯才對" }
        #expect(suggestion == " ai應該不會犯這種錯才對")
        #expect(coordinator.handleSuggestionKey(.accept))
        #expect(applied == prefix + " ai應該不會犯這種錯才對")
    }

    @Test("無標點長句超過上限時仍擷取完整格線節點起頭的尾端")
    func testLongSegmentWindow() throws {
        var positions = makePositions(
            Array(repeating: ("ㄧ", "依", false), count: 8)
                + Array(repeating: ("_letter_A", "a", false), count: 8)
                + Array(repeating: ("ㄧ", "依", false), count: 60))
        positions[16].nodeRange = 16..<18
        positions[17].nodeRange = 16..<18
        let segment = try #require(HomophoneCorrectionValidator.extractTrailingSegment(
            positions: positions, alreadyCorrectedUpTo: 0))
        #expect(segment.positions.first?.gridIndex == 16)
        #expect(segment.positions.last?.gridIndex == 75)
        #expect(segment.positions.count == 60)
    }

    @Test("關閉設定或預覽驗證失敗時保留組字")
    @MainActor
    func testSuggestionPreferenceAndPreviewGuards() async {
        for shouldFailPreview in [false, true] {
            let engine = MockHomophoneEngine()
            engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
            engine.shouldFailApply = shouldFailPreview
            let model = MockHomophoneModel { _ in "開書，" }
            var enabled = true
            var displayed = false
            var dismissals = 0
            let coordinator = HomophoneCorrectionCoordinator(
                model: model, engine: engine, isEnabledProvider: { enabled },
                onSuggestionDismissed: { dismissals += 1 })
            engine.append(reading: "ㄎㄞ", value: "開")
            engine.append(reading: "ㄇㄣˊ", value: "門")
            coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            engine.append(reading: "_punctuation", value: "，")
            coordinator.handleCompositionUpdated(
                isInputtingState: true, onSuggestion: { _ in displayed = true; return true }
            ) { _ in Issue.record("不應套用") }
            try? await Task.sleep(nanoseconds: 45_000_000)
            await waitUntil { displayed != shouldFailPreview }
            #expect(displayed != shouldFailPreview)
            enabled = false
            #expect(!coordinator.handleSuggestionKey(
                AICorrectionSuggestionKeyAction(keyCode: UInt16(kVK_Return), modifierFlags: .option)))
            #expect(dismissals == (shouldFailPreview ? 0 : 1))
            #expect(engine.appliedReplacements.isEmpty)
        }
    }

    // MARK: - 真實 KeyHandler 詞庫與橋接整合測試

    private func typeKeys(
        _ keys: String,
        into handler: KeyHandler,
        initialState: InputState = InputState.Empty()
    ) -> InputState {
        var state = initialState
        for ch in keys {
            let text = String(ch)
            let charCode = UInt16(text.unicodeScalars.first!.value)
            let input = KeyHandlerInput(
                inputText: text,
                keyCode: 0,
                charCode: charCode,
                flags: [],
                isVerticalMode: false)
            _ = handler.handle(input: input, state: state) { newState in
                state = newState
            } errorCallback: {
            }
        }
        return state
    }

    @Test("真實格線可跨讀音增減字元，保留手選詞與游標，失敗時維持原格線")
    @MainActor
    func testRealKeyHandlerAIReplacement() throws {
        let savedLayout = Preferences.keyboardLayout
        let savedAssociated = Preferences.associatedPhrasesEnabled
        let savedMoveCursor = Preferences.moveCursorAfterSelectingCandidate
        defer {
            Preferences.keyboardLayout = savedLayout
            Preferences.associatedPhrasesEnabled = savedAssociated
            Preferences.moveCursorAfterSelectingCandidate = savedMoveCursor
        }
        Preferences.keyboardLayout = .standard
        Preferences.associatedPhrasesEnabled = false
        Preferences.moveCursorAfterSelectingCandidate = false
        LanguageModelManager.loadDataModels()

        let handler = KeyHandler()
        handler.syncWithPreferences()
        _ = typeKeys("u fu3<su3", into: handler)
        var original = handler.gridPositionSnapshots()
        try #require(original.count == 4)
        handler.fixNode(reading: original[3].reading, value: original[3].currentValue,
                        originalCursorIndex: 3, useMoveCursorAfterSelectionSetting: false)
        original = handler.gridPositionSnapshots()
        #expect(original[3].isOverridden)
        let cursor = handler.cursorIndex
        let edit = KeyHandlerAIReplacement(
            startIndex: 1, originalReadings: [original[1].reading],
            originalValues: [original[1].currentValue],
            replacementReadings: [["ㄊㄧㄢ"], ["ㄅㄨˋ"]], replacementValues: ["天", "不"])
        #expect(handler.applyAIReplacements([edit], previewOnly: true))
        #expect(handler.gridPositionSnapshots().map(\.reading) == original.map(\.reading))
        #expect(handler.cursorIndex == cursor)
        #expect(handler.applyAIReplacements([edit], previewOnly: false))
        let updated = handler.gridPositionSnapshots()
        try #require(updated.count == 5)
        #expect(updated.map(\.currentValue) ==
            [original[0].currentValue, "天", "不", original[2].currentValue, original[3].currentValue])
        #expect(updated[4].isOverridden)
        #expect(handler.cursorIndex == cursor + 1)

        let stale = KeyHandlerAIReplacement(
            startIndex: 3, originalReadings: [original[2].reading], originalValues: ["過期"],
            replacementReadings: [], replacementValues: [])
        #expect(!handler.applyAIReplacements([stale], previewOnly: false))
        #expect(handler.gridPositionSnapshots().map(\.currentValue) == updated.map(\.currentValue))
        #expect(handler.cursorIndex == cursor + 1)

        let deletion = KeyHandlerAIReplacement(
            startIndex: 3, originalReadings: [updated[3].reading], originalValues: [updated[3].currentValue],
            replacementReadings: [], replacementValues: [])
        #expect(handler.applyAIReplacements([deletion], previewOnly: false))
        #expect(handler.gridPositionSnapshots().map(\.currentValue) ==
            [original[0].currentValue, "天", "不", original[3].currentValue])
        #expect(handler.gridPositionSnapshots().last?.isOverridden == true)
        #expect(handler.cursorIndex == cursor)
    }

    /// 打一個詞，再模擬 AI 改成讀音不同的字。
    /// 選過的詞會被記住並優先採用，AI 不再改它，所以每個測試用不同的詞。
    @MainActor
    private func makeHandlerWithMiscorrectedText(
        typing keys: String, word: String, to readings: [String], values: [String]
    ) throws -> KeyHandler {
        LanguageModelManager.loadDataModels()
        let handler = KeyHandler()
        handler.syncWithPreferences()
        _ = typeKeys(keys, into: handler)
        let original = handler.gridPositionSnapshots()
        try #require(original.map(\.currentValue).joined() == word)
        let edit = KeyHandlerAIReplacement(
            startIndex: 0, originalReadings: Array(original.prefix(values.count).map(\.reading)),
            originalValues: Array(original.prefix(values.count).map(\.currentValue)),
            replacementReadings: readings.map { [$0] }, replacementValues: values)
        try #require(handler.applyAIReplacements([edit], previewOnly: false))
        return handler
    }

    @MainActor
    private func pressKey(_ keyCode: Int, charCode: UInt16, in handler: KeyHandler) -> InputState {
        var state: InputState = handler.buildInputtingState()
        let input = KeyHandlerInput(
            inputText: String(UnicodeScalar(charCode)!), keyCode: UInt16(keyCode), charCode: charCode,
            flags: [], isVerticalMode: false)
        _ = handler.handle(input: input, state: state) { state = $0 } errorCallback: {}
        return state
    }

    @MainActor
    private func withStandardLayout(_ body: () throws -> Void) rethrows {
        let savedLayout = Preferences.keyboardLayout
        let savedAssociated = Preferences.associatedPhrasesEnabled
        let savedMoveCursor = Preferences.moveCursorAfterSelectingCandidate
        let savedSelectAfter = Preferences.selectPhraseAfterCursorAsCandidate
        defer {
            Preferences.keyboardLayout = savedLayout
            Preferences.associatedPhrasesEnabled = savedAssociated
            Preferences.moveCursorAfterSelectingCandidate = savedMoveCursor
            Preferences.selectPhraseAfterCursorAsCandidate = savedSelectAfter
        }
        Preferences.keyboardLayout = .standard
        Preferences.associatedPhrasesEnabled = false
        Preferences.moveCursorAfterSelectingCandidate = false
        Preferences.selectPhraseAfterCursorAsCandidate = false
        try body()
    }

    @Test("AI 改成別的讀音後，選字清單先列原本打的音，選了就改回來")
    @MainActor
    func testCandidatesIncludeTypedReadingAfterAIReplacement() throws {
        try withStandardLayout {
            let handler = try makeHandlerWithMiscorrectedText(
                typing: "u/ e9 ", word: "應該", to: ["ㄧㄣ"], values: ["因"])
            #expect(handler.gridPositionSnapshots().map(\.currentValue) == ["因", "該"])
            _ = pressKey(123, charCode: 63234, in: handler)
            #expect(handler.cursorIndex == 1)

            let state = pressKey(125, charCode: 63233, in: handler)
            let choosing = try #require(state as? InputState.ChoosingCandidate)
            // 原本的詞最先，其次是原本的字，AI 換上的讀音仍可選。
            #expect(choosing.candidates.prefix(2).map(\.value) == ["應該", "應"])
            #expect(choosing.candidates.contains { $0.reading == "ㄧㄥ" && $0.value == "英" })
            #expect(choosing.candidates.contains { $0.reading == "ㄧㄣ" && $0.value == "音" })

            handler.fixNode(
                reading: "ㄧㄥ", value: "英", originalCursorIndex: 1,
                useMoveCursorAfterSelectionSetting: false)
            let restored = handler.gridPositionSnapshots()
            #expect(restored.map(\.reading) == ["ㄧㄥ", "ㄍㄞ"])
            #expect(restored.map(\.currentValue) == ["英", "該"])
            #expect(restored[0].isOverridden)
            #expect(handler.cursorIndex == 1)
            // 已經改回原本的讀音，清單恢復正常。
            let after = try #require(
                pressKey(125, charCode: 63233, in: handler) as? InputState.ChoosingCandidate)
            #expect(!after.candidates.contains { $0.reading == "ㄧㄣ" })
        }
    }

    @Test("AI 換上的讀音正確時，仍可選該讀音的其他字")
    @MainActor
    func testChoosingWithinReplacedReadingKeepsIt() throws {
        try withStandardLayout {
            let handler = try makeHandlerWithMiscorrectedText(
                typing: "wu0 fu4", word: "天氣", to: ["ㄊㄧㄥ"], values: ["聽"])
            _ = pressKey(123, charCode: 63234, in: handler)
            handler.fixNode(
                reading: "ㄊㄧㄥ", value: "廳", originalCursorIndex: 1,
                useMoveCursorAfterSelectionSetting: false)
            #expect(handler.gridPositionSnapshots().map(\.reading) == ["ㄊㄧㄥ", "ㄑㄧˋ"])
            #expect(handler.gridPositionSnapshots().map(\.currentValue) == ["廳", "氣"])
        }
    }

    @Test("前面增刪字後，原本打的音仍對應同一個字")
    @MainActor
    func testTypedReadingFollowsPositionAfterEdits() throws {
        try withStandardLayout {
            let handler = try makeHandlerWithMiscorrectedText(
                typing: "ej/ n ", word: "公司", to: ["ㄎㄨㄥ"], values: ["空"])
            _ = pressKey(115, charCode: 63273, in: handler)
            #expect(handler.cursorIndex == 0)
            _ = typeKeys("ji3", into: handler, initialState: handler.buildInputtingState())
            #expect(handler.gridPositionSnapshots().map(\.reading) == ["ㄨㄛˇ", "ㄎㄨㄥ", "ㄙ"])
            let first = try #require(
                pressKey(125, charCode: 63233, in: handler) as? InputState.ChoosingCandidate)
            #expect(!first.candidates.contains { $0.value == "公" })

            _ = pressKey(124, charCode: 63235, in: handler)
            let second = try #require(
                pressKey(125, charCode: 63233, in: handler) as? InputState.ChoosingCandidate)
            #expect(second.candidates.first?.value == "公司")
            handler.fixNode(
                reading: "ㄍㄨㄥ-ㄙ", value: "公司", originalCursorIndex: 2,
                useMoveCursorAfterSelectionSetting: false)
            #expect(handler.gridPositionSnapshots().map(\.currentValue) == ["我", "公", "司"])
        }
    }

    @Test("AI 同時改兩個字的讀音時，只改回選到的範圍")
    @MainActor
    func testRestoringOnlyChosenRange() throws {
        try withStandardLayout {
            let handler = try makeHandlerWithMiscorrectedText(
                typing: "2u04cj84", word: "電話", to: ["ㄉㄧㄥˋ", "ㄏㄨㄛˋ"], values: ["定", "或"])
            _ = pressKey(123, charCode: 63234, in: handler)
            handler.fixNode(
                reading: "ㄉㄧㄢˋ", value: "電", originalCursorIndex: 1,
                useMoveCursorAfterSelectionSetting: false)
            #expect(handler.gridPositionSnapshots().map(\.reading) == ["ㄉㄧㄢˋ", "ㄏㄨㄛˋ"])
            #expect(handler.gridPositionSnapshots()[1].currentValue == "或")

            let other = try makeHandlerWithMiscorrectedText(
                typing: "au/6y4", word: "名字", to: ["ㄇㄧㄣˊ", "ㄓˋ"], values: ["民", "至"])
            other.fixNode(
                reading: "ㄇㄧㄥˊ-ㄗˋ", value: "名字", originalCursorIndex: 2,
                useMoveCursorAfterSelectionSetting: false)
            #expect(other.gridPositionSnapshots().map(\.currentValue) == ["名", "字"])
            #expect(other.cursorIndex == 2)
        }
    }

    @Test("AI 改過讀音後，按一下 Tab 就回到原本打的詞")
    @MainActor
    func testTabReturnsToTypedText() throws {
        try withStandardLayout {
            let handler = try makeHandlerWithMiscorrectedText(
                typing: "vm,6vul4", word: "學校", to: ["ㄒㄧㄝˊ"], values: ["協"])
            _ = pressKey(123, charCode: 63234, in: handler)
            _ = pressKey(48, charCode: 9, in: handler)
            #expect(handler.gridPositionSnapshots().map(\.currentValue) == ["學", "校"])
            #expect(handler.gridPositionSnapshots().map(\.reading) == ["ㄒㄩㄝˊ", "ㄒㄧㄠˋ"])
        }
    }

    @Test("真實格線可用詞庫候選重建英文節點")
    @MainActor
    func testRealKeyHandlerAIMixedEnglishReplacement() throws {
        let savedLetterBehavior = Preferences.letterBehavior
        let savedLayout = Preferences.keyboardLayout
        defer {
            Preferences.letterBehavior = savedLetterBehavior
            Preferences.keyboardLayout = savedLayout
        }
        Preferences.letterBehavior = 1
        Preferences.keyboardLayout = .standard
        LanguageModelManager.loadDataModels()
        let handler = KeyHandler()
        _ = typeKeys("u TEH", into: handler)
        let original = handler.gridPositionSnapshots()
        try #require(original.map(\.reading).suffix(3) == ["_letter_T", "_letter_E", "_letter_H"])
        #expect(handler.aiCandidateReadings(forValue: "Ｈ", originalReadings: []) == [["_letter_H"]])
        let edit = KeyHandlerAIReplacement(
            startIndex: 1, originalReadings: Array(original.dropFirst().map(\.reading)),
            originalValues: Array(original.dropFirst().map(\.currentValue)),
            replacementReadings: [["_letter_T"], ["_letter_H"], ["_letter_E"]],
            replacementValues: ["ｔ", "ｈ", "ｅ"])
        #expect(handler.applyAIReplacements([edit], previewOnly: false))
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() ==
            original[0].currentValue + "ｔｈｅ")
        #expect(handler.cursorIndex == 4)
    }

    @Test("真實格線可同時校正中文用字與按鍵拼字，保留驚嘆號")
    @MainActor
    func testRealKeyHandlerMeaningFirstCorrection() async throws {
        let savedLetter = Preferences.letterBehavior
        let savedLayout = Preferences.keyboardLayout
        let savedHalfWidth = Preferences.halfWidthPunctuationEnabled
        defer {
            Preferences.letterBehavior = savedLetter
            Preferences.keyboardLayout = savedLayout
            Preferences.halfWidthPunctuationEnabled = savedHalfWidth
        }
        Preferences.letterBehavior = 1
        Preferences.keyboardLayout = .standard
        Preferences.halfWidthPunctuationEnabled = false
        LanguageModelManager.loadDataModels()
        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        let engine = KeyHandlerHomophoneEngine(keyHandler: handler)
        var state = typeKeys("ji31j4vu;3ul4y9404vu84ANTERxul3", into: handler)
        let original = "我不想要在按下anter了"
        let expected = "我不想要再按下Enter了！"
        try #require(handler.gridPositionSnapshots().map(\.currentValue).joined() == original)
        let model = MockHomophoneModel { request in
            #expect(request.text == original + "！")
            #expect(request.editableEnglishWords == ["anter"])
            return "我不想要再按下 Enter 了！"
        }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: engine, isEnabledProvider: { true })
        coordinator.handleCompositionUpdated(isInputtingState: state is InputState.Inputting) { _ in }
        state = typeKeys("!", into: handler, initialState: state)
        var suggestion: String?
        coordinator.handleCompositionUpdated(
            isInputtingState: state is InputState.Inputting, onSuggestion: { suggestion = $0; return true }
        ) { _ in }
        try await Task.sleep(for: .milliseconds(60))
        await waitUntil {
            (suggestion == expected)
                && (handler.gridPositionSnapshots().map(\.currentValue).joined() == original + "！")
        }
        #expect(suggestion == expected)
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == original + "！")
        #expect(coordinator.handleSuggestionKey(.accept))
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == expected)
    }

    @Test("真實格線先顯示漏字建議，單按左右 Option 才移動游標並補字",
          arguments: [UInt16(kVK_Option), UInt16(kVK_RightOption)], [true, false])
    @MainActor
    func testRealKeyHandlerAcceptsMissingHanWithOption(keyCode: UInt16, keepField: Bool) async throws {
        let savedLetter = Preferences.letterBehavior
        let savedLayout = Preferences.keyboardLayout
        let savedHalfWidth = Preferences.halfWidthPunctuationEnabled
        defer {
            Preferences.letterBehavior = savedLetter
            Preferences.keyboardLayout = savedLayout
            Preferences.halfWidthPunctuationEnabled = savedHalfWidth
        }
        Preferences.letterBehavior = 1
        Preferences.keyboardLayout = .standard
        Preferences.halfWidthPunctuationEnabled = false
        LanguageModelManager.loadDataModels()
        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        let engine = KeyHandlerHomophoneEngine(keyHandler: handler)
        var state = typeKeys("ji31j4ul404vu84ANTERc96z8 vu04hji4j4", into: handler)
        let original = "我不要按下anter還發現錯誤"
        let expected = "我不要再按下Enter還發現錯誤！"
        try #require(handler.gridPositionSnapshots().map(\.currentValue).joined() == original)
        let coordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { _ in expected }, engine: engine, isEnabledProvider: { true })
        coordinator.handleCompositionUpdated(isInputtingState: state is InputState.Inputting) { _ in }
        state = typeKeys("!", into: handler, initialState: state)
        let originalGrid = handler.gridPositionSnapshots().map(\.reading)
        let originalCursor = handler.cursorIndex
        var suggestion: String?
        var applied: InputState.Inputting?
        var activeField = true
        coordinator.handleCompositionUpdated(
            isInputtingState: state is InputState.Inputting, canApply: { activeField },
            onSuggestion: { suggestion = $0; return true }
        ) { applied = $0 }
        try await Task.sleep(for: .milliseconds(60))
        await waitUntil {
            (suggestion == expected)
                && (handler.gridPositionSnapshots().map(\.currentValue).joined() == original + "！")
                && (handler.gridPositionSnapshots().map(\.reading) == originalGrid)
                && (handler.cursorIndex == originalCursor)
        }
        #expect(suggestion == expected)
        #expect(applied == nil)
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == original + "！")
        #expect(handler.gridPositionSnapshots().map(\.reading) == originalGrid)
        #expect(handler.cursorIndex == originalCursor)

        let detector = ModifierTapDetector(modifier: .option, secondsSinceLastPointerEvent: { 10 })
        #expect(!detector.handleFlagsChanged(keyCode: keyCode, modifierFlags: .option, timestamp: 1))
        activeField = keepField
        #expect(detector.handleFlagsChanged(keyCode: keyCode, modifierFlags: [], timestamp: 1.2))
        #expect(coordinator.handleSuggestionKey(.accept) == keepField)
        let updated = handler.gridPositionSnapshots()
        #expect(updated.map(\.currentValue).joined() == (keepField ? expected : original + "！"))
        #expect(handler.cursorIndex == originalCursor + (keepField ? 1 : 0))
        if keepField {
            var expectedReadings = originalGrid
            expectedReadings[5] = "_letter_E"
            expectedReadings.insert("ㄗㄞˋ", at: 3)
            #expect(updated.map(\.reading) == expectedReadings)
            #expect(applied?.composingBuffer == expected)
            #expect(applied?.cursorIndex == UInt(originalCursor + 1))
        } else {
            #expect(updated.map(\.reading) == originalGrid)
            #expect(applied == nil)
        }
    }

    @Test("真實 KeyHandler 搭配協調器採納無詞彙支持的同音字建議")
    @MainActor
    func testRealKeyHandlerCoordinatorEndToEndOnPunctuation() async throws {
        let savedLayout = Preferences.keyboardLayout
        let savedAssociated = Preferences.associatedPhrasesEnabled
        let savedAnnotation = Preferences.bopomofoFontAnnotationSupportEnabled
        defer {
            Preferences.keyboardLayout = savedLayout
            Preferences.associatedPhrasesEnabled = savedAssociated
            Preferences.bopomofoFontAnnotationSupportEnabled = savedAnnotation
        }

        Preferences.keyboardLayout = .standard
        Preferences.associatedPhrasesEnabled = false
        Preferences.bopomofoFontAnnotationSupportEnabled = false
        LanguageModelManager.loadDataModels()

        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        let engine = KeyHandlerHomophoneEngine(keyHandler: handler)

        var state = typeKeys("u fu3", into: handler)
        let initialSnapshots = handler.gridPositionSnapshots()
        #expect(initialSnapshots.count == 2)

        let targetReading = initialSnapshots[1].reading
        let originalSecondChar = initialSnapshots[1].currentValue
        let validSecondCandidates = handler.validCandidateValues(forReading: targetReading)
        // 固定選字，避免集合的隨機順序讓每次測的內容不同。
        let altSecondChar = "啟"
        #expect(validSecondCandidates.contains(altSecondChar))
        #expect(originalSecondChar != altSecondChar)
        let expectedCorrectedSegment = initialSnapshots[0].currentValue + altSecondChar

        let model = MockHomophoneModel { _ in
            expectedCorrectedSegment + "，"
        }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 10_000_000_000,
            isEnabledProvider: { true })

        // 先同步目前 2 字組字區
        coordinator.handleCompositionUpdated(isInputtingState: state is InputState.Inputting) {
            _ in
        }

        // 輸入全形逗號「，」
        state = typeKeys("<", into: handler, initialState: state)
        var callbackState: InputState.Inputting?
        var suggestion: String?
        coordinator.handleCompositionUpdated(
            isInputtingState: state is InputState.Inputting,
            onSuggestion: { suggestion = $0; return true }
        ) { callbackState = $0 }

        // 慢的機器需要較久，等到建議出現為止。
        for _ in 0..<500 where suggestion == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(model.requestCount == 1)
        #expect(suggestion == expectedCorrectedSegment + "，")
        #expect(callbackState == nil)
        #expect(coordinator.handleSuggestionKey(
            AICorrectionSuggestionKeyAction(keyCode: UInt16(kVK_Return), modifierFlags: .option)))
        #expect(callbackState?.composingBuffer == expectedCorrectedSegment + "，")
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == expectedCorrectedSegment + "，")
    }

    // MARK: - 放寬近音、部分保留、混打提示、動態逾時與建議留存測試

    @Test("放寬注音近音判斷允許同聲調單一聲母或介音漏打與誤增")
    func testNearReadingsAllowsSingleSymbolInsertionOrDeletion() {
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄐㄧˋ", "ㄐㄧㄡˋ", standardKeys: { _ in nil }))
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄨㄣˋ", "ㄏㄨㄣˋ", standardKeys: { _ in nil }))
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄅㄢ", "ㄅㄧㄢ", standardKeys: { _ in nil }))
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄐㄧˋ", "ㄐㄧˇ", standardKeys: { _ in nil }))
        #expect(!HomophoneCorrectionValidator.areNearReadings("ㄣˊ", "ㄥˋ", standardKeys: { _ in nil }))
        #expect(!HomophoneCorrectionValidator.areNearReadings("ㄇㄣˊ", "ㄕㄨ", standardKeys: { _ in nil }))
        #expect(!HomophoneCorrectionValidator.areNearReadings("ㄐㄧˋ", "ㄐㄧㄡˇ", standardKeys: { _ in nil }))
    }

    @Test("同音多字詞即使原詞也在詞庫內仍可自動校正，跨讀音維持原保護")
    @MainActor
    func testSameReadingMultiCharPhraseAutoCorrectsEvenIfOriginalInDictionary() {
        let input = makePositions([
            ("ㄓㄥˋ", "正", false), ("ㄑㄩㄝˋ", "確", false), ("ㄉㄜ˙", "的", false),
            ("ㄅㄧㄢˋ", "便", false), ("ㄕˋ", "是", false),
        ])
        let dictionary: [String: Set<String>] = [
            "ㄅㄧㄢˋ": ["便", "辨"],
            "ㄕˋ": ["是", "識"],
            "ㄅㄧㄢˋ-ㄕˋ": ["便是", "辨識"],
        ]
        let plan = makePlan(input, corrected: "正確的辨識", dictionary: dictionary)
        #expect(plan?.tier == .automatic)
        #expect(plan?.correctedText == "正確的辨識")

        let crossInput = makePositions([("ㄎㄞ", "開", false), ("ㄇㄣˊ", "門", false)])
        let crossDict: [String: Set<String>] = [
            "ㄎㄞ-ㄇㄣˊ": ["開門"],
            "ㄎㄞ-ㄕㄨ": ["開書"],
            "ㄕㄨ": ["書"],
        ]
        #expect(makePlan(crossInput, corrected: "開書", dictionary: crossDict) == nil)
    }

    @Test("單句內個別未獲支持修改不連坐丟棄其餘合法修正")
    @MainActor
    func testPartialValidEditsSurviveSingleInvalidEdit() {
        let input = makePositions([
            ("ㄎㄞ", "開", false), ("ㄇㄣˊ", "門", false),
            ("ㄕㄡˇ", "手", false), ("ㄨˋ", "物", false),
        ])
        let dictionary: [String: Set<String>] = [
            "ㄎㄞ-ㄇㄣˊ": ["開門"],
            "ㄎㄞ-ㄕㄨ": ["開書"],
            "ㄕㄨ": ["書"],
            "ㄨˋ": ["物", "誤"],
            "ㄕㄡˇ-ㄨˋ": ["手誤"],
        ]
        let plan = makePlan(input, corrected: "開書手誤", dictionary: dictionary)
        #expect(plan?.tier == .automatic)
        #expect(plan?.correctedText == "開門手誤")
    }

    // MARK: - 前後詞選字測試

    @Test("同音字依前後詞選出，手動選字後不再變動")
    @MainActor
    func testContextDecidesHomophones() throws {
        let savedLayout = Preferences.keyboardLayout
        defer {
            Preferences.keyboardLayout = savedLayout
        }
        Preferences.keyboardLayout = .standard
        LanguageModelManager.loadDataModels()
        func text(_ handler: KeyHandler) -> String {
            handler.gridPositionSnapshots().map(\.currentValue).joined()
        }
        for (keys, expected) in [
            ("vu tp6fu4042k7", "吸塵器按的"),
            ("5k4ek7042k7rup42j4", "這個案的進度"),
            ("2k75. k62j4", "的週額度"),
            ("5k4ek75. 2k7au04ru ", "這個洲的面積"),
            ("su35p 2k7g4y94gji qu4cj84", "你真的是在說屁話"),
            ("vu;45k4ek7u,3yj31j4tj x96", "像這個也組不出來"),
            ("w8 2k7vup cp3xo4", "他的心很累"),
            ("vup 2k71031p3", "新的版本"),
            ("cj;62u3x06y4", "黃底藍字"),
            ("e.4m/4x87", "夠用啦"),
        ] {
            let handler = KeyHandler()
            handler.inputMode = .bopomofo
            _ = typeKeys(keys, into: handler)
            #expect(text(handler) == expected)
            #expect(handler.gridPositionSnapshots().allSatisfy { !$0.isOverridden })
        }

        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        // 手動選字會被記住一段時間，因此用其他測試沒有的前文。
        let state = typeKeys("s84ek704", into: handler)
        let word = try #require(handler.gridPositionSnapshots().last)
        handler.fixNode(
            reading: word.reading, value: "按", originalCursorIndex: 3,
            useMoveCursorAfterSelectionSetting: false)
        _ = typeKeys("2k7rup42j4", into: handler, initialState: state)
        #expect(text(handler) == "那個按的進度")
    }

    @Test("比原句差太多的同音句不列入選項")
    @MainActor
    func testSentenceCandidatesExcludeUnlikelyOnes() {
        let savedLayout = Preferences.keyboardLayout
        defer { Preferences.keyboardLayout = savedLayout }
        Preferences.keyboardLayout = .standard
        LanguageModelManager.loadDataModels()
        func candidates(_ readings: [String], _ values: [String]) -> [String] {
            KeyHandler().aiSentenceCandidates(
                readings: readings, values: values,
                similarReadings: readings.map { _ in [] }, limit: 20)
        }
        let readings = ["ㄨㄛˇ", "ㄗㄞˋ", "ㄐㄧㄚ"]
        let correct = candidates(readings, ["我", "在", "家"])
        #expect(correct.first == "我在家")
        #expect(!correct.contains("我在枷"))
        // 原句本身不通順時，通順的句子一定在選項內。
        #expect(candidates(readings, ["我", "再", "家"]).contains("我在家"))
    }

    // MARK: - 個人化學習測試

    /// 以空白的學習紀錄執行，結束後清除並停用，不影響其他測試。
    @MainActor
    private func withPersonalLearning(_ body: () throws -> Void) throws {
        let savedLayout = Preferences.keyboardLayout
        let savedLearning = Preferences.personalLearningEnabled
        defer {
            _ = LanguageModelManager.clearPersonalLearning()
            Preferences.personalLearningEnabled = false
            LanguageModelManager.syncPersonalLearningWithPreferences()
            Preferences.personalLearningEnabled = savedLearning
            Preferences.keyboardLayout = savedLayout
        }
        Preferences.keyboardLayout = .standard
        Preferences.personalLearningEnabled = true
        LanguageModelManager.loadDataModels()
        _ = LanguageModelManager.clearPersonalLearning()
        LanguageModelManager.syncPersonalLearningWithPreferences()
        try body()
    }

    /// 輸入「他的心」並改選「芯」。
    @MainActor
    private func chooseRareWord() throws -> KeyHandler {
        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        _ = typeKeys("w8 2k7vup ", into: handler)
        let word = try #require(handler.gridPositionSnapshots().last)
        handler.fixNode(
            reading: word.reading, value: "芯", originalCursorIndex: 3,
            useMoveCursorAfterSelectionSetting: false)
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == "他的芯")
        return handler
    }

    /// 前文與教學時不同，避開既有的短期選字記憶，只看長期學習。
    @MainActor
    private func typeAgain() -> [KeyHandlerGridPositionSnapshot] {
        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        _ = typeKeys("ru,4g4w8 2k7vup ", into: handler)
        return handler.gridPositionSnapshots()
    }

    @Test("選過的字送出後會記住，下次直接打對；關閉或清除後恢復原狀")
    @MainActor
    func testPersonalLearningAfterCommit() throws {
        for clearsFirst in [true, false] {
            try withPersonalLearning {
                let before = typeAgain()
                #expect(before.last?.currentValue == "心")
                let readings = before.last?.reading ?? ""
                let probe = KeyHandler()
                let candidates = probe.validCandidateValues(forReading: readings)

                let handler = try chooseRareWord()
                #expect(LanguageModelManager.learnedWordCount == 0)
                if clearsFirst { handler.clear() }
                handler.learn(fromCommittedText: "他的芯")
                #expect(LanguageModelManager.learnedWordCount > 0)
                let learned = typeAgain()
                #expect(learned.last?.currentValue == "芯")
                #expect(learned.last?.isLearned == true)
                #expect(learned.first?.isLearned == false)
                #expect(learned.last?.isOverridden == false)
                #expect(probe.validCandidateValues(forReading: readings) == candidates)

                Preferences.personalLearningEnabled = false
                LanguageModelManager.syncPersonalLearningWithPreferences()
                #expect(typeAgain().last?.currentValue == "心")
                Preferences.personalLearningEnabled = true
                LanguageModelManager.syncPersonalLearningWithPreferences()
                #expect(typeAgain().last?.currentValue == "芯")

                #expect(LanguageModelManager.clearPersonalLearning())
                #expect(LanguageModelManager.learnedWordCount == 0)
                #expect(typeAgain().last?.currentValue == "心")
            }
        }
    }

    @Test("沒選過字、取消組字、內容不符或已關閉時不學習")
    @MainActor
    func testPersonalLearningSkipsUnconfirmedText() throws {
        try withPersonalLearning {
            let plain = KeyHandler()
            plain.inputMode = .bopomofo
            _ = typeKeys("vup 2k71031p3", into: plain)
            plain.clear()
            plain.learn(fromCommittedText: "新的版本")
            #expect(LanguageModelManager.learnedWordCount == 0)

            // 清空後沒有送出，之後送出別的文字。
            let cancelled = try chooseRareWord()
            cancelled.clear()
            cancelled.clear()
            cancelled.learn(fromCommittedText: "他的芯")
            #expect(LanguageModelManager.learnedWordCount == 0)

            let different = try chooseRareWord()
            different.clear()
            different.learn(fromCommittedText: "其他文字")
            different.learn(fromCommittedText: "他的芯")
            #expect(LanguageModelManager.learnedWordCount == 0)

            Preferences.personalLearningEnabled = false
            let disabled = try chooseRareWord()
            disabled.clear()
            disabled.learn(fromCommittedText: "他的芯")
            #expect(LanguageModelManager.learnedWordCount == 0)
        }
    }

    @Test("學習紀錄存檔後可重新載入，檔案只有本人可讀，清除時刪檔")
    @MainActor
    func testPersonalLearningFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = folder.appendingPathComponent("learned-words.txt").path
        defer {
            LanguageModelManager.stopPersonalLearningStorage()
            try? FileManager.default.removeItem(at: folder)
        }
        try withPersonalLearning {
            LanguageModelManager.startPersonalLearning(path: path)
            let handler = try chooseRareWord()
            handler.clear()
            handler.learn(fromCommittedText: "他的芯")
            LanguageModelManager.savePersonalLearning()
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let saved = try String(contentsOfFile: path, encoding: .utf8)
            #expect(!saved.contains("他的芯"))

            #expect(LanguageModelManager.clearPersonalLearning())
            #expect(!FileManager.default.fileExists(atPath: path))
            try saved.write(toFile: path, atomically: true, encoding: .utf8)
            LanguageModelManager.startPersonalLearning(path: path)
            #expect(typeAgain().last?.currentValue == "芯")
        }
    }

    @Test("檢視個人學習清單會帶出學到字詞的前後搭配")
    @MainActor
    func testLearnedWordEntriesIncludeContexts() throws {
        try withPersonalLearning {
            let handler = try chooseRareWord()
            handler.clear()
            handler.learn(fromCommittedText: "他的芯")
            let entry = try #require(
                LanguageModelManager.learnedWordEntries.first { $0.word == "芯" }
            )
            #expect(entry.contexts.contains { $0.before == "他的" && $0.after == "" })
        }
    }

    @Test("AI 自動套用的字不學，使用者按 Option 採納的才學")
    @MainActor
    func testPersonalLearningFromAI() throws {
        for accepted in [false, true] {
            try withPersonalLearning {
                let handler = KeyHandler()
                handler.inputMode = .bopomofo
                _ = typeKeys("ru,4g4w8 2k7vup ", into: handler)
                let word = try #require(handler.gridPositionSnapshots().last)
                #expect(word.currentValue == "心")
                let engine = KeyHandlerHomophoneEngine(keyHandler: handler)
                #expect(engine.applyAIReplacements([
                    HomophoneReplacement(
                        startIndex: word.gridIndex, originalReadings: [word.reading],
                        originalValues: [word.currentValue],
                        nodes: [.init(readings: [word.reading], value: "芯")])
                ], previewOnly: false))
                if accepted { engine.confirmAppliedReplacements() }
                let committed = handler.gridPositionSnapshots().map(\.currentValue).joined()
                #expect(committed.hasSuffix("芯"))
                handler.clear()
                handler.learn(fromCommittedText: committed)
                #expect((LanguageModelManager.learnedWordCount > 0) == accepted)
            }
        }
    }

    @Test("AI 想改使用者教過的字時只提出建議", arguments: [false, true])
    @MainActor
    func testLearnedWordsNeedConsent(isLearned: Bool) async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"], "ㄐㄧㄢˋ": ["見", "件"], "ㄗㄞˋ-ㄐㄧㄢˋ": ["再見"],
        ]
        var suggestion: String?
        let coordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { _ in "再見，" }, engine: engine, isEnabledProvider: { true })
        engine.append(reading: "ㄗㄞˋ", value: "在")
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")
        engine.snapshots[1].isLearned = isLearned
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        coordinator.handleCompositionUpdated(
            isInputtingState: true, onSuggestion: { suggestion = $0; return true }
        ) { _ in }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await waitUntil {
            (suggestion == (isLearned ? "再見，" : nil))
                && (engine.snapshots.map(\.currentValue).joined() == (isLearned ? "在件，" : "再見，"))
        }
        #expect(suggestion == (isLearned ? "再見，" : nil))
        #expect(engine.snapshots.map(\.currentValue).joined() == (isLearned ? "在件，" : "再見，"))
    }

    // MARK: - 候選句挑選測試

    /// 以真實引擎輸入按鍵並觸發標點校正，回傳自動套用與建議的文字。
    @MainActor
    private func runSelection(
        keys: String, punctuation: String = ">", model: MockSelectionModel
    ) async throws -> (composed: String, suggestion: String?, final: String) {
        let savedLayout = Preferences.keyboardLayout
        let savedAssociated = Preferences.associatedPhrasesEnabled
        let savedLetter = Preferences.letterBehavior
        defer {
            Preferences.keyboardLayout = savedLayout
            Preferences.associatedPhrasesEnabled = savedAssociated
            Preferences.letterBehavior = savedLetter
        }
        Preferences.keyboardLayout = .standard
        Preferences.associatedPhrasesEnabled = false
        Preferences.letterBehavior = 1
        LanguageModelManager.loadDataModels()
        let handler = KeyHandler()
        handler.inputMode = .bopomofo
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: KeyHandlerHomophoneEngine(keyHandler: handler),
            timeoutNanoseconds: 5_000_000_000, isEnabledProvider: { true },
            protectedTermsProvider: { [] })
        func text() -> String { handler.gridPositionSnapshots().map(\.currentValue).joined() }
        var state = typeKeys(keys, into: handler)
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        state = typeKeys(punctuation, into: handler, initialState: state)
        let composed = text()
        var suggestion: String?
        coordinator.handleCompositionUpdated(
            isInputtingState: state is InputState.Inputting,
            onSuggestion: { suggestion = $0; return true }
        ) { _ in }
        try await Task.sleep(for: .milliseconds(150))
        return (composed, suggestion, text())
    }

    @Test("按錯一個音使整個詞走樣時，仍能列出並改回原意")
    @MainActor
    func testSelectionRecoversWordFromMistypedReading() async throws {
        let target = "這杯咖啡實在太苦了。"
        let model = MockSelectionModel(choices: [target, target])
        let result = try await runSelection(keys: "5k41o d9 zo g6y94w94dj3xk7", model: model)
        #expect(result.composed != target)
        #expect(result.suggestion == target || result.final == target)
        #expect(model.recordedLists.count == 2)
        #expect(model.recordedLists.first?.contains(result.composed) == true)
        #expect(model.recordedLists.last == model.recordedLists.first.map { $0.reversed() })
        #expect(model.rewrittenTexts.isEmpty)
    }

    @Test("兩次選出不同句子時再挑一次，結果只作為建議")
    @MainActor
    func testSelectionRunoffOnlySuggests() async throws {
        let keys = "5k41o d9 zo g6y94w94dj3xk7"
        let probe = MockSelectionModel(choices: [])
        let original = try await runSelection(keys: keys, model: probe).composed
        let list = try #require(probe.recordedLists.first)
        // 取排名第一以外的兩句，讓兩次挑選無法直接決定。
        let choices = list.dropFirst().filter { $0 != original }
        try #require(choices.count >= 2)
        let (target, other) = (choices[0], choices[1])

        let model = MockSelectionModel(choices: [target, other, target])
        let result = try await runSelection(keys: keys, model: model)
        #expect(model.recordedLists.count == 3)
        #expect(model.recordedLists.last == [target, original, other])
        #expect(result.suggestion == target)
        #expect(result.final == original)
    }

    @Test("模型兩次都選原句或無法作答時保留原文，改由改寫處理")
    @MainActor
    func testSelectionKeepsOriginalAndFallsBackToRewrite() async throws {
        let original = try await runSelection(
            keys: "5k41o d9 zo g6y94w94dj3xk7", model: MockSelectionModel(choices: [])
        ).composed
        for choices in [[original, original], [nil, nil]] as [[String?]] {
            let model = MockSelectionModel(choices: choices)
            let result = try await runSelection(keys: "5k41o d9 zo g6y94w94dj3xk7", model: model)
            #expect(result.suggestion == nil)
            #expect(result.final == original)
            #expect(model.rewrittenTexts == [original])
        }
    }

    @Test("候選句投票至少兩票相同才改動")
    func testSelectionVoting() {
        let sentences = ["甲", "乙", "丙"]
        func decide(_ first: String?, _ second: String?) -> HomophoneCandidateSelection.Decision {
            HomophoneCandidateSelection.decide(
                original: "丙", sentences: sentences, first: first, second: second)
        }
        #expect(decide("乙", "乙") == .init(text: "乙", isConfident: true))
        #expect(decide("甲", "乙") == .init(text: "甲", isConfident: true))
        #expect(decide("乙", "甲") == .init(text: "甲", isConfident: true))
        #expect(decide("甲", "丙") == .init(text: "甲", isConfident: false))
        #expect(decide("丙", "甲") == .init(text: "甲", isConfident: false))
        #expect(decide("乙", "丙").text == "丙")
        #expect(decide("乙", nil).text == "丙")

        func runoff(_ original: String, _ first: String?, _ second: String?) -> [String] {
            HomophoneCandidateSelection.runoff(
                original: original,
                decision: HomophoneCandidateSelection.decide(
                    original: original, sentences: ["丙", "甲", "乙"], first: first, second: second),
                first: first, second: second)
        }
        #expect(runoff("丙", "甲", "乙") == ["甲", "丙", "乙"])
        #expect(runoff("丙", "甲", "甲").isEmpty)
        #expect(runoff("丙", "甲", "丙").isEmpty)
        #expect(runoff("丙", "甲", nil).isEmpty)
        #expect(runoff("乙", "甲", "丙").isEmpty)
    }

    @Test("落單的字能合成同音詞時列出，原本就成詞或讀音不同時不列")
    func testWordFormingSentences() {
        var positions = makePositions([("ㄕㄡˇ", "手", false), ("ㄕˋ", "是", false), ("ㄧˋ", "意", false)])
        let dictionary: [String: Set<String>] = ["ㄕˋ-ㄧˋ": ["示意", "適意", "釋義"], "ㄕㄡˇ-ㄕˋ": ["手勢"]]
        func sentences(_ ranked: [String], words: [String: Set<String>]? = nil) -> [String] {
            HomophoneCandidateSelection.wordFormingSentences(
                segment: HomophoneSegment(positions: positions), ranked: ranked,
                candidateValues: { (words ?? dictionary)[$0] ?? [] }, isApplicable: { _ in true })
        }
        for index in positions.indices { positions[index].nodeRange = index..<(index + 1) }
        #expect(sentences(["手是意", "手市意", "手事業", "守示意", "手示意"]) == ["手示意"])
        #expect(sentences(["手示意", "手適意", "手釋義"]) == ["手示意", "手適意"])
        #expect(sentences(["手勢意"]) == ["手勢意"])
        // 原本的兩字也是詞，代表不是選字拆錯。
        #expect(sentences(["手示意"], words: ["ㄕˋ-ㄧˋ": ["示意", "是意"]]).isEmpty)
        // 兩字都屬於較長的詞時不拆開。
        for index in positions.indices { positions[index].nodeRange = 0..<3 }
        #expect(sentences(["手示意"]).isEmpty)
    }

    @Test("挑選沒有結論時逐一與原句比較，兩種順序都勝出才建議")
    @MainActor
    func testWordFormingSentenceOnlySuggestsAfterTwoWins() async throws {
        // 這條路晚上很按
        let keys = "5k4wul6xj4j03g;4cp304"
        let probe = MockSelectionModel(choices: [])
        let original = try await runSelection(keys: keys, model: probe).composed
        try #require(probe.recordedLists.count > 2)
        #expect(probe.recordedLists[2].first == original && probe.recordedLists[2].count == 2)
        let target = try #require(probe.recordedLists[2].last)

        let wins = MockSelectionModel(choices: [original, original, target, target])
        let accepted = try await runSelection(keys: keys, model: wins)
        #expect(accepted.suggestion == target && accepted.final == original)
        #expect(wins.recordedLists[3] == [target, original])
        #expect(wins.rewrittenTexts.isEmpty)

        let split = MockSelectionModel(choices: [original, original, target, original, original])
        let kept = try await runSelection(keys: keys, model: split)
        #expect(kept.suggestion == nil && kept.final == original)
        #expect(split.rewrittenTexts == [original])
    }

    @Test("通用寫法沿用原字，且原句一定在選項內")
    func testSelectionRestoresInterchangeableForms() {
        func sentences(_ original: String, _ ranked: [String]) -> [String] {
            HomophoneCandidateSelection.sentences(original: original, ranked: ranked) { _ in true }
        }
        #expect(sentences("他的計畫", ["她的計劃", "他的計畫"]).isEmpty)
        #expect(sentences("他的記畫", ["她的計劃", "他的計畫"]) == ["他的計畫", "他的記畫"])
        #expect(sentences("洲額度", ["週額度", "周額度", "洲額度"]) == ["週額度", "洲額度"])
        let many = (0..<20).map { "字\($0 % 10)\($0 / 10)" }
        let limited = sentences("原句子", many)
        #expect(limited.count == HomophoneCandidateSelection.maximumSentences)
        #expect(limited.last == "原句子")
        #expect(
            HomophoneCandidateSelection.restoringOriginalForms(in: "到櫃檯報到", original: "到櫃台報道")
                == "到櫃台報到")
        // 「重做」「重作」並存，不把「做」改成「作」；反向的更正仍然有效。
        #expect(sentences("重做報表", ["重作報表", "重做報表"]).isEmpty)
        #expect(sentences("在作一次", ["再做一次", "在作一次"]) == ["再做一次", "在作一次"])
        // 不改成簡體用字；反向的更正仍然有效。
        #expect(sentences("等在家裡", ["等在家里", "等在家裡"]).isEmpty)
        #expect(sentences("稍後採用介面", ["稍后採用介面", "稍後采用介面", "稍後採用界面"]).isEmpty)
        #expect(sentences("等在家里", ["等在家裡", "等在家里"]) == ["等在家裡", "等在家里"])
    }

    @Test("詞庫沒有簡體字，AI 改成簡體字的結果不會套用")
    @MainActor
    func testLexiconHasNoSimplifiedForms() {
        LanguageModelManager.loadDataModels()
        for mode in [InputMode.bopomofo, .plainBopomofo] {
            let handler = KeyHandler()
            handler.inputMode = mode
            for character in "这个画们说体离听机着万" {
                #expect(handler.aiCandidateReadings(forValue: String(character), originalReadings: []).isEmpty)
            }
            for character in "這個畫們說體離聽機著萬" {
                #expect(!handler.aiCandidateReadings(forValue: String(character), originalReadings: []).isEmpty)
            }
        }
    }

    @Test("助詞、改動過多與沒有把握時須先確認")
    func testSelectionNeedsConsent() {
        func needs(_ original: String, _ text: String, confident: Bool = true) -> Bool {
            HomophoneCandidateSelection.needsConsent(
                original: original, decision: .init(text: text, isConfident: confident))
        }
        #expect(!needs("在做一次", "再做一次"))
        #expect(needs("在做一次", "再做一次", confident: false))
        #expect(needs("晚點再說", "晚點在說"))
        #expect(needs("寫的很好", "寫得很好"))
        #expect(needs("甲乙丙丁", "子丑寅卯"))
        #expect(HomophoneCorrectionValidator.changesMeaning(from: "部會", to: "不會"))
        #expect(!HomophoneCorrectionValidator.changesMeaning(from: "不在", to: "不再"))
    }

    @Test("挑選中文後只採用改寫結果的英文詞")
    func testSelectionMergesEnglishOnly() {
        let merge = HomophoneCandidateSelection.replacingEnglishWords
        #expect(merge("請再檢查shfit鍵", "請在檢視Shift鍵") == "請再檢查Shift鍵")
        #expect(merge("請再檢查shfit鍵", "請再檢查鍵盤") == "請再檢查shfit鍵")
    }

    @Test("相近讀音涵蓋聲調、相鄰鍵與多漏一個符號")
    func testSimilarReadings() {
        let keys = ["ㄎㄞ": "d9", "ㄎㄚ": "d8"]
        let similar = HomophoneCandidateSelection.similarReadings(to: "ㄎㄞ", standardKeys: { keys[$0] })
        #expect(similar.contains("ㄎㄚ"))
        #expect(similar.contains("ㄎㄞˇ"))
        #expect(similar.contains("ㄞ"))
        #expect(!similar.contains("ㄎㄞ"))
        #expect(!similar.contains("ㄇㄢˊ"))
        #expect(HomophoneCandidateSelection.similarReadings(to: "_letter_A", standardKeys: { _ in nil }).isEmpty)
    }

    @Test("模型回覆的編號超出範圍或不是數字時視為無法判斷")
    func testParseSelection() {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                let parse = AppleFoundationHomophoneModel.parseSelection
                #expect(parse("2", 3) == 1)
                #expect(parse(" 3. 句子", 3) == 2)
                #expect(parse("0", 3) == nil)
                #expect(parse("4", 3) == nil)
                #expect(parse("第二句", 3) == nil)
            }
        #endif
    }

    @Test("句號、頓號與引號不會讓整句中文失去校正")
    @MainActor
    func testSharedCJKPunctuationDoesNotBlockHanCorrection() {
        let dictionary: [String: Set<String>] = ["ㄅㄟ": ["杯"], "ㄓㄜˋ-ㄅㄟ": ["這杯"]]
        for mark in ["。", "，", "？", "！"] {
            let input = makePositions([
                ("ㄓㄜˋ", "這", false), ("ㄅㄟ", "悲", false), ("_punctuation_Standard", mark, false),
            ])
            #expect(makePlan(input, corrected: "這杯" + mark, dictionary: dictionary)?.correctedText == "這杯" + mark)
        }
        for mark in ["、", "「", "」", "《", "》"] {
            let input = makePositions([
                ("ㄓㄜˋ", "這", false), ("ㄅㄟ", "悲", false), ("_punctuation_list", mark, false),
                ("ㄔㄚˊ", "茶", false),
            ])
            #expect(
                makePlan(input, corrected: "這杯\(mark)茶", dictionary: dictionary)?.correctedText
                    == "這杯\(mark)茶")
        }
    }

    @Test("模型把逗號與句號互換時沿用使用者的標點")
    @MainActor
    func testCommaAndPeriodAreNotSwapped() {
        for (mark, swapped) in [("，", "。"), ("。", "，")] {
            let input = makePositions([
                ("ㄓㄜˋ", "這", false), ("ㄅㄟ", "悲", false), ("_punctuation_Standard", mark, false),
            ])
            let dictionary: [String: Set<String>] = [
                "ㄅㄟ": ["杯"], "ㄓㄜˋ-ㄅㄟ": ["這杯"], "_punctuation_Standard": [mark, swapped],
            ]
            #expect(makePlan(input, corrected: "這悲" + swapped, dictionary: dictionary) == nil)
            #expect(makePlan(input, corrected: "這杯" + swapped, dictionary: dictionary)?.correctedText == "這杯" + mark)
        }
    }

    @Test("模型指示不含可被照抄的範例")
    func testSystemInstructionsContainNoExamples() {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                let instructions = AppleFoundationHomophoneModel.systemInstructions
                    + AppleFoundationHomophoneModel.selectionInstructions
                for marker in ["→", "->", "例如", "範例", "比如", "「"] {
                    #expect(!instructions.contains(marker))
                }
            }
        #endif
    }

    @Test("中英混打請求附上英文拼寫提示，不附注音")
    func testBuildPromptIncludesEnglishHintsWithoutBopomofo() {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                let request = HomophoneCorrectionRequest(
                    text: "檢查Shfit鍵",
                    readings: ["ㄐㄧㄢˇ", "ㄔㄚˊ", "_letter_S", "_letter_H", "_letter_F", "_letter_I", "_letter_T", "ㄐㄧㄢˋ"],
                    editableEnglishWords: ["Shfit"])
                let prompt = AppleFoundationHomophoneModel.buildPrompt(
                    for: request, spellingHints: ["Shfit → Shift"])
                #expect(!prompt.contains("注音"))
                #expect(!prompt.contains("ㄐㄧㄢˇ"))
                #expect(prompt.contains("英文拼寫提示：Shfit → Shift"))
            }
        #endif
    }

    @Test("依句段字數動態放寬推論逾時")
    func testDynamicTimeoutBySegmentLength() {
        #expect(HomophoneCorrectionCoordinator.timeoutNanoseconds(forCharacterCount: 4) == 1_800_000_000)
        #expect(HomophoneCorrectionCoordinator.timeoutNanoseconds(forCharacterCount: 16) == 1_800_000_000)
        #expect(HomophoneCorrectionCoordinator.timeoutNanoseconds(forCharacterCount: 17) == 2_500_000_000)
        #expect(HomophoneCorrectionCoordinator.timeoutNanoseconds(forCharacterCount: 40) == 2_500_000_000)
    }

    @Test("繼續打字時建議與標示保留且仍可套用，原文改動才關閉")
    @MainActor
    func testSuggestionSurvivesTrailingTypingAndStillApplies() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
        let model = MockHomophoneModel { _ in "開書，" }
        var dismissals = 0
        var suggestionEvents: [String] = []
        var applied: String?
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: engine, isEnabledProvider: { true },
            onSuggestionDismissed: { dismissals += 1 })

        engine.append(reading: "ㄎㄞ", value: "開")
        engine.append(reading: "ㄇㄣˊ", value: "門")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation", value: "，")
        coordinator.handleCompositionUpdated(
            isInputtingState: true,
            onSuggestion: { suggestionEvents.append($0); return true }
        ) { applied = $0.composingBuffer }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { suggestionEvents == ["開書，"] }
        #expect(suggestionEvents == ["開書，"])
        #expect(dismissals == 0)

        // 開始拼下一個字但尚未上字：建議條保留
        engine.isReadingBufferEmpty = false
        coordinator.handleCompositionUpdated(
            isInputtingState: true,
            onSuggestion: { suggestionEvents.append($0); return true }
        ) { applied = $0.composingBuffer }
        #expect(dismissals == 0)

        // 後方新增 2 字：建議條保留並刷新位置，仍可成功採納並保留後方文字
        engine.isReadingBufferEmpty = true
        engine.append(reading: "ㄚ", value: "阿")
        coordinator.handleCompositionUpdated(
            isInputtingState: true,
            onSuggestion: { suggestionEvents.append($0); return true }
        ) { applied = $0.composingBuffer }
        engine.append(reading: "ㄅㄚ", value: "吧")
        coordinator.handleCompositionUpdated(
            isInputtingState: true,
            onSuggestion: { suggestionEvents.append($0); return true }
        ) { applied = $0.composingBuffer }
        #expect(dismissals == 0)
        #expect(suggestionEvents.count == 3)
        #expect(coordinator.handleSuggestionKey(.accept))
        #expect(applied == "開書，阿吧")
        #expect(engine.snapshots.map(\.currentValue).joined() == "開書，阿吧")

        // 第二輪：後方續打很多字仍保留，退格到原文才關閉
        let engine2 = MockHomophoneEngine()
        engine2.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
        var dismissals2 = 0
        var displayed2 = false
        var marks2: [[NSRange]] = []
        let coordinator2 = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { _ in "開書，" }, engine: engine2, isEnabledProvider: { true },
            onSuggestionDismissed: { dismissals2 += 1 },
            onSuggestionMarksChanged: { marks2.append($0) })
        engine2.append(reading: "ㄎㄞ", value: "開")
        engine2.append(reading: "ㄇㄣˊ", value: "門")
        coordinator2.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine2.append(reading: "_punctuation", value: "，")
        coordinator2.handleCompositionUpdated(
            isInputtingState: true, onSuggestion: { _ in displayed2 = true; return true }
        ) { _ in }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { displayed2 }
        #expect(displayed2)
        for _ in 0..<20 {
            engine2.append(reading: "ㄚ", value: "阿")
            coordinator2.beginInput()
            coordinator2.handleCompositionUpdated(isInputtingState: true) { _ in }
        }
        engine2.snapshots.removeLast(20)
        coordinator2.handleCompositionUpdated(isInputtingState: true) { _ in }
        #expect(dismissals2 == 0)
        #expect(marks2 == [[NSRange(location: 1, length: 1)]])
        engine2.snapshots.removeLast()
        coordinator2.handleCompositionUpdated(isInputtingState: true) { _ in }
        #expect(dismissals2 == 1)
        #expect(marks2.last == [])
        #expect(!coordinator2.handleSuggestionKey(.accept))
    }

    @Test("建議過了時限就換下一個或收起，文字維持原樣")
    @MainActor
    func testSuggestionsExpire() async {
        #expect(HomophoneCorrectionCoordinator.defaultSuggestionLifetimeNanoseconds == 10_000_000_000)
        let engine = MockHomophoneEngine()
        engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"], "ㄍㄨㄢ-ㄕㄨ": ["關書"]]
        var displayed: [String?] = []
        var marks: [NSRange] = []
        let coordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { $0.text.replacingOccurrences(of: "門", with: "書") },
            engine: engine, suggestionLifetimeNanoseconds: 200_000_000,
            isEnabledProvider: { true },
            onSuggestionDismissed: { displayed.append(nil) },
            onSuggestionMarksChanged: { marks = $0 })
        for (reading, value) in [
            ("ㄎㄞ", "開"), ("ㄇㄣˊ", "門"), ("_punctuation", "，"),
            ("ㄍㄨㄢ", "關"), ("ㄇㄣˊ", "門"), ("_punctuation", "，"),
        ] {
            coordinator.beginInput()
            engine.append(reading: reading, value: value)
            coordinator.handleCompositionUpdated(
                isInputtingState: true,
                onSuggestion: {
                    if displayed.last != $0 { displayed.append($0) }
                    return true
                }) { _ in }
        }
        await waitUntil { displayed.last == .some(nil) }
        #expect(displayed == ["開書，", "關書，", nil])
        #expect(marks.isEmpty)
        #expect(!coordinator.handleSuggestionKey(.accept))
        #expect(engine.snapshots.map(\.currentValue).joined() == "開門，關門，")
    }

    @Test("前一段還在檢查時後一段排隊，兩段的建議依序採納")
    @MainActor
    func testRequestsQueueAndSuggestionsTakeTurns() async {
        for ignoresFirst in [false, true] {
            let engine = MockHomophoneEngine()
            engine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"], "ㄍㄨㄢ-ㄕㄨ": ["關書"]]
            var requests: [String] = []
            let model = MockHomophoneModel { request in
                await MainActor.run { requests.append(request.text) }
                try? await Task.sleep(nanoseconds: 60_000_000)
                return request.text.replacingOccurrences(of: "門", with: "書")
            }
            var displayed: String?
            var marks: [NSRange] = []
            var scopes: [AICorrectionAnalysisScope?] = []
            let coordinator = HomophoneCorrectionCoordinator(
                model: model, engine: engine, isEnabledProvider: { true },
                onSuggestionDismissed: { displayed = nil },
                onAnalysisStateChanged: { scopes.append($0) },
                onSuggestionMarksChanged: { marks = $0 })
            for (reading, value) in [
                ("ㄎㄞ", "開"), ("ㄇㄣˊ", "門"), ("_punctuation", "，"),
                ("ㄍㄨㄢ", "關"), ("ㄇㄣˊ", "門"), ("_punctuation", "，"),
            ] {
                coordinator.beginInput()
                engine.append(reading: reading, value: value)
                coordinator.handleCompositionUpdated(
                    isInputtingState: true, onSuggestion: { displayed = $0; return true }) { _ in }
            }
            await waitUntil { marks.count == 2 }
            #expect(requests == ["開門，", "關門，"])
            #expect(scopes == [
                AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 3), isManual: false),
                AICorrectionAnalysisScope(utf16Range: NSRange(location: 3, length: 3), isManual: false),
                nil,
            ])
            #expect(displayed == "開書，")
            #expect(marks == [NSRange(location: 1, length: 1), NSRange(location: 4, length: 1)])

            #expect(coordinator.handleSuggestionKey(ignoresFirst ? .ignore : .accept))
            #expect(displayed == "關書，")
            #expect(marks == [NSRange(location: 4, length: 1)])
            #expect(coordinator.handleSuggestionKey(.accept))
            #expect(displayed == nil)
            #expect(marks.isEmpty)
            #expect(engine.snapshots.map(\.currentValue).joined()
                == (ignoresFirst ? "開門，關書，" : "開書，關書，"))
        }
    }

    @Test("建議標示畫在要改的字下方，直排畫在側邊")
    func testSuggestionMarkPlacement() {
        let rect = NSRect(x: 100, y: 200, width: 18, height: 22)
        let horizontal = AICorrectionWaveLayout.markPlacement(textRect: rect, usesVerticalText: false)
        #expect(horizontal.frame.minX == 100 && horizontal.frame.width == 18)
        #expect(horizontal.frame.minY < 200 && horizontal.frame.maxY < rect.midY)
        let vertical = AICorrectionWaveLayout.markPlacement(textRect: rect, usesVerticalText: true)
        #expect(vertical.frame.minY == 200 && vertical.frame.height == 22)
        #expect(vertical.frame.maxX > rect.maxX && vertical.frame.minX > rect.midX)
    }

    // MARK: - 台灣近音補強、AI 專名白名單、前文語境與模式 C 手動校對測試

    @Test("台灣常見近音規則涵蓋 ㄛㄡ、ㄝㄟ 與 ㄧㄩ")
    func testExpandedTaiwanFuzzyPairsAreNearReadings() {
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄇㄛˋ", "ㄇㄡˋ", standardKeys: { _ in nil }))
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄌㄧㄝˋ", "ㄌㄧㄟˋ", standardKeys: { _ in nil }))
        #expect(HomophoneCorrectionValidator.areNearReadings("ㄐㄧˋ", "ㄐㄩˋ", standardKeys: { _ in nil }))
    }

    @Test("AI 專名白名單可硬性禁止替換與詞內插字，同時保留同句其他修正")
    @MainActor
    func testProtectedTermsPreventReplacementAndInsertion() {
        let positions = makePositions([
            ("ㄐㄧㄢˋ", "健", false), ("ㄩˇ", "宇", false),
            ("ㄨㄣˊ", "文", false), ("ㄐㄧㄢˋ", "見", false),
        ])
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄐㄧㄢˋ": ["健", "建", "件", "見"],
            "ㄩˇ": ["宇"],
            "ㄐㄧㄢˋ-ㄩˇ": ["健宇", "建宇"],
            "ㄨㄣˊ": ["文"],
            "ㄨㄣˊ-ㄐㄧㄢˋ": ["文件"],
        ]
        let plan = HomophoneCorrectionValidator.plan(
            segment: HomophoneSegment(positions: positions),
            correctedText: "建宇文件",
            protectedTerms: ["健宇"],
            candidateReadings: engine.candidateReadings,
            candidateValues: engine.validCandidateValues,
            standardKeys: { _ in nil })
        #expect(plan?.tier == .automatic)
        #expect(plan?.correctedText == "健宇文件")

        let gapPositions = makePositions([("ㄓ", "知", false), ("ㄧㄣ", "音", false)])
        let gapEngine = MockHomophoneEngine()
        gapEngine.dictionary = ["ㄇㄧㄥˊ": ["名"], "ㄓ-ㄇㄧㄥˊ": ["知名"], "ㄇㄧㄥˊ-ㄧㄣ": ["名音"]]
        let blockedGap = HomophoneCorrectionValidator.plan(
            segment: HomophoneSegment(positions: gapPositions),
            correctedText: "知名音",
            protectedTerms: ["知音"],
            candidateReadings: gapEngine.candidateReadings,
            candidateValues: gapEngine.validCandidateValues,
            standardKeys: { _ in nil })
        #expect(blockedGap == nil)
    }

    @Test("Prompt 會帶入前文參考與僅命中的白名詞，且能剝除模型重複的前文")
    func testBuildPromptIncludesPrecedingContextAndMatchedProtectedTerms() {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                let request = HomophoneCorrectionRequest(
                    text: "知音很聰明",
                    readings: ["ㄓ", "ㄧㄣ", "ㄏㄣˇ", "ㄘㄨㄥ", "ㄇㄧㄥˊ"],
                    precedingContext: "昨天開會討論，",
                    protectedTerms: ["知音", "王小明"])
                let prompt = AppleFoundationHomophoneModel.buildPrompt(
                    for: request, spellingHints: [])
                #expect(prompt.contains("前文參考（僅供語意理解，勿重複輸出）：昨天開會討論，"))
                #expect(prompt.contains("保留專名（不得改寫）：知音"))
                #expect(!prompt.contains("王小明"))
                #expect(
                    AppleFoundationHomophoneModel.normalizeResponse(
                        "昨天開會討論，知音很聰明", precedingContext: "昨天開會討論，")
                        == "知音很聰明")
                #expect(
                    AppleFoundationHomophoneModel.normalizeResponse(
                        "昨天開會討論，", precedingContext: "昨天開會討論，")
                        == "昨天開會討論，")
                #expect(
                    AppleFoundationHomophoneModel.normalizeResponse(
                        "知音很聰明。\n前文參考：昨天開會討論，", precedingContext: "昨天開會討論，")
                        == "知音很聰明。")
            }
        #endif
    }

    @Test("模式 C 可跨標點擷取完整組字區，且能擷取有限長度的前文脈絡")
    func testExtractManualSegmentCrossesPunctuationAndExtractsPrecedingContext() throws {
        let positions = makePositions([
            ("ㄐㄧㄣ", "今", false), ("ㄊㄧㄢ", "天", false),
            ("_punctuation", "，", false),
            ("ㄇㄧㄥˊ", "明", false), ("ㄊㄧㄢ", "天", false),
        ])
        let trailing = try #require(
            HomophoneCorrectionValidator.extractTrailingSegment(
                positions: positions, alreadyCorrectedUpTo: 3, minimumLength: 2))
        #expect(trailing.text == "明天")

        let manual = try #require(
            HomophoneCorrectionValidator.extractManualSegment(positions: positions))
        #expect(manual.text == "今天，明天")

        #expect(
            HomophoneCorrectionValidator.extractPrecedingContext(
                positions: positions, before: 3, maxLength: 2) == "天，")
        #expect(
            HomophoneCorrectionValidator.extractPrecedingContext(
                positions: positions, before: 0, maxLength: 24) == "")
    }

    @Test("模式 C 手動觸發可跨標點校對整段組字區並精確回報結果狀態")
    @MainActor
    func testManualCorrectionTriggersFullBufferAndReportsOutcomes() async {
        // 1. 跨標點自動修正前後兩段，同時驗證自動模式仍會帶入前文參考
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄨㄣˊ": ["文"], "ㄐㄧㄢˋ": ["見", "件"], "ㄨㄣˊ-ㄐㄧㄢˋ": ["文件"],
            "ㄐㄧㄣ": ["今"], "ㄊㄧㄢ": ["天"],
        ]
        var capturedRequests: [HomophoneCorrectionRequest] = []
        let model = MockHomophoneModel { request in
            capturedRequests.append(request)
            return request.text.replacingOccurrences(of: "文見", with: "文件")
        }
        var outcomes: [HomophoneCorrectionCoordinator.ManualCorrectionOutcome] = []
        var applied: String?
        let coordinator = HomophoneCorrectionCoordinator(
            model: model, engine: engine,
            isEnabledProvider: { true },
            protectedTermsProvider: { ["知音"] })

        engine.append(reading: "ㄨㄣˊ", value: "文")
        engine.append(reading: "ㄐㄧㄢˋ", value: "見")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation", value: "，")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { engine.snapshots.map(\.currentValue).joined() == "文件，" }
        // 第一段修正為「文件，」並把 correctedUpToIndex 推進到標點後
        #expect(engine.snapshots.map(\.currentValue).joined() == "文件，")

        // 後續在標點後輸入「今天」，並把前面故意放一個未修到的錯字情境透過第二組引擎測模式 C 跨標點
        engine.append(reading: "ㄐㄧㄣ", value: "今")
        engine.append(reading: "ㄊㄧㄢ", value: "天")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        engine.append(reading: "_punctuation", value: "，")
        coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { capturedRequests.last?.precedingContext == "文件，" }
        #expect(capturedRequests.last?.precedingContext == "文件，")

        let manualEngine = MockHomophoneEngine()
        manualEngine.dictionary = engine.dictionary
        manualEngine.append(reading: "ㄨㄣˊ", value: "文")
        manualEngine.append(reading: "ㄐㄧㄢˋ", value: "見")
        manualEngine.append(reading: "_punctuation", value: "，")
        manualEngine.append(reading: "ㄨㄣˊ", value: "文")
        manualEngine.append(reading: "ㄐㄧㄢˋ", value: "見")
        let manualCoordinator = HomophoneCorrectionCoordinator(
            model: model, engine: manualEngine, isEnabledProvider: { true })
        #expect(
            manualCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { applied = $0.composingBuffer },
                onOutcome: { outcomes.append($0) }))
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil {
            (applied == "文件，文件")
                && (outcomes == [.applied])
        }
        #expect(applied == "文件，文件")
        #expect(outcomes == [.applied])

        // 2. 無須修改時回報 .noChange
        outcomes.removeAll()
        #expect(
            manualCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in },
                onOutcome: { outcomes.append($0) }))
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { outcomes == [.noChange] }
        #expect(outcomes == [.noChange])

        // 3. 建議模式回報 .suggestionShown
        let suggestEngine = MockHomophoneEngine()
        suggestEngine.dictionary = ["ㄕㄨ": ["書"], "ㄎㄞ-ㄕㄨ": ["開書"]]
        suggestEngine.append(reading: "ㄎㄞ", value: "開")
        suggestEngine.append(reading: "ㄇㄣˊ", value: "門")
        var suggestOutcomes: [HomophoneCorrectionCoordinator.ManualCorrectionOutcome] = []
        let suggestCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { _ in "開書" }, engine: suggestEngine,
            isEnabledProvider: { true })
        #expect(
            suggestCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onSuggestion: { _ in true },
                onApply: { _ in },
                onOutcome: { suggestOutcomes.append($0) }))
        try? await Task.sleep(nanoseconds: 40_000_000)
        await waitUntil { suggestOutcomes == [.suggestionShown] }
        #expect(suggestOutcomes == [.suggestionShown])

        // 4. 逾時回報 .timedOut
        var timeoutOutcomes: [HomophoneCorrectionCoordinator.ManualCorrectionOutcome] = []
        let slowCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return req.text
            },
            engine: suggestEngine,
            timeoutNanoseconds: 15_000_000,
            isEnabledProvider: { true })
        #expect(
            slowCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in },
                onOutcome: { timeoutOutcomes.append($0) }))
        try? await Task.sleep(nanoseconds: 110_000_000)
        await waitUntil { timeoutOutcomes == [.timedOut] }
        #expect(timeoutOutcomes == [.timedOut])
    }

    @Test("analysisUTF16Range 能正確換算中英混打、Emoji 與中後段區段的 UTF-16 範圍")
    func testAnalysisUTF16RangeComputesOffsetsWithEmojiAndASCII() throws {
        // 前段「😀，」（UTF-16 長度 = 2 + 1 = 3）+ 後段「ab中」（UTF-16 長度 = 1 + 1 + 1 = 3）
        let positions = makePositions([
            ("_symbol", "😀", false),
            ("_punctuation", "，", false),
            ("_ascii_a", "a", false),
            ("_ascii_b", "b", false),
            ("ㄓㄨㄥ", "中", false),
        ])
        let fullSegment = HomophoneSegment(positions: positions)
        #expect(
            HomophoneCorrectionCoordinator.analysisUTF16Range(for: fullSegment, in: positions)
                == NSRange(location: 0, length: 6))

        let trailingSegment = HomophoneSegment(positions: Array(positions[2..<5]))
        #expect(
            HomophoneCorrectionCoordinator.analysisUTF16Range(for: trailingSegment, in: positions)
                == NSRange(location: 3, length: 3))
    }

    @Test("AICorrectionWaveLayout 覆蓋單行、跨行折行、終端機降級、直排與螢幕夾取情境")
    func testWaveLayoutResolvesPlacementsAndFallbacks() throws {
        // 1. 單行橫排完整覆蓋
        let singleLine = try #require(
            AICorrectionWaveLayout.resolvePlacement(
                utf16Range: NSRange(location: 0, length: 4),
                bufferUTF16Length: 4,
                usesVerticalText: false,
                screenVisibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
            ) { index in
                NSRect(x: 100 + CGFloat(index) * 18, y: 200, width: 18, height: 20)
            })
        #expect(singleLine.isFallbackIndicator == false)
        #expect(singleLine.usesVerticalText == false)
        #expect(singleLine.frame.minX == 100)
        #expect(singleLine.frame.width == 72)
        #expect(singleLine.frame.minY == 200 - AICorrectionWaveLayout.horizontalBottomOffset)

        // 2. 跨行折行：索引 0~1 在前一行 (y = 200)，索引 2~4 在第二行 (y = 176)，只覆蓋最後一行
        let wrapped = try #require(
            AICorrectionWaveLayout.resolvePlacement(
                utf16Range: NSRange(location: 0, length: 5),
                bufferUTF16Length: 5,
                usesVerticalText: false,
                screenVisibleFrame: nil
            ) { index in
                if index < 2 {
                    return NSRect(x: 500 + CGFloat(index) * 20, y: 200, width: 20, height: 20)
                }
                return NSRect(x: 120 + CGFloat(index - 2) * 20, y: 176, width: 20, height: 20)
            })
        #expect(wrapped.isFallbackIndicator == false)
        #expect(wrapped.frame.minX == 120)
        #expect(wrapped.frame.width == 60)
        #expect(wrapped.frame.minY == 176 - AICorrectionWaveLayout.horizontalBottomOffset)

        // 3. 終端機零寬度游標回報時降級為 36pt 短波浪
        let terminalFallback = try #require(
            AICorrectionWaveLayout.resolvePlacement(
                utf16Range: NSRange(location: 0, length: 4),
                bufferUTF16Length: 4,
                usesVerticalText: false,
                screenVisibleFrame: nil
            ) { _ in
                NSRect(x: 320, y: 240, width: 0, height: 18)
            })
        #expect(terminalFallback.isFallbackIndicator == true)
        #expect(terminalFallback.frame.width == AICorrectionWaveLayout.fallbackLength)
        #expect(terminalFallback.frame.height == AICorrectionWaveLayout.bandThickness)

        // 4. 直排文字定位於字元右側
        let vertical = try #require(
            AICorrectionWaveLayout.resolvePlacement(
                utf16Range: NSRange(location: 0, length: 3),
                bufferUTF16Length: 3,
                usesVerticalText: true,
                screenVisibleFrame: nil
            ) { index in
                NSRect(x: 600, y: 400 - CGFloat(index) * 20, width: 22, height: 20)
            })
        #expect(vertical.isFallbackIndicator == false)
        #expect(vertical.usesVerticalText == true)
        #expect(vertical.frame.minX == 622 - AICorrectionWaveLayout.verticalLeadingOffset)
        #expect(vertical.frame.height == 60)

        // 5. 超出螢幕邊界時夾進 visibleFrame
        let clamped = try #require(
            AICorrectionWaveLayout.resolvePlacement(
                utf16Range: NSRange(location: 0, length: 2),
                bufferUTF16Length: 2,
                usesVerticalText: false,
                screenVisibleFrame: NSRect(x: 0, y: 0, width: 500, height: 400)
            ) { index in
                NSRect(x: 480 + CGFloat(index) * 20, y: 2, width: 20, height: 18)
            })
        #expect(clamped.frame.minY == 0)
        #expect(clamped.frame.maxX <= 500)

        // 6. 完全無有效矩形時回傳 nil
        let missing = AICorrectionWaveLayout.resolvePlacement(
            utf16Range: NSRange(location: 0, length: 2),
            bufferUTF16Length: 2,
            usesVerticalText: false,
            screenVisibleFrame: nil
        ) { _ in nil }
        #expect(missing == nil)
    }

    @Test("校正標示只涵蓋真正改掉的字，並在該段文字改變時失效")
    func testCorrectionHighlightRanges() throws {
        let single = try #require(AICorrectionHighlight(from: "所以活鄧取消了。", to: "所以活動取消了。"))
        #expect(single.utf16Ranges == [NSRange(location: 3, length: 1)])
        #expect(single.matches("所以活動取消了。"))
        #expect(single.matches("所以活動取消了。改ㄊ"))
        #expect(!single.matches("所以活"))
        #expect(!single.matches("那所以活動取消了。"))

        // 兩處修改、含雙碼元字元與漏字補回。
        let multiple = try #require(AICorrectionHighlight(from: "😀再家開匯", to: "😀在家開會"))
        #expect(multiple.utf16Ranges == [NSRange(location: 2, length: 1), NSRange(location: 5, length: 1)])
        let inserted = try #require(AICorrectionHighlight(from: "今天天很好", to: "今天天氣很好"))
        #expect(inserted.utf16Ranges == [NSRange(location: 3, length: 1)])

        #expect(AICorrectionHighlight(from: "好好的", to: "好的") == nil)
        #expect(AICorrectionHighlight(from: "一樣", to: "一樣") == nil)
    }

    @Test("校正標示位置涵蓋插入點寬度、末字、換行、直排，並在位置不可靠時不顯示")
    func testCorrectionHighlightLayout() throws {
        func rects(
            _ original: String, _ corrected: String, vertical: Bool = false,
            frame: (Int) -> NSRect?
        ) throws -> [NSRect] {
            AICorrectionHighlightLayout.rects(
                for: try #require(AICorrectionHighlight(from: original, to: corrected)).utf16Ranges,
                in: corrected, usesVerticalText: vertical, frameProvider: frame)
        }
        // 宿主只回報 1pt 寬的插入點時，以下一個字的起點推算。
        let caret: (Int) -> NSRect? = { NSRect(x: 100 + CGFloat($0) * 18, y: 200, width: 1, height: 22) }
        #expect(try rects("活鄧取消", "活動取消", frame: caret)
            == [NSRect(x: 118, y: 200, width: 18, height: 22)])
        // 末字沒有下一個位置時，沿用回報寬度或前一個字的寬度。
        #expect(try rects("活鄧", "活動", frame: { $0 < 2 ? caret($0) : nil })
            == [NSRect(x: 118, y: 200, width: 18, height: 22)])
        #expect(try rects("活鄧", "活動", frame: {
            $0 < 2 ? NSRect(x: 100 + CGFloat($0) * 18, y: 200, width: 18, height: 22) : nil
        }) == [NSRect(x: 118, y: 200, width: 18, height: 22)])
        // 連續兩字跨行時分成兩塊。
        #expect(try rects("甲乙丙丁", "甲活動丁", frame: {
            $0 < 2
                ? NSRect(x: 500 + CGFloat($0) * 20, y: 200, width: 20, height: 22)
                : NSRect(x: 120 + CGFloat($0 - 2) * 20, y: 170, width: 20, height: 22)
        }) == [NSRect(x: 520, y: 200, width: 20, height: 22), NSRect(x: 120, y: 170, width: 20, height: 22)])
        // 直排由上往下。
        #expect(try rects("活鄧取", "活動取", vertical: true, frame: {
            NSRect(x: 600, y: 400 - CGFloat($0) * 20, width: 22, height: 20)
        }) == [NSRect(x: 600, y: 380, width: 22, height: 20)])
        // 每個位置都回報同一個游標，或完全沒有位置時不顯示。
        #expect(try rects("活鄧取消", "活動取消", frame: { _ in
            NSRect(x: 320, y: 240, width: 0, height: 18)
        }).isEmpty)
        #expect(try rects("活鄧取消", "活動取消", frame: { _ in nil }).isEmpty)
    }

    @Test("校正標示停留 2 秒後淡出並收起")
    @MainActor
    func testCorrectionHighlightFadesOut() async throws {
        let controller = AICorrectionHighlightController()
        controller.show(rects: [NSRect(x: 100, y: 100, width: 18, height: 22)])
        #expect(controller.isVisible)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(controller.isVisible)
        controller.move(to: [NSRect(x: 140, y: 100, width: 18, height: 22)])
        #expect(controller.window?.frame.minX == 140)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(!controller.isVisible)

        controller.show(rects: [])
        #expect(!controller.isVisible)
    }

    @Test("HomophoneCorrectionCoordinator 分析狀態回呼能正確配對開始、完成、逾時、取消與覆蓋")
    @MainActor
    func testCoordinatorEmitsAnalysisScopeLifecycleEvents() async {
        // 1. 停頓觸發：收到 [scope, nil] 且 isManual == false
        let idleEngine = MockHomophoneEngine()
        idleEngine.dictionary = ["ㄐㄧㄣ": ["今"], "ㄊㄧㄢ": ["天"], "ㄏㄠˇ": ["好"], "ㄇㄚ": ["嗎"]]
        idleEngine.append(reading: "ㄐㄧㄣ", value: "今")
        idleEngine.append(reading: "ㄊㄧㄢ", value: "天")
        idleEngine.append(reading: "ㄏㄠˇ", value: "好")
        idleEngine.append(reading: "ㄇㄚ", value: "嗎")
        var idleEvents: [AICorrectionAnalysisScope?] = []
        let idleCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 25_000_000)
                return req.text
            },
            engine: idleEngine,
            idleDebounceNanoseconds: 10_000_000,
            isEnabledProvider: { true },
            onAnalysisStateChanged: { idleEvents.append($0) })
        idleCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 70_000_000)
        await waitUntil {
            (idleEvents.count == 2)
                && (idleEvents[0] == AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 4), isManual: false))
        }
        #expect(idleEvents.count == 2)
        #expect(idleEvents[0] == AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 4), isManual: false))
        #expect(idleEvents[1] == nil)

        // 2. 手動觸發與逾時：先收到 isManual == true 的 scope，逾時後收到 nil
        let manualEngine = MockHomophoneEngine()
        manualEngine.dictionary = idleEngine.dictionary
        manualEngine.append(reading: "ㄐㄧㄣ", value: "今")
        manualEngine.append(reading: "ㄊㄧㄢ", value: "天")
        var timeoutEvents: [AICorrectionAnalysisScope?] = []
        let timeoutCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return req.text
            },
            engine: manualEngine,
            timeoutNanoseconds: 15_000_000,
            isEnabledProvider: { true },
            onAnalysisStateChanged: { timeoutEvents.append($0) })
        #expect(
            timeoutCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in }))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(timeoutEvents == [
            AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 2), isManual: true),
            nil,
        ])

        // 3. 中途取消／重設：立即收到 nil
        var cancelEvents: [AICorrectionAnalysisScope?] = []
        let cancelCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return req.text
            },
            engine: manualEngine,
            isEnabledProvider: { true },
            onAnalysisStateChanged: { cancelEvents.append($0) })
        #expect(
            cancelCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in }))
        cancelCoordinator.cancelPendingCorrection()
        #expect(cancelEvents == [
            AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 2), isManual: true),
            nil,
        ])

        // 4. 推論進行中改寫正在分析的片段：即時取消推論並收到 nil
        let editEngine = MockHomophoneEngine()
        editEngine.dictionary = ["ㄐㄧㄣ": ["今", "金"], "ㄊㄧㄢ": ["天"]]
        editEngine.append(reading: "ㄐㄧㄣ", value: "今")
        editEngine.append(reading: "ㄊㄧㄢ", value: "天")
        var editEvents: [AICorrectionAnalysisScope?] = []
        let editCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 80_000_000)
                return req.text
            },
            engine: editEngine,
            isEnabledProvider: { true },
            onAnalysisStateChanged: { editEvents.append($0) })
        #expect(
            editCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in }))
        editEngine.snapshots[0] = HomophonePositionSnapshot(
            gridIndex: 0, reading: "ㄐㄧㄣ", currentValue: "金", isOverridden: true,
            nodeStartIndex: 0, nodeSpanningLength: 1, nodeReading: "ㄐㄧㄣ",
            nodeValue: "金", isSingleCodePointPerReading: true)
        editCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        #expect(editEvents == [
            AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 2), isManual: true),
            nil,
        ])

        // 5. 連續新請求覆蓋進行中請求：直接切換至新 scope，結束時收一次 nil
        let overlapEngine = MockHomophoneEngine()
        overlapEngine.dictionary = ["ㄐㄧㄣ": ["今"], "ㄊㄧㄢ": ["天"], "ㄏㄠˇ": ["好"]]
        overlapEngine.append(reading: "ㄐㄧㄣ", value: "今")
        overlapEngine.append(reading: "ㄊㄧㄢ", value: "天")
        var overlapEvents: [AICorrectionAnalysisScope?] = []
        let overlapCoordinator = HomophoneCorrectionCoordinator(
            model: MockHomophoneModel { req in
                try? await Task.sleep(nanoseconds: 40_000_000)
                return req.text
            },
            engine: overlapEngine,
            isEnabledProvider: { true },
            onAnalysisStateChanged: { overlapEvents.append($0) })
        #expect(
            overlapCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in }))
        overlapEngine.append(reading: "ㄏㄠˇ", value: "好")
        overlapCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        #expect(
            overlapCoordinator.triggerManualCorrection(
                isInputtingState: true,
                onApply: { _ in }))
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(overlapEvents == [
            AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 2), isManual: true),
            AICorrectionAnalysisScope(utf16Range: NSRange(location: 0, length: 3), isManual: true),
            nil,
        ])
    }

    @Test("組字中手動校對快速鍵僅接受 Option+Return，避免與視窗管理衝突")
    @MainActor
    func testManualAICorrectionShortcutMatchesOptionReturnOnly() {
        let cases: [(Int, NSEvent.ModifierFlags, Bool)] = [
            (kVK_Return, .option, true),
            (kVK_ANSI_KeypadEnter, .option, true),
            (kVK_Return, [.option, .capsLock], true),
            (kVK_ANSI_KeypadEnter, [.option, .numericPad], true),
            (kVK_Return, [.control, .option], false),
            (kVK_Return, [], false),
            (kVK_Return, .shift, false),
            (kVK_Return, .control, false),
            (kVK_Return, .command, false),
            (kVK_Space, .option, false),
        ]
        for (keyCode, modifiers, expected) in cases {
            #expect(
                AttuneInputMethodController.isManualAICorrectionKeyDown(
                    keyCode: UInt16(keyCode), modifierFlags: modifiers) == expected)
        }
    }
}
