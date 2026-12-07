本專案（知音 / ArchCross Attune）衍生自 OpenVanilla 的[小麥注音輸入法（McBopomofo）](https://github.com/openvanilla/McBopomofo)，原專案採 MIT License 釋出。

知音（ArchCross Attune）承襲並使用下列開源程式庫與資料：

- [SwiftyOpenCC](https://github.com/ddddxxx/SwiftyOpenCC) by DengXiang under
  the MIT License.
- [SQLite.swift](https://github.com/stephencelis/SQLite.swift) by Stephen Celis
  under the MIT License.

注音字型破音字標記資料，衍生自[注音IVS字型規格](https://github.com/ButTaiwan/bpmfvs)
專案的[國字讀音整理檔](https://github.com/ButTaiwan/bpmfvs/tree/master/phonetic)，
該專案作者為 But Ko，採 Apache License v2.0 發布。

口語詞頻資料（`Source/Data/colloquial.occ`）與部分新增詞彙，由
[PTT 中文語料](https://github.com/zake7749/Gossiping-Chinese-Corpus)斷詞統計而得，
該專案作者為 Kai-Chou Yang，採 Apache License v2.0 發布。本專案只收錄詞與次數，不含語料原文。

前後詞搭配資料（`Source/Data/data-context.txt`）由上述 PTT 中文語料，以及
[twngrams](https://huggingface.co/datasets/taiwan-corpora/twngrams)（CC0 1.0）統計而得，
只收錄詞與機率，不含語料原文。產生方式見 `Source/Data/curation/builders/context_builder.py`。
