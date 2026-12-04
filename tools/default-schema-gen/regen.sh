#!/usr/bin/env bash
# Regenerate the cosmic-settings default_schema keys and compare them against the tree.
#
#   ./regen.sh           generate into a temp dir and report which files differ (no writes)
#   ./regen.sh --apply   generate, then copy the generated files over default_schema
#
# Exit status: 0 when every generated file matches the tree, 1 when any differ.
# In --apply mode, 0 means the copy succeeded.
#
# Uses `cmp`, not `diff`: `diff` is not reliably available in every shell here.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
schema="$repo/cosmic-settings/resources/default_schema"

apply=0
case "${1-}" in
    --apply) apply=1 ;;
    "") ;;
    *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

if [ ! -d "$schema" ]; then
    echo "error: default_schema not found at $schema" >&2
    exit 2
fi

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

echo "==> building generators"
cargo build --quiet --manifest-path "$here/Cargo.toml"

echo "==> generating into $out"
"$here/target/debug/gen-theme" "$out"
"$here/target/debug/gen-comp" "$out"

echo "==> comparing against $schema"
identical=0
differing=0
missing=0

# Walk generated files; each maps to the same relative path under default_schema.
while IFS= read -r generated; do
    rel="${generated#"$out"/}"
    shipped="$schema/$rel"

    if [ ! -e "$shipped" ]; then
        echo "  MISSING IN TREE  $rel"
        missing=$((missing + 1))
    elif cmp -s "$generated" "$shipped"; then
        identical=$((identical + 1))
    else
        echo "  DIFFERS          $rel"
        differing=$((differing + 1))
    fi
done < <(find "$out" -type f | sort)

echo "==> identical: $identical  differing: $differing  missing: $missing"

if [ "$apply" -eq 1 ]; then
    echo "==> applying generated files to $schema"
    while IFS= read -r generated; do
        rel="${generated#"$out"/}"
        install -Dm0644 "$generated" "$schema/$rel"
    done < <(find "$out" -type f | sort)
    echo "==> applied. Review with: git -C $repo/cosmic-settings diff"
    exit 0
fi

if [ "$differing" -gt 0 ] || [ "$missing" -gt 0 ]; then
    echo "==> tree is out of sync with the Rust defaults; rerun with --apply to update"
    exit 1
fi

echo "==> tree matches the Rust defaults"
