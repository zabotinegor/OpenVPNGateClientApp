#!/bin/bash
# Builds and tests the app in a cloud session, following build-by-pull-request.yml.
#   bash scripts/cloud/build-and-test.sh                  everything
#   bash scripts/cloud/build-and-test.sh scripts tests    only the named steps
# Steps: scripts (Python CI tests), tests (unit tests), debug (APKs), release (unsigned APKs).
# A failed step does not stop the others; the exit code is 1 if any step failed.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
LOGS=${LOGS:-/tmp/android-build-logs}
SDK=/opt/android-sdk
export PYTHONDONTWRITEBYTECODE=1
# Test names hold non-ASCII characters and become file names: Java needs a UTF-8 locale for that.
export LC_ALL=C.UTF-8
mkdir -p "$LOGS"
cd "$REPO"

ready() {
  command -v swig > /dev/null && [ -d "$SDK/ndk" ] && [ -d "$SDK/platforms/android-37.0" ] &&
    [ -e src/external/OpenVPNEngine/main/src/main/cpp/openvpn3/CMakeLists.txt ] &&
    [ -e media/Logo/appicon.png ] && [ -e src/local.properties ]
}
if ! ready; then
  REPO="$REPO" bash scripts/cloud/setup.sh
  ready || { echo "setup failed, see above"; exit 1; }
fi

FAILED=0
step() {
  local name=$1 start=$SECONDS state=ok
  shift
  "$@" > "$LOGS/$name.log" 2>&1 || { state=FAIL; FAILED=1; }
  echo "$name: $state, $((SECONDS - start))s, log $LOGS/$name.log"
  [ "$state" = ok ] || grep -nE '^(FAIL|ERROR):|FAILED|What went wrong|^> |^e: ' "$LOGS/$name.log" | grep -v '> Task .*[^D]$' | head -n 20
}
gradle() { (cd src && bash ./gradlew --max-workers=4 "$@"); }
unit_tests() {
  # Old reports must not count as a result of this run.
  rm -rf src/{core,mobile,tv}/build/test-results/testDebugUnitTest
  gradle --continue testDebugUnitTestApp
}
count_tests() {
  python3 -I - <<'PY'
import glob, sys
import xml.etree.ElementTree as ET
total = bad = skipped = 0
for path in glob.glob("src/*/build/test-results/testDebugUnitTest/*.xml"):
    suite = ET.parse(path).getroot()
    total += int(suite.get("tests"))
    bad += int(suite.get("failures")) + int(suite.get("errors"))
    skipped += int(suite.get("skipped"))
print(f"unit tests: {total - bad - skipped} passed, {bad} failed, {skipped} skipped, {total} in all")
sys.exit(total == 0)
PY
}

for name in "${@:-scripts tests debug release}"; do for s in $name; do
  case $s in
    scripts) step scripts python3 -m unittest discover -s scripts/ci/tests -p 'test_*.py' -v ;;
    tests) step tests unit_tests; count_tests || FAILED=1 ;;
    debug) step debug gradle :mobile:assembleDebug :tv:assembleDebug ;;
    release) step release gradle assembleReleaseApp ;;
    *) echo "unknown step: $s"; exit 2 ;;
  esac
done; done
exit "$FAILED"
