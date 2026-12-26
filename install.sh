#!/usr/bin/env bash
set -euo pipefail

REPO="${SETIP_REPO:-yellowdking/setip}"
BIN_PATH="${SETIP_BIN_PATH:-/usr/local/bin/setip}"
VERSION="${SETIP_VERSION:-latest}"
MIRROR="${SETIP_MIRROR:-}"

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --mirror|-m)
            MIRROR="${2:-}"
            shift 2
            ;;
        --version|-v)
            VERSION="${2:-}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

MIRROR="${MIRROR%/}"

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

apply_mirror() {
    local url="$1"
    if [[ -z "$MIRROR" ]]; then
        echo "$url"
        return
    fi
    case "$url" in
        "${MIRROR}/"*|*://*"https://"*|*://*"http://"*)
            echo "$url"
            ;;
        *)
            echo "${MIRROR}/${url}"
            ;;
    esac
}

if [[ "$VERSION" == "latest" ]]; then
    BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
    BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

# Auto-detect mirror prefix if script URLs were rewritten by a proxy like hubproxy.
EFFECTIVE_MIRROR="$MIRROR"
if [[ -z "$EFFECTIVE_MIRROR" ]]; then
    case "$BASE_URL" in
        https://*"/https://github.com/"*)
            EFFECTIVE_MIRROR="${BASE_URL%%/https://github.com/*}"
            ;;
    esac
fi

ASSET="setip-linux-${GOARCH}"
ASSET_URL="$(apply_mirror "${BASE_URL}/${ASSET}")"
CHECKSUM_URL="$(apply_mirror "${BASE_URL}/checksums.txt")"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "下载 ${ASSET}..."
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "${ASSET_URL}" -o "${TMPDIR}/${ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "${CHECKSUM_URL}" -o "${TMPDIR}/checksums.txt"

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

if [[ -n "$EFFECTIVE_MIRROR" ]]; then
    "${BIN_PATH}" mirror set "${EFFECTIVE_MIRROR}" >/dev/null 2>&1 || true
    echo "已自动保存下载加速地址: ${EFFECTIVE_MIRROR}"
fi

echo "安装完成: $("${BIN_PATH}" --version)"
if [[ -f /opt/geoip/geoip.conf && ! -f /opt/geoip/config.toml ]]; then
    echo "检测到旧版配置，可执行 setip migrate 迁移至 config.toml"
fi
