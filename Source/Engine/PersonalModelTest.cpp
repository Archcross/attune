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

#include <memory>
#include <string>
#include <vector>

#include "AttuneLM.h"
#include "gramambular2/reading_grid.h"
#include "gtest/gtest.h"

namespace Attune {

TEST(PersonalModelTest, OnlyLearnsConfirmedWordsAndTheirNeighbors) {
  PersonalModel model;
  EXPECT_TRUE(model.isEmpty());
  EXPECT_FALSE(model.observe({{"今天"}, {"小"}, {"說"}}));
  EXPECT_FALSE(model.observe({}));
  EXPECT_TRUE(model.isEmpty());

  EXPECT_TRUE(model.observe({{"今天"}, {"小"}, {"翊", true, "易"}, {"說"}}));
  EXPECT_EQ(model.wordCount(), 1);
  EXPECT_GT(model.wordProbability("翊"), 0);
  EXPECT_EQ(model.wordProbability("小"), 0);
  EXPECT_EQ(model.wordProbability("說"), 0);
  EXPECT_NEAR(model.contextProbability("小", "翊"), 0.08 / 6, 1e-9);
  EXPECT_NEAR(model.contextProbability("翊", "說"), 0.08 / 6, 1e-9);
  EXPECT_EQ(model.contextProbability("今天", "小"), 0);
  EXPECT_EQ(model.contextProbability("", "今天"), 0);
}

TEST(PersonalModelTest, AnythingOtherThanHanIsTheBeginningOfASentence) {
  PersonalModel model;
  model.observe({{"翊", true}});
  for (const char* previous : {"", "，", "。", "A", "😀", "⋯"}) {
    EXPECT_GT(model.contextProbability(previous, "翊"), 0);
  }
  EXPECT_EQ(model.contextProbability("小", "翊"), 0);
  EXPECT_EQ(model.contextProbability("𠀋", "翊"), 0);

  PersonalModel skipped;
  skipped.observe({{"，"}, {"A"}, {"😀"}});
  EXPECT_TRUE(skipped.isEmpty());
}

TEST(PersonalModelTest, ReplacedWordsFade) {
  PersonalModel model;
  model.observe({{"我"}, {"再", true, "在"}});
  EXPECT_TRUE(model.isConfirmed("我", "再"));
  EXPECT_FALSE(model.isConfirmed("你", "再"));
  const double before = model.contextProbability("我", "再");

  model.observe({{"我"}, {"在", true, "再"}});
  EXPECT_LT(model.contextProbability("我", "再"), before);
  EXPECT_GT(model.contextProbability("我", "在"),
            model.contextProbability("我", "再"));
  EXPECT_TRUE(model.isConfirmed("我", "在"));
  EXPECT_FALSE(model.isConfirmed("我", "再"));

  // Confirmed in several places means confirmed everywhere.
  model.observe({{"他"}, {"在", true}});
  EXPECT_TRUE(model.isConfirmed("你", "在"));
}

TEST(PersonalModelTest, OldWordsDisappear) {
  PersonalModel model;
  model.observe({{"舊", true}});
  for (int i = 0; i < 3 * PersonalModel::kMaximumTotalWeight; ++i) {
    model.observe({{"新", true}});
  }
  EXPECT_EQ(model.wordProbability("舊"), 0);
  EXPECT_FALSE(model.isConfirmed("", "舊"));
  EXPECT_GT(model.wordProbability("新"), 0.05);
  EXPECT_EQ(model.wordCount(), 1);
}

TEST(PersonalModelTest, ListsWordsByWeight) {
  PersonalModel model;
  EXPECT_TRUE(model.wordsByWeight().empty());
  model.observe({{"我"}, {"丙", true}});
  model.observe({{"乙", true}});
  model.observe({{"甲", true}, {"乙", true}});
  // 只列選過的詞，前後接的詞不算。分量相同時依字碼排序。
  EXPECT_EQ(model.wordsByWeight(),
            (std::vector<std::string>{"乙", "丙", "甲"}));
  EXPECT_EQ(model.wordsByWeight().size(), model.wordCount());
}

TEST(PersonalModelTest, SerializationRoundTrip) {
  PersonalModel model;
  model.observe({{"小"}, {"翊", true, "易"}, {"說"}});
  const std::string text = model.serialize();

  PersonalModel loaded;
  ASSERT_TRUE(loaded.load(text));
  EXPECT_EQ(loaded.serialize(), text);
  EXPECT_NEAR(loaded.wordProbability("翊"), model.wordProbability("翊"), 1e-9);
  EXPECT_TRUE(loaded.isConfirmed("小", "翊"));

  ASSERT_TRUE(
      loaded.load(text + "word\nword 壞 x 1\nword 負 -1 0\npair 甲\n???\n"
                         "word abc 1 1\nword 大 1e99 1\nword 非 nan 1\n"));
  EXPECT_EQ(loaded.serialize(), text);

  EXPECT_FALSE(loaded.load("not a model"));
  EXPECT_TRUE(loaded.isEmpty());
  EXPECT_FALSE(loaded.load(""));
}

TEST(PersonalModelTest, LanguageModelLearnsWithoutReorderingCandidates) {
  const std::string words =
      "# format org.openvanilla.mcbopomofo.sorted\n"
      "ㄒㄧㄠˇ 小 -3.0\n"
      "ㄧˋ 易 -3.0\n"
      "ㄧˋ 翊 -7.0\n";
  auto lm = std::make_shared<AttuneLM>();
  lm->loadLanguageModel(std::make_unique<ParselessPhraseDB>(
      words.data(), words.size(), /*validate_pragma=*/true));
  PersonalModel personal;
  lm->setPersonalModel(&personal);
  EXPECT_FALSE(lm->hasContext());

  Formosa::Gramambular2::ReadingGrid grid(lm);
  grid.insertReading("ㄒㄧㄠˇ");
  grid.insertReading("ㄧˋ");
  EXPECT_EQ(grid.walk().valuesAsStrings(),
            (std::vector<std::string>{"小", "易"}));

  personal.observe({{"小"}, {"翊", true, "易"}});
  EXPECT_TRUE(lm->hasContext());
  EXPECT_EQ(grid.walk().valuesAsStrings(),
            (std::vector<std::string>{"小", "翊"}));
  EXPECT_EQ(grid.candidatesAt(1)[0].value, "易");

  lm->setPersonalModel(nullptr);
  EXPECT_FALSE(lm->hasContext());
  EXPECT_EQ(grid.walk().valuesAsStrings(),
            (std::vector<std::string>{"小", "易"}));
}

}  // namespace Attune
