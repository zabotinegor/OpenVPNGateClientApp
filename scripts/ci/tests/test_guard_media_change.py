from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import guard_media_change as guard  # noqa: E402


def fetcher(head_sha, required):
    def fetch(url, token):
        if "/rules/branches/" in url:
            return [{"type": "required_status_checks",
                     "parameters": {"required_status_checks": [{"context": c} for c in required]}}]
        return {"sha": head_sha if url.endswith("head") else "old", "submodule_git_url": "u"}
    return fetch


class GuardMediaChangeTests(unittest.TestCase):
    def check(self, head_sha, required):
        return guard.problem("o/r", "dev", "base", "head", "t", fetcher(head_sha, required))

    def test_unchanged_pointer_passes(self):
        self.assertIsNone(self.check("old", []))

    def test_change_without_required_validation_fails(self):
        self.assertIn("not a required check", self.check("new", ["CI Gate"]))

    def test_change_with_required_validation_passes(self):
        self.assertIsNone(self.check("new", ["CI Gate", "Media validation"]))


if __name__ == "__main__":
    unittest.main()
