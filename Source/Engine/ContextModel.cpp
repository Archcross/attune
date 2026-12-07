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

#include <cmath>
#include <memory>
#include <string>
#include <utility>

namespace Attune {

bool ContextModel::open(const char* path) {
  close();
  if (path == nullptr || !mmapedFile_.open(path)) {
    return false;
  }
  db_ = ParselessPhraseDB::CreateValidatedDB(mmapedFile_.data(),
                                             mmapedFile_.length());
  if (db_ == nullptr) {
    mmapedFile_.close();
    return false;
  }
  return true;
}

void ContextModel::close() {
  db_ = nullptr;
  mmapedFile_.close();
}

bool ContextModel::open(std::unique_ptr<ParselessPhraseDB> db) {
  close();
  db_ = std::move(db);
  return db_ != nullptr;
}

double ContextModel::probability(const std::string& previous,
                                 const std::string& current) const {
  if (db_ == nullptr || previous.empty() || current.empty()) {
    return 0;
  }

  std::string key;
  key.reserve(previous.size() + current.size() + 2);
  key.append(previous).append(" ").append(current).append(" ");
  const auto rows = db_->findRows(key);
  if (rows.empty()) {
    return 0;
  }

  int score = 0;
  bool hasDigit = false;
  for (const char c : rows.front().substr(key.size())) {
    if (c < '0' || c > '9') {
      return 0;
    }
    score = score * 10 + (c - '0');
    hasDigit = true;
  }
  return hasDigit ? std::pow(10.0, score / -100.0) : 0;
}

}  // namespace Attune
