#!/bin/bash
# Add every entry in catalog/unsigned to the signed catalog. See catalog/README.md.
# Usage: scripts/sign-catalog.sh <path-to-signing-key.json>
set -euo pipefail

stop() { echo "sign-catalog: $*" >&2; exit 1; }
git_dir() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true; }

[ $# -eq 1 ] && [ -n "$1" ] || stop "give the signing key file: scripts/sign-catalog.sh <path-to-signing-key.json>"
[ -f "$1" ] || stop "there is no key file at $1"
key="$(realpath "$1")"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# The git check also finds a key in another worktree of this repository.
key_git="$(git_dir "$(dirname "$key")")"
if [[ "$key" == "$root"/* ]] || { [ -n "$key_git" ] && [ "$key_git" -ef "$(git_dir "$root")" ]; }; then
  stop "the key is inside the repository. Move it to a folder outside, then try again."
fi

cd "$root"
shopt -s nullglob
waiting=(catalog/unsigned/*.json)
[ ${#waiting[@]} -gt 0 ] || stop "nothing waits for a signature in catalog/unsigned."

work="$(mktemp -d)"
mkdir -p "$work/before/unsigned"
cp catalog/catalog.json "$work/before/"
cp "${waiting[@]}" "$work/before/unsigned/"

finish() {
  code=$?
  trap '' INT TERM HUP
  if [ $code -ne 0 ]; then
    for file in catalog/catalog.json "${waiting[@]}"; do
      # No cp -p: cargo needs a new file time to build the old catalog again.
      cmp -s "$work/before/${file#catalog/}" "$file" || cp "$work/before/${file#catalog/}" "$file" \
        || { echo "sign-catalog: cannot restore $file. A copy is in $work/before." >&2; exit $code; }
    done
    echo "sign-catalog: failed. catalog/catalog.json and catalog/unsigned are as they were before." >&2
  fi
  rm -rf "$work"
  exit $code
}
trap finish EXIT
trap 'exit 130' INT TERM HUP

jq '.payload.models += [inputs] | .payload.sequence += 1' catalog/catalog.json "${waiting[@]}" > "$work/catalog.json"
cargo run -q -p hewn-cli -- catalog sign --key "$key" --catalog "$work/catalog.json"

cp "$work/catalog.json" catalog/catalog.json
verified="$(cargo run -q -p hewn-cli -- catalog verify)"
echo "$verified"
# Make sure that the check used the new catalog and not an old build.
[[ "$verified" == *"sequence $(jq .payload.sequence "$work/catalog.json"))"* ]] || stop "the check did not use the new catalog."

rm "${waiting[@]}"
echo "Done. Commit catalog/, then build the app again."
