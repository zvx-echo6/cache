"""IPA comparison fixtures for distinguishing formatting from sound changes."""

import unittest
from unittest.mock import patch

from ipa import canonical
from pipeline import LOCALITIES_COMMON5, decisions, second_pass, select_second_pass


def read(ipa):
    return {"id": "example", "decision": "read", "context_dependent": False, "ipa": ipa}


class CanonicalIpaTest(unittest.TestCase):
    def test_equivalent_encodings(self):
        for left, right in (
            ("ˈgranɪt", "ɡɹˈanɪt"),
            ("meɪˈbɛl", "meɪbˈɛl"),
            ("ˈd͡ʒeɪ.dən  rˈoʊd ", "dʒˈeɪdən ɹˈoʊd"),
            ("t͜ʃˈa͡ɪ", "ˈʧaɪ"),
            ("ˌæftɚˈnuːn", "ˌæftɚnˈuːn"),
            ("ˈstɹ̩", "stˈɹ̩"),
        ):
            with self.subTest(left=left, right=right):
                self.assertEqual(canonical(left), canonical(right))
        self.assertIsNone(canonical(None))

    def test_audible_differences_remain_distinct(self):
        for left, right in (
            ("ˈa.bə", "aˈbə"),
            ("bˈæbkɑːk", "bˈæbkˌɑːk"),
            ("wˌʌts", "wˈʌts"),
            ("ɹˈɑːkvɪl", "ɹˈɑkvɪl"),
            ("iː", "iˑ"),
            ("tˈɛɹɪs", "tˈɛɹəs"),
            ("ɝ", "ɜːɹ"),
            ("aɾa", "aɹa"),
            ("nʲa", "na"),
            ("ɹˈɛd ɹˈɑk", "ɹˈɛdɹˈɑk"),
            ("t͡sa", "tsa"),
            ("ˈn̩a", "n̩ˈa"),
        ):
            with self.subTest(left=left, right=right):
                self.assertNotEqual(canonical(left), canonical(right))

    def test_pass_selection_and_candidates_keep_original_ipa(self):
        item = {
            "id": "example", "key": "example", "unit": "word", "target": "Example",
            "frequency": 1, "baseline": "ɡɹˈanɪt", "coverage": [[1, "road"]],
        }
        with patch("pipeline.AGREEMENT_SAMPLE_PERCENT", 0):
            self.assertFalse(second_pass(item, read("ˈgranɪt")))
            self.assertTrue(second_pass(item, read("ˈgranˌɪt")))

        class Replies:
            attempts = {
                1: {"stage": "cal/luna", "response": {
                    "results": [read("grˈeɪ")], "accounting_stop": False}},
                2: {"stage": "cal/sol", "response": {
                    "results": [read("ˈɡɹeɪ")], "accounting_stop": False}},
            }

        candidate, = decisions(Replies(), [item])
        self.assertEqual(candidate["status"], "candidate")
        self.assertEqual(candidate["ipa"], "grˈeɪ")

    def test_approved_selection_uses_frequency_and_canonical_changes(self):
        word = {"id": "example", "unit": "word", "frequency": 1, "baseline": "ɡɹˈanɪt"}
        common = dict(word, unit="phrase", frequency=5)
        rare = dict(common, frequency=4)
        locality = dict(rare, locality=True)
        changed = read("ɡɹˈeɪnɪt")
        encoding_only = read("ˈgranɪt")
        for item, luna, expected in (
            (word, changed, True),
            (common, changed, True),
            (rare, changed, False),
            (locality, None, True),
            (locality, encoding_only, True),
            (common, encoding_only, False),
            (word, encoding_only, False),
            (word, None, False),
            (word, dict(changed, context_dependent=True), False),
            (dict(word, baseline=None), changed, False),
        ):
            with self.subTest(item=item, luna=luna):
                self.assertEqual(bool(select_second_pass([item], {"example": luna},
                                                         LOCALITIES_COMMON5)), expected)
