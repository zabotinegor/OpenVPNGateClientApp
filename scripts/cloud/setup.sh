#!/bin/bash
# Android build tools for OpenVPNGateClientApp cloud sessions. Safe to run again.
set -euo pipefail
# The checkout this file is in, or for the copy saved in the environment, the one next to it.
HERE=$(cd "$(dirname "$0")/../.." && pwd)
[ -f "$HERE/src/gradlew" ] || HERE=$PWD/OpenVPNGateClientApp
REPO="${REPO:-$HERE}"
[ -f "$REPO/src/gradlew" ] || { echo "No OpenVPNGateClientApp here, nothing to do"; exit 0; }
SDK=/opt/android-sdk
JDK=/usr/lib/jvm/java-17-openjdk-amd64
TOOLS=commandlinetools-linux-17093898_latest.zip
SHA1=004febf4fc1c08a429c3a8bb9811ce5b48c69652
LOGS=$(mktemp -d)

packages() {
  if command -v swig && [ -x $JDK/bin/javac ]; then return; fi
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends swig openjdk-17-jdk-headless
}

sources() {
  cd "$REPO"
  git submodule update --init --recursive --depth 1 --jobs 4 -- src/external/OpenVPNEngine
  # Stand-ins for private artwork. The build copies the animations over tracked files,
  # so take those very files: git stays clean.
  if [ ! -e media/Logo/appicon.png ]; then
    python3 -I scripts/ci/placeholder_media.py .
    git show HEAD:src/tv/src/main/res/raw/splash_intro.gif > "media/Video/Logo text in right.gif"
    git show HEAD:src/mobile/src/main/res/raw/splash_intro.gif > "media/Video/Logo text in bottom.gif"
  fi
  # Both files are ignored by git; the server names never resolve.
  [ -e src/local.properties ] || echo "sdk.dir=$SDK" > src/local.properties
  [ -e servers.local.json ] || echo '{"PRIMARY_SERVERS_URL": "https://primary.example.invalid/",
    "FALLBACK_SERVERS_URL": "https://fallback.example.invalid/"}' > servers.local.json
  mkdir -p ~/.gradle/init.d
  grep -qs java.home ~/.gradle/gradle.properties ||
    echo "org.gradle.java.home=$JDK" >> ~/.gradle/gradle.properties
  # Maven Central often answers 429 here: try Google's public mirror of it first.
  cat > ~/.gradle/init.d/mirror.gradle <<'END'
def mirror = 'https://maven-central.storage-download.googleapis.com/maven2/'
settingsEvaluated { s ->
  [s.pluginManagement, s.dependencyResolutionManagement]*.repositories.each { repos ->
    def all = repos.toList()
    repos.clear()
    all.each {
      if (it.url.host == 'repo.maven.apache.org') repos.maven { name = 'Mirror'; url = uri(mirror) }
      repos.add(it)
    }
  }
}
allprojects { tasks.withType(Test).configureEach { systemProperty 'robolectric.dependency.repo.url', mirror } }
END
}

sdk() {
  local bin=$SDK/cmdline-tools/latest/bin
  if [ ! -x $bin/sdkmanager ]; then
    cd "$(mktemp -d)"
    curl -fsSLO --retry 4 https://dl.google.com/android/repository/$TOOLS
    echo "$SHA1  $TOOLS" | sha1sum -c -
    unzip -q $TOOLS
    mkdir -p $SDK/cmdline-tools
    mv cmdline-tools $SDK/cmdline-tools/latest
  fi
  # Accepts the Android SDK licence, the only one these packages have.
  (yes || true) 2>&- | $bin/sdkmanager --sdk_root=$SDK --channel=0 platform-tools \
    "platforms;android-36" "platforms;android-37.0" "build-tools;35.0.0" "build-tools;36.0.0" \
    "cmake;3.22.1" "ndk;29.0.14206865" > /dev/null
}

# Downloads Gradle and the libraries ahead of the first build.
libraries() {
  cd "$REPO/src"
  echo 'allprojects { tasks.register("fetch") { doLast { configurations.findAll { it.canBeResolved }.each {
    try { it.incoming.artifactView { lenient(true) }.files.files } catch (e) { println e } } } } }' > "$LOGS/f.gradle"
  timeout 150 ./gradlew --no-daemon -I "$LOGS/f.gradle" fetch
}

run() {
  set +e
  (set -e; $1) > "$LOGS/$1" 2>&1
  local r=$?
  echo "$1: exit $r after ${SECONDS}s"
  [ $r = 0 ] || tail -n 20 "$LOGS/$1"
  return $r
}
# A failure is shown but does not keep the session from starting.
run packages & run sources & run sdk & wait
run libraries || echo "Setup is incomplete: run this script again"
