"""Structural tests for Android CI Gate and trusted integration fallback.

No GitHub API or Android SDK is required.
"""
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[3]
WORKFLOWS = REPO / ".github" / "workflows"


def read(path: str) -> str:
    return (REPO / path).read_text(encoding="utf-8")


class AndroidCiGateWorkflowTests(unittest.TestCase):
    def test_only_ci_pr_receives_pr_events(self):
        entry = read(".github/workflows/ci-pr.yml")
        build = read(".github/workflows/build-by-pull-request.yml")
        self.assertIn("on:\n  pull_request:", entry)
        self.assertIn("branches: [dev, main]", entry)
        self.assertIn("on:\n  # Called by ci-pr.yml", build)
        self.assertIn("  workflow_call:", build)
        self.assertNotRegex(build.split("permissions:", 1)[0], r"(?m)^  pull_request:")
        self.assertIn("uses: ./.github/workflows/build-by-pull-request.yml", entry)
        # PR code never receives the media signing key.
        self.assertNotIn("secrets:", entry)
        self.assertNotIn("MEDIA_APP_PRIVATE_KEY", entry + build)
        self.assertIn("scripts/ci/placeholder_media.py", build)
        # No token must stay in the checkout's git config while PR code runs.
        checkout = build.split("- name: Checkout code", 1)[1].split("- name:", 1)[0]
        self.assertIn("submodules: false", checkout)
        self.assertIn("persist-credentials: false", checkout)

    def test_no_workflow_uses_a_personal_access_token(self):
        for path in WORKFLOWS.glob("*.yml"):
            self.assertNotIn("GH_PAT", path.read_text(encoding="utf-8"), path.name)

    def test_media_token_is_read_only_and_single_repository(self):
        action = read(".github/actions/checkout-private-submodules/action.yml")
        self.assertIn("repositories: OpenVPNGateClientMedia\n", action)
        self.assertEqual(re.findall(r"permission-[a-z-]+: \w+", action), ["permission-contents: read"])
        self.assertRegex(action, r"create-github-app-token@[0-9a-f]{40} ")

    def test_media_key_is_only_used_by_protected_release_jobs(self):
        for path in WORKFLOWS.glob("*.yml"):
            text = path.read_text(encoding="utf-8")
            if path.name.startswith("release-by-"):
                # The main release also needs the signing key, and a job has one environment.
                environment = "release-signing" if path.name == "release-by-main.yml" else "media-read"
                self.assertEqual(re.findall(r"(?m)^\s+environment: (.+)$", text), [environment], path.name)
            elif path.name == "media-validate.yml":
                # Holds the key, so it must run trusted code only.
                self.assertIn("pull_request_target:", text)
                self.assertNotRegex(text, r"(?m)^\s+(ref|repository):")
                self.assertEqual(text.count("run:"), 1)
                self.assertIn("run: python3 -I scripts/ci/validate_media.py\n", text)
            else:
                self.assertNotIn("MEDIA_APP_PRIVATE_KEY", text, path.name)
                self.assertNotIn("checkout-private-submodules", text, path.name)

    def test_gate_is_published_from_live_current_head_only(self):
        entry = read(".github/workflows/ci-pr.yml")
        self.assertIn("pull-requests: read", entry)
        self.assertIn("github.rest.pulls.get", entry)
        self.assertIn("livePr.data.head.sha !== pr.head.sha", entry)
        # A moved target branch must fail closed instead of certifying an
        # obsolete merge context.
        publisher = entry.split("\n  gate:", 1)[1]
        self.assertIn("github.rest.repos.getBranch", publisher)
        self.assertIn("liveBase.data.commit.sha !== pr.base.sha", publisher)
        self.assertIn("livePr.data.base.ref !== pr.base.ref", publisher)
        self.assertIn("contents: read", publisher)
        self.assertLess(publisher.index("liveBase.data.commit.sha !== pr.base.sha"),
                        publisher.index("createCommitStatus"))

    def test_gate_is_published_from_same_pr_run_only_on_success(self):
        entry = read(".github/workflows/ci-pr.yml")
        self.assertIn("needs: [changes, build]", entry)
        self.assertIn("if: ${{ always() && github.event_name == 'pull_request' }}", entry)
        self.assertIn("statuses: write", entry)
        self.assertIn("context: 'CI Gate'", entry)
        self.assertIn("context.payload.pull_request.head.sha", entry)
        self.assertIn("const docsOnly = changesOk && heavy === 'false' && build === 'skipped'", entry)
        self.assertIn("const buildPassed = changesOk && heavy === 'true' && build === 'success'", entry)
        self.assertIn("state: ok ? 'success' : 'failure'", entry)
        self.assertIn("actions/runs/", entry)

    def test_classifier_only_uses_trusted_base_script_and_fails_closed(self):
        entry = read(".github/workflows/ci-pr.yml")
        self.assertIn("name: Classify Android PR changes", entry)
        self.assertIn("ref: ${{ github.event.pull_request.base.sha }}", entry)
        self.assertIn("submodules: false", entry)
        self.assertIn("persist-credentials: false", entry)
        self.assertIn("refs/pull/${PR_NUMBER}/head", entry)
        self.assertIn("git show \"${BASE_SHA}:scripts/ci/classify_pr_changes.py\"", entry)
        self.assertIn("echo \"run_heavy_ci=true\"", entry)
        self.assertIn("needs.changes.outputs.run_heavy_ci == 'true'", entry)
        self.assertNotIn("paths-ignore:", entry)
        self.assertNotIn("paths:", entry)

    def test_integration_is_dispatch_only_and_separates_trust(self):
        entry = read(".github/workflows/ci-integration.yml")
        start = entry.split("permissions: {}", 1)[0]
        self.assertRegex(start, r"(?m)^  workflow_dispatch:")
        self.assertNotRegex(start, r"(?m)^  pull_request:")
        self.assertIn("needs: integration-build", entry)
        self.assertIn("if: ${{ success() }}", entry)
        self.assertIn("python3 -I scripts/ci/integration_ci.py prepare", entry)
        self.assertIn("python3 -I scripts/ci/integration_ci.py publish", entry)
        self.assertIn("statuses: write", entry)
        build = entry.split("  integration-build:", 1)[1].split("  publish-evidence:", 1)[0]
        self.assertNotIn("statuses: write", build)
        self.assertIn("persist-credentials: false", build)
        self.assertNotIn("MEDIA_APP_PRIVATE_KEY", entry)
        self.assertIn("scripts/ci/placeholder_media.py", build)
        self.assertIn("cache-disabled: true", build)
        self.assertIn("testDebugUnitTestApp", build)
        self.assertIn("assembleDebugApp", build)
        self.assertIn("assembleReleaseApp", build)
        self.assertIn("bundleReleaseApp", build)
        self.assertIn("TREE: ${{ needs.integration-build.outputs.tree }}", entry)

    def test_integration_validates_trusted_wrapper_before_engine_checkout(self):
        entry = read(".github/workflows/ci-integration.yml")
        build = entry.split("  integration-build:", 1)[1].split("  publish-evidence:", 1)[0]
        initial_checkout = build.index("- name: Checkout trusted dev without submodules")
        wrapper_validation = build.index("- name: Set up Gradle without caching PR code")
        trusted_submodules = build.index("- name: Initialize trusted dev submodules without private media")
        merge_preparation = build.index("- name: Validate dispatch and prepare exact merge tree")
        merged_wrapper_guard = build.index("- name: Check exact merge retains validated application wrapper")
        submodule_verification = build.index("- name: Verify merged submodule pointers")
        builds = build.index("- name: Android unit tests, mobile and TV debug/release builds")
        self.assertTrue(
            initial_checkout < wrapper_validation < trusted_submodules <
            merge_preparation < merged_wrapper_guard < submodule_verification < builds
        )
        self.assertIn("submodules: false", build[initial_checkout:wrapper_validation])
        self.assertIn("validate-wrappers: true", build[wrapper_validation:trusted_submodules])
        self.assertIn("scripts/ci/placeholder_media.py", build[trusted_submodules:merge_preparation])
        self.assertEqual(build.count("persist-credentials: false"), 1)
        self.assertIn('git diff --quiet "$BASE_SHA" -- src/gradle/wrapper/gradle-wrapper.jar',
                      build[merged_wrapper_guard:submodule_verification])
        self.assertIn("cache-disabled: true", build[wrapper_validation:trusted_submodules])

    def test_verifier_pins_dev_live_base_and_merge_tree(self):
        code = read("scripts/ci/integration_ci.py")
        self.assertIn('TARGET_BASE_BRANCH = "dev"', code)
        self.assertIn('TARGET_BASE_REF = "refs/heads/dev"', code)
        self.assertIn('CONTEXT = "Integration CI Gate"', code)
        self.assertIn('description = f"pr={pr} base={base} tree={tree}"', code)
        self.assertIn('parents != [base, head]', code)
        self.assertIn('merge_tree.get("sha") != tree', code)
        self.assertIn('state": "success"', code)
        self.assertEqual(len(re.findall(r'CONTEXT = "Integration CI Gate"', code)), 1)


if __name__ == "__main__":
    unittest.main()
