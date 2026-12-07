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

import SwiftUI

let preferencesWindowWidth: CGFloat = 520

private func localized(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// The localized titles end with a colon, which grouped forms do not use.
private func rowTitle(_ key: String) -> String {
    localized(key).trimmingCharacters(in: CharacterSet(charactersIn: ":："))
}

struct PreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel
    @State private var selectedTab: PreferencesTab = .basic
    @State private var measuredContentHeight: PreferencesContentHeight?

    var body: some View {
        selectedTab.contentView
            .environmentObject(preferences)
            .frame(width: preferencesWindowWidth, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: PreferencesContentHeightKey.self,
                        value: PreferencesContentHeight(
                            tab: selectedTab, height: geometry.size.height))
                }
            }
            .onPreferenceChange(PreferencesContentHeightKey.self) { measurement in
                guard let measurement else {
                    return
                }
                guard measuredContentHeight != measurement else {
                    return
                }
                measuredContentHeight = measurement
            }
            .background(
                WindowToolbarConfigurator(
                    selectedTab: $selectedTab,
                    contentHeight: selectedContentHeight))
    }

    private var selectedContentHeight: CGFloat? {
        guard measuredContentHeight?.tab == selectedTab else {
            return nil
        }
        return measuredContentHeight?.height
    }
}

private struct PreferencesContentHeight: Equatable {
    let tab: PreferencesTab
    let height: CGFloat
}

private struct PreferencesContentHeightKey: PreferenceKey {
    static var defaultValue: PreferencesContentHeight?

    static func reduce(
        value: inout PreferencesContentHeight?,
        nextValue: () -> PreferencesContentHeight?
    ) {
        value = nextValue() ?? value
    }
}

enum PreferencesTab: CaseIterable, Identifiable {
    case basic
    case candidates
    case aiAndLearning
    case userPhrases
    case advanced

    var id: Self { self }
    var title: String { localized(configuration.title) }
    var imageName: String { configuration.imageName }

    @ViewBuilder
    var contentView: some View {
        switch self {
        case .basic:
            BasicPreferencesView()
        case .candidates:
            CandidatePreferencesView()
        case .aiAndLearning:
            AIAndLearningPreferencesView()
        case .userPhrases:
            UserPhrasesPreferencesView()
        case .advanced:
            AdvancedPreferencesView()
        }
    }

    private var configuration: (title: String, imageName: String) {
        switch self {
        case .basic: ("Basic", "switch.2")
        case .candidates: ("Candidates", "list.number")
        case .aiAndLearning: ("AI and Learning", "sparkles")
        case .userPhrases: ("User Phrases", "folder")
        case .advanced: ("Advanced", "gearshape")
        }
    }
}

