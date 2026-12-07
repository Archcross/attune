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
import Testing

@testable import Attune

@Suite("Attune Branding and Isolation Tests", .serialized)
final class AttuneBrandingTests {

    @Test("Test host bundle identifier and IMK configuration")
    func testBundleAndIMKConfiguration() {
        #expect(Bundle.main.bundleIdentifier == "com.archcross.inputmethod.Attune")
        #expect(kConnectionName == "com.archcross.inputmethod.Attune_Connection")

        let info = Bundle.main.infoDictionary
        #expect(info?["TISInputSourceID"] as? String == "com.archcross.inputmethod.Attune")
        #expect(info?["TISIconIsTemplate"] == nil)
        #expect(
            info?["InputMethodConnectionName"] as? String
                == "com.archcross.inputmethod.Attune_Connection")
        #expect(info?["UpdateInfoEndpoint"] == nil)
        #expect(info?["UpdateInfoSite"] == nil)

        let componentDict = info?["ComponentInputModeDict"] as? [String: Any]
        let modeList = componentDict?["tsInputModeListKey"] as? [String: Any]
        let bopomofoMode = modeList?["com.archcross.inputmethod.Attune.Bopomofo"] as? [String: Any]
        let plainBopomofoMode =
            modeList?["com.archcross.inputmethod.Attune.PlainBopomofo"] as? [String: Any]
        #expect(bopomofoMode != nil)
        #expect(plainBopomofoMode != nil)
        #expect(
            bopomofoMode?["TISInputSourceID"] as? String
                == "com.archcross.inputmethod.Attune.Bopomofo")
        #expect((bopomofoMode?["TISIconLabels"] as? [String: String])?["Primary"] == "知音")
        #expect(
            plainBopomofoMode?["TISInputSourceID"] as? String
                == "com.archcross.inputmethod.Attune.PlainBopomofo")
        #expect((plainBopomofoMode?["TISIconLabels"] as? [String: String])?["Primary"] == "傳統")

        let modeOrder = componentDict?["tsVisibleInputModeOrderedArrayKey"] as? [String]
        #expect(
            modeOrder == [
                "com.archcross.inputmethod.Attune.Bopomofo",
                "com.archcross.inputmethod.Attune.PlainBopomofo",
            ]
        )
    }

    @Test("Test host detection distinguishes XCTest from production")
    func testUnitTestHostDetection() {
        #expect(isRunningUnderUnitTests())
        #expect(
            isRunningUnderUnitTests(environment: [
                "XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"
            ]))
        #expect(isRunningUnderUnitTests(environment: ["XCTestBundlePath": "/tmp/tests.xctest"]))
        #expect(!isRunningUnderUnitTests(environment: [:]))
    }

    @Test("Test InputMode identifiers match Info.plist")
    func testInputModeIdentifiers() {
        #expect(InputMode.bopomofo.rawValue == "com.archcross.inputmethod.Attune.Bopomofo")
        #expect(
            InputMode.plainBopomofo.rawValue == "com.archcross.inputmethod.Attune.PlainBopomofo")
    }

    @Test("Test default user phrase location is isolated from McBopomofo")
    func testDefaultUserPhraseLocationIsolation() {
        let path = UserPhraseLocationHelper.defaultUserPhraseLocation
        #expect(path.hasSuffix("/Application Support/Attune"))
        #expect(!path.contains("McBopomofo"))
    }

    @Test("Test UserDefaults isolation from official McBopomofo domain")
    func testUserDefaultsIsolation() {
        let testKey = "AttuneBrandingIsolationProbeKey"
        let previousValue = UserDefaults.standard.object(forKey: testKey)
        defer {
            if let previousValue {
                UserDefaults.standard.set(previousValue, forKey: testKey)
            } else {
                UserDefaults.standard.removeObject(forKey: testKey)
            }
        }

        UserDefaults.standard.set("attune-probe", forKey: testKey)
        let officialDefaults = UserDefaults(suiteName: "org.openvanilla.inputmethod.McBopomofo")
        #expect(officialDefaults?.string(forKey: testKey) != "attune-probe")
    }

    @Test("Test localized UI strings use new branding without McBopomofo")
    func testLocalizedBrandingStrings() {
        let keys = [
            "About ArchCross Attune…",
            "ArchCross Attune Preferences",
            "ArchCross Attune is up to date.",
            "Check ArchCross Attune menu for user file issues",
        ]
        for key in keys {
            let localized = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
            #expect(!localized.contains("McBopomofo"))
            #expect(!localized.contains("小麥"))
        }

        let report = Preferences.createReport()
        #expect(report.contains("ArchCross Attune"))
        #expect(!report.contains("McBopomofo"))
    }

    @Test("Test version and ArchCross copyright metadata")
    func testVersionAndArchCrossCopyrightMetadata() {
        let info = Bundle.main.infoDictionary
        #expect(info?["CFBundleShortVersionString"] as? String == "0.1 beta")
        #expect(info?["CFBundleVersion"] as? String == "1")

        let copyright = info?["NSHumanReadableCopyright"] as? String ?? ""
        #expect(copyright.contains("ArchCross"))
        #expect(!copyright.contains("Mengjuei"))
        #expect(!copyright.contains("McBopomofo"))

        if let localizedCopyright =
            Bundle.main.localizedInfoDictionary?["NSHumanReadableCopyright"] as? String
        {
            #expect(localizedCopyright.contains("ArchCross"))
            #expect(!localizedCopyright.contains("Mengjuei"))
            #expect(!localizedCopyright.contains("McBopomofo"))
        }
    }
}
