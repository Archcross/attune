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

/// 由程式列出讀音相近的句子，交給裝置端模型挑出最通順的一句。
///
/// 裝置端小模型能分辨哪一句通順，但難以自行找出錯字。候選句依實際按下的注音與詞庫產生，
/// 因此模型只需要選擇，不會改寫使用者的句子。
enum HomophoneCandidateSelection {
    /// 交給模型挑選的句數上限，包含原句。
    static let maximumSentences = 8
    /// 向詞庫索取的句數。合併通用寫法與排除不可套用的句子後才取前幾名。
    static let searchLimit = 40
    /// 自動套用時最多改動的字數，超過即先詢問使用者。
    static let maximumAutomaticChanges = 3

    struct Decision: Equatable, Sendable {
        let text: String
        /// 兩次挑選結果相同。
        let isUnanimous: Bool
    }

    /// 兩種寫法都通用，或單看句子無法判斷的字。一律沿用使用者原本的字。
    private static let interchangeable: [Character: Character] = {
        let groups = [
            "畫劃", "台檯臺", "念唸", "記紀", "週周", "裡裏", "占佔", "杯盃", "游遊", "布佈", "才纔",
            "秘祕", "污汙", "群羣", "床牀", "搜蒐", "煙菸", "證証", "只祇", "吃喫", "著着", "峰峯",
            "線綫", "註注", "什甚", "他她它牠祂", "你妳",
        ]
        return groups.reduce(into: [:]) { result, group in
            for character in group { result[character] = group.first }
        }
    }()

    /// 用法相近、模型較常判斷錯誤的助詞。
    private static let particles: Set<Character> = ["的", "得", "地"]

    private static func fold(_ character: Character) -> Character {
        interchangeable[character] ?? character
    }

    /// 兩種寫法算同一個字。「重做」「重作」這類並存的寫法以「做」為準，不把「做」改成「作」。
    private static func isSameForm(_ original: Character, _ replacement: Character) -> Bool {
        fold(original) == fold(replacement) || (original == "做" && replacement == "作")
    }

    /// 等長的句子若只是換成通用寫法，沿用使用者原本的字。
    static func restoringOriginalForms(in text: String, original: String) -> String {
        guard text.count == original.count else { return text }
        return String(zip(original, text).map { isSameForm($0, $1) ? $0 : $1 })
    }

    /// 將候選句中的通用寫法還原為使用者原本的字，只差通用寫法的句子保留排名最前的一句。
    static func sentences(
        original: String, ranked: [String], isApplicable: (String) -> Bool
    ) -> [String] {
        var result: [String] = []
        var containsOriginal = false
        // 只差通用寫法的候選句（例如「周額度」與「週額度」）算同一句，避免模型的選擇分散。
        var foldedSentences: Set<String> = []
        for candidate in ranked {
            guard candidate.count == original.count else { continue }
            let restored = restoringOriginalForms(in: candidate, original: original)
            if restored == original {
                if !containsOriginal {
                    containsOriginal = true
                    result.append(restored)
                }
            } else if !foldedSentences.contains(String(restored.map(fold))), isApplicable(restored) {
                foldedSentences.insert(String(restored.map(fold)))
                result.append(restored)
            }
            if result.count == maximumSentences { break }
        }
        if !containsOriginal {
            // 原句一定要在選項內，模型才能表示不需要修改。
            if result.count == maximumSentences { result.removeLast() }
            result.append(original)
        }
        return result.count > 1 ? result : []
    }

    /// 以兩次挑選與詞庫排名投票，至少兩票相同才改動原句。
    static func decide(
        original: String, sentences: [String], first: String?, second: String?
    ) -> Decision {
        guard let top = sentences.first, let first, let second else {
            return Decision(text: original, isUnanimous: false)
        }
        if first == second { return Decision(text: first, isUnanimous: true) }
        if first == top || second == top { return Decision(text: top, isUnanimous: false) }
        return Decision(text: original, isUnanimous: false)
    }

    /// 兩次都認為原句需要修改、但選出不同句子而無法決定時，列出供再次挑選的句子。
    static func runoff(
        original: String, decision: Decision, first: String?, second: String?
    ) -> [String] {
        guard decision.text == original, let first, let second,
            first != original, second != original, first != second
        else { return [] }
        return [first, original, second]
    }

    /// 改動較多、只差助詞，或兩次挑選不一致時，先讓使用者確認。
    static func needsConsent(original: String, decision: Decision) -> Bool {
        let changes = zip(original, decision.text).filter { $0 != $1 }
        return !decision.isUnanimous || changes.count > maximumAutomaticChanges
            || changes.contains { particles.contains($0) && particles.contains($1) }
    }

    /// 以改寫結果中的英文詞取代對應位置的英文詞，中文維持挑選結果。
    static func replacingEnglishWords(in text: String, from rewrite: String) -> String {
        func words(_ value: String) -> [Range<String.Index>] {
            var ranges: [Range<String.Index>] = []
            var start = value.startIndex
            while let range = value.range(
                of: "[A-Za-z]+", options: .regularExpression, range: start..<value.endIndex)
            {
                ranges.append(range)
                start = range.upperBound
            }
            return ranges
        }
        let source = words(text)
        let target = words(rewrite)
        guard source.count == target.count else { return text }
        var result = text
        for (range, replacement) in zip(source, target).reversed() {
            result.replaceSubrange(range, with: rewrite[replacement])
        }
        return result
    }

    private static let symbols: [Character] = Array("ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙㄧㄨㄩㄚㄛㄜㄝㄞㄟㄠㄡㄢㄣㄤㄥㄦ")
    private static let tones: [Character] = ["ˊ", "ˇ", "ˋ", "˙"]

    /// 列出可能誤按成此讀音的其他讀音：聲調、模糊音、相鄰鍵，以及多按或漏按一個符號。
    /// 不存在的讀音由詞庫查詢時排除。
    static func similarReadings(to reading: String, standardKeys: (String) -> String?) -> [String] {
        let tone = reading.last.flatMap { tones.contains($0) ? String($0) : nil } ?? ""
        let base = Array(tone.isEmpty ? reading : String(reading.dropLast()))
        guard !base.isEmpty, base.allSatisfy(symbols.contains) else { return [] }

        var variants: [String] = ([""] + tones.map(String.init)).map { String(base) + $0 }
        for index in base.indices {
            for symbol in symbols {
                var replaced = base
                replaced[index] = symbol
                variants.append(String(replaced) + tone)
            }
            if base.count > 1 {
                var removed = base
                removed.remove(at: index)
                variants.append(String(removed) + tone)
            }
        }
        if base.count < 3 {
            for index in 0...base.count {
                for symbol in symbols {
                    var inserted = base
                    inserted.insert(symbol, at: index)
                    variants.append(String(inserted) + tone)
                }
            }
        }

        var seen: Set<String> = [reading]
        return variants.filter { variant in
            seen.insert(variant).inserted
                && HomophoneCorrectionValidator.areNearReadings(
                    reading, variant, standardKeys: standardKeys)
        }
    }
}