private struct WindowToolbarConfigurator: NSViewRepresentable {
    @Binding var selectedTab: PreferencesTab
    let contentHeight: CGFloat?

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            if let window = view.window {
                context.coordinator.configure(
                    window: window,
                    selectedTab: selectedTab,
                    contentHeight: contentHeight)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.selectedTab = selectedTab
        DispatchQueue.main.async {
            if let window = nsView.window {
                context.coordinator.configure(
                    window: window,
                    selectedTab: selectedTab,
                    contentHeight: contentHeight)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedTab: $selectedTab)
    }

    final class Coordinator: NSObject, NSToolbarDelegate {
        private static let toolbarIdentifier = NSToolbar.Identifier("PreferencesToolbar")
        private static let basicIdentifier = NSToolbarItem.Identifier("PreferencesToolbar.basic")
        private static let candidatesIdentifier = NSToolbarItem.Identifier(
            "PreferencesToolbar.candidates")
        private static let aiAndLearningIdentifier = NSToolbarItem.Identifier(
            "PreferencesToolbar.aiAndLearning")
        private static let userPhrasesIdentifier =
            NSToolbarItem.Identifier("PreferencesToolbar.userPhrases")
        private static let advancedIdentifier =
            NSToolbarItem.Identifier("PreferencesToolbar.advanced")

        @Binding var selectedTab: PreferencesTab
        private weak var window: NSWindow?
        private var hasAppliedContentHeight = false
        private var pendingTab: PreferencesTab?
        private var resizingTransitionGeneration: Int?
        private var transitionStartFrame: NSRect?
        private var transitionGeneration = 0

        init(selectedTab: Binding<PreferencesTab>) {
            _selectedTab = selectedTab
        }

        func configure(
            window: NSWindow,
            selectedTab: PreferencesTab,
            contentHeight: CGFloat?
        ) {
            self.window = window

            if window.toolbar?.identifier != Self.toolbarIdentifier {
                let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
                toolbar.allowsUserCustomization = false
                toolbar.autosavesConfiguration = false
                toolbar.displayMode = .iconAndLabel
                toolbar.sizeMode = .regular
                toolbar.delegate = self

                window.toolbar = toolbar
                window.toolbarStyle = .preference
            }

            let toolbarTab = pendingTab ?? selectedTab
            window.title = toolbarTab.title
            window.toolbar?.selectedItemIdentifier = Self.identifier(for: toolbarTab)
            if let contentHeight {
                if pendingTab == selectedTab {
                    resizeForPendingTransition(
                        window: window,
                        contentHeight: contentHeight)
                } else {
                    resize(
                        window: window,
                        contentHeight: contentHeight,
                        animate: hasAppliedContentHeight)
                }
                hasAppliedContentHeight = true
            }
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [
                Self.basicIdentifier,
                Self.candidatesIdentifier,
                Self.aiAndLearningIdentifier,
                Self.userPhrasesIdentifier,
                Self.advancedIdentifier,
            ]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar)
        }

        func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar)
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            guard let tab = Self.tab(for: itemIdentifier) else {
                return nil
            }

            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = tab.title
            item.paletteLabel = tab.title
            item.toolTip = tab.title
            item.image = NSImage(
                systemSymbolName: tab.imageName, accessibilityDescription: tab.title)
            item.target = self
            item.action = #selector(selectToolbarItem(_:))
            return item
        }

        @objc private func selectToolbarItem(_ sender: NSToolbarItem) {
            guard let tab = Self.tab(for: sender.itemIdentifier) else {
                return
            }

            transitionGeneration += 1
            let generation = transitionGeneration
            sender.toolbar?.selectedItemIdentifier = sender.itemIdentifier
            window?.title = tab.title

            if tab == selectedTab {
                pendingTab = nil
                resizingTransitionGeneration = nil
                transitionStartFrame = nil
                restoreContentVisibility(generation: generation)
                return
            }

            pendingTab = tab
            guard
                let window,
                window.isVisible,
                let contentView = window.contentView
            else {
                selectedTab = tab
                pendingTab = nil
                return
            }
            transitionStartFrame = window.frame

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.05
                contentView.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, generation == self.transitionGeneration else {
                    return
                }
                self.selectedTab = tab
            }
        }

        private func resizeForPendingTransition(window: NSWindow, contentHeight: CGFloat) {
            let generation = transitionGeneration
            guard resizingTransitionGeneration != generation else {
                return
            }
            resizingTransitionGeneration = generation
            if let transitionStartFrame {
                window.setFrame(transitionStartFrame, display: true, animate: false)
            }

            resize(
                window: window,
                contentHeight: contentHeight,
                animate: true
            ) { [weak self, weak window] in
                guard
                    let self,
                    let window,
                    generation == self.transitionGeneration
                else {
                    return
                }
                self.pendingTab = nil
                self.resizingTransitionGeneration = nil
                self.transitionStartFrame = nil
                guard let contentView = window.contentView else {
                    return
                }
                contentView.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.05
                    contentView.animator().alphaValue = 1
                }
            }
        }

        private func restoreContentVisibility(generation: Int) {
            guard let contentView = window?.contentView else {
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.05
                contentView.animator().alphaValue = 1
            } completionHandler: { [weak self] in
                guard let self, generation == self.transitionGeneration else {
                    return
                }
                self.resizingTransitionGeneration = nil
            }
        }

        private func resize(
            window: NSWindow,
            contentHeight: CGFloat,
            animate: Bool,
            completion: @escaping () -> Void = {}
        ) {
            let targetContentSize = NSSize(
                width: preferencesWindowWidth,
                height: contentHeight)
            let currentContentSize = window.contentView?.frame.size ?? .zero

            guard
                abs(currentContentSize.width - targetContentSize.width) > 0.5
                    || abs(currentContentSize.height - targetContentSize.height) > 0.5
            else {
                completion()
                return
            }

            var frame = window.frameRect(
                forContentRect: NSRect(origin: .zero, size: targetContentSize))
            frame.origin.x = window.frame.origin.x
            frame.origin.y = window.frame.maxY - frame.height
            guard animate else {
                window.setFrame(frame, display: true, animate: false)
                completion()
                return
            }

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.1
                window.animator().setFrame(frame, display: true)
            } completionHandler: {
                completion()
            }
        }

        private static func identifier(for tab: PreferencesTab) -> NSToolbarItem.Identifier {
            switch tab {
            case .basic:
                basicIdentifier
            case .candidates:
                candidatesIdentifier
            case .aiAndLearning:
                aiAndLearningIdentifier
            case .userPhrases:
                userPhrasesIdentifier
            case .advanced:
                advancedIdentifier
            }
        }

        private static func tab(for identifier: NSToolbarItem.Identifier) -> PreferencesTab? {
            switch identifier {
            case basicIdentifier:
                .basic
            case candidatesIdentifier:
                .candidates
            case aiAndLearningIdentifier:
                .aiAndLearning
            case userPhrasesIdentifier:
                .userPhrases
            case advancedIdentifier:
                .advanced
            default:
                nil
            }
        }
    }
}

