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

#ifndef SRC_ENGINE_CONTEXTMODEL_H_
#define SRC_ENGINE_CONTEXTMODEL_H_

#include <memory>
#include <string>

#include "MemoryMappedFile.h"
#include "ParselessPhraseDB.h"

namespace Attune {

// 前後詞搭配資料：前一個詞已知時，後一個詞接著出現的機率。檔案由
// Source/Data/curation/builders/context_builder.py 產生，每行為「前詞 後詞 分數」，
// 分數是 -100 × log10(機率) 的整數，並依位元組順序排序。
class ContextModel {
 public:
  ContextModel() = default;
  ContextModel(const ContextModel&) = delete;
  ContextModel(ContextModel&&) = delete;
  ContextModel& operator=(const ContextModel&) = delete;
  ContextModel& operator=(ContextModel&&) = delete;

  bool open(const char* path);
  void close();
  [[nodiscard]] bool isLoaded() const { return db_ != nullptr; }

  // 供測試直接載入記憶體內的資料。
  bool open(std::unique_ptr<ParselessPhraseDB> db);

  // 沒有收錄的搭配回傳 0。
  [[nodiscard]] double probability(const std::string& previous,
                                   const std::string& current) const;

 private:
  MemoryMappedFile mmapedFile_;
  std::unique_ptr<ParselessPhraseDB> db_;
};

}  // namespace Attune

#endif  // SRC_ENGINE_CONTEXTMODEL_H_
