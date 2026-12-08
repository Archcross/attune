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

import Foundation
import Testing

@testable import Attune

@Suite("Version Update API Tests")
struct VersionUpdateApiTests {
    private let currentInfo: [String: Any] = [
        "CFBundleIdentifier": "com.archcross.inputmethod.Attune",
        "CFBundleVersion": "9",
        "CFBundleShortVersionString": "0.1 beta",
    ]

    private func report(
        version: String = "10", overriding overrides: [String: Any] = [:], statusCode: Int = 200,
        preferredLanguages: [String] = ["zh-Hant-TW"]
    ) throws -> VersionUpdateReport? {
        var remote: [String: Any] = [
            "CFBundleIdentifier": "com.archcross.inputmethod.Attune",
            "CFBundleVersion": version,
            "CFBundleShortVersionString": "0.2 beta",
            "UpdateInfoSite": "https://github.com/Archcross/attune/releases/latest",
            "Description": ["en": "What's new", "zh-Hant": "更新內容"],
        ]
        remote.merge(overrides) { $1 }
        return try VersionUpdateApi.report(
            data: PropertyListSerialization.data(
                fromPropertyList: remote, format: .xml, options: 0),
            statusCode: statusCode, currentInfo: currentInfo,
            preferredLanguages: preferredLanguages)
    }

    @Test("A higher build number is reported, compared as a number")
    func newerVersion() throws {
        let update = try #require(try report())
        #expect(update.currentVersion == "9")
        #expect(update.remoteVersion == "10")
        #expect(update.remoteShortVersion == "0.2 beta")
        #expect(
            update.siteUrl.absoluteString == "https://github.com/Archcross/attune/releases/latest")
        #expect(update.versionDescription == "更新內容")
    }

    @Test("The description follows the preferred language")
    func descriptionLanguage() throws {
        #expect(try report(preferredLanguages: ["en-US"])?.versionDescription == "What's new")
        #expect(try report(overriding: ["Description": [String: String]()])?.versionDescription == "")
    }

    @Test("The same or an older version needs no update", arguments: ["9", "8", "1"])
    func upToDate(version: String) throws {
        #expect(try report(version: version) == nil)
    }

    @Test("A missing file is an error, not an up-to-date result")
    func missingFile() {
        #expect(throws: VersionUpdateApiError.self) { try report(statusCode: 404) }
    }

    @Test("Version information from another app or with an unsafe link is rejected")
    func invalidInfo() {
        #expect(throws: VersionUpdateApiError.self) {
            try report(overriding: ["CFBundleIdentifier": "com.example.other"])
        }
        #expect(throws: VersionUpdateApiError.self) {
            try report(overriding: ["UpdateInfoSite": "file:///Applications"])
        }
        #expect(throws: VersionUpdateApiError.self) {
            try VersionUpdateApi.report(
                data: Data("<html></html>".utf8), statusCode: 200, currentInfo: currentInfo)
        }
    }
}
