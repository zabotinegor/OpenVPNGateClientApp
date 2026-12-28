"""Structural tests for GitHub Actions release signing and cache contracts.

Only GitHub Actions is in scope. No GitHub API, secrets or Android SDK are
required: the tests read the workflow and Gradle files as text.
"""
import base64
import os
from pathlib import Path
import re
import subprocess
import textwrap
import unittest

REPO = Path(__file__).resolve().parents[3]

# Published with the request signing contract: the bytes 0..31. Not a secret.
PUBLIC_TEST_KEY = base64.b64encode(bytes(range(32))).decode()

RELEASE_WORKFLOWS = (
    ".github/workflows/release-by-dev.yml",
    ".github/workflows/release-by-main.yml",
    ".github/workflows/release-by-tag.yml",
)
PULL_REQUEST_WORKFLOWS = (
    ".github/workflows/ci-pr.yml",
    ".github/workflows/build-by-pull-request.yml",
)


def read(path: str) -> str:
    return (REPO / path).read_text(encoding="utf-8")


def step(text: str, name: str) -> str:
    """Return the body of the step named `name` (up to the next step)."""
    marker = f"- name: {name}"
    assert marker in text, f"step '{name}' not found"
    return text.split(marker, 1)[1].split("\n      - name:", 1)[0]


