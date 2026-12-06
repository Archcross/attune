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
import os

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
    static let defaultIdleDebounceNanoseconds: UInt64 = 600_000_000

    private static let logger = Logger(
        subsystem: "com.archcross.inputmethod.Attune", category: "AICorrection")

    private struct PendingCorrection {
        let generation: UInt64
        let correctedText: String
        let segmentStartIndex: Int
        let segmentReadings: [String]
        let segmentOriginalValues: [String]
        let recordIdleSignature: Bool
    }

    private struct SegmentSignature: Equatable {
        let startIndex: Int
        let readings: [String]
        let values: [String]
    }

    private let model: any HomophoneCorrectionModel
    private let engine: any HomophoneCorrectionEngine
    private let timeoutNanoseconds: UInt64
    private let idleDebounceNanoseconds: UInt64
    private let isEnabledProvider: () -> Bool

    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var idleDebounceTask: Task<Void, Never>?
    private var pendingCorrection: PendingCorrection?
    private var userSelectedIndices: Set<Int> = []
    private var correctedUpToIndex: Int = 0
    private var lastKnownReadings: [String] = []
    private var lastIdleCorrectedSignature: SegmentSignature?

    init(
        model: any HomophoneCorrectionModel,
        engine: any HomophoneCorrectionEngine,
        timeoutNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultTimeoutNanoseconds,
        idleDebounceNanoseconds: UInt64 = HomophoneCorrectionCoordinator
            .defaultIdleDebounceNanoseconds,
        isEnabledProvider: @escaping () -> Bool = { Preferences.aiHomophoneCorrectionEnabled }
    ) {
        self.model = model
        self.engine = engine
        self.timeoutNanoseconds = timeoutNanoseconds
        self.idleDebounceNanoseconds = idleDebounceNanoseconds
        self.isEnabledProvider = isEnabledProvider
    }

    deinit {
        activeTask?.cancel()
        idleDebounceTask?.cancel()
    }

    /// 結束或送出組字時立即取消未完成的校正請求，並重設狀態追蹤。
    func reset() {
        cancelPendingCorrection()
        userSelectedIndices.removeAll()
        correctedUpToIndex = 0
        lastKnownReadings.removeAll()
        lastIdleCorrectedSignature = nil
    }

    /// 僅取消正在進行中的模型請求與停頓倒數（保留現有組字追蹤狀態）。
    func cancelPendingCorrection() {
        cancelIdleDebounce()
        activeTask?.cancel()
        activeTask = nil
        pendingCorrection = nil
        generation &+= 1
    }

    private func cancelIdleDebounce() {
        idleDebounceTask?.cancel()
        idleDebounceTask = nil
    }

    /// 記錄使用者手動選字的節點範圍，確保後續 AI 校正不覆蓋使用者選擇。
    func markUserSelected(atActualCursorIndex cursorIndex: Int) {
        cancelIdleDebounce()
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

    /// 組字內容更新後呼叫；於輸入句讀標點或短暫停頓後在背景發起非阻塞校正。
    func handleCompositionUpdated(
        isInputtingState: Bool,
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        cancelIdleDebounce()

        guard isInputtingState, engine.isBopomofoMode else {
            return
        }

        guard engine.isReadingBufferEmpty else {
            return
        }

        var snapshots = engine.gridPositionSnapshots()
        let previousReadings = lastKnownReadings
        let currentReadings = snapshots.map(\.reading)
        let readingsChanged = (currentReadings != previousReadings)
        let wasSingleInsertion = (currentReadings.count == previousReadings.count + 1)
        syncTracking(with: currentReadings)

        // 若先前的背景校正因正在拼下一個注音而暫存，待組字區就緒後立即補套用。
        if let pending = pendingCorrection {
            pendingCorrection = nil
            if pending.generation == generation,
                applyCorrectionResult(
                    pending.correctedText,
                    generation: pending.generation,
                    segmentStartIndex: pending.segmentStartIndex,
                    segmentReadings: pending.segmentReadings,
                    segmentOriginalValues: pending.segmentOriginalValues,
                    recordIdleSignature: pending.recordIdleSignature,
                    onApply: onApply)
            {
                snapshots = engine.gridPositionSnapshots()
            }
        }

        guard isEnabledProvider(), model.availability == .available else {
            return
        }

        // 1. 優先檢查是否剛新增句讀標點。
        if wasSingleInsertion {
            let cursor = engine.currentCursorIndex
            if cursor > 0, cursor <= snapshots.count {
                let punctuationGridIndex = cursor - 1
                let inserted = snapshots[punctuationGridIndex]
                if HomophoneCorrectionValidator.triggerPunctuations.contains(inserted.currentValue)
                {
                    let positions = makePositions(from: snapshots)
                    guard
                        let segment = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
                            positions: positions,
                            punctuationGridIndex: punctuationGridIndex,
                            alreadyCorrectedUpTo: correctedUpToIndex)
                    else {
                        lastIdleCorrectedSignature = nil
                        return
                    }

                    correctedUpToIndex = segment.punctuationGridIndex + 1
                    let signature = makeSignature(for: segment)
                    let lastIdle = lastIdleCorrectedSignature
                    lastIdleCorrectedSignature = nil

                    if signature == lastIdle {
                        Self.logger.info("correction skipped: already corrected on idle")
                        return
                    }

                    startCorrectionTask(
                        for: segment,
                        trigger: "punctuation",
                        recordIdleSignature: false,
                        onApply: onApply)
                    return
                }
            }
        }

        // 2. 無標點場景：組字內容有變動時，於短暫停頓後觸發背景校正。
        if readingsChanged {
            scheduleIdleCorrectionIfEligible(snapshots: snapshots, onApply: onApply)
        }
    }

    private func scheduleIdleCorrectionIfEligible(
        snapshots: [HomophonePositionSnapshot],
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        let positions = makePositions(from: snapshots)
        guard
            let segment = HomophoneCorrectionValidator.extractTrailingSegment(
                positions: positions,
                alreadyCorrectedUpTo: correctedUpToIndex)
        else {
            return
        }

        let signature = makeSignature(for: segment)
        guard signature != lastIdleCorrectedSignature else {
            return
        }

        let scheduledGeneration = generation
        let debounceNs = idleDebounceNanoseconds

        idleDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounceNs)
            guard let self,
                !Task.isCancelled,
                self.generation == scheduledGeneration,
                self.isEnabledProvider(),
                self.model.availability == .available,
                self.engine.isBopomofoMode,
                self.engine.isReadingBufferEmpty
            else {
                return
            }

            self.idleDebounceTask = nil
            let latestSnapshots = self.engine.gridPositionSnapshots()
            let latestPositions = self.makePositions(from: latestSnapshots)
            guard
                let latestSegment = HomophoneCorrectionValidator.extractTrailingSegment(
                    positions: latestPositions,
                    alreadyCorrectedUpTo: self.correctedUpToIndex)
            else {
                return
            }

            let latestSignature = self.makeSignature(for: latestSegment)
            guard latestSignature != self.lastIdleCorrectedSignature else {
                return
            }

            self.lastIdleCorrectedSignature = latestSignature
            self.startCorrectionTask(
                for: latestSegment,
                trigger: "idle",
                recordIdleSignature: true,
                onApply: onApply)
        }
    }

    private func makeSignature(for segment: HomophoneSegment) -> SegmentSignature {
        SegmentSignature(
            startIndex: segment.positions.first?.gridIndex ?? 0,
            readings: segment.readings,
            values: segment.positions.map(\.currentValue))
    }

    private func startCorrectionTask(
        for segment: HomophoneSegment,
        trigger: String,
        recordIdleSignature: Bool,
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
        Self.logger.info(
            "correction started trigger=\(trigger, privacy: .public) gen=\(requestGeneration, privacy: .public) length=\(segmentReadings.count, privacy: .public)"
        )

        activeTask = Task { @MainActor [weak self] in
            let startedAt = ContinuousClock.now
            let correctedText = await Self.runModelWithTimeout(
                model: correctionModel,
                request: request,
                timeoutNanoseconds: timeoutNs)
            let elapsedMs = Int(startedAt.duration(to: .now).components.attoseconds / 1_000_000_000_000_000)

            guard let self,
                !Task.isCancelled,
                self.generation == requestGeneration
            else {
                return
            }

            self.activeTask = nil
            guard let correctedText, !correctedText.isEmpty else {
                Self.logger.info(
                    "correction timed out or empty gen=\(requestGeneration, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
                )
                return
            }

            Self.logger.info(
                "correction responded gen=\(requestGeneration, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
            )
            _ = self.applyCorrectionResult(
                correctedText,
                generation: requestGeneration,
                segmentStartIndex: segmentStartIndex,
                segmentReadings: segmentReadings,
                segmentOriginalValues: segmentOriginalValues,
                recordIdleSignature: recordIdleSignature,
                onApply: onApply)
        }
    }

    @discardableResult
    private func applyCorrectionResult(
        _ correctedText: String,
        generation requestGeneration: UInt64,
        segmentStartIndex: Int,
        segmentReadings: [String],
        segmentOriginalValues: [String],
        recordIdleSignature: Bool,
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) -> Bool {
        guard engine.isBopomofoMode else {
            return false
        }

        // 若使用者正在輸入下一個字的注音尚未按聲調，先暫存結果待該字組字完成後再套用。
        guard engine.isReadingBufferEmpty else {
            pendingCorrection = PendingCorrection(
                generation: requestGeneration,
                correctedText: correctedText,
                segmentStartIndex: segmentStartIndex,
                segmentReadings: segmentReadings,
                segmentOriginalValues: segmentOriginalValues,
                recordIdleSignature: recordIdleSignature)
            Self.logger.info("correction deferred until reading buffer empty")
            return false
        }

        let latestSnapshots = engine.gridPositionSnapshots()
        let segmentEndIndex = segmentStartIndex + segmentReadings.count
        guard segmentStartIndex >= 0, segmentEndIndex <= latestSnapshots.count else {
            Self.logger.info("correction dropped: segment out of bounds")
            return false
        }

        let sliceSnapshots = Array(latestSnapshots[segmentStartIndex..<segmentEndIndex])
        guard sliceSnapshots.map(\.reading) == segmentReadings else {
            Self.logger.info("correction dropped: readings changed")
            return false
        }

        // 若等待期間使用者刪改或重組了待校正片段內未鎖定的字，捨棄過期結果。
        for (snapshot, originalValue) in zip(sliceSnapshots, segmentOriginalValues) {
            if !userSelectedIndices.contains(snapshot.gridIndex),
                snapshot.currentValue != originalValue
            {
                Self.logger.info("correction dropped: segment text modified")
                return false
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
                })
        else {
            Self.logger.info("correction dropped: failed validation")
            return false
        }

        guard !overrides.isEmpty else {
            Self.logger.info("correction skipped: no changes")
            return false
        }

        var expectedValues = latestSnapshots.map(\.currentValue)
        for item in overrides {
            guard item.gridIndex >= 0, item.gridIndex < expectedValues.count else {
                return false
            }
            expectedValues[item.gridIndex] = item.value
        }

        guard engine.applyAICandidateOverrides(overrides, expectedValues: expectedValues),
            let updatedState = engine.buildInputtingState()
        else {
            Self.logger.info("correction dropped: engine apply rejected")
            return false
        }

        Self.logger.info("correction applied count=\(overrides.count, privacy: .public)")
        let updatedSnapshots = engine.gridPositionSnapshots()
        lastKnownReadings = updatedSnapshots.map(\.reading)
        if recordIdleSignature,
            segmentStartIndex >= 0,
            segmentEndIndex <= updatedSnapshots.count
        {
            let updatedSlice = Array(updatedSnapshots[segmentStartIndex..<segmentEndIndex])
            lastIdleCorrectedSignature = SegmentSignature(
                startIndex: segmentStartIndex,
                readings: updatedSlice.map(\.reading),
                values: updatedSlice.map(\.currentValue))
        }
        onApply(updatedState)
        return true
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
