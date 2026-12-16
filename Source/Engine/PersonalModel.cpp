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

#include "PersonalModel.h"

#include <algorithm>
#include <cmath>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace Attune {

namespace {

constexpr char kHeader[] = "# ArchCross Attune personal model 1";
constexpr char kSentenceStart[] = "^";

// 以模擬資料選定。詞的分量要累積較多才有明顯影響，搭配則選過一次就有效。
constexpr double kWordShare = 0.07;
constexpr double kWordPrior = 2000;
constexpr double kContextShare = 0.08;
constexpr double kContextPrior = 5;

// 減半後低於此值就刪除。只選過一次的詞，經過三次減半後消失。
constexpr double kMinimumWeight = 0.2;
constexpr unsigned kConfirmationsForWord = 2;

bool StartsWithHan(const std::string& text) {
  const auto byte = [&](size_t i) {
    return i < text.size() ? static_cast<unsigned char>(text[i]) : 0U;
  };
  // 擴充 A 區與基本區：U+3400–U+9FFF。
  if ((byte(0) & 0xF0U) == 0xE0U) {
    const unsigned code =
        ((byte(0) & 0x0FU) << 12U) | ((byte(1) & 0x3FU) << 6U);
    return code >= 0x3400U && code <= 0x9FFFU;
  }
  // 擴充 B 區以後：U+20000 起。表情符號在 U+1F000 一帶，不算漢字。
  return byte(0) == 0xF0U && byte(1) >= 0xA0U;
}

const std::string& ContextKey(const std::string& previous) {
  static const std::string start = kSentenceStart;
  return StartsWithHan(previous) ? previous : start;
}

}  // namespace

bool PersonalModel::observe(const std::vector<Word>& words) {
  bool changed = false;
  std::string previous = kSentenceStart;
  bool previousConfirmed = false;
  for (const Word& word : words) {
    if (!StartsWithHan(word.value)) {
      previous = kSentenceStart;
      previousConfirmed = false;
      continue;
    }
    if (word.confirmed) {
      if (!word.replaced.empty() && word.replaced != word.value) {
        reject(previous, word.replaced);
      }
      Entry& entry = words_[word.value];
      entry.weight += 1;
      ++entry.confirmations;
      totalWeight_ += 1;
      changed = true;
    }
    // 選過的詞與它前後的詞各記一組搭配。
    if (word.confirmed || previousConfirmed) {
      Followers& followers = followers_[previous];
      Entry& entry = followers.entries[word.value];
      entry.weight += 1;
      entry.confirmations += word.confirmed ? 1 : 0;
      followers.total += 1;
    }
    previous = word.value;
    previousConfirmed = word.confirmed;
  }
  if (totalWeight_ > kMaximumTotalWeight) {
    fade();
  }
  return changed;
}

void PersonalModel::reject(const std::string& previous,
                           const std::string& word) {
  const auto lower = [](Entry& entry) {
    const double removed = entry.weight / 2;
    entry.weight -= removed;
    entry.confirmations = 0;
    return removed;
  };
  if (auto it = words_.find(word); it != words_.end()) {
    totalWeight_ -= lower(it->second);
  }
  if (auto it = followers_.find(previous); it != followers_.end()) {
    auto& entries = it->second.entries;
    if (auto pair = entries.find(word); pair != entries.end()) {
      it->second.total -= lower(pair->second);
    }
  }
}

void PersonalModel::fade() {
  const auto halve = [](auto& entries) {
    double total = 0;
    for (auto it = entries.begin(); it != entries.end();) {
      it->second.weight /= 2;
      if (it->second.weight < kMinimumWeight) {
        it = entries.erase(it);
      } else {
        total += it->second.weight;
        ++it;
      }
    }
    return total;
  };
  totalWeight_ = halve(words_);
  for (auto it = followers_.begin(); it != followers_.end();) {
    it->second.total = halve(it->second.entries);
    if (it->second.entries.empty()) {
      it = followers_.erase(it);
    } else {
      ++it;
    }
  }
}

double PersonalModel::wordProbability(const std::string& word) const {
  const auto it = words_.find(word);
  return it == words_.end()
             ? 0
             : kWordShare * it->second.weight / (totalWeight_ + kWordPrior);
}

double PersonalModel::contextProbability(const std::string& previous,
                                         const std::string& word) const {
  const auto it = followers_.find(ContextKey(previous));
  if (it == followers_.end()) {
    return 0;
  }
  const auto pair = it->second.entries.find(word);
  return pair == it->second.entries.end()
             ? 0
             : kContextShare * pair->second.weight /
                   (it->second.total + kContextPrior);
}

bool PersonalModel::isConfirmed(const std::string& previous,
                                const std::string& word) const {
  const auto found = words_.find(word);
  if (found == words_.end()) {
    return false;
  }
  if (found->second.confirmations >= kConfirmationsForWord) {
    return true;
  }
  const auto it = followers_.find(ContextKey(previous));
  if (it == followers_.end()) {
    return false;
  }
  const auto pair = it->second.entries.find(word);
  return pair != it->second.entries.end() && pair->second.confirmations > 0;
}

