#!/usr/bin/env bash
set -euo pipefail

REPO="${SETIP_REPO:-yellowdking/setip}"
BIN_PATH="${SETIP_BIN_PATH:-/usr/local/bin/setip}"
VERSION="${SETIP_VERSION:-latest}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "请使用 root 运行安装脚本" >&2
    exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64)   GOARCH="amd64" ;;
    aarch64|arm64)  GOARCH="arm64" ;;
    *)
        echo "不支持的架构: $ARCH（仅支持 x86_64 / aarch64）" >&2
        exit 1
        ;;
esac

if [[ "$VERSION" == "latest" ]]; then
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
    BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

ASSET="setip-linux-${GOARCH}"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "下载 ${ASSET}..."
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "${BASE_URL}/${ASSET}" -o "${TMPDIR}/${ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "${BASE_URL}/checksums.txt" -o "${TMPDIR}/checksums.txt"

EXPECTED="$(awk -v f="$ASSET" '$2 == f || $2 == "*"f {print $1; exit}' "${TMPDIR}/checksums.txt")"
if [[ -z "$EXPECTED" ]]; then
    echo "checksums.txt 中未找到 ${ASSET}" >&2
    exit 1
fi

ACTUAL="$(sha256sum "${TMPDIR}/${ASSET}" | awk '{print $1}')"
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
    echo "SHA-256 校验失败: 期望 ${EXPECTED}，实际 ${ACTUAL}" >&2
    exit 1
fi

install -d -m 0755 "$(dirname "$BIN_PATH")"
install -m 0755 "${TMPDIR}/${ASSET}" "${BIN_PATH}.new.$$"
mv -f "${BIN_PATH}.new.$$" "$BIN_PATH"

echo "安装完成: $("${BIN_PATH}" --version)"
if [[ -f /opt/geoip/geoip.conf && ! -f /opt/geoip/config.toml ]]; then
    echo "检测到旧版配置，可执行 setip migrate 迁移至 config.toml"
fi
