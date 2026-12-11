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

import Cocoa
import FSEventStreamHelper
import InputMethodKit

private let kNextUpdateCheckDateKey = "NextUpdateCheckDate"
private let kUpdateInfoEndpointKey = "UpdateInfoEndpoint"
private let kUpdateInfoSiteKey = "UpdateInfoSite"
private let kNextCheckInterval: TimeInterval = 86400.0
/// 按下「以後再說」之後，隔這麼久才再提醒。
private let kPostponedCheckInterval: TimeInterval = 7 * 86400.0
private let kTimeoutInterval: TimeInterval = 60.0

struct VersionUpdateReport: Equatable {
    var siteUrl: URL
    var currentShortVersion: String
    var currentVersion: String
    var remoteShortVersion: String
    var remoteVersion: String
    var versionDescription: String
}

enum VersionUpdateApiError: Error, LocalizedError {
    case connectionError(message: String)
    case invalidVersionInfo

    var errorDescription: String? {
        switch self {
        case .connectionError(let message):
            return String(
                format: NSLocalizedString(
                    "There may be no internet connection or the server failed to respond.\n\nError message: %@",
                    comment: ""), message)
        case .invalidVersionInfo:
            return NSLocalizedString(
                "The version information could not be read. Please try again later.", comment: "")
        }
    }
}

/// 下載版本資訊檔並與目前版本比較。只下載檔案，不附帶任何使用者資料。
struct VersionUpdateApi {
    /// 有新版時回傳內容，已是最新版時回傳 nil。結果在主執行緒送回。
    static func check(
        endpoint: URL, callback: @escaping (Result<VersionUpdateReport?, Error>) -> Void
    ) -> URLSessionTask {
        let request = URLRequest(
            url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: kTimeoutInterval)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            let result = Result<VersionUpdateReport?, Error> {
                if let error {
                    throw VersionUpdateApiError.connectionError(message: error.localizedDescription)
                }
                return try report(
                    data: data ?? Data(),
                    statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                    currentInfo: Bundle.main.infoDictionary ?? [:])
            }
            DispatchQueue.main.async { callback(result) }
        }
        task.resume()
        return task
    }

    static func report(
        data: Data, statusCode: Int, currentInfo: [String: Any],
        preferredLanguages: [String] = Locale.preferredLanguages
    ) throws -> VersionUpdateReport? {
        guard statusCode == 200 else {
            throw VersionUpdateApiError.connectionError(message: "HTTP \(statusCode)")
        }
        guard
            let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
            plist[kCFBundleIdentifierKey as String] as? String
                == currentInfo[kCFBundleIdentifierKey as String] as? String,
            let remoteVersion = plist[kCFBundleVersionKey as String] as? String,
            let remoteShortVersion = plist["CFBundleShortVersionString"] as? String,
            let site = plist[kUpdateInfoSiteKey] as? String,
            let siteURL = URL(string: site), siteURL.scheme == "https",
            let currentVersion = currentInfo[kCFBundleVersionKey as String] as? String
        else {
            throw VersionUpdateApiError.invalidVersionInfo
        }

        guard currentVersion.compare(remoteVersion, options: .numeric) == .orderedAscending else {
            return nil
        }

        let descriptions = plist["Description"] as? [String: String] ?? [:]
        let language = Bundle.preferredLocalizations(
            from: descriptions.keys.sorted(), forPreferences: preferredLanguages
        ).first
        return VersionUpdateReport(
            siteUrl: siteURL,
            currentShortVersion: currentInfo["CFBundleShortVersionString"] as? String ?? "",
            currentVersion: currentVersion,
            remoteShortVersion: remoteShortVersion,
            remoteVersion: remoteVersion,
            versionDescription: language.flatMap { descriptions[$0] } ?? "")
    }
}

@objc(AppDelegate)
class AppDelegate: NSObject, NSApplicationDelegate, NonModalAlertWindowControllerDelegate {