private struct BasicPreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel

    var body: some View {
        PreferencesForm {
            Section {
                Picker(
                    rowTitle("Output Text:"), selection: $preferences.chineseConversionEnabled
                ) {
                    Text(localized("Traditional Chinese")).tag(false)
                    Text(localized("Simplified Chinese")).tag(true)
                }
                Toggle(
                    localized("Use Half-Width Punctuations"),
                    isOn: $preferences.halfWidthPunctuationEnabled)
            }

            Section {
                Picker(
                    rowTitle("Bopomofo Keyboard Layout:"), selection: $preferences.keyboardLayout
                ) {
                    ForEach(KeyboardLayout.allCasesForPreferences, id: \.rawValue) { layout in
                        Text(localized(layout.name)).tag(layout)
                    }
                }
                Picker(
                    rowTitle("Alphanumeric Keyboard Layout:"),
                    selection: $preferences.basisKeyboardLayout
                ) {
                    ForEach(preferences.basisKeyboardLayoutOptions) { layout in
                        Text(layout.localizedName).tag(layout.id)
                    }
                }
            }

            Section {
                Toggle(
                    localized("Press Shift to toggle Chinese/English mode"),
                    isOn: $preferences.shiftKeyToggleChineseEnglishEnabled)
                Picker(rowTitle("Shift + Letter Keys:"), selection: $preferences.letterBehavior) {
                    Text(localized("Input uppercase letters directly")).tag(0)
                    Text(localized("Input lowercased letters to buffer")).tag(1)
                }
                Toggle(isOn: $preferences.shiftEnterCommitAndNewlineEnabled) {
                    Text(rowTitle("Shift + Enter Key:"))
                    Text(localized("Commit composing text and insert newline"))
                }
                Toggle(
                    localized("ESC key clears entire input buffer"),
                    isOn: $preferences.escToCleanInputBuffer)
            }

            Section {
                Toggle(
                    localized("Beep upon input error"), isOn: $preferences.beepUponInputError)
            }
        }
    }
}

private struct CandidatePreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel

    var body: some View {
        PreferencesForm {
            Section {
                LabeledContent(rowTitle("Selection Keys:")) {
                    ComboBoxTextField(
                        text: $preferences.candidateKeys,
                        suggestions: Preferences.suggestedCandidateKeys
                    )
                    .frame(width: 200)
                }
                Toggle(
                    localized("Space key chooses candidate"),
                    isOn: $preferences.chooseCandidateUsingSpace)
            }

            Section {
                Picker(
                    rowTitle("Show Candidate Phrase:"),
                    selection: $preferences.selectPhraseAfterCursorAsCandidate
                ) {
                    Text(localized("Before the cursor (like Hanin)")).tag(false)
                    Text(localized("After the cursor (like MS IME)")).tag(true)
                }
                Picker(
                    rowTitle("When Selecting Candidates:"),
                    selection: $preferences.allowMovingCursorWhenChoosingCandidates
                ) {
                    Text(localized("Disabled")).tag(MovingCursorKey.disabled)
                    Text(localized("JK keys move the cursor")).tag(MovingCursorKey.useJK)
                    Text(localized("HL keys move the cursor")).tag(MovingCursorKey.useHL)
                }
                Toggle(
                    localized("Move cursor after selection"),
                    isOn: $preferences.moveCursorAfterSelectingCandidate)
            }

            Section {
                Picker(
                    rowTitle("Candidate List Style:"),
                    selection: $preferences.useHorizontalCandidateList
                ) {
                    Text(localized("Vertical")).tag(false)
                    Text(localized("Horizontal")).tag(true)
                }
                Toggle(
                    localized("Expandable"),
                    isOn: $preferences.useExpandableCandidateWindow
                )
                .disabled(preferences.useHorizontalCandidateList)
                Picker(
                    rowTitle("Candidate Text Size:"), selection: $preferences.candidateListTextSize
                ) {
                    ForEach(preferences.candidateListTextSizeOptions, id: \.self) { size in
                        Text("\(Int(size))").tag(size)
                    }
                }
            }
        }
    }
}

