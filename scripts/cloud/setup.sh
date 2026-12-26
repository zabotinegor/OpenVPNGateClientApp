#!/bin/bash
# Android build tools for OpenVPNGateClientApp cloud sessions. Safe to run again.
set -euo pipefail
REPO="${REPO:-$PWD/OpenVPNGateClientApp}"
if [ ! -f "$REPO/src/gradlew" ]; then echo "OpenVPNGateClientApp is not here, nothing to do"; exit 0; fi
SDK=/opt/android-sdk
JDK=/usr/lib/jvm/java-17-openjdk-amd64
TOOLS=commandlinetools-linux-17093898_latest.zip
TOOLS_SHA1=004febf4fc1c08a429c3a8bb9811ce5b48c69652
LOGS=$(mktemp -d)
system_packages() {
  if command -v swig && [ -x "$JDK/bin/javac" ]; then return 0; fi
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends swig openjdk-17-jdk-headless
}

sources() {
  cd "$REPO"
  git submodule update --init --recursive --depth 1 --jobs 4 -- src/external/OpenVPNEngine
  # The real artwork is private, so the CI script writes stand-ins. The build copies the two
  # animations over tracked files: use those very files, so that a build leaves git clean.
  if [ ! -e media/Logo/appicon.png ]; then
    python3 -I scripts/ci/placeholder_media.py .
    git show HEAD:src/tv/src/main/res/raw/splash_intro.gif > "media/Video/Logo text in right.gif"
    git show HEAD:src/mobile/src/main/res/raw/splash_intro.gif > "media/Video/Logo text in bottom.gif"
  fi
  # Ignored by git. The server names are stand-ins that never resolve.
  [ -e src/local.properties ] || echo "sdk.dir=$SDK" > src/local.properties
  [ -e servers.local.json ] || [ -e src/servers.local.json ] || printf '%s\n' \
    '{"PRIMARY_SERVERS_URL": "https://primary.example.invalid/",' \
    ' "FALLBACK_SERVERS_URL": "https://fallback.example.invalid/"}' > servers.local.json
  # Google's public mirror of Maven Central comes first, Maven Central itself stays as the fallback.
  mkdir -p ~/.gradle/init.d
  cat > ~/.gradle/init.d/central-mirror.gradle <<'GRADLE'
def mirror = 'https://maven-central.storage-download.googleapis.com/maven2/'
settingsEvaluated { s ->
  [s.pluginManagement.repositories, s.dependencyResolutionManagement.repositories].each { repos ->
    def all = repos.toList()
    repos.clear()
    all.each {
      if (it.hasProperty('url') && it.url.host == 'repo.maven.apache.org') {
        repos.maven { name = 'CentralMirror'; url = uri(mirror) }
      }
      repos.add(it)
    }
  }
}
allprojects { tasks.withType(Test).configureEach { systemProperty 'robolectric.dependency.repo.url', mirror } }
GRADLE
  # Maven Central limits busy addresses for a while (429): retry slower, up to about two minutes.
  grep -qs '^org.gradle.java.home=' ~/.gradle/gradle.properties || printf '%s\n' \
    "org.gradle.java.home=$JDK" \
    "systemProp.org.gradle.internal.repository.max.tentatives=8" \
    "systemProp.org.gradle.internal.repository.initial.backoff=1000" >> ~/.gradle/gradle.properties
}

android_sdk() {
  local manager="$SDK/cmdline-tools/latest/bin/sdkmanager" tmp
  if [ ! -x "$manager" ]; then
    tmp=$(mktemp -d)
    curl -fsSL --retry 4 -o "$tmp/tools.zip" "https://dl.google.com/android/repository/$TOOLS"
    echo "$TOOLS_SHA1  $tmp/tools.zip" | sha1sum -c -
    unzip -q "$tmp/tools.zip" -d "$tmp"
    mkdir -p "$SDK/cmdline-tools"
    mv "$tmp/cmdline-tools" "$SDK/cmdline-tools/latest"
  fi
  # Answers only the licence of the packages named here (stable channel): the Android SDK licence.
  yes 2>/dev/null | "$manager" --sdk_root="$SDK" --channel=0 "platform-tools" \
    "platforms;android-36" "platforms;android-37.0" "build-tools;35.0.0" \
    "build-tools;36.0.0" "cmake;3.22.1" "ndk;29.0.14206865" > /dev/null || [ "${PIPESTATUS[1]}" -eq 0 ]
}

# Downloads Gradle and the libraries now, so a session does not have to. A build fetches what is missing.
libraries() {
  cd "$REPO/src"
  cat > "$LOGS/fetch.init.gradle" <<'GRADLE'
allprojects { tasks.register("fetchLibraries") { doLast {
  configurations.findAll { it.canBeResolved }.each {
    try { it.incoming.artifactView { lenient(true) }.files.files } catch (Exception e) { println e.message } }
} } }
GRADLE
  timeout 150 ./gradlew --no-daemon --max-workers=4 -I "$LOGS/fetch.init.gradle" fetchLibraries
}

run() {
  local s=$SECONDS r
  set +e; ( set -e; "$1" ) > "$LOGS/$1" 2>&1; r=$?
  echo "$1: $((SECONDS - s))s, exit $r"; return $r
}
run system_packages & P1=$!
run sources & P2=$!
run android_sdk & P3=$!
FAILED=0
for p in $P1 $P2 $P3; do wait "$p" || FAILED=1; done
if [ "$FAILED" -ne 0 ]; then
  # A session with a clear message is more use than one that does not start.
  tail -n 30 "$LOGS"/*; echo "ANDROID SETUP FAILED, see above; run this script again"; exit "${STRICT:-0}"
fi
run libraries || true
rm -rf "$LOGS"
