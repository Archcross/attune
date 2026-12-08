import unittest

from curation.builders import context_builder as builder

SCORES = {"他的": -3.0, "心": -3.5, "新": -3.0, "協": -5.0, "作": -3.6, "做": -3.5, "協作": -5.8}


class ContextBuilderTest(unittest.TestCase):
    def test_segment_prefers_words(self):
        self.assertEqual(builder.segment("他的心", SCORES), ["他的", "心"])

    def test_preferred_forms_are_merged(self):
        pairs = builder.count_ptt(["他的作", "他的做"], SCORES)
        self.assertEqual(pairs, {("他的", "做"): 2})

    def test_web_pairs_forming_a_word_are_skipped(self):
        pairs = builder.count_web(["90\t協 作\n", "80\t他的 心\n", "70\t他的 無\n"], SCORES)
        self.assertEqual(pairs, {("他的", "心"): 80})

    def test_rare_or_useless_pairs_are_dropped(self):
        ptt = {("他的", "心"): 100, ("他的", "新"): 1}
        table = builder.probabilities(ptt, {}, SCORES)
        self.assertIn(("他的", "心"), table)
        self.assertNotIn(("他的", "新"), table)

    def test_misspelled_complements_are_dropped(self):
        scores = {w: -4.0 for w in ("買的", "買得到", "到", "到的", "人", "多的", "多得是", "是")}
        pairs = [("買的", "到"), ("買的", "到的"), ("買的", "人"), ("多的", "是")]
        table = builder.probabilities({pair: 100 for pair in pairs}, {}, scores)
        self.assertNotIn(("買的", "到"), table)
        self.assertNotIn(("買的", "到的"), table)
        self.assertIn(("買的", "人"), table)
        self.assertIn(("多的", "是"), table)

    def test_rows_are_sorted_by_bytes(self):
        rows = builder.rows({("心", "新"): 0.1, ("他的", "心"): 0.01, ("他", "心"): 0.001})
        self.assertEqual(rows, sorted(rows, key=str.encode))
        self.assertIn("他的 心 200\n", rows)


if __name__ == "__main__":
    unittest.main()
