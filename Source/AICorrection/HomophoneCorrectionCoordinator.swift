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

/// 正在進行裝置端 AI 分析的組字區段範圍與觸發方式。
struct AICorrectionAnalysisScope: Equatable, Sendable {
    let utf16Range: NSRange
    let isManual: Bool
}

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
    var isLearned: Bool = false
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
    /// 依讀音列出相近的整句。讀音為空字串的位置沿用原文。
    func sentenceCandidates(readings: [String], values: [String], limit: Int) -> [String]
    func applyAIReplacements(_ replacements: [HomophoneReplacement], previewOnly: Bool) -> Bool
    /// 使用者採納了最近一次套用的修改。
    func confirmAppliedReplacements()
    func buildInputtingState() -> InputState.Inputting?
}

extension HomophoneCorrectionEngine {
    func confirmAppliedReplacements() {}
    func sentenceCandidates(readings: [String], values: [String], limit: Int) -> [String] { [] }
}

/// 正式環境中將 KeyHandler 包裝為 HomophoneCorrectionEngine 的橋接層。
@MainActor
final class KeyHandlerHomophoneEngine: HomophoneCorrectionEngine {
    private let keyHandler: KeyHandler
    private var similarReadingsCache: [String: [String]] = [:]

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
                isUserPhrase: snapshot.isUserPhrase,
                isLearned: snapshot.isLearned)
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

    func sentenceCandidates(readings: [String], values: [String], limit: Int) -> [String] {
        let similarReadings = readings.map { reading -> [String] in
            guard !reading.isEmpty else { return [] }
            // 鍵盤配置改變時，相鄰鍵的判斷也會改變。
            let cacheKey = reading + "|" + (standardKeys(for: reading) ?? "")
            if let cached = similarReadingsCache[cacheKey] { return cached }
            let similar = HomophoneCandidateSelection.similarReadings(
                to: reading, standardKeys: standardKeys)
            similarReadingsCache[cacheKey] = similar
            return similar
        }
        return keyHandler.aiSentenceCandidates(
            readings: readings, values: values, similarReadings: similarReadings, limit: limit)
    }

    func applyAIReplacements(_ replacements: [HomophoneReplacement], previewOnly: Bool) -> Bool {
        keyHandler.applyAIReplacements(replacements.map { edit in
            KeyHandlerAIReplacement(
                startIndex: edit.startIndex, originalReadings: edit.originalReadings,
                originalValues: edit.originalValues, replacementReadings: edit.nodes.map(\.readings),
                replacementValues: edit.nodes.map(\.value))
        }, previewOnly: previewOnly)
    }

    func confirmAppliedReplacements() {
        keyHandler.confirmAppliedAIReplacements()
    }

    func buildInputtingState() -> InputState.Inputting? {
        keyHandler.buildInputtingState() as? InputState.Inputting
    }
}

/// 協調裝置端校正、組字版本與採納流程。
@MainActor
final class HomophoneCorrectionCoordinator {
    nonisolated static let defaultManualTimeoutNanoseconds: UInt64 = 3_000_000_000
    nonisolated static let defaultIdleDebounceNanoseconds: UInt64 = 600_000_000
    /// 建議顯示這麼久仍未處理，就視為不採納。
    nonisolated static let defaultSuggestionLifetimeNanoseconds: UInt64 = 10_000_000_000

    enum ManualCorrectionOutcome: Equatable, Sendable {
        case applied
        case suggestionShown
        case noChange
        case timedOut
        case unavailable
    }

    nonisolated static func timeoutNanoseconds(forCharacterCount count: Int) -> UInt64 {
        count <= 16 ? 1_800_000_000 : 2_500_000_000
    }