    @IBOutlet weak var window: NSWindow?
    private var preferencesWindowController: PreferencesWindowController?
    private var checkTask: URLSessionTask?
    private var updateNextStepURL: URL?
    private var fsStreamHelper: FSEventStreamHelper?
    private var serviceProvider = ServiceProvider()
    private var serviceProviderHelper = ServiceProviderInputHelper()
    @MainActor private lazy var secureInputMonitor = SecureInputMonitor()

    func updateUserPhrases() {
        LanguageModelManager.loadUserPhrases(
            enableForPlainBopomofo: Preferences.enableUserPhrasesInPlainBopomofo)
        LanguageModelManager.loadUserPhraseReplacement()

        fsStreamHelper?.delegate = nil
        fsStreamHelper?.stop()
        fsStreamHelper = FSEventStreamHelper(
            path: LanguageModelManager.dataFolderPath, queue: DispatchQueue(label: "User Phrases"))
        fsStreamHelper?.delegate = self
        _ = fsStreamHelper?.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LanguageModelManager.setupDataModelValueConverter()
        updateUserPhrases()
        startPersonalLearning()

        // 知音不提供聯想詞。清掉舊版可能留下的開啟狀態。
        if !isRunningUnderUnitTests() {
            Preferences.associatedPhrasesEnabled = false
            Preferences.shiftEnterEnabled = false
        }

        if UserDefaults.standard.object(forKey: kBeepUponInputErrorKey) == nil {
            UserDefaults.standard.set(true, forKey: kBeepUponInputErrorKey)
            UserDefaults.standard.synchronize()
        }

        NotificationCenter.default.addObserver(
            forName: .userPhraseLocationDidChange, object: nil, queue: OperationQueue.main
        ) { notification in
            self.updateUserPhrases()
        }

        serviceProvider.delegate = (serviceProviderHelper as! any ServiceProviderDelegate)
        NSApp.servicesProvider = serviceProvider

        if Preferences.aiHomophoneCorrectionEnabled {
            HomophoneCorrectionModelFactory.prewarmDefaultModelIfAvailable()
        }

        if !isRunningUnderUnitTests() {
            secureInputMonitor.start()
        }

        checkForUpdate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        LanguageModelManager.savePersonalLearning()
    }

    /// 學習紀錄不放在使用者詞彙資料夾：該資料夾可能設在雲端同步位置。
    private func startPersonalLearning() {
        // 執行測試時不讀寫使用者的學習紀錄。
        guard !isRunningUnderUnitTests(),
            let bundleID = Bundle.main.bundleIdentifier,
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else {
            return
        }
        let file = support.appendingPathComponent(bundleID).appendingPathComponent("learned-words.txt")
        LanguageModelManager.startPersonalLearning(path: file.path)
    }

    @MainActor
    @objc func showPreferences() {
        if preferencesWindowController == nil {
            preferencesWindowController = PreferencesWindowController()
        }
        preferencesWindowController?.showAndActivate()
    }

    /// 自動檢查，每天最多一次。沒有新版或連線失敗時不打擾使用者。
    func checkForUpdate() {
        // 執行測試時不連網。
        guard !isRunningUnderUnitTests(), Preferences.checkUpdateAutomatically else {
            return
        }
        if let nextDate = UserDefaults.standard.object(forKey: kNextUpdateCheckDateKey) as? Date,
            Date() < nextDate
        {
            return
        }
        checkForUpdate(forced: false)
    }

    /// `forced` 表示使用者主動要求檢查，不論結果都要回應。
    func checkForUpdate(forced: Bool) {
        guard checkTask == nil,
            let endpoint = (Bundle.main.object(forInfoDictionaryKey: kUpdateInfoEndpointKey)
                as? String).flatMap(URL.init(string:))
        else {
            return
        }

        scheduleNextUpdateCheck(after: kNextCheckInterval)
        checkTask = VersionUpdateApi.check(endpoint: endpoint) { result in
            self.checkTask = nil
            switch result {
            case .success(let report?):
                self.showUpdate(report, forced: forced)
            case .success(nil):
                guard forced else { return }
                NonModalAlertWindowController.shared.show(
                    title: NSLocalizedString("Check for Update Completed", comment: ""),
                    content: NSLocalizedString("ArchCross Attune is up to date.", comment: ""),
                    confirmButtonTitle: NSLocalizedString("OK", comment: ""),
                    cancelButtonTitle: nil, delegate: nil)
            case .failure(let error):
                guard forced else { return }
                NonModalAlertWindowController.shared.show(
                    title: NSLocalizedString("Update Check Failed", comment: ""),
                    content: error.localizedDescription,
                    confirmButtonTitle: NSLocalizedString("Dismiss", comment: ""),
                    cancelButtonTitle: nil, delegate: nil)
            }
        }
    }

