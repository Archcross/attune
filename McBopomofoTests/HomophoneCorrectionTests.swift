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
        lock.lock()
        recordedRequests.append(request)
        let currentHandler = handler
        lock.unlock()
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
    var appliedOverridesHistory: [[HomophoneValidatedOverride]] = []
    var shouldFailApply: Bool = false

    func gridPositionSnapshots() -> [HomophonePositionSnapshot] {
        snapshots
    }

    func validCandidateValues(forReading reading: String) -> Set<String> {
        dictionary[reading] ?? []
    }

    func applyAICandidateOverrides(
        _ overrides: [HomophoneValidatedOverride],
        expectedValues: [String]
    ) -> Bool {
        if shouldFailApply || snapshots.count != expectedValues.count {
            return false
        }
        appliedOverridesHistory.append(overrides)
        for item in overrides {
            let old = snapshots[item.gridIndex]
            snapshots[item.gridIndex] = HomophonePositionSnapshot(
                gridIndex: old.gridIndex,
                reading: old.reading,
                currentValue: item.value,
                isOverridden: true,
                nodeStartIndex: old.gridIndex,
                nodeSpanningLength: 1,
                nodeReading: old.reading,
                nodeValue: item.value,
                isSingleCodePointPerReading: true)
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

    @Test("驗證器應丟棄字數不符的輸出")
    func testValidatorRejectsLengthMismatch() {
        let positions = makePositions([("ㄗㄞˋ", "在", false), ("ㄐㄧㄢˋ", "見", false)])
        let segment = HomophoneSegment(positions: positions, punctuationGridIndex: 2)
        let dictionary: [String: Set<String>] = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
        ]

        #expect(
            HomophoneCorrectionValidator.validate(
                segment: segment,
                correctedText: "再",
                candidateLookup: { dictionary[$0] ?? [] }) == nil)
        #expect(
            HomophoneCorrectionValidator.validate(
                segment: segment,
                correctedText: "再見了",
                candidateLookup: { dictionary[$0] ?? [] }) == nil)
        #expect(
            HomophoneCorrectionValidator.validate(
                segment: segment,
                correctedText: "",
                candidateLookup: { dictionary[$0] ?? [] }) == nil)
    }

    @Test("驗證器應丟棄包含非同音字的整段結果")
    func testValidatorRejectsNonHomophoneReplacement() {
        let positions = makePositions([
            ("ㄨㄛˇ", "我", false),
            ("ㄗㄞˋ", "在", false),
            ("ㄐㄧㄚ", "家", false),
        ])
        let segment = HomophoneSegment(positions: positions, punctuationGridIndex: 3)
        let dictionary: [String: Set<String>] = [
            "ㄨㄛˇ": ["我"],
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄚ": ["家", "加"],
        ]

        // 「您」不是 ㄨㄛˇ 的候選字，必須整段丟棄（不可只套用後面的「再」）。
        let result = HomophoneCorrectionValidator.validate(
            segment: segment,
            correctedText: "您再家",
            candidateLookup: { dictionary[$0] ?? [] })
        #expect(result == nil)
    }

    @Test("驗證器應拒絕改動非注音或標點位置")
    func testValidatorRejectsNonBopomofoPositionModification() {
        let positions = [
            HomophonePosition(
                gridIndex: 0, reading: "ㄨㄛˇ", currentValue: "我", isOverridden: false,
                isUserSelected: false, isSingleCodePointPerReading: true),
            HomophonePosition(
                gridIndex: 1, reading: "_letter_A", currentValue: "a", isOverridden: false,
                isUserSelected: false, isSingleCodePointPerReading: true),
        ]
        let segment = HomophoneSegment(positions: positions, punctuationGridIndex: 2)
        let result = HomophoneCorrectionValidator.validate(
            segment: segment,
            correctedText: "我b",
            candidateLookup: { _ in ["b"] })
        #expect(result == nil)
    }

    @Test("驗證器應保留使用者手動選字位置同時允許修正其他同音字")
    func testValidatorRespectsUserSelectedPositions() {
        let positions = makePositions([
            ("ㄗㄞˋ", "在", true),
            ("ㄐㄧㄢˋ", "件", false),
        ])
        let segment = HomophoneSegment(positions: positions, punctuationGridIndex: 2)
        let dictionary: [String: Set<String>] = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
        ]

        let result = HomophoneCorrectionValidator.validate(
            segment: segment,
            correctedText: "再見",
            candidateLookup: { dictionary[$0] ?? [] })
        #expect(
            result == [
                HomophoneValidatedOverride(gridIndex: 1, reading: "ㄐㄧㄢˋ", value: "見")
            ])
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
            "ㄋㄧˇ": ["你", "擬"],
        ]

        let model = MockHomophoneModel { request in
            #expect(request.text == "在件")
            try? await Task.sleep(nanoseconds: 30_000_000)
            return "再見"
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
            "ㄋㄧˇ": ["你", "擬"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 30_000_000)
            return "再見"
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
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 250_000_000)
            return "再見"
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
        #expect(engine.appliedOverridesHistory.isEmpty)
        #expect(engine.snapshots.map(\.currentValue).joined() == "在件，")
    }

    @Test("送出或重設時立即取消未完成請求且不套用")
    @MainActor
    func testCoordinatorCancelsPendingRequestOnReset() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return "再見"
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
        #expect(engine.appliedOverridesHistory.isEmpty)
    }

    @Test("等待模型回覆期間若原區間注音被改動應丟棄過期結果")
    @MainActor
    func testCoordinatorDiscardsStaleResultWhenSegmentEdited() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
            "ㄇㄚ˙": ["嗎", "媽"],
        ]

        let model = MockHomophoneModel { _ in
            try? await Task.sleep(nanoseconds: 60_000_000)
            return "再見"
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
        #expect(engine.appliedOverridesHistory.isEmpty)
    }

    @Test("使用者手動選過的字不得被後續 AI 校正覆蓋")
    @MainActor
    func testCoordinatorProtectsUserSelectedCharacters() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
        ]

        let model = MockHomophoneModel { _ in
            "再見"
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
        #expect(
            engine.appliedOverridesHistory == [
                [HomophoneValidatedOverride(gridIndex: 1, reading: "ㄐㄧㄢˋ", value: "見")]
            ])
    }

    @Test("開關關閉、模型不可用或純注音模式下不觸發校正")
    @MainActor
    func testCoordinatorSkipsWhenDisabledUnavailableOrPlainMode() async {
        let engine = MockHomophoneEngine()
        engine.dictionary = [
            "ㄗㄞˋ": ["在", "再"],
            "ㄐㄧㄢˋ": ["見", "件"],
        ]
        engine.append(reading: "ㄗㄞˋ", value: "在")
        engine.append(reading: "ㄐㄧㄢˋ", value: "件")

        // 1. 開關關閉
        let model1 = MockHomophoneModel { _ in "再見" }
        let disabledCoordinator = HomophoneCorrectionCoordinator(
            model: model1, engine: engine, isEnabledProvider: { false })
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        disabledCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(model1.requestCount == 0)

        // 2. 模型不可用
        engine.snapshots.removeLast()
        let unavailableModel = MockHomophoneModel(availability: .deviceNotEligible) { _ in "再見" }
        let unavailableCoordinator = HomophoneCorrectionCoordinator(
            model: unavailableModel, engine: engine, isEnabledProvider: { true })
        engine.append(reading: "_punctuation_Standard_<", value: "，")
        unavailableCoordinator.handleCompositionUpdated(isInputtingState: true) { _ in }
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(unavailableModel.requestCount == 0)

        // 3. 純注音模式
        engine.snapshots.removeLast()
        engine.isBopomofoMode = false
        let model3 = MockHomophoneModel { _ in "再見" }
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

    @Test("真實 KeyHandler 多字詞拆字保護：只改多字詞中一字時同詞其餘字元不漂移且保留游標")
    @MainActor
    func testRealKeyHandlerMultiCharacterNodeProtectionAndCursorPreservation() throws {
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

        // 「ㄧ」+「ㄑㄧˇ」-> 通常組成多字詞節點「一起」
        var state = typeKeys("u fu3", into: handler)
        // 再加上全形逗號與下一個字「ㄋㄧˇ」
        state = typeKeys("<su3", into: handler, initialState: state)
        // 把游標移動到中間（索引 2，逗號前），確認後續套用應保持該游標位置
        let leftInput = KeyHandlerInput(
            inputText: "", keyCode: KeyCode.left.rawValue, charCode: 0, flags: [],
            isVerticalMode: false)
        _ = handler.handle(input: leftInput, state: state) { state = $0 } errorCallback: {}
        _ = handler.handle(input: leftInput, state: state) { state = $0 } errorCallback: {}

        let snapshots = handler.gridPositionSnapshots()
        #expect(snapshots.count == 4)
        let savedCursorBeforeApply = handler.cursorIndex

        // 從真實詞庫查出索引 1（ㄑㄧˇ）的其他合法候選字（排除原字）
        let targetPos = snapshots[1]
        let validCandidates = handler.validCandidateValues(forReading: targetPos.reading)
        let replacement = try #require(validCandidates.first { $0 != targetPos.currentValue })

        var expectedValues = snapshots.map(\.currentValue)
        expectedValues[1] = replacement

        let applied = handler.applyAICandidateOverrides(
            [
                KeyHandlerCandidateOverride(
                    gridIndex: 1, reading: targetPos.reading, value: replacement)
            ],
            expectedComposingValues: expectedValues)
        #expect(applied == true)
        #expect(handler.cursorIndex == savedCursorBeforeApply)

        let updatedSnapshots = handler.gridPositionSnapshots()
        // 確認同詞的索引 0（未修改字元）以及後面的字完全沒有漂移！
        #expect(updatedSnapshots.map(\.currentValue) == expectedValues)

        // 若傳入不在詞庫的非法目標字，應失敗並完整回滾維持現況
        var invalidExpected = updatedSnapshots.map(\.currentValue)
        invalidExpected[0] = "齉"
        let rejected = handler.applyAICandidateOverrides(
            [KeyHandlerCandidateOverride(gridIndex: 0, reading: updatedSnapshots[0].reading, value: "齉")],
            expectedComposingValues: invalidExpected)
        #expect(rejected == false)
        #expect(handler.gridPositionSnapshots().map(\.currentValue) == expectedValues)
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

    @Test("真實 KeyHandler 搭配協調器輸入標點後完成同音字背景校正")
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
            expectedCorrectedSegment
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
        coordinator.handleCompositionUpdated(isInputtingState: state is InputState.Inputting) {
            updated in
            callbackState = updated
        }

        try? await Task.sleep(nanoseconds: 80_000_000)

        #expect(model.requestCount == 1)
        #expect(callbackState?.composingBuffer == expectedCorrectedSegment + "，")
        #expect(handler.gridPositionSnapshots().map(\.currentValue).joined() == expectedCorrectedSegment + "，")
    }
}
