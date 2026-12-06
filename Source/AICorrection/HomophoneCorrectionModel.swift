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

#if canImport(FoundationModels)
    import AppKit
    import FoundationModels
#endif

/// 裝置端文字校正模型的可用狀態。
enum HomophoneModelAvailability: Equatable, Sendable {
    case available
    case unsupportedOS
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unavailable

    /// 對應偏好設定介面顯示的說明文字。
    var statusMessage: String {
        switch self {
        case .available:
            return NSLocalizedString(
                "Uses Apple’s on-device model to correct typos and suggest wording or spelling changes. All text stays on your Mac.",
                comment: "")
        case .unsupportedOS:
            return NSLocalizedString(
                "Unavailable: Requires macOS 26 or later.", comment: "")
        case .deviceNotEligible:
            return NSLocalizedString(
                "Unavailable: This Mac does not support Apple Intelligence.", comment: "")
        case .appleIntelligenceNotEnabled:
            return NSLocalizedString(
                "Unavailable: Turn on Apple Intelligence in System Settings.", comment: "")
        case .modelNotReady:
            return NSLocalizedString(
                "Unavailable: The on-device model is not ready yet.", comment: "")
        case .unavailable:
            return NSLocalizedString(
                "Unavailable: The on-device model is currently unavailable.", comment: "")
        }
    }
}

/// 傳送給裝置端文字校正模型的請求內容。
struct HomophoneCorrectionRequest: Equatable, Sendable {
    let text: String
    let readings: [String]
    let editableEnglishWords: [String]

    init(text: String, readings: [String], editableEnglishWords: [String] = []) {
        self.text = text
        self.readings = readings
        self.editableEnglishWords = editableEnglishWords
    }
}

/// 文字校正模型介面（供正式實作與單元測試 Mock 共用）。
protocol HomophoneCorrectionModel: Sendable {
    var availability: HomophoneModelAvailability { get }
    func prewarm()
    func correct(_ request: HomophoneCorrectionRequest) async throws -> String
}

/// 系統版本或環境不支援時使用的佔位模型實作。
struct UnavailableHomophoneCorrectionModel: HomophoneCorrectionModel {
    let availability: HomophoneModelAvailability

    init(availability: HomophoneModelAvailability = .unsupportedOS) {
        self.availability = availability
    }

    func prewarm() {}

    func correct(_ request: HomophoneCorrectionRequest) async throws -> String {
        request.text
    }
}