private struct AIAndLearningPreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel

    var body: some View {
        PreferencesForm {
            Section(rowTitle("AI Text Correction:")) {
                // The setting is on by default, but reads as off where the model cannot run.
                Toggle(
                    isOn: Binding(
                        get: {
                            preferences.isAIHomophoneCorrectionAvailable
                                && preferences.aiHomophoneCorrectionEnabled
                        },
                        set: { preferences.aiHomophoneCorrectionEnabled = $0 }
                    )
                ) {
                    Text(localized("Correct typos on punctuation or a brief pause"))
                    Text(preferences.aiHomophoneCorrectionStatusMessage)
                }
                .disabled(!preferences.isAIHomophoneCorrectionAvailable)

                VStack(alignment: .leading, spacing: 6) {
                    Text(rowTitle("AI Protected Terms:"))
                    TextField(
                        rowTitle("AI Protected Terms:"),
                        text: $preferences.aiProtectedTermsText,
                        prompt: Text(localized("Comma or newline separated (e.g. names, terms)"))
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    FormCaption(
                        "Protected terms will not be modified by AI. Press ⌥↩ while composing to check the full buffer."
                    )
                }
            }

            Section(rowTitle("Personal Learning:")) {
                Toggle(isOn: $preferences.personalLearningEnabled) {
                    Text(localized("Learn from the words I choose"))
                    Text(
                        localized(
                            "Remembers words you pick or accept with ⌥, along with their neighboring words and counts. Whole sentences are never saved, and nothing leaves this Mac. AI will not change learned words without asking."
                        ))
                }

                LabeledContent(
                    String(
                        format: NSLocalizedString("%ld words learned", comment: ""),
                        preferences.learnedWordCount)
                ) {
                    Button(localized("Clear Learned Words…")) {
                        preferences.clearPersonalLearning()
                    }
                    .disabled(preferences.learnedWordCount == 0)
                }
            }
        }
        .onAppear {
            preferences.refreshAIHomophoneCorrectionAvailability()
        }
    }
}

private struct UserPhrasesPreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel

    var body: some View {
        PreferencesForm {
            Section {
                LabeledContent(localized("User Phrases")) {
                    Button(localized("Edit…")) { preferences.editUserPhrases() }
                }
                LabeledContent(localized("Excluded Phrases")) {
                    Button(localized("Edit…")) { preferences.editExcludedPhrases() }
                }
                LabeledContent(localized("Phrase Replacement Table")) {
                    Button(localized("Edit…")) { preferences.editPhraseReplacements() }
                }
                Toggle(
                    localized("Use Phrase Replacement"),
                    isOn: $preferences.phraseReplacementEnabled)
                if preferences.hasUserFileIssues {
                    Button(localized("Show Issues in User Files ⚠️")) {
                        preferences.showUserFileIssues()
                    }
                }
            }

            Section {
                Picker(
                    rowTitle("User Phrase Location:"),
                    selection: $preferences.useCustomUserPhraseLocation
                ) {
                    Text(localized("Default")).tag(false)
                    Text(localized("Custom")).tag(true)
                }
                if preferences.useCustomUserPhraseLocation {
                    HStack(spacing: 8) {
                        TextField(
                            rowTitle("Path:"),
                            text: Binding(
                                get: { preferences.customUserPhraseLocationText },
                                set: { preferences.customUserPhraseLocation = $0 }
                            )
                        )
                        Button {
                            preferences.chooseUserPhraseFolder()
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help(localized("Choose folder"))
                    }
                }
                LabeledContent {
                    Button(localized("Open folder")) { preferences.openUserPhraseFolder() }
                } label: {
                    Text(preferences.effectiveUserPhraseLocation)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(preferences.effectiveUserPhraseLocation)
                }
            } footer: {
                FormCaption(
                    "You can specify the folder to store user phrases to the folder of Google Drive, DropBox and so on so you can backup the phrases."
                )
            }

            Section {
                Toggle(localized("Run a shell script"), isOn: $preferences.addPhraseHookEnabled)
                TextField(rowTitle("Path:"), text: $preferences.addPhraseHookPath)
                    .disabled(!preferences.addPhraseHookEnabled)
            } header: {
                Text(rowTitle("After Adding a New Phrase:"))
            } footer: {
                FormCaption(
                    "You can run a script to use git to backup your phrases. The script will run in the folder of your user phrases folder."
                )
            }
        }
    }
}

