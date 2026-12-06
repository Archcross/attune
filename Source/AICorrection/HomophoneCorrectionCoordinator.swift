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

/// 從組字引擎取得的單一位置狀態快照。
struct HomophonePositionSnapshot: Equatable, Sendable {
    let gridIndex: Int
    let reading: String
    let currentValue: String
    let isOverridden: Bool
    let nodeStartIndex: Int
    let nodeSpanningLength: Int
    let nodeReading: String
    let nodeValue: String
    let isSingleCodePointPerReading: Bool
}

/// 供協調器操作組字引擎的抽象介面（正式環境橋接 KeyHandler，測試可注入 Mock）。
@MainActor
protocol HomophoneCorrectionEngine: AnyObject {
    var isBopomofoMode: Bool { get }
    var isReadingBufferEmpty: Bool { get }
    var currentCursorIndex: Int { get }
    func gridPositionSnapshots() -> [HomophonePositionSnapshot]
    func validCandidateValues(forReading reading: String) -> Set<String>
    func applyAICandidateOverrides(
        _ overrides: [HomophoneValidatedOverride],
        expectedValues: [String]
    ) -> Bool
    func buildInputtingState() -> InputState.Inputting?
}

/// 正式環境中將 KeyHandler 包裝為 HomophoneCorrectionEngine 的橋接層。
@MainActor
final class KeyHandlerHomophoneEngine: HomophoneCorrectionEngine {
    private let keyHandler: KeyHandler

    init(keyHandler: KeyHandler) {
        self.keyHandler = keyHandler
    }

    var isBopomofoMode: Bool {
        keyHandler.inputMode == .bopomofo
    }

    var isReadingBufferEmpty: Bool {
        keyHandler.isReadingBufferEmpty
    }

    var currentCursorIndex: Int {
        keyHandler.cursorIndex
    }

    func gridPositionSnapshots() -> [HomophonePositionSnapshot] {
        keyHandler.gridPositionSnapshots().map { snapshot in
            HomophonePositionSnapshot(
                gridIndex: snapshot.gridIndex,
                reading: snapshot.reading,
                currentValue: snapshot.currentValue,
                isOverridden: snapshot.isOverridden,
                nodeStartIndex: snapshot.nodeStartIndex,
                nodeSpanningLength: snapshot.nodeSpanningLength,
                nodeReading: snapshot.nodeReading,
                nodeValue: snapshot.nodeValue,
                isSingleCodePointPerReading: snapshot.isSingleCodePointPerReading)
        }
    }

    func validCandidateValues(forReading reading: String) -> Set<String> {
        Set(keyHandler.validCandidateValues(forReading: reading))
    }

    func applyAICandidateOverrides(
        _ overrides: [HomophoneValidatedOverride],
        expectedValues: [String]
    ) -> Bool {
        let objcOverrides = overrides.map { item in
            KeyHandlerCandidateOverride(
                gridIndex: item.gridIndex,
                reading: item.reading,
                value: item.value)
        }
        return keyHandler.applyAICandidateOverrides(
            objcOverrides, expectedComposingValues: expectedValues)
    }

    func buildInputtingState() -> InputState.Inputting? {
        keyHandler.buildInputtingState() as? InputState.Inputting
    }
}

/// 協調背景 AI 同音字校正的生命週期、手動選字保護、逾時放棄與安全套用。
@MainActor
final class HomophoneCorrectionCoordinator {
    static let defaultTimeoutNanoseconds: UInt64 = 1_000_000_000

    private let model: any HomophoneCorrectionModel
    private let engine: any HomophoneCorrectionEngine
    private let timeoutNanoseconds: UInt64
    private let isEnabledProvider: () -> Bool

    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var userSelectedIndices: Set<Int> = []
    private var correctedUpToIndex: Int = 0
    private var lastKnownReadings: [String] = []

    init(
        model: any HomophoneCorrectionModel,
        engine: any HomophoneCorrectionEngine,
        timeoutNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultTimeoutNanoseconds,
        isEnabledProvider: @escaping () -> Bool = { Preferences.aiHomophoneCorrectionEnabled }
    ) {
        self.model = model
        self.engine = engine
        self.timeoutNanoseconds = timeoutNanoseconds
        self.isEnabledProvider = isEnabledProvider
    }

