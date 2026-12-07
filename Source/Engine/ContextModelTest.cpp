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

#include "ContextModel.h"

#include <memory>
#include <string>
#include <vector>

#include "AttuneLM.h"
#include "gramambular2/reading_grid.h"
#include "gtest/gtest.h"

namespace Attune {

namespace {

constexpr char kContext[] =
    "# format org.openvanilla.mcbopomofo.sorted\n"
    "# comment\n"
    "他的 心 150\n"
    "他的 心情 200\n"
    "壞 行 x\n";

constexpr char kWords[] =
    "# format org.openvanilla.mcbopomofo.sorted\n"
    "ㄉㄜ˙ 的 -2.0\n"
    "ㄊㄚ 他 -2.0\n"
    "ㄊㄚ-ㄉㄜ˙ 他的 -3.0\n"
    "ㄒㄧㄣ 新 -3.0\n"
    "ㄒㄧㄣ 心 -3.5\n";

std::unique_ptr<ParselessPhraseDB> DB(const std::string& data) {
  return std::make_unique<ParselessPhraseDB>(data.data(), data.size(),
                                             /*validate_pragma=*/true);
}

}  // namespace

TEST(ContextModelTest, LooksUpExactPairs) {
  const std::string data = kContext;
  ContextModel model;
  EXPECT_FALSE(model.isLoaded());
  EXPECT_EQ(model.probability("他的", "心"), 0);

  ASSERT_TRUE(model.open(DB(data)));
  EXPECT_NEAR(model.probability("他的", "心"), 0.0316228, 1e-6);
  EXPECT_NEAR(model.probability("他的", "心情"), 0.01, 1e-9);
  EXPECT_EQ(model.probability("他的", "新"), 0);
  EXPECT_EQ(model.probability("他", "心"), 0);
  EXPECT_EQ(model.probability("", "心"), 0);
  EXPECT_EQ(model.probability("他的", ""), 0);
  EXPECT_EQ(model.probability("壞", "行"), 0);

  model.close();
  EXPECT_FALSE(model.isLoaded());
}

TEST(ContextModelTest, MissingFileLeavesModelUnloaded) {
  ContextModel model;
  EXPECT_FALSE(model.open("/nonexistent/data-context.txt"));
  EXPECT_FALSE(model.open(static_cast<const char*>(nullptr)));
  EXPECT_FALSE(model.isLoaded());
}

TEST(ContextModelTest, AttuneLMUsesValuesBeforeConversion) {
  const std::string words = kWords;
  const std::string context = kContext;
  auto lm = std::make_shared<AttuneLM>();
  lm->loadLanguageModel(DB(words));
  EXPECT_FALSE(lm->hasContext());
  lm->loadContextModel(DB(context));
  EXPECT_TRUE(lm->hasContext());
  lm->setExternalConverter([](const std::string& value) {
    return value == "他的" ? std::string("HIS") : value;
  });
  lm->setExternalConverterEnabled(true);

  const auto previous = lm->getUnigrams("ㄊㄚ-ㄉㄜ˙");
  const auto current = lm->getUnigrams("ㄒㄧㄣ");
  ASSERT_EQ(previous.size(), 1);
  ASSERT_EQ(current.size(), 2);
  EXPECT_EQ(previous[0].value(), "HIS");
  EXPECT_EQ(lm->contextProbability(&previous[0], current[0]), 0);
  EXPECT_GT(lm->contextProbability(&previous[0], current[1]), 0);
  EXPECT_EQ(lm->contextProbability(nullptr, current[1]), 0);

  Formosa::Gramambular2::ReadingGrid grid(lm);
  grid.insertReading("ㄊㄚ");
  grid.insertReading("ㄉㄜ˙");
  grid.insertReading("ㄒㄧㄣ");
  EXPECT_EQ(grid.walk().valuesAsStrings(),
            (std::vector<std::string>{"HIS", "心"}));
}

}  // namespace Attune