private struct AdvancedPreferencesView: View {
    @EnvironmentObject private var preferences: PreferencesViewModel

    var body: some View {
        PreferencesForm {
            Section {
                Picker(
                    rowTitle("Chinese Conversion Style:"),
                    selection: $preferences.chineseConversionStyle
                ) {
                    Text(localized("Convert output")).tag(ChineseConversionStyle.output)
                    Text(localized("Convert models")).tag(ChineseConversionStyle.model)
                }
                Picker(rowTitle("Ctrl + Enter Key:"), selection: $preferences.controlEnterOutput) {
                    ForEach(ControlEnterOutput.allCasesForPreferences, id: \.rawValue) { output in
                        Text(localized(output.name)).tag(output)
                    }
                }
                Toggle(isOn: $preferences.big5InputEnabled) {
                    Text(rowTitle("Ctrl + ` Key:"))
                    Text(localized("Input Big 5 Code"))
                }
                Toggle(isOn: $preferences.repeatedPunctuationToSelectCandidateEnabled) {
                    Text(localized("Repeated key to next candidate"))
                    Text(
                        localized(
                            "When enabled, if you type \"Shift+,\" repeatedly with the standard layout, it will produce symbols like < and 《."
                        ))
                }
                Toggle(
                    rowTitle("Bopomofo Font Annotation Support:"),
                    isOn: $preferences.bopomofoFontAnnotationSupportEnabled)
            }

            Section {
                Button(localized("Create System Report")) {
                    preferences.openSystemInfoReport()
                }
            } footer: {
                FormCaption(
                    "You can create a system report and attach it when filing an issue, so the developers can help you better."
                )
            }
        }
    }
}

/// The grouped form used by System Settings, sized to its content.
private struct PreferencesForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form {
            content
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FormCaption: View {
    let key: String

    init(_ key: String) {
        self.key = key
    }

    var body: some View {
        Text(localized(key))
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ComboBoxTextField: NSViewRepresentable {
    @Binding var text: String
    let suggestions: [String]

    func makeNSView(context: Context) -> NSComboBox {
        let comboBox = NSComboBox()
        comboBox.usesDataSource = false
        comboBox.completes = true
        comboBox.numberOfVisibleItems = suggestions.count
        comboBox.addItems(withObjectValues: suggestions)
        comboBox.delegate = context.coordinator
        return comboBox
    }

    func updateNSView(_ nsView: NSComboBox, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, NSComboBoxDelegate {
        @Binding private var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            updateText(notification)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            updateText(notification)
        }

        private func updateText(_ notification: Notification) {
            guard let comboBox = notification.object as? NSComboBox else {
                return
            }
            text = comboBox.stringValue
        }
    }
}

extension KeyboardLayout {
    fileprivate static var allCasesForPreferences: [KeyboardLayout] {
        [.standard, .eten, .hsu, .eten26, .hanyuPinyin, .IBM]
    }
}

extension ControlEnterOutput {
    fileprivate static var allCasesForPreferences: [ControlEnterOutput] {
        [.off, .bpmfReading, .htmlRuby, .brailleUnicode, .hanyuPinyin, .brailleAscii]
    }
}
