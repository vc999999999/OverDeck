#!/bin/bash
# OverDeck 本地代码签名证书一键安装（幂等：已存在有效身份则跳过）
#
# 为什么需要它：ad-hoc 签名每次重编译 cdhash 都会变，macOS TCC 辅助功能
# 授权随之失效。用固定的自签名证书签名后，TCC 按证书的 designated
# requirement 识别应用，重编译不再丢授权。
#
# 仅本地自用：私钥不设复杂密码，信任只写入登录钥匙串（用户域，无需 sudo）。
set -e
cd "$(dirname "$0")/.."

IDENTITY="${OVERDECK_SIGN_IDENTITY:-WindowTiler Local Signer}"  # 默认沿用历史身份名：TCC 按证书识别，换证书会丢已授权权限
LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
P12_PASS="windowtiler"   # 本地自用固定密码，仅保护临时 p12 文件
TMP_DIR="tmp"

# 已有可用签名身份 → 幂等跳过
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
    echo "==> 签名身份已存在：$IDENTITY（跳过）"
    exit 0
fi

mkdir -p "$TMP_DIR"
KEY_PEM="$TMP_DIR/wt-signer.key.pem"
CERT_PEM="$TMP_DIR/wt-signer.cert.pem"
P12="$TMP_DIR/wt-signer.p12"
cleanup() { rm -f "$KEY_PEM" "$CERT_PEM" "$P12"; }
trap cleanup EXIT

# 若钥匙串里有同名残留（证书在但身份无效），先删掉再重建，保证幂等
if security find-certificate -c "$IDENTITY" "$LOGIN_KEYCHAIN" >/dev/null 2>&1; then
    echo "==> 发现同名残留证书，先删除..."
    security delete-identity -c "$IDENTITY" "$LOGIN_KEYCHAIN" >/dev/null 2>&1 || true
fi

# 带超时执行，防止 security 命令弹 GUI 授权框后无限阻塞
run_with_timeout() {
    local secs="$1"; shift
    "$@" &
    local pid=$!
    ( sleep "$secs"; kill "$pid" 2>/dev/null ) &
    local watcher=$!
    local rc=0
    wait "$pid" 2>/dev/null || rc=$?
    kill "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true
    return "$rc"
}

echo "==> 生成自签名代码签名证书（CN=$IDENTITY，10 年有效期）..."
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$KEY_PEM" -out "$CERT_PEM" \
    -subj "/CN=$IDENTITY" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:FALSE" 2>/dev/null

# macOS security 不认 OpenSSL 3 默认的 AES/PBKDF2 p12，用传统 3DES 算法导出
openssl pkcs12 -export -inkey "$KEY_PEM" -in "$CERT_PEM" -out "$P12" \
    -passout "pass:$P12_PASS" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 2>/dev/null

echo "==> 导入登录钥匙串（授权 codesign 使用私钥）..."
if ! run_with_timeout 20 security import "$P12" -k "$LOGIN_KEYCHAIN" \
        -P "$P12_PASS" -T /usr/bin/codesign; then
    echo "    常规导入失败/超时（可能弹了 GUI 授权框），改用 -A 允许所有应用访问..."
    # 清掉可能已导入的半成品，避免重复
    security delete-identity -c "$IDENTITY" "$LOGIN_KEYCHAIN" >/dev/null 2>&1 || true
    run_with_timeout 20 security import "$P12" -k "$LOGIN_KEYCHAIN" \
        -P "$P12_PASS" -A
fi

echo "==> 信任证书（仅登录钥匙串用户域，无需 sudo）..."
# 信任写入可能触发 SecurityAgent 确认，实测可耗时 30s+，给足 60s
if ! run_with_timeout 60 security add-trusted-cert -r trustRoot -p codeSign \
        -k "$LOGIN_KEYCHAIN" "$CERT_PEM"; then
    echo "    首次信任写入超时，重试一次（信任设置可能已部分写入）..."
    run_with_timeout 60 security add-trusted-cert -r trustRoot -p codeSign \
        -k "$LOGIN_KEYCHAIN" "$CERT_PEM" || true
fi

if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
    echo "==> 完成：签名身份 \"$IDENTITY\" 可用"
else
    echo "!!  证书导入后身份仍不可用，build.sh 将回退 ad-hoc 签名" >&2
    exit 1
fi