class ReleaseSigningContractTests(unittest.TestCase):
    def test_release_workflows_decode_keystore_from_signing_secret(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                self.assertEqual(text.count("- name: Decode Keystore"), 1)
                decode = step(text, "Decode Keystore")
                self.assertIn("secrets.SIGNING_KEY_BASE64", decode)
                self.assertIn("base64 --decode > keystore.jks", decode)
                for secret in ("KEY_ALIAS", "KEY_PASSWORD", "STORE_PASSWORD"):
                    self.assertIn(f"secrets.{secret}", decode)
                self.assertIn("storeFile=keystore.jks", decode)
                self.assertIn("working-directory: ./src", decode)

    def test_release_build_runs_after_keystore_decode_in_same_directory(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                self.assertLess(text.index("- name: Decode Keystore"),
                                text.index("- name: Stage Artifacts"))
                stage = step(text, "Stage Artifacts")
                self.assertIn("./gradlew", stage)
                self.assertIn("stageReleaseArtifacts", stage)
                self.assertIn("working-directory: ./src", stage)

    def test_gradle_signs_release_with_keystore_properties(self):
        # The decoded keystore.properties lives in src/ (the Gradle root).
        for path in ("src/mobile/build.gradle.kts", "src/tv/build.gradle.kts"):
            with self.subTest(module=path):
                text = read(path)
                self.assertIn('rootProject.file("keystore.properties")', text)
                self.assertIn('signingConfig = signingConfigs.getByName("release")', text)

    def test_pull_request_workflows_do_not_decode_keystore(self):
        for path in PULL_REQUEST_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                self.assertNotIn("Decode Keystore", text)
                self.assertNotIn("SIGNING_KEY_BASE64", text)
                self.assertNotIn("keystore.jks", text)
                self.assertNotIn("keystore.properties", text)
                for secret in ("KEY_ALIAS", "KEY_PASSWORD", "STORE_PASSWORD"):
                    self.assertNotIn(f"secrets.{secret}", text)

    def test_pull_request_workflows_are_pull_request_triggered(self):
        self.assertIn("on:\n  pull_request:", read(PULL_REQUEST_WORKFLOWS[0]))
        self.assertIn("workflow_call:", read(PULL_REQUEST_WORKFLOWS[1]))


class CanonicalEndpointContractTests(unittest.TestCase):
    def test_release_workflows_validate_endpoints_before_building(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                self.assertEqual(text.count("- name: Validate production endpoint configuration"), 1)
                validate = step(text, "Validate production endpoint configuration")
                self.assertIn("validate-production-endpoints.sh --mode strict --require-versions-api", validate)
                for name in ("PRIMARY_SERVERS_URL", "FALLBACK_SERVERS_URL", "VERSIONS_API_BASE_URL"):
                    self.assertIn(f"{name}: ${{{{ vars.{name} }}}}", validate)
                self.assertNotIn("secrets.", validate)
                self.assertLess(text.index("- name: Validate production endpoint configuration"),
                                text.index("- name: Stage Artifacts"))

    def test_release_workflows_verify_artifacts_before_tagging_and_publishing(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                name = "- name: Verify release artifacts embed the canonical API origin"
                self.assertEqual(text.count(name), 1)
                verify = step(text, "Verify release artifacts embed the canonical API origin")
                self.assertIn("verify-artifact-endpoints.sh", verify)
                self.assertIn("EXPECTED_ORIGIN: ${{ vars.PRIMARY_SERVERS_URL }}", verify)
                run_lines = verify.split("run:", 1)[1]
                self.assertIn('verify-artifact-endpoints.sh "$EXPECTED_ORIGIN"', run_lines)
                self.assertIn('inspect-buildconfig-origin.py "$EXPECTED_ORIGIN" '
                              'src/core/build/generated/source/buildConfig/release', run_lines)
                self.assertNotIn("${{", run_lines)
                self.assertNotIn("working-directory", verify)
                self.assertIn("output/*.apk output/*.aab", verify)
                self.assertGreater(text.index(name), text.index("- name: Stage Artifacts"))
                for later in ("- name: Push unified version release", "- name: Publish"):
                    if later in text:
                        self.assertLess(text.index(name), text.index(later))

    def test_release_workflows_use_the_same_endpoint_variables(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                text = read(path)
                self.assertIn("ORG_GRADLE_PROJECT_PRIMARY_SERVERS_URL: ${{ vars.PRIMARY_SERVERS_URL }}", text)
                self.assertIn("ORG_GRADLE_PROJECT_FALLBACK_SERVERS_URL: ${{ vars.FALLBACK_SERVERS_URL }}", text)
                self.assertIn("VERSIONS_API_BASE_URL: ${{ vars.VERSIONS_API_BASE_URL }}", text)
                self.assertIn("VERSIONS_API_KEY: ${{ secrets.VERSIONS_API_KEY }}", text)

    def test_pull_request_build_only_warns_about_endpoint_configuration(self):
        build = read(PULL_REQUEST_WORKFLOWS[1])
        check = step(build, "Check endpoint scripts and configuration")
        self.assertIn("validate-production-endpoints.sh --mode warn", check)
        self.assertNotIn("--mode strict", check)

    def test_endpoint_scripts_hardcode_only_the_retired_and_canonical_hosts(self):
        for path in (".github/ci/validate-production-endpoints.sh",
                     ".github/ci/verify-artifact-endpoints.sh"):
            with self.subTest(script=path):
                self.assertIn("openvpngateclient.azurewebsites.net", read(path))

    def test_gradle_rejects_retired_host_for_release_builds(self):
        text = read("src/core/build.gradle.kts")
        self.assertIn("openvpngateclient.azurewebsites.net", text)
        self.assertIn("isRetiredPublicHost", text)


class GradleCacheContractTests(unittest.TestCase):
    def test_release_workflows_set_cache_read_only_false_explicitly(self):
        for path in RELEASE_WORKFLOWS:
            with self.subTest(workflow=path):
                setup = step(read(path), "Setup Gradle")
                self.assertIn("gradle/actions/setup-gradle@v3", setup)
                self.assertRegex(setup, r"(?m)^\s+cache-read-only: false\s*$")

    def test_pull_request_build_sets_cache_read_only_true_explicitly(self):
        setup = step(read(PULL_REQUEST_WORKFLOWS[1]), "Setup Gradle")
        self.assertRegex(setup, r"(?m)^\s+cache-read-only: true\s*$")


class TestSignedReleaseApkContractTests(unittest.TestCase):
    def test_pull_request_release_apks_use_a_throwaway_key_and_no_secret(self):
        text = read(PULL_REQUEST_WORKFLOWS[1])
        sign = step(text, "Sign release APKs with a throwaway key (test builds)")
        self.assertIn("-genkeypair", sign)
        self.assertIn("openssl rand", sign)
        self.assertNotIn("secrets.", sign)
        for app in ("mobile", "tv"):
            upload = step(text, f"Upload test-signed release APK ({app})")
            self.assertIn(f"name: apk-{app}-release-test-signed_", upload)
            self.assertIn("retention-days: 3", upload)


class RequestSigningContractTests(unittest.TestCase):
    MAIN = ".github/workflows/release-by-main.yml"

    def test_release_from_main_requires_the_key_from_an_environment(self):
        text = read(self.MAIN)
        self.assertIn("    environment: release-signing\n", text)
        stage = step(text, "Stage Artifacts")
        self.assertIn("APP_SIGNING_KEY: ${{ secrets.APP_SIGNING_KEY }}", stage)
        self.assertIn("APP_SIGNING_KEY_ID: ${{ vars.APP_SIGNING_KEY_ID }}", stage)
        self.assertIn("APP_SIGNING_REQUIRED: 'true'", stage)

    def test_no_other_workflow_receives_the_release_key(self):
        literals = {}
        for path in sorted((REPO / ".github/workflows").glob("*.yml")):
            text = path.read_text(encoding="utf-8")
            if path.name == "release-by-main.yml":
                self.assertNotIn(PUBLIC_TEST_KEY, text)
                continue
            with self.subTest(workflow=path.name):
                self.assertNotIn("secrets.APP_SIGNING", text)
                self.assertNotIn("vars.APP_SIGNING", text)
                self.assertNotIn("release-signing", text)
            for value in re.findall(r"(?m)^\s*APP_SIGNING_KEY(?:_ID)?:\s*(.+)$", text):
                literals.setdefault(path.name, []).append(value)
        self.assertEqual(literals, {"build-by-pull-request.yml": [PUBLIC_TEST_KEY, "test-1"]})

    def test_only_the_release_build_step_of_the_pr_check_signs(self):
        text = read(PULL_REQUEST_WORKFLOWS[1])
        self.assertEqual(text.count("APP_SIGNING_KEY:"), 1)
        build = step(text, "Build Release APKs (test build, signs requests with the public test key)")
        self.assertIn(f"APP_SIGNING_KEY: {PUBLIC_TEST_KEY}", build)
        self.assertNotIn("APP_SIGNING", step(text, "Build Debug APKs (mobile + tv)"))

    def test_release_from_main_refuses_the_public_test_key(self):
        text = read(self.MAIN)
        self.assertLess(text.index("- name: Refuse the public test key"), text.index("- name: Stage Artifacts"))
        script = textwrap.dedent(step(text, "Refuse the public test key").split("        run: |\n", 1)[1])

        def accepted(key: str, key_id: str) -> bool:
            env = {**os.environ, "APP_SIGNING_KEY": key, "APP_SIGNING_KEY_ID": key_id}
            return subprocess.run(["bash", "-c", script], env=env, capture_output=True).returncode == 0

        other = base64.b64encode(bytes(range(1, 33))).decode()
        self.assertTrue(accepted(other, "live-1"))
        self.assertFalse(accepted(other, "test-1"))
        self.assertFalse(accepted(other, " test-1\n"))
        self.assertFalse(accepted(PUBLIC_TEST_KEY, "live-1"))
        self.assertFalse(accepted(PUBLIC_TEST_KEY + "\n", "live-1"))
        self.assertFalse(accepted("not base64 !", "live-1"))


if __name__ == "__main__":
    unittest.main()