    deinit {
        activeTask?.cancel()
    }

    /// 結束或送出組字時立即取消未完成的校正請求，並重設狀態追蹤。
    func reset() {
        cancelPendingCorrection()
        userSelectedIndices.removeAll()
        correctedUpToIndex = 0
        lastKnownReadings.removeAll()
    }

    /// 僅取消正在進行中的模型請求（保留現有組字追蹤狀態）。
    func cancelPendingCorrection() {
        activeTask?.cancel()
        activeTask = nil
        generation &+= 1
    }

    /// 記錄使用者手動選字的節點範圍，確保後續 AI 校正不覆蓋使用者選擇。
    func markUserSelected(atActualCursorIndex cursorIndex: Int) {
        let snapshots = engine.gridPositionSnapshots()
        let currentReadings = snapshots.map(\.reading)
        syncTracking(with: currentReadings)

        guard cursorIndex >= 0, cursorIndex < snapshots.count else {
            return
        }
        let target = snapshots[cursorIndex]
        let start = max(0, target.nodeStartIndex)
        let end = min(snapshots.count, start + max(1, target.nodeSpanningLength))
        for index in start..<end {
            userSelectedIndices.insert(index)
        }
    }

    /// 組字內容更新後呼叫；當使用者於一般注音模式輸入句讀標點時，在背景發起非阻塞校正。
    func handleCompositionUpdated(
        isInputtingState: Bool,
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        guard isInputtingState, engine.isBopomofoMode else {
            return
        }

        guard engine.isReadingBufferEmpty else {
            return
        }

        let snapshots = engine.gridPositionSnapshots()
        let previousReadings = lastKnownReadings
        let currentReadings = snapshots.map(\.reading)
        syncTracking(with: currentReadings)

        // 只在剛新增 1 個組字位置（例如剛敲出句讀標點）時判斷是否觸發，避免移動游標或連按換符號誤觸。
        guard currentReadings.count == previousReadings.count + 1 else {
            return
        }

        let cursor = engine.currentCursorIndex
        guard cursor > 0, cursor <= snapshots.count else {
            return
        }
        let punctuationGridIndex = cursor - 1
        let inserted = snapshots[punctuationGridIndex]
        guard HomophoneCorrectionValidator.triggerPunctuations.contains(inserted.currentValue)
        else {
            return
        }

        guard isEnabledProvider(), model.availability == .available else {
            return
        }

        let positions = makePositions(from: snapshots)
        guard
            let segment = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
                positions: positions,
                punctuationGridIndex: punctuationGridIndex,
                alreadyCorrectedUpTo: correctedUpToIndex)
        else {
            return
        }

