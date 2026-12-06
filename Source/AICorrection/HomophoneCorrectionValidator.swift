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

/// 組字區單一位置供驗證器檢查的模型。
struct HomophonePosition: Equatable, Sendable {
    let gridIndex: Int
    let reading: String
    let currentValue: String
    let isOverridden: Bool
    let isUserSelected: Bool
    let isSingleCodePointPerReading: Bool
}

/// 擷取出的待校正片段（不包含觸發校正的句讀標點本身）。
struct HomophoneSegment: Equatable, Sendable {
    let positions: [HomophonePosition]
    let punctuationGridIndex: Int

    var text: String {
        positions.map(\.currentValue).joined()
    }

    var readings: [String] {
        positions.map(\.reading)
    }
}

/// 通過所有安全規則、可套用回組字引擎的單字覆寫項目。
struct HomophoneValidatedOverride: Equatable, Sendable {
    let gridIndex: Int
    let reading: String
    let value: String
}

/// 嚴格驗證 AI 模型輸出的同音字校正結果，任一位置不符規則即整段丟棄。
enum HomophoneCorrectionValidator {
    /// 觸發同音字校正的句讀標點集合。
    static let triggerPunctuations: Set<String> = ["，", "。", "？", "！", "；", "："]

    /// 單字片段最短須達 2 個注音位置才送交校正。
    static let minimumSegmentLength = 2

    /// 停頓觸發時，未校正的純注音片段最短須達 4 個字才送交校正。
    static let minimumIdleSegmentLength = 4

    /// 判斷指定位置是否為可參與校正的一般注音字元（排除標點、英數符號、空白與非單字元節點）。
    static func isCorrectableBopomofoPosition(_ position: HomophonePosition) -> Bool {
        !position.reading.isEmpty
            && !position.reading.hasPrefix("_")
            && position.reading != " "
            && position.isSingleCodePointPerReading
            && position.currentValue.count == 1
    }

    /// 依句讀標點位置往前擷取尚未校正過的一段純注音文字。
    static func extractSegmentBeforePunctuation(
        positions: [HomophonePosition],
        punctuationGridIndex: Int,
        alreadyCorrectedUpTo: Int
    ) -> HomophoneSegment? {
        guard punctuationGridIndex > 0, punctuationGridIndex < positions.count else {
            return nil
        }
        let punctuationPos = positions[punctuationGridIndex]
        guard triggerPunctuations.contains(punctuationPos.currentValue) else {
            return nil
        }

        let lowerBound = max(0, alreadyCorrectedUpTo)
        var collected: [HomophonePosition] = []
        var index = punctuationGridIndex - 1

        while index >= lowerBound {
            let pos = positions[index]
            if triggerPunctuations.contains(pos.currentValue) || !isCorrectableBopomofoPosition(pos)
            {
                break
            }
            collected.append(pos)
            index -= 1
        }

        guard collected.count >= minimumSegmentLength else {
            return nil
        }

        let ordered = Array(collected.reversed())
        // 若所有字元皆為使用者手動選過，無可改動範圍，不必呼叫模型。
        guard ordered.contains(where: { !$0.isUserSelected }) else {
            return nil
        }

        return HomophoneSegment(
            positions: ordered,
            punctuationGridIndex: punctuationGridIndex)
    }

    /// 擷取目前組字區尾端尚未校正的純注音片段（用於打字短暫停頓時觸發）。
    static func extractTrailingSegment(
        positions: [HomophonePosition],
        alreadyCorrectedUpTo: Int,
        minimumLength: Int = minimumIdleSegmentLength
    ) -> HomophoneSegment? {
        guard !positions.isEmpty else {
            return nil
        }

        let lowerBound = max(0, alreadyCorrectedUpTo)
        var collected: [HomophonePosition] = []
        var index = positions.count - 1

        while index >= lowerBound {
            let pos = positions[index]
            if triggerPunctuations.contains(pos.currentValue) || !isCorrectableBopomofoPosition(pos)
            {
                break
            }
            collected.append(pos)
            index -= 1
        }

        guard collected.count >= minimumLength else {
            return nil
        }

        let ordered = Array(collected.reversed())
        guard ordered.contains(where: { !$0.isUserSelected }) else {
            return nil
        }

        return HomophoneSegment(
            positions: ordered,
            punctuationGridIndex: positions.count)
    }

    /// 逐字驗證模型輸出；任一位置字數不符、觸及非注音或非該注音的詞庫合法候選字即整段回傳 nil。
    static func validate(
        segment: HomophoneSegment,
        correctedText: String,
        candidateLookup: (String) -> Set<String>
    ) -> [HomophoneValidatedOverride]? {
        let trimmed = correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let characters = Array(trimmed)
        guard characters.count == segment.positions.count else {
            return nil
        }

        var overrides: [HomophoneValidatedOverride] = []
        for (position, character) in zip(segment.positions, characters) {
            let newValue = String(character)
            if newValue == position.currentValue {
                continue
            }

            guard isCorrectableBopomofoPosition(position) else {
                return nil
            }

            let validCandidates = candidateLookup(position.reading)
            guard validCandidates.contains(newValue) else {
                return nil
            }

            // 使用者手動選過的字永遠優先，模型若企圖改動該位置則保留原字。
            if position.isUserSelected {
                continue
            }

            overrides.append(
                HomophoneValidatedOverride(
                    gridIndex: position.gridIndex,
                    reading: position.reading,
                    value: newValue))
        }

        return overrides
    }
}
