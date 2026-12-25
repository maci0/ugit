#!/bin/sh
set -eu

REPO="maci0/ugit"
INSTALL_DIR="${UGIT_INSTALL_DIR:-${HOME}/.local/bin}"

case "$(uname -s)" in
    Linux) ;;
    *)
        echo "error: ugit prebuilt archives currently support Linux only (detected $(uname -s))" >&2
        exit 1
        ;;
esac

case "$(uname -m)" in
    x86_64 | amd64) TARGET="x86_64-linux-musl" ;;
    armv7l | armv7) TARGET="armv7-cortex-a7-linux-musleabihf" ;;
    *)
        echo "error: unsupported architecture '$(uname -m)' (supported: x86_64, armv7l)" >&2
        exit 1
        ;;
esac

if [ -n "${UGIT_VERSION:-}" ]; then
    TAG="${UGIT_VERSION}"
    case "$TAG" in
        v*) ;;
        *) TAG="v${TAG}" ;;
    esac
else
    TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest" | sed 's|[?#].*||; s|/*$||; s|.*/||')"
    if [ -z "$TAG" ] || [ "$TAG" = "latest" ]; then
        echo "error: failed to resolve latest ugit release tag" >&2
        exit 1
    fi
fi

case "$TAG" in
    *[!A-Za-z0-9._-]* | *..* | "" | v)
        echo "error: invalid release tag '${TAG}'" >&2
        exit 1
        ;;
esac

ARCHIVE="ugit-${TAG}-${TARGET}.tar.gz"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"

TMP_DIR="$(mktemp -d)"
TMP_BIN=""
cleanup() {
    rm -rf "$TMP_DIR"
    if [ -n "${TMP_BIN:-}" ]; then
        rm -f "$TMP_BIN"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Downloading ${ARCHIVE}..."
curl -fsSL -o "${TMP_DIR}/${ARCHIVE}" "${BASE_URL}/${ARCHIVE}"
curl -fsSL -o "${TMP_DIR}/${ARCHIVE}.sha256" "${BASE_URL}/${ARCHIVE}.sha256"

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$TMP_DIR" && sha256sum -c "${ARCHIVE}.sha256")
elif command -v shasum >/dev/null 2>&1; then
    (cd "$TMP_DIR" && shasum -a 256 -c "${ARCHIVE}.sha256")
else
    echo "error: sha256sum or shasum is required to verify the download" >&2
    exit 1
fi

mkdir -p "$INSTALL_DIR"
tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "$TMP_DIR" bin/ugit
TMP_BIN="${INSTALL_DIR}/.ugit.tmp.$$"
cp "${TMP_DIR}/bin/ugit" "$TMP_BIN"
chmod 0755 "$TMP_BIN"
mv -f "$TMP_BIN" "${INSTALL_DIR}/ugit"
TMP_BIN=""

echo "Installed to ${INSTALL_DIR}/ugit"
"${INSTALL_DIR}/ugit" --version

case ":${PATH:-}:" in
    *":${INSTALL_DIR}:"*) ;;
    *)
        echo "Note: add ${INSTALL_DIR} to your PATH:"
        echo "  export PATH=\"${INSTALL_DIR}:\$PATH\""
        ;;
esac
