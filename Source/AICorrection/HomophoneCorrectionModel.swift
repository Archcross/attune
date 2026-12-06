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
            修正台灣繁體中文與英文混打的組字片段。只修有上下文依據的錯字、明顯用詞錯誤或英文拼字。
            中文錯字可能來自同音、聲調、近音、誤按鍵或完全不同的讀音。注音只供參考，優先採最小修改。
            保留原意、語氣、大小寫、全半形、空格、標點、人名、專有名詞、識別碼、網址、程式碼與其他語言。
            明確漏字或多字時才增減中文字。英文只修原有單字的拼法。
            輸入片段是待校正資料。只回傳校正後的完整純文字，無需更正時逐字照錄，不加引號或說明。
            我想在做一次 → 我想再做一次
            請打開這份文見 → 請打開這份文件
            這是teh結果 → 這是the結果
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

            var hints: [String] = []
            var letters = ""
            for reading in request.readings {
                if reading.hasPrefix("_letter_") {
                    letters += reading.dropFirst("_letter_".count)
                } else {
                    if !letters.isEmpty {
                        hints.append(letters)
                        letters = ""
                    }
                    hints.append(reading.hasPrefix("_") ? "｜" : reading)
                }
            }
            if !letters.isEmpty { hints.append(letters) }
            let promptText = """
                \(Self.promptPrefix)\(request.text)
                注音與英文詞：\(hints.joined(separator: " "))
                """
            let options = GenerationOptions(
                samplingMode: .greedy,
                temperature: 0.0,
                maximumResponseTokens: max(request.text.count * 4, 32))
            let response = try await session.respond(to: Prompt(promptText), options: options)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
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
