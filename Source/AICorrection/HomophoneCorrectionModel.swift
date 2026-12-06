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

/// 裝置端同音字校正模型的可用狀態。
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
                "Uses Apple's on-device model to fix homophone typos when punctuation is entered. All text stays on your Mac.",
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

/// 傳送給裝置端同音字校正模型的請求內容。
struct HomophoneCorrectionRequest: Equatable, Sendable {
    let text: String
    let readings: [String]
}

/// 同音字校正模型介面（供正式實作與單元測試 Mock 共用）。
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
    /// 透過 Apple FoundationModels 呼叫裝置端模型執行同音字校正。
    /// 嚴禁將任何輸入文字、注音或模型輸出寫入日誌，也不會傳送到裝置以外的地方。
    @available(macOS 26.0, *)
    final class AppleFoundationHomophoneModel: HomophoneCorrectionModel, @unchecked Sendable {
        static let shared = AppleFoundationHomophoneModel()

        private static let systemInstructions = """
            你是繁體中文輸入法的同音字校正器。
            規則：
            1. 僅修正同音錯別字，保持語意自然通順。
            2. 輸出字數必須與輸入完全相同，不可增字、刪字或改動標點符號。
            3. 若沒有同音錯字，直接原樣輸出。
            4. 只輸出修正後的句子本身，不要加上引號、解釋或任何額外文字。
            """

        private static let promptPrefix = "請修正以下繁體中文片段中的同音錯字（僅輸出修正後文字，字數必須相同）："

        private final class UncheckedSessionBox: @unchecked Sendable {
            let session: LanguageModelSession

            init(_ session: LanguageModelSession) {
                self.session = session
            }
        }

        private actor SessionManager {
            private var warmSession: LanguageModelSession?

            func prewarmIfNeeded() {
                guard SystemLanguageModel.default.availability == .available else {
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
                guard SystemLanguageModel.default.availability == .available,
                    warmSession == nil
                else {
                    return
                }
                warmSession = makePrewarmedSession()
            }

            private func makeFreshSession() -> LanguageModelSession {
                LanguageModelSession(
                    model: SystemLanguageModel.default,
                    instructions: Instructions(AppleFoundationHomophoneModel.systemInstructions))
            }

            private func makePrewarmedSession() -> LanguageModelSession {
                let session = makeFreshSession()
                session.prewarm(
                    promptPrefix: Prompt(AppleFoundationHomophoneModel.promptPrefix))
                return session
            }
        }

        private let sessionManager = SessionManager()

        var availability: HomophoneModelAvailability {
            switch SystemLanguageModel.default.availability {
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

            let promptText = """
                \(Self.promptPrefix)
                文字：\(request.text)
                注音：\(request.readings.joined(separator: " "))
                """
            let options = GenerationOptions(
                samplingMode: .greedy,
                temperature: 0.0,
                maximumResponseTokens: max(request.text.count * 3, 32))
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
