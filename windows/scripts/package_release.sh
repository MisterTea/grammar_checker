#!/usr/bin/env bash
# Builds GrammarChecker for Windows and packages it with llama-server as
# GrammarChecker-Windows-<version>-x64.zip in the given directory (default
# windows/build/dist). Runs on Windows with Git Bash, Rust, and 7-Zip.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$(mkdir -p "${1:-${ROOT}/build/dist}" && cd "${1:-${ROOT}/build/dist}" && pwd)"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "${ROOT}/Cargo.toml" | head -1)"
NAME="GrammarChecker-Windows-${VERSION}-x64"
STAGE="${ROOT}/build/stage/GrammarChecker"

"${ROOT}/scripts/bootstrap_llama.sh"
(cd "${ROOT}" && cargo build --release -p grammar_checker)

rm -rf "${STAGE}"
mkdir -p "${STAGE}/llama"
cp "${ROOT}/target/release/GrammarChecker.exe" "${STAGE}/"
# Only the server and the libraries it loads; the archive also has CLI tools.
cp "${ROOT}/build/llama/llama-server.exe" "${ROOT}/build/llama/"*.dll "${STAGE}/llama/"
cp "${ROOT}/build/llama/"LICENSE* "${STAGE}/llama/" 2>/dev/null || true
cat > "${STAGE}/README.txt" <<EOF
GrammarChecker ${VERSION} for Windows

Run GrammarChecker.exe. It lives in the notification area; on first run it
downloads the Gemma model (about 3 GB) to %LOCALAPPDATA%\\GrammarChecker and
registers itself to start when you sign in (see the tray menu).

Keep the llama folder next to GrammarChecker.exe: it holds llama.cpp's server,
which runs the model on this computer. Nothing you type leaves the computer.
EOF

rm -f "${DIST}/${NAME}.zip"
(cd "${ROOT}/build/stage" && 7z a -tzip -bd -mx=9 "${DIST}/${NAME}.zip" GrammarChecker >/dev/null)
echo "${DIST}/${NAME}.zip"
