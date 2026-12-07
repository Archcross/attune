import tempfile
import unittest

from curation.builders.frequency_builder import load_colloquial_occurrences


class FrequencyBuilderTest(unittest.TestCase):
    def test_load_colloquial_occurrences_skips_comments(self):
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".occ") as f:
            f.write("# 說明\n\n屁話 12\n像這個 3\n")
            f.flush()
            self.assertEqual(
                load_colloquial_occurrences(f.name), {"屁話": 12, "像這個": 3}
            )


if __name__ == "__main__":
    unittest.main()
