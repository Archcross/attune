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

#ifndef SRC_ENGINE_PERSONALMODEL_H_
#define SRC_ENGINE_PERSONALMODEL_H_

#include <cstddef>
#include <string>
#include <unordered_map>
#include <vector>

namespace Attune {

// 使用者的個人用詞統計：選過哪些詞，以及這些詞前後接了什麼。
//
// 只學使用者確認過的詞（手動選字、採納建議）。沒有更動就送出的詞可能是沒發現的
// 錯字，因此不學。總量超過上限時全部減半，久沒用到的詞會消失。
//
// 只保存詞、搭配與分量，不保存句子。這個類別不處理檔案，由擁有者決定何時存檔。
class PersonalModel {
 public:
  struct Word {
    std::string value;
    // 使用者親自選過或採納的詞。
    bool confirmed = false;
    // 使用者選字前的原字。空字串表示沒有，或無法對應到同樣長度的詞。
    std::string replaced;
  };

  struct LearnedContext {
    std::string before;
    std::string after;
  };

  struct LearnedEntry {
    std::string word;
    std::vector<LearnedContext> contexts;
  };

  // 從送出的一段文字學習。標點與英文視為句子的分隔。沒有確認過的詞時不會有任何
  // 改變，並回傳 false。
  bool observe(const std::vector<Word>& words);

  // 回傳的機率直接與詞庫的機率相加。沒有記錄時為 0。
  [[nodiscard]] double wordProbability(const std::string& word) const;
  // 前詞不是漢字（句首、標點、英文）時，一律視為句首。
  [[nodiscard]] double contextProbability(const std::string& previous,
                                          const std::string& word) const;

  // 使用者曾在同樣的前詞後面選過這個詞，或多次選過這個詞。
  [[nodiscard]] bool isConfirmed(const std::string& previous,
                                 const std::string& word) const;

  [[nodiscard]] bool isEmpty() const { return words_.empty(); }
  [[nodiscard]] size_t wordCount() const { return words_.size(); }
  // 學過的所有詞，分量高的在前。分量相同時依字碼排序，讓每次的順序一致。
  [[nodiscard]] std::vector<std::string> wordsByWeight() const;
  // 學過的所有詞及其前後搭配，常用詞與常見搭配排在前面。
  [[nodiscard]] std::vector<LearnedEntry> learnedEntries() const;
  void clear();

  // 純文字格式，方便使用者自行檢視。load 會取代現有內容，格式不符的行略過。
  [[nodiscard]] std::string serialize() const;
  bool load(const std::string& text);

  static constexpr double kMaximumTotalWeight = 10000;

 private:
  struct Entry {
    double weight = 0;
    unsigned confirmations = 0;
  };
  struct Followers {
    double total = 0;
    std::unordered_map<std::string, Entry> entries;
  };

  void reject(const std::string& previous, const std::string& word);
  void fade();

  std::unordered_map<std::string, Entry> words_;
  std::unordered_map<std::string, Followers> followers_;
  double totalWeight_ = 0;
};

}  // namespace Attune

#endif  // SRC_ENGINE_PERSONALMODEL_H_