std::vector<std::string> PersonalModel::wordsByWeight() const {
  std::vector<std::string> result;
  result.reserve(words_.size());
  for (const auto& [word, entry] : words_) {
    result.push_back(word);
  }
  std::sort(result.begin(), result.end(),
            [this](const std::string& a, const std::string& b) {
              const double left = words_.at(a).weight;
              const double right = words_.at(b).weight;
              return left != right ? left > right : a < b;
            });
  return result;
}

std::vector<PersonalModel::LearnedEntry> PersonalModel::learnedEntries() const {
  struct ContextCandidate {
    LearnedContext context;
    std::string display;
    double weight = 0;
  };

  // 建立由後詞查回前詞的索引，跳過句首標記。
  std::unordered_map<std::string, std::vector<std::pair<std::string, double>>>
      incoming;
  for (const auto& [previous, followers] : followers_) {
    if (previous == kSentenceStart) {
      continue;
    }
    for (const auto& [next, entry] : followers.entries) {
      if (entry.weight > 0) {
        incoming[next].emplace_back(previous, entry.weight);
      }
    }
  }

  std::vector<LearnedEntry> entries;
  const std::vector<std::string> words = wordsByWeight();
  entries.reserve(words.size());

  for (const std::string& word : words) {
    std::unordered_map<std::string, ContextCandidate> deduped;
    auto record = [&](const std::string& before, const std::string& after,
                      double weight) {
      std::string display = before + word + after;
      // 鍵與值各存一份顯示字串。不能在同一個 emplace 裡把 display 搬給值：
      // 值先建好時 display 已被搬空，鍵會變成空字串，所有搭配擠成一筆。
      auto [it, inserted] = deduped.try_emplace(
          display, ContextCandidate{{before, after}, display, weight});
      if (inserted) {
        return;
      }
      if (weight > it->second.weight ||
          (weight == it->second.weight && it->second.context.before.empty() &&
           !before.empty())) {
        it->second.context = {before, after};
        it->second.weight = weight;
      }
    };

    if (const auto it = incoming.find(word); it != incoming.end()) {
      for (const auto& [previous, weight] : it->second) {
        record(previous, "", weight);
      }
    }
    if (const auto it = followers_.find(word); it != followers_.end()) {
      for (const auto& [next, entry] : it->second.entries) {
        if (entry.weight > 0) {
          record("", next, entry.weight);
        }
      }
    }

    std::vector<ContextCandidate> candidates;
    candidates.reserve(deduped.size());
    for (auto& [display, candidate] : deduped) {
      candidates.push_back(std::move(candidate));
    }
    std::sort(candidates.begin(), candidates.end(),
              [](const ContextCandidate& a, const ContextCandidate& b) {
                if (a.weight != b.weight) {
                  return a.weight > b.weight;
                }
                if (a.display != b.display) {
                  return a.display < b.display;
                }
                return a.context.before < b.context.before;
              });

    LearnedEntry learned;
    learned.word = word;
    learned.contexts.reserve(candidates.size());
    for (auto& candidate : candidates) {
      learned.contexts.push_back(std::move(candidate.context));
    }
    entries.push_back(std::move(learned));
  }

  return entries;
}

void PersonalModel::clear() {
  words_.clear();
  followers_.clear();
  totalWeight_ = 0;
}

std::string PersonalModel::serialize() const {
  std::vector<std::string> lines;
  const auto append = [&](const std::string& key, const Entry& entry) {
    std::ostringstream line;
    line.precision(6);
    line << key << ' ' << entry.weight << ' ' << entry.confirmations;
    lines.push_back(line.str());
  };
  for (const auto& [word, entry] : words_) {
    append("word " + word, entry);
  }
  for (const auto& [previous, followers] : followers_) {
    for (const auto& [word, entry] : followers.entries) {
      append("pair " + previous + " " + word, entry);
    }
  }
  std::sort(lines.begin(), lines.end());
  std::string result = std::string(kHeader) + "\n";
  for (const auto& line : lines) {
    result.append(line).append("\n");
  }
  return result;
}

bool PersonalModel::load(const std::string& text) {
  clear();
  std::istringstream stream(text);
  std::string line;
  if (!std::getline(stream, line) || line != kHeader) {
    return false;
  }
  while (std::getline(stream, line)) {
    std::istringstream fields(line);
    std::string type;
    std::string previous;
    std::string word;
    Entry entry;
    fields >> type;
    if (type == "pair") {
      fields >> previous;
    } else if (type != "word") {
      continue;
    }
    fields >> word >> entry.weight >> entry.confirmations;
    if (fields.fail() || !StartsWithHan(word) || !std::isfinite(entry.weight) ||
        entry.weight <= 0 || entry.weight > kMaximumTotalWeight) {
      continue;
    }
    if (type == "word") {
      if (words_.emplace(word, entry).second) {
        totalWeight_ += entry.weight;
      }
    } else if (StartsWithHan(previous) || previous == kSentenceStart) {
      Followers& followers = followers_[previous];
      if (followers.entries.emplace(word, entry).second) {
        followers.total += entry.weight;
      }
    }
  }
  return true;
}

}  // namespace Attune
