#!/usr/bin/env bash
# git difftool command: like kdiff3, but files marked `diff=payload` in
# .gitattributes are run through their textconv driver first, so the
# tool shows the unpacked payload instead of binary data.
# Usage (from git config): difftool-payload.sh "$LOCAL" "$REMOTE" "$MERGED"
set -euo pipefail

local_file=$1 remote_file=$2 merged=$3
viewer=${DIFFTOOL_PAYLOAD_VIEWER:-kdiff3}

attr=$(git check-attr diff -- "$merged" | awk -F': ' '{ print $3 }')
textconv=$(git config "diff.$attr.textconv" 2>/dev/null || true)

if [[ -z $textconv ]]; then
    exec "$viewer" --L1 "$merged (old)" --L2 "$merged (new)" "$local_file" "$remote_file"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
name=$(basename "$merged")
"$textconv" "$local_file" >"$tmp/old-$name.txt"
"$textconv" "$remote_file" >"$tmp/new-$name.txt"
"$viewer" --L1 "$merged (old, unpacked)" --L2 "$merged (new, unpacked)" \
    "$tmp/old-$name.txt" "$tmp/new-$name.txt"