    /// 計算指定待校對區段在完整組字位置序列中的 UTF-16 字元範圍。
    nonisolated static func analysisUTF16Range(
        for segment: HomophoneSegment,
        in positions: [HomophonePosition]
    ) -> NSRange? {
        guard let firstGridIndex = segment.positions.first?.gridIndex,
            firstGridIndex >= 0,
            firstGridIndex + segment.positions.count <= positions.count
        else { return nil }
        let location = positions[0..<firstGridIndex].reduce(0) { $0 + $1.currentValue.utf16.count }
        let length = segment.positions.reduce(0) { $0 + $1.currentValue.utf16.count }
        guard length > 0 else { return nil }
        return NSRange(location: location, length: length)
    }

    private static let logger = Logger(
        subsystem: "com.archcross.inputmethod.Attune", category: "AICorrection")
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
        /// 輪到檢查時才取得最新的文字，因此等待中的請求以格線位置與讀音辨認。
        var segment: HomophoneSegment
        let fromIdle: Bool
        let isManual: Bool
        let canApply: @MainActor () -> Bool
        let onApply: @MainActor (InputState.Inputting) -> Void
        let onSuggestion: @MainActor (String) -> Bool
        let onOutcome: @MainActor (ManualCorrectionOutcome) -> Void
        var protectedTerms: [String] = []

