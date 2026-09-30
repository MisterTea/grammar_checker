# Sourced by install_local.sh and run_system_tests.sh.
#
# Accessibility (TCC) grants are keyed to the designated requirement; ad-hoc
# signatures pin the cdhash, so every rebuild would lose the grant. A
# persistent certificate keeps the requirement stable, so one grant covers
# every build signed with it.
#
# The identity lives in a dedicated keychain whose password is stored beside
# it, so signing never needs a login-keychain approval dialog.

IDENTITY="GrammarChecker Local Signing"
SIGNING_DIR="${HOME}/Library/Application Support/GrammarChecker-signing"
KEYCHAIN="${SIGNING_DIR}/signing.keychain-db"
PASSWORD_FILE="${SIGNING_DIR}/keychain-password"

create_identity() {
  mkdir -p "${SIGNING_DIR}"
  chmod 700 "${SIGNING_DIR}"
  (umask 077; openssl rand -hex 24 > "${PASSWORD_FILE}")
  local password work
  password="$(<"${PASSWORD_FILE}")"
  work="$(mktemp -d)"
  cat > "${work}/cert.cfg" <<EOF
[req]
distinguished_name=dn
prompt=no
[dn]
CN=${IDENTITY}
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "${work}/key.pem" -out "${work}/cert.pem" \
    -config "${work}/cert.cfg" -extensions ext 2>/dev/null
  openssl pkcs12 -export -legacy -inkey "${work}/key.pem" -in "${work}/cert.pem" \
    -out "${work}/identity.p12" -passout "pass:${password}" 2>/dev/null
  security create-keychain -p "${password}" "${KEYCHAIN}"
  security set-keychain-settings "${KEYCHAIN}"
  security import "${work}/identity.p12" -k "${KEYCHAIN}" -P "${password}" \
    -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
    -k "${password}" "${KEYCHAIN}" >/dev/null
  rm -rf "${work}"
}

ensure_signing_identity() {
  [[ -f "${KEYCHAIN}" && -f "${PASSWORD_FILE}" ]] || create_identity
  security unlock-keychain -p "$(<"${PASSWORD_FILE}")" "${KEYCHAIN}"
  local search_list
  search_list=("${(@f)$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')}")
  if [[ ${search_list[(Ie)${KEYCHAIN}]} -eq 0 ]]; then
    security list-keychains -d user -s "${search_list[@]}" "${KEYCHAIN}"
  fi
}

local_sign() {
  codesign --force --timestamp=none \
    --keychain "${KEYCHAIN}" --sign "${IDENTITY}" "$@"
}

# Signs GrammarChecker.app at $1 and its embedded tools. $2 is the
# entitlements file.
sign_grammar_checker() {
  local app="$1" entitlements="$2"
  if [[ -d "${app}/Contents/Frameworks/llama.framework" ]]; then
    local_sign "${app}/Contents/Frameworks/llama.framework"
  fi
  local server="${app}/Contents/Resources/Tools/llama-server"
  if [[ -x "${server}" ]]; then
    local_sign --options runtime "${server}"
  fi
  local_sign --options runtime --entitlements "${entitlements}" "${app}"
  codesign --verify --deep --strict "${app}"
}
