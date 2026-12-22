#!/usr/bin/env python3
"""Tests for generate.py and the credential-rules.json it wrote. Run on macOS: the drift check compiles the
rules with ICU (osascript) and Go, as generate.py does."""

import json
import os
import re
import subprocess
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import generate  # noqa: E402

with open(generate.OUTPUT, encoding="utf-8") as f:
    RULES = json.load(f)


class VisiblePrefixes(unittest.TestCase):
    def test_every_rule_annotates_its_static_part(self):
        for rule in RULES["rules"]:
            with self.subTest(rule=rule["id"]):
                self.assertIn("visible", rule)
                generate.check_visible(rule)

    def test_a_prefix_never_reaches_past_the_fixed_characters(self):
        too_long = [
            ({"regex": r"\bglpat-[0-9a-zA-Z_-]{20}", "visible": ["glpat-x"]}, "random character"),
            ({"regex": r"\bxox[a-z]-[0-9]{10}", "visible": ["xoxb"]}, "class of 26 is random"),
            ({"regex": r"\b(?:ghp|gho)_[0-9a-z]{36}", "visible": ["ghx_"]}, "not an alternative"),
            ({"regex": r"key=([0-9a-f]{32})", "visible": ["key="]}, "outside the secret group"),
            ({"regex": r"\bAKIA", "visible": ["AKIA"]}, "nothing random follows"),
            ({"regex": r"(a)|(bcd[0-9]+)", "visible": ["bcd"]}, "first non-empty group varies"),
        ]
        for rule, why in too_long:
            with self.subTest(why=why):
                with self.assertRaises(generate.RuleError):
                    generate.check_visible(rule)

    def test_fixed_choices_are_allowed(self):
        for rule in [
            {"regex": r"\b(?:sk|rk)_(?:test|live)_[a-z0-9]{10}", "visible": ["sk_test_", "rk_live_"]},
            {"regex": r"\bdo[opr]_v1_[a-f0-9]{64}", "visible": ["dop_v1_"]},
            {"regex": r"(?i)\b(GLPAT-[a-z0-9]{20})", "visible": ["glpat-"]},
            {"regex": r"\b((live|test)_[a-f0-9]{35})", "visible": ["live_"]},
            {"regex": r"\bsk-[a-z0-9]{20}", "visible": []},
        ]:
            with self.subTest(regex=rule["regex"]):
                generate.check_visible(rule)


class Rewriting(unittest.TestCase):
    def test_go_syntax_reads_the_same_everywhere(self):
        cases = {
            r"\b(p8e-(?i)[a-z0-9]{32})": r"\b(p8e-(?i:[a-z0-9]{32}))",
            r"x(?i)ab|cd": r"x(?i:ab)|(?i:cd)",
            r"[[:alnum:]]{3}": r"[0-9A-Za-z]{3}",
            r"\${{[^}]+}}": r"\$\{\{[^\}]+\}\}",
            r"a{2,3}b{4}": r"a{2,3}b{4}",
            r"(?P<alg>ab)c": r"(ab)c",
        }
        for go, portable in cases.items():
            with self.subTest(go=go):
                self.assertEqual(generate.rewrite(go), portable)

    def test_rewritten_flags_keep_their_meaning(self):
        rewritten = re.compile(generate.rewrite(r"x(?i)ab|cd"))
        self.assertTrue(rewritten.fullmatch("xAB"))
        self.assertTrue(rewritten.fullmatch("CD"))
        self.assertFalse(rewritten.fullmatch("XAB"))


class Output(unittest.TestCase):
    def test_every_gitleaks_rule_is_imported_or_listed_as_skipped(self):
        with open(generate.SOURCE, encoding="utf-8") as f:
            upstream = {r["id"] for r in generate.load_upstream(json.load(f))}
        ours = {r["id"] for r in RULES["rules"]}
        skipped = set(RULES["gitleaks"]["skipped"])
        self.assertEqual(upstream - ours - skipped, set())
        self.assertEqual(len((upstream & ours) - skipped), RULES["gitleaks"]["imported"])

    def test_every_rule_runs_fast_on_a_clipping_holding_every_keyword(self):
        # Python's re backtracks like ICU and PCRE2. The slowest rule kept takes about 0.13 s of CPU time on an M4; a rule
        # far past that gets a "skip" in flycut-rules.json, so the generated file never depends on load.
        text = generate.stress_text(RULES["rules"])
        for rule in RULES["rules"]:
            with self.subTest(rule=rule["id"]):
                regex = re.compile(rule["regex"])
                start = time.process_time()
                for _ in regex.finditer(text):
                    pass
                self.assertLess(time.process_time() - start, 2.0)

    def test_generated_file_is_up_to_date(self):
        result = subprocess.run([sys.executable, generate.__file__, "--check"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
