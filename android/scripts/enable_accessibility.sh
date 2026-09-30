#!/usr/bin/env bash
set -euo pipefail

PACKAGE_NAME="${1:-com.mistertea.grammarchecker}"
SERVICE_CLASS="${2:-com.mistertea.grammarchecker.GrammarOverlayAccessibilityService}"
SERVICE_COMPONENT="${PACKAGE_NAME}/${SERVICE_CLASS}"
ADB_BIN="${ADB_BIN:-/Users/jjg/Library/Android/sdk/platform-tools/adb}"

if [[ ! -x "${ADB_BIN}" ]]; then
  echo "adb not found at ${ADB_BIN}" >&2
  exit 1
fi

if [[ -n "${ANDROID_SERIAL:-}" ]]; then
  ADB_TARGET=( -s "${ANDROID_SERIAL}" )
else
  # Emulators are supported; debug builds there use the host llama-server.
  ADB_TARGET=()
fi

if ! "${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} get-state >/dev/null 2>&1; then
  echo "No single device selected. Connect one device or set ANDROID_SERIAL." >&2
  echo "Example: ANDROID_SERIAL=<device_id> ./android/scripts/enable_accessibility.sh" >&2
  echo "Connected devices:" >&2
  "${ADB_BIN}" devices >&2 || true
  exit 1
fi

CURRENT="$("${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} shell settings get secure enabled_accessibility_services | tr -d '\r')"

if [[ "${CURRENT}" == "null" || -z "${CURRENT}" ]]; then
  UPDATED="${SERVICE_COMPONENT}"
elif [[ "${CURRENT}" == *"${SERVICE_COMPONENT}"* ]]; then
  UPDATED="${CURRENT}"
else
  UPDATED="${CURRENT}:${SERVICE_COMPONENT}"
fi

"${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} shell settings put secure enabled_accessibility_services "${UPDATED}"
"${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} shell settings put secure accessibility_enabled 1

# On newer Android versions, this command updates the in-memory accessibility state immediately.
if "${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} shell cmd accessibility help 2>/dev/null | grep -q "set-service-enabled"; then
  "${ADB_BIN}" ${ADB_TARGET[@]+"${ADB_TARGET[@]}"} shell cmd accessibility set-service-enabled "${SERVICE_COMPONENT}" true >/dev/null || true
fi

echo "Enabled accessibility service: ${SERVICE_COMPONENT}"
