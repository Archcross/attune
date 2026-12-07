// Copyright (c) 2022 and onwards The McBopomofo Authors.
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

import CandidateKit
import Carbon
import Cocoa
import InputMethodKit
import InputSourceHelper
import NotifierUI
import OpenCCBridge
import SystemCharacterInfo
import TooltipUI
import os

extension Bool {
    fileprivate var state: NSControl.StateValue {
        self ? .on : .off
    }
}

enum AICorrectionSuggestionKeyAction {
    case accept, ignore, passThrough

    init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        let modifiers = modifierFlags.intersection([.option, .command, .shift, .control, .function])
        switch (Int(keyCode), modifiers) {
        case (kVK_Return, .option), (kVK_ANSI_KeypadEnter, .option):
            self = .accept
        case (kVK_Escape, []):
            self = .ignore
        default:
            self = .passThrough
        }
    }
}

private struct AICorrectionFieldAnchor: Equatable {
    let markedRange: NSRange
    let selectedRange: NSRange

    init(client: IMKTextInput) {
        markedRange = client.markedRange()
        selectedRange = client.selectedRange()
    }
}

private struct CandidateTextAnchorContext {
    let lineHeightRect: NSRect
    let usesVerticalText: Bool
    let compositionRect: NSRect?
    let compositionLeadingX: CGFloat
    let compositionTrailingXProvider: () -> CGFloat
}

@MainActor internal var gCurrentCandidateController: CandidateController?

extension CandidateController {
    static let horizontal = HorizontalCandidateController()
    static let vertical = VerticalCandidateController()
}

@MainActor
@objc(AttuneInputMethodController)
class AttuneInputMethodController: IMKInputController {

    private static let tooltipController = TooltipController()
    private static let modeTooltipController = TooltipController()
    private static let aiCorrectionTooltipController = TooltipController()
    private static let shiftToggleLogger = Logger(
        subsystem: "com.archcross.inputmethod.Attune", category: "ShiftToggle")

    // MARK: -

    var currentClient: Any?
    var keyHandler: KeyHandler = KeyHandler()
    var state: InputState = InputState.Empty()
    private let shiftToggleDetector = ModifierTapDetector(modifier: .shift)
    private let aiSuggestionTapDetector = ModifierTapDetector(modifier: .option)
    private var aiDefaultsObserver: NSObjectProtocol?
    private let aiSuggestionTooltipController = TooltipController()
    private let aiAnalysisWaveController = AICorrectionWaveOverlayController()
    private var aiSuggestionAnchor: AICorrectionFieldAnchor?
    private var activeAIAnalysisScope: AICorrectionAnalysisScope?
    private var isManualAICheckTooltipShowing = false
    private(set) lazy var homophoneCorrectionCoordinator = HomophoneCorrectionCoordinator(
        model: HomophoneCorrectionModelFactory.makeDefaultModel(),
        engine: KeyHandlerHomophoneEngine(keyHandler: keyHandler),
        onSuggestionDismissed: { [weak self] in self?.hideAISuggestion() },
        onAnalysisStateChanged: { [weak self] scope in self?.handleAIAnalysisStateChanged(scope) }
    )

    // Share the stored issues, so a set of issues is shown as notification only once.
    static var latestUserFileIssues: [String] = []

    // MARK: - IMKInputController methods

    override init!(server: IMKServer!, delegate: Any!, client inputClient: Any!) {
        super.init(server: server, delegate: delegate, client: inputClient)
        keyHandler.delegate = self
        aiSuggestionTooltipController.window?.ignoresMouseEvents = true
        let cancelIfDisabled: @MainActor @Sendable () -> Void = { [weak self] in
            if let self, self.currentClient != nil, !Preferences.aiHomophoneCorrectionEnabled {
                self.homophoneCorrectionCoordinator.cancelPendingCorrection()
            }
        }
        aiDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { _ in
            Task { @MainActor in cancelIfDisabled() }
        }
    }

    deinit {
        if let aiDefaultsObserver {
            NotificationCenter.default.removeObserver(aiDefaultsObserver)
        }
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "Input Method Menu")

