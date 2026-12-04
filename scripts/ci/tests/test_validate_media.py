from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import placeholder_media  # noqa: E402
import validate_media as media  # noqa: E402

HEAD = "a" * 40
GOOD = ["Logo/appicon.png", "Logo/appbanner_GP_1280x720.png", *media.VIDEOS]


def fetcher(files, available=True):
    def fetch(url, token):
        if "/contents/media" in url:
            return {"type": "submodule", "sha": "b" * 40}
        if not available:
            raise OSError("HTTP 404")
        return {"tree": [{"type": "blob", "path": f, "size": 1} for f in files]}
    return fetch


class ValidateMediaTests(unittest.TestCase):
    def run_validate(self, fetch):
        return media.validate("owner/app", HEAD, "r", "m", fetch)

    def test_complete_revision_passes(self):
        self.assertEqual(self.run_validate(fetcher(GOOD)), [])

    def test_each_missing_asset_fails(self):
        for absent in GOOD:
            self.assertTrue(self.run_validate(fetcher([f for f in GOOD if f != absent])), absent)

    def test_unavailable_revision_is_not_a_pass(self):
        with self.assertRaises(OSError):
            self.run_validate(fetcher(GOOD, available=False))

    def test_placeholders_follow_the_same_contract(self):
        files = {p.removeprefix("media/") for p in placeholder_media.FILES}
        self.assertEqual(media.missing_assets(files), [])

    def test_placeholder_splash_is_a_one_shot_animation(self):
        data = placeholder_media.GIF
        control = b"\x21\xf9\x04\x00\x0a\x00"  # graphic control with a nonzero delay
        self.assertEqual(data.count(control), 2)
        self.assertNotIn(b"NETSCAPE", data)


if __name__ == "__main__":
    unittest.main()