    private func showUpdate(_ report: VersionUpdateReport, forced: Bool) {
        var content = String(
            format: NSLocalizedString(
                "You're currently using ArchCross Attune %@ (%@), and version %@ (%@) is now available. Do you want to open the download page?",
                comment: ""),
            report.currentShortVersion,
            report.currentVersion,
            report.remoteShortVersion,
            report.remoteVersion)
        if !report.versionDescription.isEmpty {
            content += "\n\n" + report.versionDescription
        }
        // 自動檢查時使用者可能正在打字，視窗不搶走鍵盤焦點。
        NonModalAlertWindowController.shared.show(
            title: NSLocalizedString("New Version Available", comment: ""),
            content: content,
            confirmButtonTitle: NSLocalizedString("Open Download Page", comment: ""),
            cancelButtonTitle: NSLocalizedString("Not Now", comment: ""),
            delegate: self, takesFocus: forced)
        // 顯示時會先關閉舊的視窗並清掉舊網址，所以在顯示之後才設定。
        updateNextStepURL = report.siteUrl
    }

    private func scheduleNextUpdateCheck(after interval: TimeInterval) {
        UserDefaults.standard.set(
            Date(timeIntervalSinceNow: interval), forKey: kNextUpdateCheckDateKey)
    }

    func nonModalAlertWindowControllerDidConfirm(_ controller: NonModalAlertWindowController) {
        if let updateNextStepURL = updateNextStepURL {
            NSWorkspace.shared.open(updateNextStepURL)
        }
        updateNextStepURL = nil
    }

    func nonModalAlertWindowControllerDidCancel(_ controller: NonModalAlertWindowController) {
        if updateNextStepURL != nil {
            scheduleNextUpdateCheck(after: kPostponedCheckInterval)
        }
        updateNextStepURL = nil
    }
}

extension AppDelegate: FSEventStreamHelperDelegate {
    func helper(_ helper: FSEventStreamHelper, didReceive events: [FSEventStreamHelper.Event]) {
        DispatchQueue.main.async {
            LanguageModelManager.loadUserPhrases(
                enableForPlainBopomofo: Preferences.enableUserPhrasesInPlainBopomofo)
            LanguageModelManager.loadUserPhraseReplacement()
        }
    }
}

extension AppDelegate {
    private func open(userFileAt path: String) {
        func checkIfUserFilesExist() -> Bool {
            if !LanguageModelManager.checkIfUserLanguageModelFilesExist() {
                let content = String(
                    format: NSLocalizedString(
                        "Please check the permission of the path at \"%@\".", comment: ""),
                    LanguageModelManager.dataFolderPath)
                NonModalAlertWindowController.shared.show(
                    title: NSLocalizedString("Failed to Create the User Phrase File", comment: ""),
                    content: content, confirmButtonTitle: NSLocalizedString("OK", comment: ""),
                    cancelButtonTitle: nil, delegate: nil)
                return false
            }
            return true
        }

        if !checkIfUserFilesExist() {
            return
        }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.open(url)
    }

    @objc func openUserPhrases(_ sender: Any?) {
        open(userFileAt: LanguageModelManager.userPhrasesDataPathAttune)
    }

    @objc func openExcludedPhrasesAttune(_ sender: Any?) {
        open(userFileAt: LanguageModelManager.excludedPhrasesDataPathAttune)
    }

    @objc func openPhraseReplacementAttune(_ sender: Any?) {
        open(userFileAt: LanguageModelManager.phraseReplacementDataPathAttune)
    }
}
