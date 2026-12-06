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
    var isUserPhrase: Bool = false
}

/// 供協調器操作組字引擎的抽象介面（正式環境橋接 KeyHandler，測試可注入 Mock）。
@MainActor
protocol HomophoneCorrectionEngine: AnyObject {
    var isBopomofoMode: Bool { get }
    var isReadingBufferEmpty: Bool { get }
    var currentCursorIndex: Int { get }
    func gridPositionSnapshots() -> [HomophonePositionSnapshot]
    func validCandidateValues(forReading reading: String) -> Set<String>
    func candidateReadings(for value: String, originalReadings: [String]) -> [[String]]
    func standardKeys(for reading: String) -> String?
    func applyAIReplacements(_ replacements: [HomophoneReplacement], previewOnly: Bool) -> Bool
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
                isSingleCodePointPerReading: snapshot.isSingleCodePointPerReading,
                isUserPhrase: snapshot.isUserPhrase)
        }
    }

    func validCandidateValues(forReading reading: String) -> Set<String> {
        Set(keyHandler.validCandidateValues(forReading: reading))
    }

    func candidateReadings(for value: String, originalReadings: [String]) -> [[String]] {
        keyHandler.aiCandidateReadings(forValue: value, originalReadings: originalReadings)
    }

    func standardKeys(for reading: String) -> String? {
        keyHandler.aiStandardKeys(forReading: reading)
    }

    func applyAIReplacements(_ replacements: [HomophoneReplacement], previewOnly: Bool) -> Bool {
        keyHandler.applyAIReplacements(replacements.map { edit in
            KeyHandlerAIReplacement(
                startIndex: edit.startIndex, originalReadings: edit.originalReadings,
                originalValues: edit.originalValues, replacementReadings: edit.nodes.map(\.readings),
                replacementValues: edit.nodes.map(\.value))
        }, previewOnly: previewOnly)
    }

    func buildInputtingState() -> InputState.Inputting? {
        keyHandler.buildInputtingState() as? InputState.Inputting
    }
}

/// 協調裝置端校正、組字版本與採納流程。
@MainActor
final class HomophoneCorrectionCoordinator {
    nonisolated static let defaultTimeoutNanoseconds: UInt64 = 1_000_000_000
    nonisolated static let defaultIdleDebounceNanoseconds: UInt64 = 600_000_000

