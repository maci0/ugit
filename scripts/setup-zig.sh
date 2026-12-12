#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# CI uses Linux x86-64; Zig cross-compiles the printer artifact.
set -euo pipefail
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]]
: "${GITHUB_PATH:?GitHub Actions path file is required}"
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
version=0.17.1
distribution="zig-x86_64-linux-$version"
archive="$distribution.tar.xz"
checksum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
directory="$root/.scratch/toolchain"
mkdir -p "$directory"
curl --fail --location --retry 3 --output "$directory/$archive" "https://ziglang.org/download/$version/$archive"
printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256sum --check
tar -xJf "$directory/$archive" -C "$directory"
compiler="$directory/$distribution"
[[ $("$compiler/zig" version) == "$version" ]]
printf '%s\n' "$compiler" >> "$GITHUB_PATH"
