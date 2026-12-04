#!/usr/bin/env bash
# Git textconv driver for self-extracting scripts with a tar.gz payload.
# Prints the script part, then every file in the payload (nested *.tar.gz
# archives are unpacked too), so `git diff` shows readable changes.
set -euo pipefail

src=$1
marker='__PAYLOAD_BELOW__'

start=$(awk -v m="$marker" '$0 == m { print NR + 1; exit }' "$src")
if [[ -z $start ]]; then
    cat "$src"
    exit 0
fi

head -n "$((start - 1))" "$src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! tail -n +"$start" "$src" | tar -xz -C "$tmp" 2>/dev/null; then
    echo "### payload: <not a valid tar.gz>"
    exit 0
fi

# Unpack nested archives in place, next to the archive itself.
find "$tmp" -type f -name '*.tar.gz' -print0 | while IFS= read -r -d '' t; do
    d="${t%.tar.gz}.unpacked"
    mkdir -p "$d"
    tar -xzf "$t" -C "$d" 2>/dev/null || echo "<invalid archive>" > "$d/.error"
    rm -f "$t"
done

(cd "$tmp" && find . -type f -print0 | LC_ALL=C sort -z) | while IFS= read -r -d '' f; do
    rel=${f#./}
    echo
    echo "### payload: $rel"
    if grep -qI . "$tmp/$rel" 2>/dev/null || [[ ! -s $tmp/$rel ]]; then
        cat "$tmp/$rel"
    else
        echo "<binary, sha256 $(sha256sum < "$tmp/$rel" | cut -d' ' -f1)>"
    fi
done