    private static let logger = Logger(
        subsystem: "com.archcross.inputmethod.Attune", category: "AICorrection")
    // 首次需要拼字後備時，在背景讀取系統隨附的本機英文詞表。
    private static let englishWords = Task.detached(priority: .utility) {
        guard let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8)
        else { return Set<Substring>() }
        return Set(text.split(separator: "\n"))
    }

    private struct Signature: Equatable {
        let start: Int
        let readings: [String]
        let values: [String]

        init(_ positions: [HomophonePosition]) {
            start = positions.first?.gridIndex ?? 0
            readings = positions.map(\.reading)
            values = positions.map(\.currentValue)
        }
    }

    private struct Request {
        let segment: HomophoneSegment
        let revision: UInt64
        let cursor: Int
        let fromIdle: Bool
        let deadline: ContinuousClock.Instant
        let canApply: @MainActor () -> Bool
        let onApply: @MainActor (InputState.Inputting) -> Void
        let onSuggestion: @MainActor (String) -> Bool
    }

    private struct Result {
        let request: Request
        let plan: HomophoneCorrectionPlan
    }

    private let model: any HomophoneCorrectionModel
    private let engine: any HomophoneCorrectionEngine
    private let timeoutNanoseconds: UInt64
    private let idleDebounceNanoseconds: UInt64
    private let isEnabledProvider: () -> Bool
    private let onSuggestionDismissed: @MainActor () -> Void

    private var revision: UInt64 = 0
    private var requestID: UInt64 = 0
    private var inferenceTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var pendingCorrection: Result?
    private var suggestion: Result?
    private var userSelectedIndices: Set<Int> = []
    private var correctedUpToIndex = 0
    private var lastKnownReadings: [String] = []
    private var lastSnapshots: [HomophonePositionSnapshot] = []
    private var lastIdleSignature: Signature?

    init(
        model: any HomophoneCorrectionModel,
        engine: any HomophoneCorrectionEngine,
        timeoutNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultTimeoutNanoseconds,
        idleDebounceNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultIdleDebounceNanoseconds,
        isEnabledProvider: @escaping () -> Bool = { Preferences.aiHomophoneCorrectionEnabled },
        onSuggestionDismissed: @escaping @MainActor () -> Void = {}
    ) {
        self.model = model
        self.engine = engine
        self.timeoutNanoseconds = timeoutNanoseconds
        self.idleDebounceNanoseconds = idleDebounceNanoseconds
        self.isEnabledProvider = isEnabledProvider
        self.onSuggestionDismissed = onSuggestionDismissed
    }

    deinit {
        inferenceTask?.cancel()
        timeoutTask?.cancel()
        idleTask?.cancel()
    }

    func reset() {
        cancelPendingCorrection()
        userSelectedIndices.removeAll()
        correctedUpToIndex = 0
        lastKnownReadings.removeAll()
        lastSnapshots.removeAll()
        lastIdleSignature = nil
    }

    func cancelPendingCorrection() {
        beginInput()
        cancelInference()
        pendingCorrection = nil
    }

    /// 每個實際按鍵都使等待中的建議過期。已確認的第一級結果仍可在下一字完成後驗證。
    func beginInput() {
        revision &+= 1
        idleTask?.cancel()
        idleTask = nil
        dismissSuggestion()
    }

    private func dismissSuggestion() {
        guard suggestion != nil else { return }
        suggestion = nil
        onSuggestionDismissed()
    }

    /// 由控制器確認面板與宿主欄位後攔截按鍵。
    func handleSuggestionKey(_ action: AICorrectionSuggestionKeyAction) -> Bool {
        guard let suggestion, isEnabledProvider(), engine.isBopomofoMode,
            engine.isReadingBufferEmpty, suggestion.request.canApply(),
            isUnchanged(suggestion.request)
        else {
            dismissSuggestion()
            return false
        }

        switch action {
        case .ignore:
            dismissSuggestion()
            return true
        case .accept:
            dismissSuggestion()
            return apply(suggestion)
        case .passThrough:
            dismissSuggestion()
            return false
        }
    }

    func markUserSelected(atActualCursorIndex cursorIndex: Int) {
        cancelPendingCorrection()
        let snapshots = engine.gridPositionSnapshots()
        syncTracking(with: snapshots.map(\.reading))
        guard snapshots.indices.contains(cursorIndex) else { return }
        let target = snapshots[cursorIndex]
        let start = max(0, target.nodeStartIndex)
        let end = min(snapshots.count, start + max(1, target.nodeSpanningLength))
        userSelectedIndices.formUnion(start..<end)
    }

    func handleCompositionUpdated(
        isInputtingState: Bool,
        canApply: @escaping @MainActor () -> Bool = { true },
        onSuggestion: @escaping @MainActor (String) -> Bool = { _ in false },
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        guard isInputtingState, engine.isBopomofoMode, isEnabledProvider(), canApply() else {
            cancelPendingCorrection()
            return
        }
        guard engine.isReadingBufferEmpty else {
            beginInput()
            return
        }

        var snapshots = engine.gridPositionSnapshots()
        let changed = snapshots != lastSnapshots
        let inserted = snapshots.count == lastSnapshots.count + 1
        if changed { beginInput() }
        lastSnapshots = snapshots
        syncTracking(with: snapshots.map(\.reading))

        if let pending = pendingCorrection {
            pendingCorrection = nil
            if ContinuousClock.now < pending.request.deadline, apply(pending) {
                snapshots = engine.gridPositionSnapshots()
            }
        }
        guard model.availability == .available, changed else { return }

        if inserted, snapshots.indices.contains(engine.currentCursorIndex - 1) {
            let index = engine.currentCursorIndex - 1
            if HomophoneCorrectionValidator.triggerPunctuations.contains(snapshots[index].currentValue) {
                let segment = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
                    positions: makePositions(from: snapshots), punctuationGridIndex: index,
                    alreadyCorrectedUpTo: correctedUpToIndex)
                correctedUpToIndex = max(correctedUpToIndex, index + 1)
                if let segment, Signature(segment.positions) != lastIdleSignature {
                    startRequest(segment, fromIdle: false, canApply: canApply,
                                 onSuggestion: onSuggestion, onApply: onApply)
                }
                return
            }
        }

        let positions = makePositions(from: snapshots)
        guard let segment = HomophoneCorrectionValidator.extractTrailingSegment(
            positions: positions, alreadyCorrectedUpTo: correctedUpToIndex)
        else { return }
        let signature = Signature(segment.positions)
        guard signature != lastIdleSignature else { return }

        let scheduledRevision = revision
        let debounce = idleDebounceNanoseconds
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounce)
            guard let self, !Task.isCancelled, self.revision == scheduledRevision,
                self.isEnabledProvider(), self.engine.isReadingBufferEmpty,
                self.engine.isBopomofoMode, canApply(),
                self.makePositions(from: self.engine.gridPositionSnapshots()) == positions
            else { return }
            self.idleTask = nil
            self.lastIdleSignature = signature
            self.startRequest(segment, fromIdle: true, canApply: canApply,
                              onSuggestion: onSuggestion, onApply: onApply)
        }
    }

    private func cancelInference() {
        requestID &+= 1
        inferenceTask?.cancel()
        timeoutTask?.cancel()
        inferenceTask = nil
        timeoutTask = nil
    }

    private func startRequest(
        _ segment: HomophoneSegment,
        fromIdle: Bool,
        canApply: @escaping @MainActor () -> Bool,
        onSuggestion: @escaping @MainActor (String) -> Bool,
        onApply: @escaping @MainActor (InputState.Inputting) -> Void
    ) {
        cancelInference()
        pendingCorrection = nil
        let id = requestID
        let timeout = timeoutNanoseconds
        let started = ContinuousClock.now
        let request = Request(
            segment: segment, revision: revision, cursor: engine.currentCursorIndex, fromIdle: fromIdle,
            deadline: started.advanced(by: .nanoseconds(Int64(clamping: timeout))),
            canApply: canApply, onApply: onApply, onSuggestion: onSuggestion)
        let input = HomophoneCorrectionRequest(text: segment.text, readings: segment.readings)
        Self.logger.info("correction started idle=\(fromIdle, privacy: .public)")
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard let self, !Task.isCancelled, self.requestID == id else { return }
            self.cancelInference()
            Self.logger.info("correction timed out")
        }
        inferenceTask = Task { @MainActor [weak self, model] in
            let response = try? await model.correct(input)
            guard let self, !Task.isCancelled, self.requestID == id else { return }
            defer {
                if self.requestID == id { self.inferenceTask = nil }
            }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            let ended = ContinuousClock.now
            guard ended < request.deadline, let response else { return }
            let elapsed = started.duration(to: ended).components
            let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            Self.logger.info("correction responded elapsedMs=\(milliseconds, privacy: .public)")
            await self.receive(response, for: request)
        }
    }

    private func receive(_ text: String, for request: Request) async {
        guard isEnabledProvider(), engine.isBopomofoMode, request.canApply(),
            segmentMatches(request.segment)
        else { return }
        let modelPlan = HomophoneCorrectionValidator.plan(
            segment: request.segment, correctedText: text,
            candidateReadings: engine.candidateReadings,
            candidateValues: engine.validCandidateValues,
            standardKeys: engine.standardKeys)
        let plan: HomophoneCorrectionPlan
        if let modelPlan {
            plan = modelPlan
        } else {
            guard engine.isReadingBufferEmpty, isUnchanged(request),
                request.segment.positions.contains(where: HomophoneCorrectionValidator.isEnglishPosition)
            else { return }
            let words = await Self.englishWords.value
            guard !Task.isCancelled, ContinuousClock.now < request.deadline,
                isEnabledProvider(), engine.isBopomofoMode, request.canApply(),
                let fallback = HomophoneCorrectionValidator.spellingPlan(
                    segment: request.segment, containsWord: { words.contains($0[...]) })
            else { return }
            plan = fallback
        }
        let result = Result(request: request, plan: plan)
        switch plan.tier {
        case .automatic:
            if !engine.isReadingBufferEmpty {
                pendingCorrection = result
                Self.logger.info("correction deferred")
            } else {
                _ = apply(result)
            }
        case .suggestion:
            guard engine.isReadingBufferEmpty, isUnchanged(request),
                engine.applyAIReplacements(plan.replacements, previewOnly: true),
                request.onSuggestion(plan.correctedText)
            else { return }
            suggestion = result
            Self.logger.info("correction suggestion shown")
        }
    }

    private func isUnchanged(_ request: Request) -> Bool {
        revision == request.revision && engine.currentCursorIndex == request.cursor
            && engine.gridPositionSnapshots() == lastSnapshots && segmentMatches(request.segment)
    }

    private func segmentMatches(_ segment: HomophoneSegment) -> Bool {
        guard let start = segment.positions.first?.gridIndex, start >= 0 else { return false }
        let snapshots = engine.gridPositionSnapshots()
        let end = start + segment.positions.count
        guard end <= snapshots.count else { return false }
        return makePositions(from: Array(snapshots[start..<end])) == segment.positions
    }

    @discardableResult
    private func apply(_ result: Result) -> Bool {
        let request = result.request
        let plan = result.plan
        guard isEnabledProvider(), engine.isBopomofoMode, engine.isReadingBufferEmpty,
            request.canApply(), segmentMatches(request.segment),
            engine.applyAIReplacements(plan.replacements, previewOnly: false),
            let state = engine.buildInputtingState()
        else {
            Self.logger.info("correction rejected")
            return false
        }
        revision &+= 1
        userSelectedIndices = Set(userSelectedIndices.map(plan.remap))
        correctedUpToIndex = plan.remap(correctedUpToIndex)
        lastSnapshots = engine.gridPositionSnapshots()
        lastKnownReadings = lastSnapshots.map(\.reading)
        if request.fromIdle, let first = request.segment.positions.first?.gridIndex {
            let end = plan.remap(first + request.segment.positions.count)
            if first < end, end <= lastSnapshots.count {
                lastIdleSignature = Signature(makePositions(from: Array(lastSnapshots[first..<end])))
            }
        }
        request.onApply(state)
        Self.logger.info("correction applied")
        return true
    }

    private func makePositions(from snapshots: [HomophonePositionSnapshot]) -> [HomophonePosition] {
        snapshots.map { snapshot in
            HomophonePosition(
                gridIndex: snapshot.gridIndex, reading: snapshot.reading, currentValue: snapshot.currentValue,
                isOverridden: snapshot.isOverridden,
                isUserSelected: userSelectedIndices.contains(snapshot.gridIndex),
                isSingleCodePointPerReading: snapshot.isSingleCodePointPerReading,
                isUserPhrase: snapshot.isUserPhrase,
                nodeRange: snapshot.nodeStartIndex..<(snapshot.nodeStartIndex + snapshot.nodeSpanningLength))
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

}
