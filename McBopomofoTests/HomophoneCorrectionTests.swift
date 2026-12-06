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

@testable import McBopomofo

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
        #expect(model.requestCount == 1)
        #expect(appliedStates.last?.composingBuffer == "我想再做")

        // 停頓校正完緊接著補打逗號，內容完全相同時不應再次送出請求。
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        coordinator.handleCompositionUpdated(isInputtingState: true) { newState in
            appliedStates.append(newState)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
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

    @Test("第二級晚到結果在開始拼音、版本改變或切欄位後失效")
    @MainActor
    func testLateSuggestionIsInvalidated() async {
        for change in 0..<3 {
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
            ) { _ in Issue.record("晚到結果不應套用") }

            switch change {
            case 0:
                engine.isReadingBufferEmpty = false
                coordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
            case 1:
                coordinator.beginInput()
            default:
                activeField = false
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            #expect(suggestions == 0)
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
            if stale { coordinator.beginInput() }
            try? await Task.sleep(for: .milliseconds(60))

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
        let savedConversion = Preferences.chineseConversionEnabled
        let savedAssociated = Preferences.associatedPhrasesEnabled
        let savedAnnotation = Preferences.bopomofoFontAnnotationSupportEnabled
        defer {
            Preferences.keyboardLayout = savedLayout
            Preferences.chineseConversionEnabled = savedConversion
            Preferences.associatedPhrasesEnabled = savedAssociated
            Preferences.bopomofoFontAnnotationSupportEnabled = savedAnnotation
        }

        Preferences.keyboardLayout = .standard
        Preferences.chineseConversionEnabled = false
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
        let altSecondChar = try #require(
            validSecondCandidates.first { $0 != originalSecondChar })
        let expectedCorrectedSegment = initialSnapshots[0].currentValue + altSecondChar

        let model = MockHomophoneModel { _ in
            expectedCorrectedSegment + "，"
        }
        let coordinator = HomophoneCorrectionCoordinator(
            model: model,
            engine: engine,
            timeoutNanoseconds: 500_000_000,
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

        try? await Task.sleep(nanoseconds: 150_000_000)

        #expect(model.requestCount == 1)
        #expect(suggestion == expectedCorrectedSegment + "，")
        #expect(callbackState == nil)
        #expect(coordinator.handleSuggestionKey(
            AICorrectionSuggestionKeyAction(keyCode: UInt16(kVK_Return), modifierFlags: .option)))
        #expect(callbackState?.composingBuffer == expectedCorrectedSegment + "，")
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == expectedCorrectedSegment + "，")
    }
}