        var range: Range<Int> {
            let start = segment.positions.first?.gridIndex ?? 0
            return start..<(start + segment.positions.count)
        }
    }

    private struct Result {
        let id = UUID()
        let request: Request
        let plan: HomophoneCorrectionPlan
    }

    private let model: any HomophoneCorrectionModel
    private let engine: any HomophoneCorrectionEngine
    private let timeoutNanoseconds: UInt64?
    private let idleDebounceNanoseconds: UInt64
    private let suggestionLifetimeNanoseconds: UInt64
    private let isEnabledProvider: () -> Bool
    private let protectedTermsProvider: () -> [String]
    private let onSuggestionDismissed: @MainActor () -> Void
    private let onAnalysisStateChanged: @MainActor (AICorrectionAnalysisScope?) -> Void
    private let onSuggestionMarksChanged: @MainActor ([NSRange]) -> Void

    private var requestID: UInt64 = 0
    private var inferenceTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var activeRequest: Request?
    /// 前一段還在檢查時，後面打完的句段依序等待。
    private var waitingRequests: [Request] = []
    private var pendingCorrections: [Result] = []
    /// 等待採納的建議。畫面一次只顯示最早的一個，處理完才輪到下一個。
    private var suggestions: [Result] = [] {
        didSet { restartSuggestionTimerIfNeeded() }
    }
    private var displayedSuggestionID: UUID?
    private var suggestionTimer: Task<Void, Never>?
    private var suggestionMarks: [NSRange] = []
    private var activeAnalysisScope: AICorrectionAnalysisScope?
    private var userSelectedIndices: Set<Int> = []
    private var correctedUpToIndex = 0
    private var lastKnownReadings: [String] = []
    private var lastSnapshots: [HomophonePositionSnapshot] = []
    private var lastIdleSignature: Signature?

    init(
        model: any HomophoneCorrectionModel,
        engine: any HomophoneCorrectionEngine,
        timeoutNanoseconds: UInt64? = nil,
        idleDebounceNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultIdleDebounceNanoseconds,
        suggestionLifetimeNanoseconds: UInt64 = HomophoneCorrectionCoordinator.defaultSuggestionLifetimeNanoseconds,
        isEnabledProvider: @escaping () -> Bool = { Preferences.aiHomophoneCorrectionEnabled },
        protectedTermsProvider: @escaping () -> [String] = { Preferences.aiProtectedTerms },
        onSuggestionDismissed: @escaping @MainActor () -> Void = {},
        onAnalysisStateChanged: @escaping @MainActor (AICorrectionAnalysisScope?) -> Void = { _ in },
        onSuggestionMarksChanged: @escaping @MainActor ([NSRange]) -> Void = { _ in }
    ) {
        self.model = model
        self.engine = engine
        self.timeoutNanoseconds = timeoutNanoseconds
        self.idleDebounceNanoseconds = idleDebounceNanoseconds
        self.suggestionLifetimeNanoseconds = suggestionLifetimeNanoseconds
        self.isEnabledProvider = isEnabledProvider
        self.protectedTermsProvider = protectedTermsProvider
        self.onSuggestionDismissed = onSuggestionDismissed
        self.onAnalysisStateChanged = onAnalysisStateChanged
        self.onSuggestionMarksChanged = onSuggestionMarksChanged
    }

    deinit {
        inferenceTask?.cancel()
        timeoutTask?.cancel()
        idleTask?.cancel()
        suggestionTimer?.cancel()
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
        waitingRequests.removeAll()
        pendingCorrections.removeAll()
        cancelInference()
        dismissSuggestions()
    }

    /// 每個實際按鍵都重新計算停頓時間。進行中的檢查與等待採納的建議不受影響。
    func beginInput() {
        idleTask?.cancel()
        idleTask = nil
    }

    /// 從建議輪到顯示時開始計時，繼續打字不會重新計算。
    private func restartSuggestionTimerIfNeeded() {
        guard displayedSuggestionID != suggestions.first?.id else { return }
        displayedSuggestionID = suggestions.first?.id
        suggestionTimer?.cancel()
        suggestionTimer = nil
        guard let id = displayedSuggestionID else { return }
        let lifetime = suggestionLifetimeNanoseconds
        suggestionTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: lifetime)
            guard let self, !Task.isCancelled, self.suggestions.first?.id == id else { return }
            guard self.suggestions.count > 1 else {
                self.dismissSuggestions()
                return
            }
            self.suggestions.removeFirst()
            self.refreshSuggestions()
        }
    }

    private func dismissSuggestions() {
        guard !suggestions.isEmpty else { return }
        suggestions.removeAll()
        updateSuggestionMarks()
        onSuggestionDismissed()
    }

    /// 移除原文已經改變的建議，並在目前游標位置重新顯示最早的一個。
    private func refreshSuggestions() {
        guard !suggestions.isEmpty else { return }
        suggestions.removeAll { !$0.request.canApply() || !segmentMatches($0.request.segment) }
        updateSuggestionMarks()
        if let current = suggestions.first {
            _ = current.request.onSuggestion(current.plan.correctedText)
        } else {
            onSuggestionDismissed()
        }
    }

    private func updateSuggestionMarks() {
        let indices = Set(suggestions.flatMap(\.plan.markedIndices))
        var marks: [NSRange] = []
        if !indices.isEmpty {
            var location = 0
            for (index, snapshot) in engine.gridPositionSnapshots().enumerated() {
                let length = snapshot.currentValue.utf16.count
                if indices.contains(index) {
                    if let last = marks.last, NSMaxRange(last) == location {
                        marks[marks.count - 1].length += length
                    } else {
                        marks.append(NSRange(location: location, length: length))
                    }
                }
                location += length
            }
        }
        guard marks != suggestionMarks else { return }
        suggestionMarks = marks
        onSuggestionMarksChanged(marks)
    }

    /// 由控制器確認面板與宿主欄位後攔截按鍵。
    func handleSuggestionKey(_ action: AICorrectionSuggestionKeyAction) -> Bool {
        guard let current = suggestions.first, engine.isReadingBufferEmpty else { return false }
        guard isEnabledProvider(), engine.isBopomofoMode,
            current.request.canApply(), segmentMatches(current.request.segment)
        else {
            dismissSuggestions()
            return false
        }

        guard action != .passThrough else {
            dismissSuggestions()
            return false
        }
        suggestions.removeFirst()
        updateSuggestionMarks()
        if suggestions.isEmpty { onSuggestionDismissed() }
        guard action == .accept else {
            refreshSuggestions()
            return true
        }
        guard apply(current) else {
            refreshSuggestions()
            return false
        }
        engine.confirmAppliedReplacements()
        return true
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
        if let activeRequest, !segmentMatches(activeRequest.segment) {
            cancelInference()
            startNextRequest()
        }

        let pending = pendingCorrections
        pendingCorrections.removeAll()
        for result in pending where apply(result) {
            snapshots = engine.gridPositionSnapshots()
        }
        refreshSuggestions()
        guard model.availability == .available, changed else { return }

        let protectedTerms = protectedTermsProvider()
        if inserted, snapshots.indices.contains(engine.currentCursorIndex - 1) {
            let index = engine.currentCursorIndex - 1
            let positions = makePositions(from: snapshots)
            if HomophoneCorrectionValidator.isCorrectionBoundary(positions, at: index) {
                let segment = HomophoneCorrectionValidator.extractSegmentBeforePunctuation(
                    positions: positions, punctuationGridIndex: index,
                    alreadyCorrectedUpTo: correctedUpToIndex,
                    protectedTerms: protectedTerms)
                correctedUpToIndex = max(correctedUpToIndex, index + 1)
                if let segment, Signature(segment.positions) != lastIdleSignature {
                    let sentence = HomophoneSegment(positions: segment.positions + [positions[index]])
                    enqueue(Request(
                        segment: sentence, fromIdle: false, isManual: false, canApply: canApply,
                        onApply: onApply, onSuggestion: onSuggestion, onOutcome: { _ in }))
                }
                return
            }
        }

        let positions = makePositions(from: snapshots)
        guard let segment = HomophoneCorrectionValidator.extractTrailingSegment(
            positions: positions, alreadyCorrectedUpTo: correctedUpToIndex,
            protectedTerms: protectedTerms)
        else { return }
        let signature = Signature(segment.positions)
        guard signature != lastIdleSignature else { return }

        let debounce = idleDebounceNanoseconds
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounce)
            guard let self, !Task.isCancelled, self.isEnabledProvider(),
                self.engine.isReadingBufferEmpty, self.engine.isBopomofoMode, canApply(),
                self.makePositions(from: self.engine.gridPositionSnapshots()) == positions
            else { return }
            self.idleTask = nil
            self.lastIdleSignature = signature
            self.enqueue(Request(
                segment: segment, fromIdle: true, isManual: false, canApply: canApply,
                onApply: onApply, onSuggestion: onSuggestion, onOutcome: { _ in }))
        }
    }

    /// 模式 C 手動熱鍵觸發整段組字區校對。
    @discardableResult
    func triggerManualCorrection(
        isInputtingState: Bool,
        canApply: @escaping @MainActor () -> Bool = { true },
        onSuggestion: @escaping @MainActor (String) -> Bool = { _ in false },
        onApply: @escaping @MainActor (InputState.Inputting) -> Void,
        onOutcome: @escaping @MainActor (ManualCorrectionOutcome) -> Void = { _ in }
    ) -> Bool {
        guard isInputtingState, engine.isBopomofoMode, isEnabledProvider(),
            engine.isReadingBufferEmpty, canApply()
        else { return false }
        guard model.availability == .available else {
            onOutcome(.unavailable)
            return false
        }

        let snapshots = engine.gridPositionSnapshots()
        lastSnapshots = snapshots
        syncTracking(with: snapshots.map(\.reading))
        guard let segment = HomophoneCorrectionValidator.extractManualSegment(
            positions: makePositions(from: snapshots), protectedTerms: protectedTermsProvider())
        else {
            onOutcome(.noChange)
            return false
        }

        // 手動校對涵蓋整個組字區，取代其他檢查與建議。
        beginInput()
        waitingRequests.removeAll()
        pendingCorrections.removeAll()
        cancelInference(notifyEnded: false)
        dismissSuggestions()
        enqueue(Request(
            segment: segment, fromIdle: false, isManual: true, canApply: canApply,
            onApply: onApply, onSuggestion: onSuggestion, onOutcome: onOutcome))
        return true
    }

    private func setActiveAnalysisScope(_ scope: AICorrectionAnalysisScope?) {
        guard activeAnalysisScope != scope else { return }
        activeAnalysisScope = scope
        onAnalysisStateChanged(scope)
    }

    private func cancelInference(notifyEnded: Bool = true) {
        requestID &+= 1
        inferenceTask?.cancel()
        timeoutTask?.cancel()
        inferenceTask = nil
        timeoutTask = nil
        activeRequest = nil
        if notifyEnded {
            setActiveAnalysisScope(nil)
        }
    }

    /// 新的句段涵蓋舊的就取代它，其餘排在後面，繼續打字不會中斷前一段的檢查。
    private func enqueue(_ request: Request) {
        func replaces(_ other: Request) -> Bool {
            request.range.lowerBound <= other.range.lowerBound
                && request.range.upperBound >= other.range.upperBound
        }
        waitingRequests.removeAll(where: replaces)
        if let activeRequest, replaces(activeRequest) {
            cancelInference(notifyEnded: false)
        }
        waitingRequests.append(request)
        startNextRequest()
    }

    private func startNextRequest() {
        guard activeRequest == nil else { return }
        while !waitingRequests.isEmpty {
            if start(waitingRequests.removeFirst()) { return }
        }
        setActiveAnalysisScope(nil)
    }

    private func start(_ waiting: Request) -> Bool {
        let positions = makePositions(from: engine.gridPositionSnapshots())
        guard isEnabledProvider(), engine.isBopomofoMode, waiting.canApply(),
            waiting.range.upperBound <= positions.count,
            positions[waiting.range].map(\.reading) == waiting.segment.readings
        else { return false }
        // 等待期間前一段的校正可能改過其中的字，以目前的文字檢查。
        var request = waiting
        request.segment = HomophoneSegment(positions: Array(positions[waiting.range]))
        request.protectedTerms = protectedTermsProvider()
        let segment = request.segment
        let protectedTerms = request.protectedTerms

        requestID &+= 1
        let id = requestID
        activeRequest = request
        setActiveAnalysisScope(Self.analysisUTF16Range(for: segment, in: positions).map {
            AICorrectionAnalysisScope(utf16Range: $0, isManual: request.isManual)
        })
        let timeout =
            timeoutNanoseconds
            ?? (request.isManual
                ? Self.defaultManualTimeoutNanoseconds
                : Self.timeoutNanoseconds(forCharacterCount: segment.positions.count))
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .nanoseconds(Int64(clamping: timeout)))
        let input = HomophoneCorrectionRequest(
            text: segment.text, readings: segment.readings,
            editableEnglishWords: HomophoneCorrectionValidator.editableEnglishWords(
                in: segment, protectedTerms: protectedTerms),
            precedingContext: HomophoneCorrectionValidator.extractPrecedingContext(
                positions: positions, before: request.range.lowerBound),
            protectedTerms: protectedTerms)
        Self.logger.info("correction started idle=\(request.fromIdle, privacy: .public) manual=\(request.isManual, privacy: .public)")
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard let self, !Task.isCancelled, self.requestID == id else { return }
            self.cancelInference(notifyEnded: false)
            Self.logger.info("correction timed out")
            request.onOutcome(.timedOut)
            self.startNextRequest()
        }
        let options = selectableSentences(for: segment, protectedTerms: protectedTerms)
        inferenceTask = Task { @MainActor [weak self, model] in
            let response = try? await Self.resolve(input, options: options, model: model)
            guard let self, !Task.isCancelled, self.requestID == id else { return }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            self.inferenceTask = nil
            self.activeRequest = nil
            let ended = ContinuousClock.now
            let elapsed = started.duration(to: ended).components
            let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            Self.logger.info("correction responded elapsedMs=\(milliseconds, privacy: .public)")
            if ended >= deadline {
                request.onOutcome(.timedOut)
            } else if let response {
                self.receive(response, for: request)
            } else {
                request.onOutcome(.noChange)
            }
            self.startNextRequest()
        }
        return true
    }

    private struct Response: Sendable {
        let text: String
        /// 由讀音相近的候選句挑出的結果。`nil` 表示由模型改寫。
        let selection: HomophoneCandidateSelection.Decision?
    }

    private struct SelectionOptions: Sendable {
        /// 一次列出讓模型挑選的句子，包含原句。
        var sentences: [String] = []
        /// 挑選後仍維持原句時，逐一與原句比較的句子。
        var wordForming: [String] = []
    }

    private func selectableSentences(
        for segment: HomophoneSegment, protectedTerms: [String]
    ) -> SelectionOptions {
        let editable = HomophoneCorrectionValidator.editableHanPositions(
            in: segment, protectedTerms: protectedTerms)
        guard editable.contains(true) else { return SelectionOptions() }
        let ranked = engine.sentenceCandidates(
            readings: zip(segment.readings, editable).map { $1 ? $0 : "" },
            values: segment.positions.map(\.currentValue),
            limit: HomophoneCandidateSelection.searchLimit)
        func isApplicable(_ text: String) -> Bool {
            makePlan(for: segment, text: text, protectedTerms: protectedTerms, allowsMeaningChange: true) != nil
        }
        return SelectionOptions(
            sentences: HomophoneCandidateSelection.sentences(
                original: segment.text, ranked: ranked, isApplicable: isApplicable),
            wordForming: HomophoneCandidateSelection.wordFormingSentences(
                segment: segment, ranked: ranked, candidateValues: engine.validCandidateValues,
                isApplicable: isApplicable))
    }

    /// 先由候選句挑選中文，再以改寫處理候選句無法涵蓋的英文拼字、漏字與標點。
    private static func resolve(
        _ input: HomophoneCorrectionRequest, options: SelectionOptions, model: any HomophoneCorrectionModel
    ) async throws -> Response {
        let sentences = options.sentences
        var decision: HomophoneCandidateSelection.Decision?
        if !sentences.isEmpty {
            func choose(_ options: [String]) async throws -> String? {
                let lines = options.map { input.precedingContext + $0 }
                return try await model.chooseSentence(from: lines).map { options[$0] }
            }
            // 模型偏好固定位置的選項，因此以相反順序再問一次。
            let first = try await choose(sentences)
            try Task.checkCancellation()
            let second = try await choose(sentences.reversed())
            try Task.checkCancellation()
            let vote = HomophoneCandidateSelection.decide(
                original: input.text, sentences: sentences, first: first, second: second)
            decision = vote
            let finalists = HomophoneCandidateSelection.runoff(
                original: input.text, decision: vote, first: first, second: second)
            if !finalists.isEmpty, let winner = try await choose(finalists) {
                decision = .init(text: winner, isConfident: false)
            }
            try Task.checkCancellation()
            if decision?.text == input.text {
                // 兩種順序都勝過原句才採用，而且只作為建議。
                for sentence in options.wordForming {
                    guard try await choose([input.text, sentence]) == sentence,
                        try await choose([sentence, input.text]) == sentence
                    else { continue }
                    decision = .init(text: sentence, isConfident: false)
                    break
                }
                try Task.checkCancellation()
            }
        }
        guard let decision, decision.text != input.text else {
            let rewrite = try await model.correct(input)
            return Response(
                text: HomophoneCandidateSelection.restoringOriginalForms(in: rewrite, original: input.text),
                selection: nil)
        }
        guard !input.editableEnglishWords.isEmpty else {
            return Response(text: decision.text, selection: decision)
        }
        let rewrite = try? await model.correct(
            HomophoneCorrectionRequest(
                text: decision.text, readings: input.readings,
                editableEnglishWords: input.editableEnglishWords,
                precedingContext: input.precedingContext, protectedTerms: input.protectedTerms))
        let text = rewrite.map {
            HomophoneCandidateSelection.replacingEnglishWords(in: decision.text, from: $0)
        }
        return Response(text: text ?? decision.text, selection: decision)
    }

    private func makePlan(
        for segment: HomophoneSegment, text: String, protectedTerms: [String], allowsMeaningChange: Bool
    ) -> HomophoneCorrectionPlan? {
        HomophoneCorrectionValidator.plan(
            segment: segment, correctedText: text, protectedTerms: protectedTerms,
            allowsMeaningChange: allowsMeaningChange,
            candidateReadings: engine.candidateReadings,
            candidateValues: engine.validCandidateValues,
            standardKeys: engine.standardKeys)
    }

    private func receive(_ response: Response, for request: Request) {
        let text = response.text
        guard isEnabledProvider(), engine.isBopomofoMode, request.canApply(),
            segmentMatches(request.segment)
        else {
            request.onOutcome(.noChange)
            return
        }
        guard var plan = makePlan(
            for: request.segment, text: text, protectedTerms: request.protectedTerms,
            allowsMeaningChange: response.selection != nil)
        else {
            request.onOutcome(.noChange)
            return
        }
        if let selection = response.selection,
            HomophoneCandidateSelection.needsConsent(original: request.segment.text, decision: selection)
                || HomophoneCorrectionValidator.changesMeaning(
                    from: request.segment.text, to: selection.text)
        {
            plan = plan.requiringConsent
        }
        // 使用者教過的字只提出建議，不自動改掉。
        let learned = Set(request.segment.positions.filter(\.isLearned).map(\.gridIndex))
        if plan.replacements.contains(where: { !learned.isDisjoint(with: $0.startIndex..<$0.endIndex) }) {
            plan = plan.requiringConsent
        }
        let result = Result(request: request, plan: plan)
        switch plan.tier {
        case .automatic:
            if !engine.isReadingBufferEmpty {
                pendingCorrections.append(result)
                Self.logger.info("correction deferred")
                request.onOutcome(.noChange)
            } else if apply(result) {
                request.onOutcome(.applied)
            } else {
                request.onOutcome(.noChange)
            }
        case .suggestion:
            var preview = result
            if !engine.applyAIReplacements(plan.replacements, previewOnly: true) {
                guard plan.hasInsertion, let spelling = HomophoneCorrectionValidator.spellingPlan(
                    segment: request.segment, correctedText: text,
                    protectedTerms: request.protectedTerms),
                    engine.applyAIReplacements(spelling.replacements, previewOnly: true)
                else {
                    request.onOutcome(.noChange)
                    return
                }
                preview = Result(request: request, plan: spelling)
            }
            // 同一段重新檢查過時，以看過較完整句子的結果為準。
            suggestions.removeAll { $0.request.range.overlaps(request.range) }
            suggestions.append(preview)
            if suggestions.count > 1 {
                refreshSuggestions()
            } else if request.onSuggestion(preview.plan.correctedText) {
                updateSuggestionMarks()
            } else {
                dismissSuggestions()
                request.onOutcome(.noChange)
                return
            }
            Self.logger.info("correction suggestion shown")
            request.onOutcome(.suggestionShown)
        }
    }

    private func segmentMatches(_ segment: HomophoneSegment) -> Bool {
        guard let start = segment.positions.first?.gridIndex, start >= 0 else { return false }
        let snapshots = engine.gridPositionSnapshots()
        let end = start + segment.positions.count
        guard end <= snapshots.count else { return false }
        // 後面接著打字時，同樣的文字可能改由不同長度的詞組成，不影響原本的修改。
        func identity(_ position: HomophonePosition) -> HomophonePosition {
            var position = position
            position.nodeRange = nil
            position.isLearned = false
            return position
        }
        return makePositions(from: Array(snapshots[start..<end])).map(identity)
            == segment.positions.map(identity)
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
        if plan.hasInsertion {
            userSelectedIndices = Set(userSelectedIndices.map(plan.remap))
            correctedUpToIndex = plan.remap(correctedUpToIndex)
        }
        lastSnapshots = engine.gridPositionSnapshots()
        lastKnownReadings = lastSnapshots.map(\.reading)
        if request.fromIdle, let first = request.segment.positions.first?.gridIndex {
            let end = plan.remap(first + request.segment.positions.count)
            if first < end, end <= lastSnapshots.count {
                lastIdleSignature = Signature(makePositions(from: Array(lastSnapshots[first..<end])))
            }
        }
        request.onApply(state)
        refreshSuggestions()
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
                isLearned: snapshot.isLearned,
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
