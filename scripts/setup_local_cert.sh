#!/bin/zsh
set -euo pipefail

CERT_NAME="${1:-DisplaySwitch Local Dev}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "${KEYCHAIN}" 2>/dev/null | grep -q "${CERT_NAME}"; then
    echo "✓ 钥匙串中已存在有效的代码签名证书: ${CERT_NAME}"
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

CONF_FILE="${TMP_DIR}/cert.conf"
KEY_FILE="${TMP_DIR}/cert.key"
CRT_FILE="${TMP_DIR}/cert.crt"
P12_FILE="${TMP_DIR}/cert.p12"
P12_PASS="displayswitch-local"

cat > "${CONF_FILE}" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = ${CERT_NAME}

[v3_codesign]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
subjectKeyIdentifier = hash
EOF

echo "==> 生成本地自签名代码签名证书 (${CERT_NAME})..."
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${KEY_FILE}" \
    -out "${CRT_FILE}" \
    -days 3650 \
    -config "${CONF_FILE}" 2>/dev/null

openssl pkcs12 -export \
    -out "${P12_FILE}" \
    -inkey "${KEY_FILE}" \
    -in "${CRT_FILE}" \
    -passout "pass:${P12_PASS}" \
    -legacy 2>/dev/null || \
openssl pkcs12 -export \
    -out "${P12_FILE}" \
    -inkey "${KEY_FILE}" \
    -in "${CRT_FILE}" \
    -passout "pass:${P12_PASS}" 2>/dev/null

echo "==> 导入证书与私钥到登录钥匙串..."
security import "${P12_FILE}" -k "${KEYCHAIN}" -P "${P12_PASS}" -T /usr/bin/codesign >/dev/null

echo "==> 设置代码签名信任（macOS 会弹出一次指纹/密码确认窗口）..."
security add-trusted-cert -r trustRoot -p codeSign -k "${KEYCHAIN}" "${CRT_FILE}"

echo "==> 验证可用签名身份..."
security find-identity -v -p codesigning "${KEYCHAIN}" | grep "${CERT_NAME}"
echo "✓ 本地代码签名证书配置完成！以后执行 ./build.sh 将自动使用此证书，无需重复授予辅助功能权限。"
