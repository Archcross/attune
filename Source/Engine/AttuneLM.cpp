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

#include "AttuneLM.h"

#include <algorithm>
#include <iterator>
#include <limits>
#include <memory>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

#include "gramambular2/reading_grid.h"

namespace Attune {

static constexpr std::string_view kMacroPrefix = "MACRO@";
static constexpr double kMacroScore = -8.0;

void AttuneLM::loadLanguageModel(const char* languageModelDataPath) {
  if (languageModelDataPath) {
    languageModel_.close();
    languageModel_.open(languageModelDataPath);
  }
}

bool AttuneLM::isDataModelLoaded() const {
  return languageModel_.isLoaded();
}

void AttuneLM::loadAssociatedPhrasesV2(const char* associatedPhrasesPath) {
  if (associatedPhrasesPath) {
    associatedPhrasesV2_.close();
    associatedPhrasesV2_.open(associatedPhrasesPath);
  }
}

void AttuneLM::loadContextModel(const char* contextModelPath) {
  if (contextModelPath) {
    contextModel_.open(contextModelPath);
  }
}

bool AttuneLM::isContextModelLoaded() const { return contextModel_.isLoaded(); }

void AttuneLM::loadUserPhrases(const char* userPhrasesDataPath,
                                   const char* excludedPhrasesDataPath) {
  userPhrases_.close();
  excludedPhrases_.close();

  if (userPhrasesDataPath) {
    userPhrasesDataPath_ = userPhrasesDataPath;
    userPhrases_.open(userPhrasesDataPath);
  } else {
    userPhrasesDataPath_.reset();
  }

  if (excludedPhrasesDataPath) {
    excludedPhrasesDataPath_ = excludedPhrasesDataPath;
    excludedPhrases_.open(excludedPhrasesDataPath);
  } else {
    excludedPhrasesDataPath_.reset();
  }
}

bool AttuneLM::isAssociatedPhrasesV2Loaded() const {
  return associatedPhrasesV2_.isLoaded();
}

void AttuneLM::loadPhraseReplacementMap(const char* phraseReplacementPath) {
  phraseReplacement_.close();

  if (phraseReplacementPath) {
    phraseReplacementPath_ = phraseReplacementPath;
    phraseReplacement_.open(phraseReplacementPath);
  } else {
    phraseReplacementPath_.reset();
  }
}

static AttuneLM::IssueType TranslateIssue(
    ByteBlockBackedDictionary::Issue::Type t) {
  switch (t) {
    case ByteBlockBackedDictionary::Issue::Type::MISSING_SECOND_COLUMN:
      return AttuneLM::IssueType::MISSING_SECOND_COLUMN;
    case ByteBlockBackedDictionary::Issue::Type::NULL_CHARACTER_IN_TEXT:
      return AttuneLM::IssueType::NULL_CHARACTER_IN_TEXT;
    default:
      // should not happen
      return AttuneLM::IssueType::NO_ISSUE;
  }
}

std::vector<AttuneLM::UserFileIssue> AttuneLM::getUserFileIssues()
    const {
  std::vector<AttuneLM::UserFileIssue> issues;

  if (userPhrasesDataPath_.has_value()) {
    for (const auto& issue : userPhrases_.getParsingIssues()) {
      issues.emplace_back(AttuneLM::UserFileType::USER_PHRASES,
                          userPhrasesDataPath_.value(),
                          TranslateIssue(issue.type), issue.lineNumber);
    }
  }

  if (excludedPhrasesDataPath_.has_value()) {
    for (const auto& issue : excludedPhrases_.getParsingIssues()) {
      issues.emplace_back(AttuneLM::UserFileType::EXCLUDED_PHRASES,
                          excludedPhrasesDataPath_.value(),
                          TranslateIssue(issue.type), issue.lineNumber);
    }
  }

  if (phraseReplacementPath_.has_value()) {
    for (const auto& issue : phraseReplacement_.getParsingIssues()) {
      issues.emplace_back(AttuneLM::UserFileType::PHRASE_REPLACEMENT_MAP,
                          phraseReplacementPath_.value(),
                          TranslateIssue(issue.type), issue.lineNumber);
    }
  }

  return issues;
}

std::vector<Formosa::Gramambular2::LanguageModel::Unigram>
AttuneLM::getUnigrams(const std::string& key) {
  if (key == " ") {
    std::vector<Formosa::Gramambular2::LanguageModel::Unigram> spaceUnigrams;
    spaceUnigrams.emplace_back(" ", 0);
    return spaceUnigrams;
  }

  std::vector<Formosa::Gramambular2::LanguageModel::Unigram> allUnigrams;
  std::vector<Formosa::Gramambular2::LanguageModel::Unigram> userUnigrams;

  std::unordered_set<std::string> excludedValues;
  std::unordered_set<std::string> insertedValues;

  if (excludedPhrases_.hasUnigrams(key)) {
    std::vector<Formosa::Gramambular2::LanguageModel::Unigram>
        excludedUnigrams = excludedPhrases_.getUnigrams(key);
    std::transform(excludedUnigrams.begin(), excludedUnigrams.end(),
                   std::inserter(excludedValues, excludedValues.end()),
                   [](const Formosa::Gramambular2::LanguageModel::Unigram& u) {
                     return u.value();
                   });
  }

  if (userPhrases_.hasUnigrams(key)) {
    std::vector<Formosa::Gramambular2::LanguageModel::Unigram> rawUserUnigrams =
        userPhrases_.getUnigrams(key);
    userUnigrams = filterAndTransformUnigrams(rawUserUnigrams, excludedValues,
                                              insertedValues);
  }

  if (languageModel_.hasUnigrams(key)) {
    std::vector<Formosa::Gramambular2::LanguageModel::Unigram>
        rawGlobalUnigrams = languageModel_.getUnigrams(key);
    allUnigrams = filterAndTransformUnigrams(rawGlobalUnigrams, excludedValues,
                                             insertedValues);
  }

  // This relies on the fact that we always use the default separator.
  bool isKeyMultiSyllable =
      key.find(Formosa::Gramambular2::ReadingGrid::kDefaultSeparator) !=
      std::string::npos;

  // If key is multi-syllabic (for example, ㄉㄨㄥˋ-ㄈㄢˋ), we just
  // insert all collected userUnigrams on top of the unigrams fetched from
  // the database. If key is mono-syllabic (for example, ㄉㄨㄥˋ), then
  // we'll have to rewrite the collected userUnigrams.
  //
  // This is because, by default, user unigrams have a score of 0, which
  // guarantees that grid walks will choose them. This is problematic,
  // however, when a single-syllabic user phrase is competing with other
  // multisyllabic phrases that start with the same syllable. For example,
  // if a user has 丼 for ㄉㄨㄥˋ, and because that unigram has a score
  // of 0, no other phrases in the database that start with ㄉㄨㄥˋ would
  // be able to compete with it. Without the rewrite, ㄉㄨㄥˋ-ㄗㄨㄛˋ
  // would always result in "丼" + "作" instead of "動作" because the
  // node for "丼" would dominate the walk.
  if (isKeyMultiSyllable || allUnigrams.empty()) {
    allUnigrams.insert(allUnigrams.begin(), userUnigrams.begin(),
                       userUnigrams.end());
  } else if (!userUnigrams.empty()) {
    // Find the highest score from the existing allUnigrams.
    double topScore = std::numeric_limits<double>::lowest();
    for (const auto& unigram : allUnigrams) {
      topScore = std::max(topScore, unigram.score());
    }

    // Boost by a very small number. This is the score for user phrases.
    constexpr double epsilon = 0.000000001;
    double boostedScore = topScore + epsilon;

    std::vector<Formosa::Gramambular2::LanguageModel::Unigram>
        rewrittenUserUnigrams;
    for (const auto& unigram : userUnigrams) {
      rewrittenUserUnigrams.emplace_back(unigram.value(), boostedScore);
    }
    allUnigrams.insert(allUnigrams.begin(), rewrittenUserUnigrams.begin(),
                       rewrittenUserUnigrams.end());
  }

  return allUnigrams;
}

bool AttuneLM::hasUnigrams(const std::string& key) {
  if (key == " ") {
    return true;
  }

  if (!excludedPhrases_.hasUnigrams(key)) {
    return userPhrases_.hasUnigrams(key) || languageModel_.hasUnigrams(key);
  }

  return !getUnigrams(key).empty();
}

bool AttuneLM::hasContext() const {
  return contextModel_.isLoaded() ||
         (personalModel_ != nullptr && !personalModel_->isEmpty());
}

double AttuneLM::wordProbability(const Unigram& current) const {
  return personalModel_ == nullptr
             ? 0
             : personalModel_->wordProbability(OriginalValue(current));
}

double AttuneLM::contextProbability(const Unigram* previous,
                                    const Unigram& current) const {
  static const std::string none;
  const std::string& first =
      previous == nullptr ? none : OriginalValue(*previous);
  const std::string& second = OriginalValue(current);
  double probability = contextModel_.probability(first, second);
  if (personalModel_ != nullptr) {
    probability += personalModel_->contextProbability(first, second);
  }
  return probability;
}

bool AttuneLM::isLearned(const Unigram* previous,
                         const Unigram& current) const {
  return personalModel_ != nullptr &&
         personalModel_->isConfirmed(
             previous == nullptr ? std::string() : OriginalValue(*previous),
             OriginalValue(current));
}

std::vector<std::string> AttuneLM::candidateReadingsForValue(
    const std::string& value) const {
  std::vector<std::string> sourceValues{value};
  if (phraseReplacementEnabled_) {
    for (auto source : phraseReplacement_.sourceValuesFor(value)) {
      sourceValues.push_back(std::move(source));
    }
  }

  std::unordered_set<std::string> seen;
  std::vector<std::string> readings;
  for (const auto& source : sourceValues) {
    for (auto reading : userPhrases_.readingsForValue(source)) {
      if (seen.insert(reading).second) {
        readings.push_back(std::move(reading));
      }
    }
    auto matches = languageModel_.getReadings(source);
    std::stable_sort(matches.begin(), matches.end(), [](const auto& a, const auto& b) {
      return a.score > b.score;
    });
    for (auto& match : matches) {
      if (seen.insert(match.reading).second) {
        readings.push_back(std::move(match.reading));
      }
    }
  }
  return readings;
}

bool AttuneLM::isUserPhrase(const std::string& reading,
                               const std::string& value) {
  std::unordered_set<std::string> excluded;
  for (const auto& unigram : excludedPhrases_.getUnigrams(reading)) {
    excluded.insert(unigram.value());
  }
  std::unordered_set<std::string> inserted;
  for (const auto& unigram :
       filterAndTransformUnigrams(userPhrases_.getUnigrams(reading), excluded, inserted)) {
    if (unigram.value() == value) {
      return true;
    }
  }
  return false;
}

std::string AttuneLM::getReading(const std::string& value) const {
  std::vector<ParselessLM::FoundReading> foundReadings =
      languageModel_.getReadings(value);
  double topScore = std::numeric_limits<double>::lowest();
  std::string topValue;
  for (const auto& foundReading : foundReadings) {
    if (foundReading.score > topScore) {
      topValue = foundReading.reading;
      topScore = foundReading.score;
    }
  }
  return topValue;
}

std::vector<AssociatedPhrasesV2::Phrase> AttuneLM::findAssociatedPhrasesV2(
    const std::string& prefixValue,
    const std::vector<std::string>& prefixReadings) const {
  return associatedPhrasesV2_.findPhrases(prefixValue, prefixReadings);
}

void AttuneLM::setPhraseReplacementEnabled(bool enabled) {
  phraseReplacementEnabled_ = enabled;
}

bool AttuneLM::phraseReplacementEnabled() const {
  return phraseReplacementEnabled_;
}

void AttuneLM::setExternalConverterEnabled(bool enabled) {
  externalConverterEnabled_ = enabled;
}

bool AttuneLM::externalConverterEnabled() const {
  return externalConverterEnabled_;
}

void AttuneLM::setExternalConverter(
    std::function<std::string(const std::string&)> externalConverter) {
  externalConverter_ = std::move(externalConverter);
}

void AttuneLM::setMacroConverter(
    std::function<std::string(const std::string&)> macroConverter) {
  macroConverter_ = std::move(macroConverter);
}

std::string AttuneLM::convertMacro(const std::string& input) const {
  if (macroConverter_ != nullptr) {
    return macroConverter_(input);
  }
  return input;
}

std::vector<Formosa::Gramambular2::LanguageModel::Unigram>
AttuneLM::filterAndTransformUnigrams(
    const std::vector<Formosa::Gramambular2::LanguageModel::Unigram>& unigrams,
    const std::unordered_set<std::string>& excludedValues,
    std::unordered_set<std::string>& insertedValues) const {
  std::vector<Formosa::Gramambular2::LanguageModel::Unigram> results;

  for (auto&& unigram : unigrams) {
    // excludedValues filters out the unigrams with the original value.
    // insertedValues filters out the ones with the converted value
    const std::string& rawValue = unigram.value();
    if (excludedValues.find(rawValue) != excludedValues.end()) {
      continue;
    }

    std::string value = rawValue;
    if (phraseReplacementEnabled_) {
      std::string replacement = phraseReplacement_.valueForKey(value);
      if (!replacement.empty()) {
        if (value != replacement) {
          value = replacement;
        }
      }
    }
    if (macroConverter_ != nullptr) {
      std::string replacement = macroConverter_(value);
      if (value != replacement) {
        value = replacement;
      }
    }

    // Check if the string is an unsupported macro
    if (unigram.score() == kMacroScore && value.size() > kMacroPrefix.size() &&
        value.compare(0, kMacroPrefix.size(), kMacroPrefix) == 0) {
      continue;
    }

    if (externalConverterEnabled_ && externalConverter_ != nullptr) {
      std::string replacement = externalConverter_(value);
      if (value != replacement) {
        value = replacement;
      }
    }
    if (insertedValues.find(value) == insertedValues.end()) {
      results.emplace_back(value, unigram.score(), rawValue);
      insertedValues.insert(value);
    }
  }
  return results;
}

void AttuneLM::loadLanguageModel(std::unique_ptr<ParselessPhraseDB> db) {
  languageModel_.close();
  languageModel_.open(std::move(db));
}

void AttuneLM::loadAssociatedPhrasesV2(
    std::unique_ptr<ParselessPhraseDB> db) {
  associatedPhrasesV2_.close();
  associatedPhrasesV2_.open(std::move(db));
}

void AttuneLM::loadContextModel(std::unique_ptr<ParselessPhraseDB> db) {
  contextModel_.open(std::move(db));
}

void AttuneLM::loadUserPhrases(const char* data, size_t length) {
  userPhrases_.close();
  userPhrases_.load(data, length);
}

void AttuneLM::loadExcludedPhrases(const char* data, size_t length) {
  excludedPhrases_.close();
  excludedPhrases_.load(data, length);
}

void AttuneLM::loadPhraseReplacementMap(const char* data, size_t length) {
  phraseReplacement_.close();
  phraseReplacement_.load(data, length);
}

}  // namespace Attune
