"""產生 data-context.txt：哪些詞常接在一起。

輸入法只看單詞常不常用時，「案的／按的」「洲／週」這類同音字會選錯。這份檔案記錄
「前一個詞出現時，後一個詞接著出現的機率」，選字時用來加分；查不到的搭配不扣分。

來源（只保存詞與統計值，不含原文）：
- PTT 八卦版問答語料 Gossiping-QA-Dataset（Kai-Chou Yang，Apache-2.0）
- twngrams 的 token_2gram.tsv（CC0）

語料不放進倉庫。要重新產生時，下載兩份語料後執行：

    python3 -m curation.builders.context_builder \
        --ptt Gossiping-QA-Dataset-2_0.csv --web token_2gram.tsv \
        --data data.txt --output data-context.txt

輸出每行為「前詞 後詞 分數」，分數是 -100 × log10(機率)，取整數。
"""

import argparse
import collections
import csv
import math
import re
import zlib

from curation.utils.lmreader import read_lm

HEADER = """# format org.openvanilla.mcbopomofo.sorted
# PTT Gossiping-QA-Dataset (Kai-Chou Yang, Apache-2.0) + twngrams (CC0); see curation/builders/context_builder.py
"""
HAN = re.compile("[一-鿿]+")
MAX_WORD = 8

# 兩份語料混用、但詞庫已選定優先寫法的詞。合併計數，避免搭配次數把選定的寫法翻回去。
PREFERRED = {
    "作": "做",
    "作法": "做法",
    "煙": "菸",
    "抽煙": "抽菸",
    "唸": "念",
    "姊": "姐",
    "台風": "颱風",
}

# 「的」與「得」都通用的寫法。
LEGITIMATE_DE = {"多的是"}

MIN_PTT_COUNT = 2
DISCOUNT = 0.75
PTT_WEIGHT = 0.21
PTT_PRIOR = 50
WEB_WEIGHT = 0.09
WEB_PRIOR = 200

# 語料沒有收到，或因用語偏書面、法律而失準的搭配，直接指定機率。
OVERRIDES = {
    ("按", "的"): 0.045,
    ("這個", "案"): 0.003,
    ("那個", "案"): 0.003,
    **{(first, "在說"): 0.002 for first in "是 不是 真的是 你真的是 你是 他是 我是 都 一直".split()},
    **{(first, "上線"): 0.002 for first in "已經 正式 系統 功能 網站 版本 準時 重新".split()},
    **{(first, "訂位"): 0.002 for first in "幫我 幫你 要 先 需要 電話 線上 餐廳".split()},
}


def word_scores(lm):
    scores = {}
    for reading, entries in lm.items():
        if reading.startswith("_"):
            continue
        length = reading.count("-") + 1
        for word, score in entries:
            if len(word) == length:
                scores[word] = max(scores.get(word, -99.0), float(score))
    return scores


def segment(text, scores):
    """依詞庫分數把原文切成詞，與輸入法的單詞計分一致。"""
    size = len(text)
    best = [0.0] + [-math.inf] * size
    back = [0] * (size + 1)
    for start in range(size):
        for end in range(start + 1, min(size, start + MAX_WORD) + 1):
            score = scores.get(text[start:end])
            if score is None:
                if end > start + 1:
                    continue
                score = -9.0
            if best[start] + score > best[end]:
                best[end] = best[start] + score
                back[end] = start
    words = []
    end = size
    while end:
        words.append(text[back[end] : end])
        end = back[end]
    return words[::-1]


def ptt_segments(path):
    """每十則問答保留兩則不用，留給正確率測試。"""
    seen = set()
    with open(path, encoding="utf-8", newline="") as file:
        for row in csv.reader(file):
            if zlib.crc32("".join(row).encode()) % 10 >= 8:
                continue
            for text in row:
                for part in HAN.findall(text):
                    if 3 <= len(part) <= 24 and part not in seen:
                        seen.add(part)
                        yield part


def count_ptt(segments, scores):
    pairs = collections.Counter()
    for text in segments:
        words = [PREFERRED.get(w, w) for w in segment(text, scores)]
        pairs.update(zip(words, words[1:]))
    return pairs


def count_web(lines, scores):
    pairs = collections.Counter()
    for line in lines:
        count, words = line.rstrip("\n").split("\t")
        first, second = words.split(" ")
        # 這份語料的斷詞與詞庫不同，「協」「作」會拆開。合起來已是詞庫裡的詞就不重複加分。
        if first in scores and second in scores and first + second not in scores:
            pairs[PREFERRED.get(first, first), PREFERRED.get(second, second)] += int(count)
    return pairs


def is_misspelled_complement(first, second, scores):
    """語料常把「買得到」打成「買的到」。「得」的寫法已是詞庫裡的詞時，這種搭配是錯字。"""
    complement = second.removesuffix("的")
    return (
        len(first) > 1
        and first.endswith("的")
        and complement != ""
        and first[:-1] + "得" + complement in scores
        and first + complement not in LEGITIMATE_DE
    )


def probabilities(ptt, web, scores):
    result = collections.defaultdict(float)
    for pairs, weight, prior, minimum, discount in (
        (ptt, PTT_WEIGHT, PTT_PRIOR, MIN_PTT_COUNT, DISCOUNT),
        (web, WEB_WEIGHT, WEB_PRIOR, 1, 0),
    ):
        totals = collections.Counter()
        for (first, _), count in pairs.items():
            totals[first] += count
        for (first, second), count in pairs.items():
            if is_misspelled_complement(first, second, scores):
                continue
            if count >= minimum and first in scores and second in scores:
                result[first, second] += weight * (count - discount) / (totals[first] + prior)
    # 加分不到一倍的搭配影響不大，不收，檔案可以小四成。
    kept = {pair: p for pair, p in result.items() if p > 10 ** scores[pair[1]]}
    kept.update(OVERRIDES)
    return kept


def rows(table):
    lines = (
        f"{first} {second} {max(0, round(-100 * math.log10(p)))}\n"
        for (first, second), p in table.items()
    )
    return sorted(lines, key=lambda line: line.encode("utf-8"))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--ptt", required=True)
    parser.add_argument("--web", required=True)
    parser.add_argument("--data", default="data.txt")
    parser.add_argument("--output", default="data-context.txt")
    args = parser.parse_args()

    scores = word_scores(read_lm(args.data))
    ptt = count_ptt(ptt_segments(args.ptt), scores)
    with open(args.web, encoding="utf-8") as file:
        web = count_web(file, scores)
    with open(args.output, "w", encoding="utf-8") as file:
        file.write(HEADER)
        file.writelines(rows(probabilities(ptt, web, scores)))


if __name__ == "__main__":
    main()
