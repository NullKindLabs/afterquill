#!/bin/bash
# Download only the pinned Rust source and headers. Upstream archives also contain every model.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
rev=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
mkdir -p "$1"
cd "$1"
mkdir -p src/lid include
while read -r digest name; do
  if ! echo "$digest  $name" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://raw.githubusercontent.com/dkaraush/tinyasr/$rev/$name" -o "$name"
  fi
done < "$here/SHA256SUMS"
shasum -a 256 -c "$here/SHA256SUMS"
cargo build --release --offline --features c-api --target-dir target
