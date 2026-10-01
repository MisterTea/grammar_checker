#!/bin/zsh
# Builds a signed release APK. The keystore lives outside the repo and is
# created on first use; keep it, since updates must be signed with the same key.
# Usage: scripts/package_release.sh [output-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${${1:-${ROOT}/build/dist}:A}"
SIGNING_DIR="${HOME}/Library/Application Support/GrammarChecker-signing"
KEYSTORE="${SIGNING_DIR}/android-release.jks"
PASSWORD_FILE="${SIGNING_DIR}/android-release-password"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"

if [[ ! -f "${KEYSTORE}" ]]; then
  mkdir -p "${SIGNING_DIR}"
  chmod 700 "${SIGNING_DIR}"
  (umask 077; openssl rand -hex 24 > "${PASSWORD_FILE}")
  "${JAVA_HOME}/bin/keytool" -genkeypair -keystore "${KEYSTORE}" -alias grammarchecker \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=GrammarChecker" \
    -storepass "$(<"${PASSWORD_FILE}")" -keypass "$(<"${PASSWORD_FILE}")"
fi

export GRAMMAR_RELEASE_STORE_FILE="${KEYSTORE}"
export GRAMMAR_RELEASE_STORE_PASSWORD="$(<"${PASSWORD_FILE}")"
cd "${ROOT}"
./gradlew -q :app:assembleRelease

APK="${ROOT}/app/build/outputs/apk/release/app-release.apk"
VERSION="$(sed -n 's/.*versionName = "\(.*\)"/\1/p' app/build.gradle.kts)"
mkdir -p "${OUT}"
cp "${APK}" "${OUT}/GrammarChecker-Android-${VERSION}.apk"
echo "Packaged ${OUT}/GrammarChecker-Android-${VERSION}.apk"