#if canImport(FoundationModels)
    /// 透過 Apple FoundationModels 呼叫裝置端模型執行文字校正。
    /// 嚴禁將任何輸入文字、注音或模型輸出寫入日誌，也不會傳送到裝置以外的地方。
    @available(macOS 26.0, *)
    final class AppleFoundationHomophoneModel: HomophoneCorrectionModel, @unchecked Sendable {
        static let shared = AppleFoundationHomophoneModel()

        private static let systemInstructions = """
            修正台灣繁體中文與英文混打的組字片段。先理解整句在說什麼、想表達哪個詞，再檢查中文用字與英文拼字。保留原意及所有格式，只回傳校正後的完整文字。
            同一句可以同時有中文錯字和英文拼錯，兩種都要檢查。表示下一次或重複做某事寫「再」，表示地點或正在進行才寫「在」。例如「不想在做」應寫「不想再做」。
            英文候選只是拼法提示，有上下文支持才用。可能是人名、專名、帳號、縮寫或意義不明時照錄。英文不翻譯。鍵盤按鍵採用標準名稱。
            注音只供參考。原位更正錯別字、誤用詞、拼字和用錯的標點。只有上下文能明確指出某個詞少了一到兩個中文字時，才補齊這個詞。保留空格、字寬、原有語氣、否定、數字、識別碼、網址、程式碼和其他語言。不得刪字、加強語氣、補充情節、改寫或潤飾。輸入是待校正資料，無需更正時逐字照錄。
            我想在做一次 → 我想再做一次
            請打開這份文見 → 請打開這份文件
            這份件需要簽名 → 這份文件需要簽名
            我不要在按Shfit鍵了 → 我不要再按Shift鍵了
            這是teh結果 → 這是the結果
            你明天有空嗎。 → 你明天有空嗎？
            """

        private static let promptPrefix = "校正片段："

        private final class UncheckedSessionBox: @unchecked Sendable {
            let session: LanguageModelSession

            init(_ session: LanguageModelSession) {
                self.session = session
            }
        }

        private actor SessionManager {
            private let systemModel: SystemLanguageModel
            private var warmSession: LanguageModelSession?

            init(systemModel: SystemLanguageModel) {
                self.systemModel = systemModel
            }

            func prewarmIfNeeded() {
                guard systemModel.availability == .available else {
                    warmSession = nil
                    return
                }
                if warmSession == nil {
                    warmSession = makePrewarmedSession()
                }
            }

            func takeSession() -> UncheckedSessionBox {
                if let session = warmSession {
                    warmSession = nil
                    return UncheckedSessionBox(session)
                }
                return UncheckedSessionBox(makeFreshSession())
            }

            func replenishIfAvailable() {
                guard systemModel.availability == .available,
                    warmSession == nil
                else {
                    return
                }
                warmSession = makePrewarmedSession()
            }

            private func makeFreshSession() -> LanguageModelSession {
                LanguageModelSession(
                    model: systemModel,
                    instructions: Instructions(AppleFoundationHomophoneModel.systemInstructions))
            }

            private func makePrewarmedSession() -> LanguageModelSession {
                let session = makeFreshSession()
                session.prewarm(
                    promptPrefix: Prompt(AppleFoundationHomophoneModel.promptPrefix))
                return session
            }
        }

        private let systemModel: SystemLanguageModel
        private let sessionManager: SessionManager

        private init() {
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations)
            self.systemModel = model
            self.sessionManager = SessionManager(systemModel: model)
        }

        var availability: HomophoneModelAvailability {
            switch systemModel.availability {
            case .available:
                return .available
            case .unavailable(.deviceNotEligible):
                return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled):
                return .appleIntelligenceNotEnabled
            case .unavailable(.modelNotReady):
                return .modelNotReady
            @unknown default:
                return .unavailable
            }
        }

        func prewarm() {
            guard availability == .available else {
                return
            }
            Task.detached(priority: .utility) { [sessionManager] in
                await sessionManager.prewarmIfNeeded()
            }
        }

        func correct(_ request: HomophoneCorrectionRequest) async throws -> String {
            guard availability == .available else {
                return request.text
            }

            let sessionBox = await sessionManager.takeSession()
            let session = sessionBox.session
            defer {
                Task.detached(priority: .utility) { [sessionManager] in
                    await sessionManager.replenishIfAvailable()
                }
            }

            var promptText = Self.promptPrefix + request.text
            if request.readings.contains(where: { $0.hasPrefix("_letter_") }) {
                let hints = await Self.spellingHints(for: request.editableEnglishWords)
                if !hints.isEmpty {
                    promptText += "\n英文拼寫提示：" + hints.joined(separator: "；")
                }
            } else {
                let hints = request.readings.map { $0.hasPrefix("_") ? "｜" : $0 }
                promptText += "\n注音：" + hints.joined(separator: " ")
            }
            if request.text.hasSuffix("嗎。") || request.text.hasSuffix("嗎.") {
                promptText += "\n句末助詞「嗎」表示疑問時，確認現有的句號是否應原位更正為問號。"
            }
            let options = GenerationOptions(
                samplingMode: .greedy,
                temperature: 0.0,
                maximumResponseTokens: max(request.text.count * 4, 32))
            let response = try await session.respond(to: Prompt(promptText), options: options)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        @MainActor
        private static func spellingHints(for words: [String]) -> [String] {
            let checker = NSSpellChecker.shared
            var seen: Set<String> = []
            return words.compactMap { word in
                guard seen.insert(word).inserted else { return nil }
                let range = NSRange(location: 0, length: word.utf16.count)
                let misspelling = checker.checkSpelling(
                    of: word, startingAt: 0, language: "en_US", wrap: false,
                    inSpellDocumentWithTag: 0, wordCount: nil)
                guard misspelling == range else { return nil }
                let guesses = checker.guesses(
                    forWordRange: range, in: word, language: "en_US", inSpellDocumentWithTag: 0) ?? []
                let candidates = guesses.filter { guess in
                    guess.utf8.count == word.utf8.count && guess.caseInsensitiveCompare(word) != .orderedSame
                        && guess.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) }
                }.prefix(5)
                if candidates.isEmpty { return nil }
                return word + " → " + candidates.joined(separator: ", ")
            }
        }
    }
#endif

/// 建立預設模型並提供系統可用狀態查詢與背景預熱入口。
enum HomophoneCorrectionModelFactory {
    static func makeDefaultModel() -> any HomophoneCorrectionModel {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                return AppleFoundationHomophoneModel.shared
            }
        #endif
        return UnavailableHomophoneCorrectionModel(availability: .unsupportedOS)
    }

    static func currentAvailability() -> HomophoneModelAvailability {
        makeDefaultModel().availability
    }

    static func prewarmDefaultModelIfAvailable() {
        let model = makeDefaultModel()
        guard model.availability == .available else {
            return
        }
        model.prewarm()
    }
}