        if Preferences.shiftKeyToggleChineseEnglishEnabled {
            let englishModeItem = menu.addItem(
                withTitle: NSLocalizedString("English Mode", comment: ""),
                action: #selector(toggleEnglishMode(_:)), keyEquivalent: "")
            englishModeItem.state = InputModeStateManager.shared.effectiveEnglishMode.state
            menu.addItem(NSMenuItem.separator())
        }

        let chineseConversionItem = menu.addItem(
            withTitle: NSLocalizedString("Convert to Simplified Chinese", comment: ""),
            action: #selector(toggleChineseConverter(_:)), keyEquivalent: "g")
        chineseConversionItem.keyEquivalentModifierMask = [.command, .control]
        chineseConversionItem.state = Preferences.chineseConversionEnabled.state

        let halfWidthPunctuationItem = menu.addItem(
            withTitle: NSLocalizedString("Use Half-Width Punctuations", comment: ""),
            action: #selector(toggleHalfWidthPunctuation(_:)), keyEquivalent: "h")
        halfWidthPunctuationItem.keyEquivalentModifierMask = [.command, .control]
        halfWidthPunctuationItem.state = Preferences.halfWidthPunctuationEnabled.state
        let associatedPhrasesItem = menu.addItem(
            withTitle: NSLocalizedString("Associated Phrases", comment: ""),
            action: #selector(toggleAssociatedPhrasesEnabled(_:)), keyEquivalent: "")
        associatedPhrasesItem.state = Preferences.associatedPhrasesEnabled.state

        let inputMode = keyHandler.inputMode

        // Only Bopomofo mode supports Bopomofo Font Annotation. If support is
        // on, ensure that the user has a way to disable it. Otherwise, only
        // show the item when it is set to show in the input menu.
        if inputMode == .bopomofo
            && (Preferences.showBopomofoFontAnnotationSupportItemInInputMenu
                || Preferences.bopomofoFontAnnotationSupportEnabled)
        {
            let bopomofoFontAnnotationSupportItem = menu.addItem(
                withTitle: NSLocalizedString("Bopomofo Font Annotation Support", comment: ""),
                action: #selector(toggleBopomofoFontAnnotationSupport(_:)), keyEquivalent: "")
            bopomofoFontAnnotationSupportItem.state =
                Preferences.bopomofoFontAnnotationSupportEnabled.state
        }

        let optionKeyPressed = NSEvent.modifierFlags.contains(.option)
        if inputMode == .bopomofo && optionKeyPressed {
            let phaseReplacementItem = menu.addItem(
                withTitle: NSLocalizedString("Use Phrase Replacement", comment: ""),
                action: #selector(togglePhraseReplacement(_:)), keyEquivalent: "")
            phaseReplacementItem.state = Preferences.phraseReplacementEnabled.state
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(
            withTitle: NSLocalizedString("User Phrases", comment: ""), action: nil,
            keyEquivalent: "")

        if inputMode == .plainBopomofo {
            if Preferences.enableUserPhrasesInPlainBopomofo {
                menu.addItem(
                    withTitle: NSLocalizedString("Edit User Phrases", comment: ""),
                    action: #selector(openUserPhrasesPlainBopomofo(_:)), keyEquivalent: "")
            }
            menu.addItem(
                withTitle: NSLocalizedString("Edit Excluded Phrases", comment: ""),
                action: #selector(openExcludedPhrasesPlainBopomofo(_:)), keyEquivalent: "")
        } else {
            menu.addItem(
                withTitle: NSLocalizedString("Edit User Phrases", comment: ""),
                action: #selector(openUserPhrases(_:)), keyEquivalent: "")
            menu.addItem(
                withTitle: NSLocalizedString("Edit Excluded Phrases", comment: ""),
                action: #selector(openExcludedPhrasesAttune(_:)), keyEquivalent: "")
            if optionKeyPressed {
                menu.addItem(
                    withTitle: NSLocalizedString("Edit Phrase Replacement Table", comment: ""),
                    action: #selector(openPhraseReplacementAttune(_:)), keyEquivalent: "")
            }
        }

        menu.addItem(
            withTitle: NSLocalizedString("Reload User Phrases", comment: ""),
            action: #selector(reloadUserPhrases(_:)), keyEquivalent: "")

        if !AttuneInputMethodController.latestUserFileIssues.isEmpty {
            // Setting menuItem.image does not work in input method menus even on macOS 26,
            // so we just use the alert emoji in the menu item title.
            let menuItem = NSMenuItem(
                title: NSLocalizedString("Show Issues in User Files ⚠️", comment: ""),
                action: #selector(showUserFileIssues(_:)), keyEquivalent: "")
            menu.addItem(menuItem)
        }

        menu.addItem(NSMenuItem.separator())

        menu.addItem(
            withTitle: NSLocalizedString("ArchCross Attune Preferences", comment: ""),
            action: #selector(showPreferences(_:)), keyEquivalent: "")
        menu.addItem(
            withTitle: NSLocalizedString("Check for Updates…", comment: ""),
            action: #selector(checkForUpdate(_:)), keyEquivalent: "")
        menu.addItem(
            withTitle: NSLocalizedString("About ArchCross Attune…", comment: ""),
            action: #selector(showAbout(_:)), keyEquivalent: "")
        return menu
    }

    // MARK: - IMKStateSetting protocol methods

    override func activateServer(_ client: Any!) {
        UserDefaults.standard.synchronize()

        // Override the keyboard layout. Use US if not set.
        (client as? IMKTextInput)?.overrideKeyboard(
            withKeyboardNamed: Preferences.basisKeyboardLayout)
        // reset the state
        currentClient = client
        shiftToggleDetector.reset()
        aiSuggestionTapDetector.reset(modifierIsDown: NSEvent.modifierFlags.contains(.option))
        _ = InputModeStateManager.shared

        keyHandler.clear()
        keyHandler.syncWithPreferences()
        homophoneCorrectionCoordinator.reset()

        (NSApp.delegate as? AppDelegate)?.checkForUpdate()
    }

    override func deactivateServer(_ client: Any!) {
        currentClient = nil
        shiftToggleDetector.reset()
        aiSuggestionTapDetector.cancel()
        isManualAICheckTooltipShowing = false
        activeAIAnalysisScope = nil
        hideAIAnalysisWave()
        AttuneInputMethodController.modeTooltipController.hide()
        AttuneInputMethodController.aiCorrectionTooltipController.hide()
        homophoneCorrectionCoordinator.reset()
        keyHandler.clear()
        self.handle(state: .Deactivated(), client: client)
        LanguageModelManager.savePersonalLearning()
    }

    override func setValue(_ value: Any!, forTag tag: Int, client: Any!) {
        shiftToggleDetector.reset()
        _ = InputModeStateManager.shared
        let newInputMode = InputMode(rawValue: value as? String ?? InputMode.bopomofo.rawValue)
        LanguageModelManager.loadDataModel(newInputMode)
        // Restore the client layout even when the internal input mode is unchanged.
        (client as? IMKTextInput)?.overrideKeyboard(
            withKeyboardNamed: Preferences.basisKeyboardLayout)
        if keyHandler.inputMode != newInputMode {
            UserDefaults.standard.synchronize()
            // Remember to override the keyboard layout again -- treat this as an activate event.
            homophoneCorrectionCoordinator.reset()
            keyHandler.clear()
            keyHandler.inputMode = newInputMode
            self.handle(state: .Empty(), client: client)
        }

        // Since setValue is called after activateServer, show user file issues here, if any.
        checkUserFileIssues()
    }

    // MARK: - IMKServerInput protocol methods

    override func commitComposition(_ client: Any!) {
        activeAIAnalysisScope = nil
        hideAIAnalysisWave()
        homophoneCorrectionCoordinator.reset()
        keyHandler.handleForceCommit(stateCallback: { newState in
            self.handle(state: newState, client: client)
        })
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        let events: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]
        return Int(events.rawValue)
    }

    override func handle(_ maybeEvent: NSEvent!, client: Any!) -> Bool {
        // nil may be passed, applefeedback://FB11472618
        guard let event = maybeEvent else {
            commitComposition(client)
            return false
        }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            aiSuggestionTapDetector.cancel()
            homophoneCorrectionCoordinator.cancelPendingCorrection()
            return false
        }
        if let client {
            if let previous = currentClient, (previous as AnyObject) !== (client as AnyObject) {
                aiSuggestionTapDetector.cancel()
                homophoneCorrectionCoordinator.reset()
            }
            currentClient = client
        }

        if event.type == .flagsChanged {
            if aiSuggestionTapDetector.handleFlagsChanged(
                keyCode: event.keyCode, modifierFlags: event.modifierFlags,
                timestamp: event.timestamp,
                canBeginTap: canHandleAISuggestion(client: client)
            ), canHandleAISuggestion(client: client),
                homophoneCorrectionCoordinator.handleSuggestionKey(.accept)
            {
                return true
            }

            if Preferences.shiftKeyToggleChineseEnglishEnabled {
                let toggled = shiftToggleDetector.handleFlagsChanged(
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp)
                Self.shiftToggleLogger.info(
                    "flagsChanged keyCode=\(event.keyCode, privacy: .public) flagsRaw=\(event.modifierFlags.rawValue, privacy: .public) timestamp=\(event.timestamp, privacy: .public) toggled=\(toggled, privacy: .public)"
                )
                if toggled {
                    toggleEnglishModeAndNotify(client: client)
                    return false
                }
            }

            if Preferences.switchInputSourceUponCommandKeyPressEnabled,
               (event.keyCode == UInt16(kVK_Command) || event.keyCode == UInt16(kVK_RightCommand)),
               event.modifierFlags.contains(.command) {
                homophoneCorrectionCoordinator.reset()
                keyHandler.clear()
                handle(state: InputState.SwitchingInputSource(sourceID: Preferences.switchInputSourceUponCommandKeyPressInputSourceID), client: client)
                return false
            }

            if state is InputState.Empty {
                return false
            }
            // Handle key up events during active input state.
            //
            // This prevents double-space from affecting the current input.
            // While macOS may normally insert a period on double space, this
            // should be suppressed when there is an active composing buffer or
            // candidate window.
            return true
        }

        if event.type == .keyDown {
            shiftToggleDetector.cancel()
            aiSuggestionTapDetector.cancel()
            hideManualAICheckTooltipIfNeeded()
            let correction = homophoneCorrectionCoordinator
            if InputModeStateManager.shared.effectiveEnglishMode {
                correction.cancelPendingCorrection()
                return false
            }
            var handledSuggestion = false
            if canHandleAISuggestion(client: client) {
                let action = AICorrectionSuggestionKeyAction(
                    keyCode: event.keyCode, modifierFlags: event.modifierFlags)
                if action != .passThrough || Self.shouldDismissAISuggestionOnKeyDown(event) {
                    if correction.handleSuggestionKey(action) {
                        return true
                    }
                    handledSuggestion = true
                }
            }
            if Self.isManualAICorrectionKeyDown(event),
                let originClient = client as? IMKTextInput,
                correction.triggerManualCorrection(
                    isInputtingState: state is InputState.Inputting,
                    canApply: { [weak self] in self?.isActiveAIClient(originClient) == true },
                    onSuggestion: { [weak self] text in
                        self?.showAISuggestion(text, client: originClient) == true
                    },
                    onApply: { [weak self] updatedState in
                        guard let self, self.isActiveAIClient(originClient) else { return }
                        self.handle(state: updatedState, client: originClient)
                        self.showAICorrectionIndicator(client: originClient)
                    },
                    onOutcome: { [weak self] outcome in
                        self?.handleManualAICorrectionOutcome(outcome, client: originClient)
                    })
            {
                if !aiAnalysisWaveController.isVisible {
                    showManualAICheckTooltip(
                        key: "AI Checking…", autoHideAfter: 3.2, isChecking: true, client: originClient)
                }
                return true
            }
            if !handledSuggestion && !canHandleAISuggestion(client: client) {
                correction.beginInput()
            }
            if let textToCommit = ShiftEnterNewlineHandler.composingTextToCommit(
                event: event,
                state: state,
                featureEnabled: Preferences.shiftEnterCommitAndNewlineEnabled,
                isEnglishMode: false
            ) {
                homophoneCorrectionCoordinator.reset()
                keyHandler.clear()
                handle(state: .Committing(poppedText: textToCommit), client: client)
                handle(state: .Empty(), client: client)
                return false
            }
        }

        if event.type == .keyUp {
            aiSuggestionTapDetector.cancel()
            if InputModeStateManager.shared.effectiveEnglishMode {
                return false
            }
        }

        if event.type == .flagsChanged {
            let functionKeyKeyboardLayoutID = Preferences.functionKeyboardLayout
            let basisKeyboardLayoutID = Preferences.basisKeyboardLayout

            if functionKeyKeyboardLayoutID == basisKeyboardLayoutID {
                return false
            }

            let includeShift = Preferences.functionKeyKeyboardLayoutOverrideIncludeShiftKey
            let notShift = NSEvent.ModifierFlags(rawValue: ~(NSEvent.ModifierFlags.shift.rawValue))
            if event.modifierFlags.contains(notShift)
                || (event.modifierFlags.contains(.shift) && includeShift)
            {
                (client as? IMKTextInput)?.overrideKeyboard(
                    withKeyboardNamed: functionKeyKeyboardLayoutID)
                return false
            }
            (client as? IMKTextInput)?.overrideKeyboard(withKeyboardNamed: basisKeyboardLayoutID)
            return false
        }

        var textFrame = NSRect.zero
        let attributes: [AnyHashable: Any]? = (client as? IMKTextInput)?.attributes(
            forCharacterIndex: 0, lineHeightRectangle: &textFrame)
        let useVerticalMode =
            (attributes?["IMKTextOrientation"] as? NSNumber)?.intValue == 0 || false
        let input = KeyHandlerInput(event: event, isVerticalMode: useVerticalMode)

        let stateBefore = state
        let result = keyHandler.handle(input: input, state: state) { newState in
            self.handle(state: newState, client: client)
        } errorCallback: {
            if Preferences.beepUponInputError {
                NSSound.beep()
            }
        }
        if event.type == .keyDown {
            if event.keyCode == UInt16(kVK_Tab),
                stateBefore is InputState.Inputting,
                state is InputState.Inputting
            {
                homophoneCorrectionCoordinator.markUserSelected(
                    atActualCursorIndex: keyHandler.actualCandidateCursorIndex)
            }
            if let originClient = client as? IMKTextInput {
                homophoneCorrectionCoordinator.handleCompositionUpdated(
                    isInputtingState: state is InputState.Inputting,
                    canApply: { [weak self] in self?.isActiveAIClient(originClient) == true },
                    onSuggestion: { [weak self] text in
                        self?.showAISuggestion(text, client: originClient) == true
                    }
                ) { [weak self] updatedState in
                    guard let self, self.isActiveAIClient(originClient) else { return }
                    self.handle(state: updatedState, client: originClient)
                    self.showAICorrectionIndicator(client: originClient)
                }
            }
        }
        return result
    }

    // MARK: - Menu Items

    @objc func toggleEnglishMode(_ sender: Any?) {
        toggleEnglishModeAndNotify(client: currentClient)
    }

    private func toggleEnglishModeAndNotify(client: Any?) {
        homophoneCorrectionCoordinator.reset()
        if !(state is InputState.Empty) {
            commitComposition(client)
            keyHandler.clear()
            handle(state: .Empty(), client: client)
        }
        let isEnglish = InputModeStateManager.shared.toggleEnglishMode()
        showModeIndicator(isEnglishMode: isEnglish, client: client)
    }

    private func cursorOrigin(for client: Any?) -> NSPoint? {
        var lineHeightRect = NSRect.zero
        if let textInput = client as? IMKTextInput {
            _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &lineHeightRect)
        }
        guard lineHeightRect != .zero && lineHeightRect.origin != .zero else {
            return nil
        }
        return lineHeightRect.origin
    }

    private func showModeIndicator(isEnglishMode: Bool, client: Any?) {
        let label = isEnglishMode ? "英" : "中"
        if let origin = cursorOrigin(for: client) {
            AttuneInputMethodController.modeTooltipController.show(
                tooltip: label, at: origin, autoHideAfter: 0.8)
        } else {
            NotifierController.notify(message: label)
        }
    }

    private func isActiveAIClient(_ client: IMKTextInput) -> Bool {
        guard let activeClient = currentClient as? IMKTextInput,
            (activeClient as AnyObject) === (client as AnyObject),
            let inputting = state as? InputState.Inputting, !inputting.composingBuffer.isEmpty,
            !InputModeStateManager.shared.effectiveEnglishMode
        else { return false }
        return true
    }

    private func canHandleAISuggestion(client: Any?) -> Bool {
        guard aiSuggestionTooltipController.window?.isVisible == true,
            Preferences.aiHomophoneCorrectionEnabled, keyHandler.inputMode == .bopomofo,
            keyHandler.isReadingBufferEmpty, let textInput = client as? IMKTextInput,
            isActiveAIClient(textInput)
        else { return false }
        return aiSuggestionAnchor == AICorrectionFieldAnchor(client: textInput)
    }

    static func isManualAICorrectionKeyDown(
        keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        let key = Int(keyCode)
        guard key == kVK_Return || key == kVK_ANSI_KeypadEnter else {
            return false
        }
        let modifiers = modifierFlags.intersection([.option, .command, .shift, .control, .function])
        return modifiers == [.option]
    }

    private static func isManualAICorrectionKeyDown(_ event: NSEvent) -> Bool {
        isManualAICorrectionKeyDown(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
    }

    private static func shouldDismissAISuggestionOnKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control])
        if !modifiers.isEmpty {
            return true
        }
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape,
            kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
            kVK_Delete, kVK_ForwardDelete:
            return true
        default:
            return false
        }
    }

    private func showAISuggestion(_ text: String, client: IMKTextInput) -> Bool {
        guard isActiveAIClient(client), let inputting = state as? InputState.Inputting else { return false }
        let anchor = AICorrectionFieldAnchor(client: client)
        if anchor.markedRange.location != NSNotFound,
            anchor.markedRange.length != inputting.composingBuffer.utf16.count
        {
            return false
        }
        guard let point = aiCursorOrigin(for: client, inputting: inputting) else { return false }
        aiSuggestionTapDetector.cancel()
        Self.aiCorrectionTooltipController.hide()
        let format = NSLocalizedString("AI suggestion: %@ (tap ⌥)", comment: "")
        aiSuggestionTooltipController.show(tooltip: String(format: format, text), at: point)
        aiSuggestionAnchor = anchor
        return aiSuggestionTooltipController.window?.isVisible == true
    }

    private func hideAISuggestion() {
        aiSuggestionTapDetector.cancel()
        aiSuggestionAnchor = nil
        aiSuggestionTooltipController.hide()
    }

    private func handleAIAnalysisStateChanged(_ scope: AICorrectionAnalysisScope?) {
        activeAIAnalysisScope = scope
        guard let scope, let client = currentClient as? IMKTextInput else {
            hideAIAnalysisWave()
            return
        }
        updateAIAnalysisWave(scope: scope, client: client)
    }

    private func updateAIAnalysisWave(scope: AICorrectionAnalysisScope, client: IMKTextInput) {
        guard isActiveAIClient(client), let inputting = state as? InputState.Inputting else {
            hideAIAnalysisWave()
            return
        }
        let bufferLength = inputting.composingBuffer.utf16.count
        guard bufferLength > 0 else {
            hideAIAnalysisWave()
            return
        }

        let tailIndex = max(0, min(bufferLength - 1, scope.utf16Range.location + max(0, scope.utf16Range.length - 1)))
        let headIndex = max(0, min(bufferLength - 1, scope.utf16Range.location))
        let cursorFallback = max(0, min(bufferLength - 1, Int(inputting.cursorIndex)))
        let anchorInfo = [tailIndex, headIndex, cursorFallback, 0]
            .compactMap { candidateTextFrameWithOrientation(at: $0, client: client) }
            .first
        guard let anchorInfo else {
            hideAIAnalysisWave()
            return
        }

        let anchorPoint = anchorInfo.rect.origin
        let screenVisibleFrame =
            NSScreen.screens.first { $0.frame.contains(anchorPoint) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame

        guard let placement = AICorrectionWaveLayout.resolvePlacement(
            utf16Range: scope.utf16Range,
            bufferUTF16Length: bufferLength,
            usesVerticalText: anchorInfo.usesVerticalText,
            screenVisibleFrame: screenVisibleFrame,
            frameProvider: { [weak self] index in
                self?.candidateTextFrame(at: index, client: client)
            }
        ) else {
            hideAIAnalysisWave()
            return
        }
        aiAnalysisWaveController.show(placement: placement)
    }

    private func hideAIAnalysisWave() {
        aiAnalysisWaveController.hide()
    }

    private func candidateTextFrameWithOrientation(
        at index: Int, client: IMKTextInput
    ) -> (rect: NSRect, usesVerticalText: Bool)? {
        var frame = NSRect.zero
        let attributes = client.attributes(forCharacterIndex: index, lineHeightRectangle: &frame)
        guard frame != .zero, frame.origin != .zero else {
            return nil
        }
        let usesVerticalText = (attributes?["IMKTextOrientation"] as? NSNumber)?.intValue == 0
        return (frame, usesVerticalText)
    }

    private func aiCursorOrigin(for client: IMKTextInput, inputting: InputState.Inputting) -> NSPoint? {
        let end = inputting.composingBuffer.utf16.count
        let cursor = min(Int(inputting.cursorIndex), end)
        for index in [cursor, max(0, cursor - 1), 0] {
            if let rect = candidateTextFrame(at: index, client: client), rect.origin != .zero {
                return NSPoint(x: index < cursor ? rect.maxX : rect.minX, y: rect.minY)
            }
        }
        return nil
    }

    private func showAICorrectionIndicator(client: Any?) {
        isManualAICheckTooltipShowing = false
        guard let client = client as? IMKTextInput, let inputting = state as? InputState.Inputting,
            let origin = aiCursorOrigin(for: client, inputting: inputting)
        else { return }
        AttuneInputMethodController.aiCorrectionTooltipController.show(
            tooltip: NSLocalizedString("AI Corrected", comment: ""),
            at: origin,
            autoHideAfter: 0.8)
    }

    private func showManualAICheckTooltip(
        key: String, autoHideAfter: TimeInterval, isChecking: Bool, client: IMKTextInput
    ) {
        guard isActiveAIClient(client), let inputting = state as? InputState.Inputting,
            let origin = aiCursorOrigin(for: client, inputting: inputting)
        else { return }
        isManualAICheckTooltipShowing = isChecking
        AttuneInputMethodController.aiCorrectionTooltipController.show(
            tooltip: NSLocalizedString(key, comment: ""),
            at: origin,
            autoHideAfter: autoHideAfter)
    }

    private func hideManualAICheckTooltipIfNeeded() {
        guard isManualAICheckTooltipShowing else { return }
        isManualAICheckTooltipShowing = false
        AttuneInputMethodController.aiCorrectionTooltipController.hide()
    }

    private func handleManualAICorrectionOutcome(
        _ outcome: HomophoneCorrectionCoordinator.ManualCorrectionOutcome,
        client: IMKTextInput
    ) {
        switch outcome {
        case .applied, .suggestionShown:
            isManualAICheckTooltipShowing = false
        case .noChange:
            showManualAICheckTooltip(
                key: "AI No Changes Needed", autoHideAfter: 0.9, isChecking: false, client: client)
        case .timedOut:
            showManualAICheckTooltip(
                key: "AI Check Timed Out", autoHideAfter: 1.0, isChecking: false, client: client)
        case .unavailable:
            hideManualAICheckTooltipIfNeeded()
        }
    }

    @objc override func showPreferences(_ sender: Any?) {
        super.showPreferences(sender)
    }

    @objc func toggleChineseConverter(_ sender: Any?) {
        let enabled = Preferences.toggleChineseConversionEnabled()
        NotifierController.notify(
            message: enabled
                ? NSLocalizedString("Chinese Conversion On", comment: "")
                : NSLocalizedString("Chinese Conversion Off", comment: ""))
        if let currentClient = currentClient {
            homophoneCorrectionCoordinator.reset()
            keyHandler.clear()
            self.handle(state: InputState.Empty(), client: currentClient)
        }
    }

    @objc func toggleHalfWidthPunctuation(_ sender: Any?) {
        let enabled = Preferences.toggleHalfWidthPunctuationEnabled()
        NotifierController.notify(
            message: enabled
                ? NSLocalizedString("Half-Width Punctuation On", comment: "")
                : NSLocalizedString("Half-Width Punctuation Off", comment: ""))
        if let currentClient = currentClient {
            homophoneCorrectionCoordinator.reset()
            keyHandler.clear()
            self.handle(state: InputState.Empty(), client: currentClient)
        }
    }

    @objc func toggleAssociatedPhrasesEnabled(_ sender: Any?) {
        _ = Preferences.toggleAssociatedPhrasesEnabled()
    }

    @objc func toggleBopomofoFontAnnotationSupport(_ sender: Any?) {
        let enabled = Preferences.toggleBopomofoFontAnnotationSupportEnabled()
        NotifierController.notify(
            message: enabled
                ? NSLocalizedString("Bopomofo Font Annotation Support On", comment: "")
                : NSLocalizedString("Bopomofo Font Annotation Support Off", comment: ""))
    }

    @objc func togglePhraseReplacement(_ sender: Any?) {
        let enabled = Preferences.togglePhraseReplacementEnabled()
        LanguageModelManager.phraseReplacementEnabled = enabled
    }

    @objc func checkForUpdate(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.checkForUpdate(forced: true)
    }

    @objc func openUserPhrases(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openUserPhrases(sender)
    }

    @objc func openUserPhrasesPlainBopomofo(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openUserPhrasesPlainBopomofo(sender)
    }

    @objc func openExcludedPhrasesPlainBopomofo(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openExcludedPhrasesPlainBopomofo(sender)
    }

    @objc func openExcludedPhrasesAttune(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openExcludedPhrasesAttune(sender)
    }

    @objc func openPhraseReplacementAttune(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.openPhraseReplacementAttune(sender)
    }

    @objc func reloadUserPhrases(_ sender: Any?) {
        LanguageModelManager.loadUserPhrases(
            enableForPlainBopomofo: Preferences.enableUserPhrasesInPlainBopomofo)
        LanguageModelManager.loadUserPhraseReplacement()

        // Empty the issues so that if there are still the same issues, a
        // notification will be shown.
        AttuneInputMethodController.latestUserFileIssues = []
        checkUserFileIssues()
    }

    @objc func showUserFileIssues(_ sender: Any?) {
        let header = NSLocalizedString(
            "Issues were found in the following user phrase files:", comment: "")
        let report =
            header + "\n\n"
            + AttuneInputMethodController.latestUserFileIssues.joined(separator: "\n")
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss.SSS"
        let dateString = formatter.string(from: now)
        let fileName = "UserFileIssues-\(dateString).txt"
        let fileURL = tempDir.appendingPathComponent(fileName)
        do {
            try report.write(to: fileURL, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open(fileURL)
        } catch {
            NSLog("Failed to write report to temporary file: \(error)")
            return
        }
    }

    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

}

// MARK: - State Handling

extension AttuneInputMethodController {

    func handle(state newState: InputState, client: Any?) {
        let previous = state
        state = newState
        if !(newState is InputState.Inputting) {
            homophoneCorrectionCoordinator.cancelPendingCorrection()
            hideAIAnalysisWave()
        }

        switch newState {
        case let newState as InputState.Deactivated:
            homophoneCorrectionCoordinator.reset()
            handle(state: newState, previous: previous, client: client)
            state = .Empty()
        case let newState as InputState.SwitchingInputSource:
            homophoneCorrectionCoordinator.reset()
            handle(state: newState, previous: previous, client: client)
            state = .Empty()
            if !InputSourceHelper.selectInputSource(withID: newState.sourceID) {
                NSLog("Unable to switch to input source: %@", newState.sourceID)
            }
        case let newState as InputState.Empty:
            homophoneCorrectionCoordinator.reset()
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.EmptyIgnoringPreviousState:
            homophoneCorrectionCoordinator.reset()
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.Committing:
            homophoneCorrectionCoordinator.reset()
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.Inputting:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.Marking:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.ChoosingCandidate:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.AssociatedPhrases:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.AssociatedPhrasesPlain:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.SelectingFeature:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.SelectingDateMacro:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.Number:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.IcuTransform:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.Big5:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.SelectingDictionary:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.ShowingCharInfo:
            handle(state: newState, previous: previous, client: client)
        case let newState as InputState.CustomMenu:
            handle(state: newState, previous: previous, client: client)
        default:
            break
        }
    }

    private func commit(text: String, client: Any!) {
        if !IsSecureEventInputEnabled() {
            keyHandler.learn(fromCommittedText: text)
        }

        func convertToSimplifiedChineseIfRequired(_ text: String) -> String {
            if !Preferences.chineseConversionEnabled {
                return text
            }
            if Preferences.chineseConversionStyle == .model {
                return text
            }
            return OpenCCBridge.shared.convertToSimplified(text) ?? ""
        }

        let buffer = convertToSimplifiedChineseIfRequired(text)
        if buffer.isEmpty {
            return
        }
        (client as? IMKTextInput)?.insertText(
            buffer, replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
    }

    private func handle(state: InputState.Deactivated, previous: InputState, client: Any?) {
        currentClient = nil

        gCurrentCandidateController?.delegate = nil
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        switch previous {
        case let previous as InputState.NotEmpty:
            commit(text: previous.composingBuffer, client: client)
        case is InputState.Big5,
            is InputState.Number,
            is InputState.IcuTransform:
            client.setMarkedText(
                "", selectionRange: NSMakeRange(0, 0), replacementRange: NSMakeRange(0, 0))
        default:
            break
        }

        // Unlike the Empty state handler, we don't call client.setMarkedText() here:
        // there's no point calling setMarkedText() with an empty string as the session
        // is being deactivated anyway, and we have found issues with how certains app
        // could not handle setMarkedText() at this point (see GitHub issue #346).
    }

    private func handle(state: InputState.Empty, previous: InputState, client: Any?) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        if let previous = previous as? InputState.NotEmpty {
            commit(text: previous.composingBuffer, client: client)
        }
        client.setMarkedText(
            "", selectionRange: NSMakeRange(0, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
    }

    private func handle(
        state: InputState.EmptyIgnoringPreviousState, previous: InputState, client: Any!
    ) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        client.setMarkedText(
            "", selectionRange: NSMakeRange(0, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
    }

    private func handle(state: InputState.Committing, previous: InputState, client: Any?) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        let poppedText = state.poppedText
        if !poppedText.isEmpty {
            commit(text: poppedText, client: client)
        }
        client.setMarkedText(
            "", selectionRange: NSMakeRange(0, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
    }

    private func handle(state: InputState.Inputting, previous: InputState, client: Any?) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        client.setMarkedText(
            state.attributedString, selectionRange: NSMakeRange(Int(state.cursorIndex), 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        if !state.tooltip.isEmpty {
            show(
                tooltip: state.tooltip, composingBuffer: state.composingBuffer,
                cursorIndex: state.cursorIndex, client: client)
        }
        if let scope = activeAIAnalysisScope, isActiveAIClient(client) {
            updateAIAnalysisWave(scope: scope, client: client)
        }
    }

    private func handle(state: InputState.Marking, previous: InputState, client: Any?) {
        gCurrentCandidateController?.visible = false
        guard let client = client as? IMKTextInput else {
            hideTooltip()
            return
        }

        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        client.setMarkedText(
            state.attributedString, selectionRange: NSMakeRange(Int(state.cursorIndex), 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))

        if state.tooltip.isEmpty {
            hideTooltip()
        } else {
            show(
                tooltip: state.tooltip, composingBuffer: state.composingBuffer,
                cursorIndex: state.markerIndex, client: client)
        }
    }

    private func handle(state: InputState.ChoosingCandidate, previous: InputState, client: Any?) {
        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }

        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        client.setMarkedText(
            state.attributedString, selectionRange: NSMakeRange(Int(state.cursorIndex), 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        show(candidateWindowWith: state, client: client)
    }

    private func handle(state: InputState.AssociatedPhrases, previous: InputState, client: Any?) {
        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }

        let previousState = state.previousState
        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        switch previousState {
        case let previousState as InputState.ChoosingCandidate:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        case let previousState as InputState.Inputting:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        default:
            break
        }
        show(candidateWindowWith: state, client: client)
    }

    private func handle(
        state: InputState.AssociatedPhrasesPlain, previous: InputState, client: Any?
    ) {
        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }
        client.setMarkedText(
            "", selectionRange: NSMakeRange(0, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        show(candidateWindowWith: state, client: client)
    }

    private func handle(state: InputState.SelectingFeature, previous: InputState, client: Any?) {
        handleStateWithSimpleCandidateWindow(state: state, previous: previous, client: client)
    }

    private func handle(state: InputState.SelectingDateMacro, previous: InputState, client: Any?) {
        handleStateWithSimpleCandidateWindow(state: state, previous: previous, client: client)
    }

    private func handleSpecialInputWithCandidateWindow(state: InputState, composingBuffer: String, candidateCount: Int, client: Any?) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        client.setMarkedText(
            composingBuffer,
            selectionRange: NSMakeRange(
                (composingBuffer as NSString).length,
                0
            ),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound)
        )
        if candidateCount > 0 {
            show(candidateWindowWith: state, client: client)
        }
    }


    private func handle(state: InputState.Number, previous: InputState, client: Any?) {
        handleSpecialInputWithCandidateWindow(state: state, composingBuffer: state.composingBuffer, candidateCount: state.candidateCount, client: client)
    }

    private func handle(state: InputState.IcuTransform, previous: InputState, client: Any?) {
        handleSpecialInputWithCandidateWindow(state: state, composingBuffer: state.composingBuffer, candidateCount: state.candidateCount, client: client)
    }

    private func handle(state: InputState.Big5, previous: InputState, client: Any?) {
        handleStateForCustomInput(
            composingBuffer: state.composingBuffer, previous: previous, client: client)
    }

    private func handle(state: InputState.SelectingDictionary, previous: InputState, client: Any?) {
        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }
        let previousState = state.previousState
        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer

        switch previousState {
        case let previousState as InputState.ChoosingCandidate:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        case let previousState as InputState.Marking:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        default:
            break
        }
        show(candidateWindowWith: state, client: client)
    }

    private func handle(state: InputState.ShowingCharInfo, previous: InputState, client: Any?) {

        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }
        let previousState = state.previousState.previousState
        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        switch previousState {
        case let previousState as InputState.ChoosingCandidate:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        case let previousState as InputState.Marking:
            client.setMarkedText(
                previousState.attributedString,
                selectionRange: NSMakeRange(Int(previousState.cursorIndex), 0),
                replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        default:
            break
        }
        show(candidateWindowWith: state, client: client)
    }

    private func handle(state: InputState.CustomMenu, previous: InputState, client: Any?) {
        hideTooltip()
        guard let client = client as? IMKTextInput else {
            gCurrentCandidateController?.visible = false
            return
        }
        show(candidateWindowWith: state, client: client)
    }
}

// MARK: -

extension AttuneInputMethodController {
    private func handleStateForCustomInput(
        composingBuffer: String, previous: InputState, client: Any?
    ) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        if let previous = previous as? InputState.NotEmpty {
            commit(text: previous.composingBuffer, client: client)
        }
        client.setMarkedText(
            composingBuffer, selectionRange: NSMakeRange(composingBuffer.utf16.count, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
    }

    private func handleStateWithSimpleCandidateWindow(
        state: InputState, previous: InputState, client: Any?
    ) {
        gCurrentCandidateController?.visible = false
        hideTooltip()

        guard let client = client as? IMKTextInput else {
            return
        }

        if let previous = previous as? InputState.NotEmpty {
            commit(text: previous.composingBuffer, client: client)
        }
        // the selection range is where the cursor is, with the length being 0 and replacement range NSNotFound,
        // i.e. the client app needs to take care of where to put this composing buffer
        client.setMarkedText(
            "", selectionRange: NSMakeRange(0, 0),
            replacementRange: NSMakeRange(NSNotFound, NSNotFound))
        show(candidateWindowWith: state, client: client)
    }

    private func show(candidateWindowWith state: InputState, client: Any!) {
        let useVerticalMode: Bool = {
            var useVerticalMode = false
            var candidates: [InputState.Candidate] = []
            switch state {
            case let state as InputState.ChoosingCandidate:
                useVerticalMode = state.useVerticalMode
                candidates = state.candidates
            case let state as InputState.AssociatedPhrasesPlain:
                useVerticalMode = state.useVerticalMode
                candidates = state.candidates
            case let state as InputState.AssociatedPhrases:
                useVerticalMode = state.useVerticalMode
                candidates = state.candidates
            case is InputState.SelectingFeature,
                is InputState.SelectingDateMacro,
                is InputState.SelectingDictionary,
                is InputState.ShowingCharInfo,
                is InputState.Number,
                is InputState.IcuTransform:
                return true
            default:
                break
            }

            if useVerticalMode == true {
                return true
            }
            // If there is a candidate which is too long, we use the vertical
            // candidate list window automatically.
            return candidates.contains { $0.displayText.count > 8 }
        }()

        gCurrentCandidateController?.delegate = nil
        gCurrentCandidateController?.visible = false

        let candidateController: CandidateController
        if useVerticalMode {
            candidateController = .vertical
        } else if Preferences.useHorizontalCandidateList {
            candidateController = .horizontal
        } else {
            candidateController = .vertical
        }
        gCurrentCandidateController = candidateController
        currentClient = client

        candidateController.tooltip =
            switch state {
            case let state as InputState.SelectingDictionary:
                String(format: NSLocalizedString("Look up %@", comment: ""), state.selectedPhrase)
            case let state as InputState.AssociatedPhrases:
                String(format: NSLocalizedString("%@…", comment: ""), state.prefixValue)
            case let state as InputState.CustomMenu:
                state.title
            default:
                ""
            }

        // set the attributes for the candidate panel (which uses NSAttributedString)
        let textSize = Preferences.candidateListTextSize

        func font(name: String?, size: CGFloat) -> NSFont {
            if let name = name {
                return NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size)
            }
            return NSFont.systemFont(ofSize: size)
        }

        let candidateKeys: String = {
            // Validation ignores surrounding whitespace, so use the same trimmed keys.
            let preferredKeys = Preferences.candidateKeys.trimmingCharacters(
                in: .whitespacesAndNewlines)
            do {
                try Preferences.validate(candidateKeys: preferredKeys)
                return preferredKeys
            } catch {
                return Preferences.defaultCandidateKeys
            }
        }()
        let keyLabels = Array(candidateKeys)
        let isAutoAssociatedPhrase = (state as? InputState.AssociatedPhrases)?.autoTriggered == true
        let usesShiftedKeys =
            state is InputState.AssociatedPhrasesPlain
            || state is InputState.Number || state is InputState.IcuTransform

        var configuration = candidateController.configuration
        configuration.allowsExpansion =
            Preferences.useExpandableCandidateWindow
            && !NSWorkspace.shared.isVoiceOverEnabled
            && !(state is InputState.Number || state is InputState.IcuTransform
                || state is InputState.SelectingDictionary)
        configuration.showsKeyLabelsAsDetails = usesShiftedKeys
        configuration.pageSize = keyLabels.count
        candidateController.apply(configuration: configuration)

        candidateController.synchronizeTheme(
            clientAppearance: NSApp.effectiveAppearance,
            clientBundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        )
        candidateController.keyLabelFont = font(
            name: Preferences.candidateKeyLabelFontName, size: textSize)
        candidateController.candidateFont = font(
            name: Preferences.candidateTextFontName, size: textSize)

        candidateController.keyLabels =
            isAutoAssociatedPhrase
            ? []
            : keyLabels.map {
                CandidateKeyLabel(
                    key: String($0),
                    displayedText: usesShiftedKeys ? "⇧ " + String($0) : String($0))
            }

        candidateController.delegate = self
        candidateController.reloadData()

        guard let textClient = client as? IMKTextInput else {
            return
        }
        let anchorContext = candidateTextAnchorContext(for: state, client: textClient)

        candidateController.show(
            near: anchorContext.lineHeightRect,
            usesVerticalText: anchorContext.usesVerticalText,
            compositionRect: anchorContext.compositionRect,
            compositionLeadingX: anchorContext.compositionLeadingX,
            compositionTrailingXProvider: anchorContext.compositionTrailingXProvider
        )
    }

    private func candidateTextAnchorContext(
        for state: InputState,
        client: IMKTextInput
    ) -> CandidateTextAnchorContext {
        var cursor = 0
        var composingBuffer: String?
        if let state = state as? InputState.NotEmpty {
            composingBuffer = state.composingBuffer
            let bufferLength = (state.composingBuffer as NSString).length
            cursor = min(Int(state.cursorIndex), bufferLength)
            if cursor == bufferLength && cursor != 0 {
                cursor -= 1
            }
        }

        var lineHeightRect = NSRect.zero
        var usesVerticalText = false
        while cursor >= 0 {
            var measuredRect = NSRect.zero
            let attributes = client.attributes(
                forCharacterIndex: cursor, lineHeightRectangle: &measuredRect)
            if measuredRect != .zero {
                lineHeightRect = measuredRect
                usesVerticalText = (attributes?["IMKTextOrientation"] as? NSNumber)?.intValue == 0
                break
            }
            cursor -= 1
        }
        if lineHeightRect == .zero {
            lineHeightRect = NSMakeRect(0.0, 0.0, 16.0, 16.0)
        }

        var compositionRect: NSRect? = usesVerticalText ? lineHeightRect : nil
        var compositionLeadingX = lineHeightRect.minX
        var compositionTrailingX = lineHeightRect.maxX
        var compositionTrailingIndex: Int?
        if let composingBuffer {
            let bufferLength = (composingBuffer as NSString).length
            if bufferLength > 0 {
                if let leadingFrame = candidateTextFrame(at: 0, client: client) {
                    compositionLeadingX = leadingFrame.minX
                    compositionRect = compositionRect?.union(leadingFrame)
                }
                compositionTrailingIndex = bufferLength - 1
                if let trailingFrame = candidateTextFrame(at: bufferLength - 1, client: client) {
                    compositionTrailingX = trailingFrame.maxX
                    compositionRect = compositionRect?.union(trailingFrame)
                }
            }
        }

        let trailingXProvider = { [weak self] in
            guard let self,
                let compositionTrailingIndex,
                let currentClient = currentClient as? IMKTextInput,
                let trailingFrame = candidateTextFrame(
                    at: compositionTrailingIndex, client: currentClient)
            else {
                return compositionTrailingX
            }
            return trailingFrame.maxX
        }
        return CandidateTextAnchorContext(
            lineHeightRect: lineHeightRect,
            usesVerticalText: usesVerticalText,
            compositionRect: compositionRect,
            compositionLeadingX: compositionLeadingX,
            compositionTrailingXProvider: trailingXProvider
        )
    }

    private func candidateTextFrame(at index: Int, client: IMKTextInput) -> NSRect? {
        var frame = NSRect.zero
        client.attributes(forCharacterIndex: index, lineHeightRectangle: &frame)
        return frame == .zero ? nil : frame
    }

    private func show(tooltip: String, composingBuffer: String, cursorIndex: UInt, client: Any!) {
        var lineHeightRect = NSMakeRect(0.0, 0.0, 16.0, 16.0)
        var cursor: Int = Int(cursorIndex)
        if cursor == composingBuffer.count && cursor != 0 {
            cursor -= 1
        }

        var isVerticalMode = false
        while lineHeightRect.origin.x == 0 && lineHeightRect.origin.y == 0 && cursor >= 0 {
            let attributes: [AnyHashable: Any]? = (client as? IMKTextInput)?.attributes(
                forCharacterIndex: cursor, lineHeightRectangle: &lineHeightRect)
            let useVerticalMode =
                (attributes?["IMKTextOrientation"] as? NSNumber)?.intValue == 0 || false
            isVerticalMode = isVerticalMode || useVerticalMode
            cursor -= 1
        }

        // Make sure that tooltip hovers next to the vertical text.
        if isVerticalMode && lineHeightRect.size.height > 0 {
            lineHeightRect.origin.x += (lineHeightRect.size.width + 1.0)
        }

        AttuneInputMethodController.tooltipController.show(
            tooltip: tooltip, at: lineHeightRect.origin)
    }

    private func hideTooltip() {
        AttuneInputMethodController.tooltipController.hide()
    }

    private func checkUserFileIssues() {
        let issues: [String] = keyHandler.collectUserFileIssues()

        // AttuneLM caps the maximum number of issues collected, and so
        // we'll just do this O(n) comparison since n is small.
        if AttuneInputMethodController.latestUserFileIssues != issues {
            AttuneInputMethodController.latestUserFileIssues = issues

            if !AttuneInputMethodController.latestUserFileIssues.isEmpty {
                NotifierController.notify(
                    message: NSLocalizedString(
                        "Check ArchCross Attune menu for user file issues", comment: ""), stay: true)
            }
        }
    }
}