        correctedUpToIndex = segment.punctuationGridIndex + 1
        startCorrectionTask(for: segment, onApply: onApply)
    }

    private func startCorrectionTask(
        for segment: HomophoneSegment,
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        cancelPendingCorrection()
        let requestGeneration = generation
        let segmentStartIndex = segment.positions.first?.gridIndex ?? 0
        let segmentReadings = segment.readings
        let segmentOriginalValues = segment.positions.map(\.currentValue)
        let request = HomophoneCorrectionRequest(text: segment.text, readings: segmentReadings)
        let timeoutNs = timeoutNanoseconds
        let correctionModel = model

        activeTask = Task { @MainActor [weak self] in
            let correctedText = await Self.runModelWithTimeout(
                model: correctionModel,
                request: request,
                timeoutNanoseconds: timeoutNs)

            guard let self,
                !Task.isCancelled,
                self.generation == requestGeneration,
                let correctedText,
                !correctedText.isEmpty
            else {
                return
            }

            self.activeTask = nil
            self.applyCorrectionResult(
                correctedText,
                segmentStartIndex: segmentStartIndex,
                segmentReadings: segmentReadings,
                segmentOriginalValues: segmentOriginalValues,
                onApply: onApply)
        }
    }

    private func applyCorrectionResult(
        _ correctedText: String,
        segmentStartIndex: Int,
        segmentReadings: [String],
        segmentOriginalValues: [String],
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        guard engine.isBopomofoMode, engine.isReadingBufferEmpty else {
            return
        }

        let latestSnapshots = engine.gridPositionSnapshots()
        let segmentEndIndex = segmentStartIndex + segmentReadings.count
        guard segmentStartIndex >= 0, segmentEndIndex <= latestSnapshots.count else {
            return
        }

        let sliceSnapshots = Array(latestSnapshots[segmentStartIndex..<segmentEndIndex])
        guard sliceSnapshots.map(\.reading) == segmentReadings else {
            return
        }

        // 若等待期間使用者刪改或重組了待校正片段內未鎖定的字，捨棄過期結果。
        for (snapshot, originalValue) in zip(sliceSnapshots, segmentOriginalValues) {
            if !userSelectedIndices.contains(snapshot.gridIndex),
                snapshot.currentValue != originalValue
            {
                return
            }
        }

        let latestSegment = HomophoneSegment(
            positions: makePositions(from: sliceSnapshots),
            punctuationGridIndex: segmentEndIndex)

        guard
            let overrides = HomophoneCorrectionValidator.validate(
                segment: latestSegment,
                correctedText: correctedText,
                candidateLookup: { [engine] reading in
                    engine.validCandidateValues(forReading: reading)
                }),
            !overrides.isEmpty
        else {
            return
        }

        var expectedValues = latestSnapshots.map(\.currentValue)
        for item in overrides {
            guard item.gridIndex >= 0, item.gridIndex < expectedValues.count else {
                return
            }
            expectedValues[item.gridIndex] = item.value
        }

        guard engine.applyAICandidateOverrides(overrides, expectedValues: expectedValues),
            let updatedState = engine.buildInputtingState()
        else {
            return
        }

        lastKnownReadings = engine.gridPositionSnapshots().map(\.reading)
        onApply(updatedState)
    }

    private func makePositions(from snapshots: [HomophonePositionSnapshot]) -> [HomophonePosition] {
        snapshots.map { snapshot in
            HomophonePosition(
                gridIndex: snapshot.gridIndex,
                reading: snapshot.reading,
                currentValue: snapshot.currentValue,
                isOverridden: snapshot.isOverridden,
                isUserSelected: userSelectedIndices.contains(snapshot.gridIndex),
                isSingleCodePointPerReading: snapshot.isSingleCodePointPerReading)
        }
    }

    private func syncTracking(with currentReadings: [String]) {
        let previousReadings = lastKnownReadings
        defer {
            lastKnownReadings = currentReadings
        }

        if previousReadings == currentReadings {
            return
        }

        if previousReadings.isEmpty || currentReadings.isEmpty {
            userSelectedIndices.removeAll()
            correctedUpToIndex = 0
            return
        }

        let minCount = min(previousReadings.count, currentReadings.count)
        var prefixLength = 0
        while prefixLength < minCount, previousReadings[prefixLength] == currentReadings[prefixLength] {
            prefixLength += 1
        }

        var suffixLength = 0
        while suffixLength < (minCount - prefixLength),
            previousReadings[previousReadings.count - 1 - suffixLength]
                == currentReadings[currentReadings.count - 1 - suffixLength]
        {
            suffixLength += 1
        }

        let oldEditedEnd = previousReadings.count - suffixLength
        let delta = currentReadings.count - previousReadings.count

        var updatedUserSelected: Set<Int> = []
        for idx in userSelectedIndices {
            if idx < prefixLength {
                updatedUserSelected.insert(idx)
            } else if idx >= oldEditedEnd {
                updatedUserSelected.insert(idx + delta)
            }
        }
        userSelectedIndices = updatedUserSelected

        if correctedUpToIndex > prefixLength {
            if correctedUpToIndex >= oldEditedEnd {
                correctedUpToIndex = max(0, correctedUpToIndex + delta)
            } else {
                correctedUpToIndex = min(prefixLength, correctedUpToIndex)
            }
        }
    }

    private static func runModelWithTimeout(
        model: any HomophoneCorrectionModel,
        request: HomophoneCorrectionRequest,
        timeoutNanoseconds: UInt64
    ) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                try? await model.correct(request)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let firstResult = await group.next() ?? nil
            group.cancelAll()
            return firstResult
        }
    }
}
