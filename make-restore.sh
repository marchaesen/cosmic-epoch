#!/usr/bin/env bash
# Snapshot a git repo and all its submodules (recursively) into a single
# self-extracting restore script that recreates the exact local state elsewhere:
#   - HEAD commit and branch of every repo
#   - local commits not on origin (shipped as git bundles)
#   - all tracked local changes, restored staged (staged and unstaged alike)
#   - untracked files, only with --untracked (ignored files are always skipped);
#     an untracked stashlist.sh is always captured
#   - submodule gitlinks in each index (including newly added submodules)
#
# Usage: make-restore.sh [-u|--untracked] [-o|--output file] [dir]
#   dir             any folder inside the repo to snapshot (default: current dir);
#                   the repo root must contain stashlist.sh
#   -u, --untracked also capture untracked files; without it they are neither
#                   captured nor touched by the restore
#   -o, --output    restore script to write
#                   (default: <repo-parent>/restore-<repo>-<timestamp>.sh)
set -euo pipefail

usage() {
  echo "usage: $(basename "$0") [-u|--untracked] [-o|--output file] [dir]" >&2
  exit "${1:-2}"
}

untracked=0
src=.
out=
while [[ $# -gt 0 ]]; do
  case $1 in
    -u | --untracked) untracked=1 ;;
    -o | --output)
      [[ $# -ge 2 ]] || usage
      out=$2
      shift
      ;;
    -h | --help) usage 0 ;;
    -*) usage ;;
    *) src=$1 ;;
  esac
  shift
done

root=$(git -C "$src" rev-parse --show-toplevel)
name=$(basename "$root")
out=${out:-$(dirname "$root")/restore-$name-$(date +%Y%m%d-%H%M%S).sh}

# The restore script's path in the repo, when it is written into it (e.g. a
# committed restore.sh). It is never part of its own snapshot.
self=$(realpath -m "$out")
if [[ $self == "$root"/* ]]; then self=${self#"$root"/}; else self=; fi

# Only repos that ship stashlist.sh are supported.
if [[ ! -f $root/stashlist.sh ]]; then
  echo "error: stashlist.sh not found in $root; only repos containing it are supported" >&2
  exit 1
fi

# Stashes are not part of the snapshot; refuse instead of silently dropping them.
stashed=$(
  git -C "$root" rev-parse -q --verify refs/stash >/dev/null && echo .
  git -C "$root" submodule foreach --recursive --quiet \
    'git rev-parse -q --verify refs/stash >/dev/null && echo "$displaypath" || true'
)
if [[ -n $stashed ]]; then
  echo "error: stashes found (see stashlist.sh), clear them first:" >&2
  printf '  %s\n' $stashed >&2
  exit 1
fi

# Untracked files a snapshot captures (run from a repo's top level): all of
# them with --untracked (minus the exclude pathspecs given), otherwise only
# stashlist.sh, which is always shipped.
untracked_files() {
  if [[ $untracked == 1 ]]; then
    git ls-files -z --others --exclude-standard -- . "$@"
  else
    git ls-files -z --others --exclude-standard -- stashlist.sh
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/payload"

# Reproducible tar.gz on stdout (tar options and members follow), so the same
# repo state always produces a byte-identical restore script.
tgz() {
  tar --format=gnu --sort=name --owner=0 --group=0 --numeric-owner -cf - "$@" | gzip -n
}

# Commit a repo's snapshot is taken against (run from its top level, with the
# repo's path in the snapshot). For the top-level repo that is HEAD minus the
# commits on top that only change the restore script and submodule pointers,
# i.e. the commits that store a snapshot, so committing a restore script does
# not change the next snapshot. Every other repo uses HEAD.
snapshot_base() {
  local c
  c=$(git rev-parse HEAD)
  if [[ $1 == . && -n $self ]]; then
    while [[ $(git rev-list --parents -n 1 "$c" | wc -w) == 2 ]] &&
      git diff-tree -r --raw "$c^" "$c" | awk -F'\t' -v self="$self" '
        { split($1, m, " ")
          if ($2 == self) touched = 1
          else if (m[1] != ":160000" && m[2] != "160000") other = 1 }
        END { exit !(touched && !other) }'; do
      c=$(git rev-parse "$c^")
    done
  fi
  echo "$c"
}

# Fingerprint of everything a snapshot captures for one repo (dir and its path
# in the snapshot). It is copied into the restore script, so a repo already in
# the snapshot state can be skipped there without rewriting its files.
repo_state() {
  (
    cd "$1"
    local base ex=()
    [[ $2 == . && -n $self ]] && ex=(":(exclude)$self")
    base=$(snapshot_base "$2")
    echo "$base"
    git symbolic-ref -q --short HEAD || true
    git ls-files -s | awk '$1 == "160000"'
    # Index and working tree combined: whether a change is staged is not part
    # of the state, because a restore always stages everything.
    git diff --binary --full-index --no-color --no-ext-diff --ignore-submodules=all \
      "$base" -- . "${ex[@]}"
    untracked_files "${ex[@]}" |
      while IFS= read -r -d '' f; do
        if [[ -f $f ]]; then sha1sum -- "$f"; else printf '%s\n' "$f"; fi
      done
  ) | sha1sum | awk '{print $1}'
}

# Bundle a commit as the bundle's HEAD, which is what the restore fetches, via
# a scratch repo borrowing the objects, so it need not be the repo's own HEAD.
# Extra arguments (--not ...) limit the history.
bundle_commit() {
  local dir=$1 commit=$2 bundle=$3 tmp=$work/bundle-repo
  shift 3
  rm -rf "$tmp"
  git init -q --bare "$tmp"
  printf '%s/objects\n' "$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir)" \
    >"$tmp/objects/info/alternates"
  git -C "$tmp" update-ref --no-deref HEAD "$commit"
  git -C "$tmp" -c pack.threads=1 bundle create "$bundle" HEAD "$@" 2>/dev/null
}

snapshot_repo() {
  local rel=$1 dir id d head branch url kind ex=()
  dir=$root/$rel
  id=$(printf '%s' "$rel" | md5sum | awk '{print $1}')
  d=$work/payload/$id
  mkdir -p "$d"
  [[ $rel == . && -n $self ]] && ex=(":(exclude)$self")

  head=$(cd "$dir" && snapshot_base "$rel")
  branch=$(git -C "$dir" symbolic-ref -q --short HEAD || true)
  url=$(git -C "$dir" remote get-url origin 2>/dev/null || true)

  if [[ -z $url ]]; then
    kind=full
    bundle_commit "$dir" "$head" "$d/repo.bundle"
  elif [[ $(git -C "$dir" rev-list --count "$head" --not --remotes=origin) -gt 0 ]]; then
    kind=local
    # shellcheck disable=SC2046 # one argument per remote-tracking commit
    bundle_commit "$dir" "$head" "$d/local.bundle" --not $(git -C "$dir" rev-parse --remotes=origin)
  else
    kind=none
  fi

  git -C "$dir" diff --binary --ignore-submodules=all "$head" -- . "${ex[@]}" >"$d/changes.patch"
  git -C "$dir" ls-files -s | awk '$1 == "160000" { print $2 "\t" $4 }' >"$d/gitlinks"
  (cd "$dir" && untracked_files "${ex[@]}") |
    tgz -C "$dir" --null -T - >"$d/untracked.tar.gz"
  repo_state "$dir" "$rel" >"$d/state"

  printf '%s|%s|%s|%s|%s|%s\n' "$rel" "$url" "$head" "$branch" "$kind" "$id" \
    >>"$work/payload/manifest"
  printf '  %-30s %s %s\n' "$rel" "${head:0:10}" "$kind" >&2
}

echo "Snapshotting $root ($([[ $untracked == 1 ]] && echo with || echo without) untracked files)" >&2
snapshot_repo .
git -C "$root" submodule foreach --recursive --quiet 'printf "%s\n" "$displaypath"' |
  while read -r sm; do snapshot_repo "$sm"; done

{
  printf '#!/usr/bin/env bash\n'
  printf 'default_target=%q\n' "$name"
  printf 'root_url=%q\n' "$(git -C "$root" remote get-url origin 2>/dev/null || true)"
  printf 'untracked=%d\n' "$untracked"
  printf 'self=%q\n' "$self"
  declare -f untracked_files snapshot_base repo_state
  cat <<'RESTORE'
# Recreates a snapshot taken with make-restore.sh.
# Usage: ./restore.sh [--force] [target-dir]
#
# Without target-dir: run from inside a checkout of the snapshotted repo (or
# one of its submodules) to restore that checkout, like make-restore.sh;
# anywhere else outside a git repo, ./<repo-name> is created.
#
# Every local change of a snapshot ends up staged, in every repo.
#
# Without --force the target must not exist. With --force an existing checkout
# is reset to the snapshot: local commits on checked-out branches are moved
# away from (still in the reflog), and tracked changes are discarded in every
# repo. Untracked files are discarded too if the snapshot includes them
# (make-restore.sh --untracked), otherwise they are left in place. Ignored
# files (build output) are always kept. The top-level branch is never moved
# backwards: if its HEAD already contains the recorded commit, it is kept.
set -euo pipefail

force=0
if [[ ${1:-} == --force ]]; then
  force=1
  shift
fi
if [[ -n ${1:-} ]]; then
  target=$(realpath -m "$1")
elif top=$(git rev-parse --show-toplevel 2>/dev/null); then
  # Climb out of submodules to the outermost superproject.
  while super=$(git -C "$top" rev-parse --show-superproject-working-tree) && [[ -n $super ]]; do
    top=$super
  done
  if [[ -n $root_url && $(git -C "$top" remote get-url origin 2>/dev/null) == "$root_url" ]] ||
    [[ -z $root_url && $(basename "$top") == "$default_target" ]]; then
    target=$top
  else
    echo "error: $PWD is inside $top, which is not a checkout of this snapshot" >&2
    echo "       run from a checkout of it, outside any git repo, or pass a target dir" >&2
    exit 1
  fi
else
  target=$(realpath -m "$default_target")
fi
if [[ -e $target && $force != 1 ]]; then
  echo "error: $target already exists; rerun with --force to reset it to this snapshot" >&2
  echo "       (all local changes in it and its submodules will be discarded)" >&2
  exit 1
fi

payload=$(mktemp -d)
trap 'rm -rf "$payload"' EXIT
start=$(awk '/^__PAYLOAD_BELOW__$/ { print NR + 1; exit }' "$0")
tail -n +"$start" "$0" | tar -xz -C "$payload"
restored=0

# Paths a restore can change in an existing repo: its current local changes
# plus everything the snapshot writes back.
candidate_paths() {
  local dir=$1 b=$2
  {
    git -C "$dir" diff --name-only --ignore-submodules=all HEAD
    git -C "$dir" diff --name-only --cached --ignore-submodules=all
    (cd "$dir" && untracked_files) | tr '\0' '\n'
    tar -tzf "$b/untracked.tar.gz" | awk '!/\/$/'
    if [[ -s $b/changes.patch ]]; then
      git -C "$dir" apply --numstat "$b/changes.patch" | awk -F'\t' '{ print $3 }'
    fi
  } | sort -u
}

# One line per path (read from stdin): its index entry and working tree content.
path_states() {
  local dir=$1 p
  while IFS= read -r p; do
    printf '%s|%s|%s|%s\n' "$p" \
      "$(git --literal-pathspecs -C "$dir" ls-files -s -- "$p" | awk '{ print $1, $2 }')" \
      "$(git -C "$dir" hash-object --no-filters -- "$p" 2>/dev/null || echo -)" \
      "$([[ -x $dir/$p ]] && echo x || true)"
  done
}

# Apply a snapshot patch (extra git apply options after it), skipping it when
# it is already applied, e.g. committed together with this restore script.
apply_patch() {
  local dir=$1 patch=$2
  shift 2
  [[ -s $patch ]] || return 0
  if ! git -C "$dir" apply "$@" --check "$patch" 2>/dev/null &&
    git -C "$dir" apply "$@" -R --check "$patch" 2>/dev/null; then
    return 0
  fi
  git -C "$dir" apply "$@" --whitespace=nowarn "$patch"
}

# Stage the tracked working tree changes of a repo (dir, path in the snapshot),
# so all local changes end up staged. Submodule pointers are left alone, and so
# is the restore script itself when it lives in the repo.
stage_all() {
  local ex=()
  [[ $2 == . && -n $self ]] && ex=(":(exclude)$self")
  git -C "$1" diff --quiet --ignore-submodules=all -- . "${ex[@]}" && return 0
  git -C "$1" diff --binary --ignore-submodules=all -- . "${ex[@]}" |
    git -C "$1" apply --cached --whitespace=nowarn
}

ref_name() { # branch or short commit of a repo's HEAD
  git -C "$1" symbolic-ref -q --short HEAD || git -C "$1" rev-parse --short HEAD
}

# Pass 1: clone (or reset) every repo and check out its recorded HEAD
# (parents before children). Repos already in the snapshot state are skipped.
while IFS='|' read -r rel url head branch kind id <&3; do
  dir=$target/$rel
  b=$payload/$id
  if [[ -e $dir/.git && $(repo_state "$dir" "$rel") == "$(<"$b/state")" ]]; then
    touch "$b/skip"
    continue
  fi
  restored=1
  if [[ -e $dir/.git ]]; then
    if [[ $kind == full ]]; then
      git -C "$dir" fetch -q "$b/repo.bundle" HEAD
    elif ! git -C "$dir" cat-file -e "$head^{commit}" 2>/dev/null; then
      git -C "$dir" fetch -q origin
    fi
    candidate_paths "$dir" "$b" >"$b/paths"
    path_states "$dir" <"$b/paths" >"$b/before"
    ref_name "$dir" >"$b/ref-before"
    # Submodule worktrees are left alone here; each is reset in its own turn.
    # Plain -f (not -ff) never deletes nested repos such as submodules.
    # Submodules added after HEAD keep their worktree; drop git's rmdir warnings for them.
    git -C "$dir" reset -q --hard 2> >(awk '!/^warning: unable to rmdir/' >&2)
    if [[ $untracked == 1 ]]; then
      git -C "$dir" clean -q -fd
    fi
  else
    echo "cloning $rel" >&2
    mkdir -p "$(dirname "$dir")"
    if [[ $kind == full ]]; then
      git clone -q --no-checkout "$b/repo.bundle" "$dir"
      git -C "$dir" remote remove origin
    else
      git clone -q --no-checkout "$url" "$dir"
    fi
  fi
  if [[ $kind == local ]]; then
    git -C "$dir" fetch -q "$b/local.bundle" HEAD
  fi
  # Never move the top-level branch backwards: a restore script committed into
  # the repo can only record the parent of its own commit, so keep a HEAD on the
  # same branch that already contains the recorded commit.
  if [[ $rel == . && -n $branch ]] &&
    [[ $(git -C "$dir" symbolic-ref -q --short HEAD || true) == "$branch" ]] &&
    git -C "$dir" merge-base --is-ancestor "$head" HEAD 2>/dev/null; then
    head=$(git -C "$dir" rev-parse HEAD)
  fi
  if [[ -n $branch ]]; then
    git -C "$dir" checkout -q -B "$branch" "$head"
    git -C "$dir" branch -q --set-upstream-to="origin/$branch" 2>/dev/null || true
  else
    git -C "$dir" checkout -q --detach "$head"
  fi
done 3<"$payload/manifest"

# Pass 2: replay index state, working tree changes and untracked files.
while IFS='|' read -r rel url head branch kind id <&3; do
  dir=$target/$rel
  b=$payload/$id
  if [[ -e $b/skip ]]; then
    stage_all "$dir" "$rel"
    continue
  fi
  apply_patch "$dir" "$b/changes.patch" --index
  stage_all "$dir" "$rel"
  tar -xzf "$b/untracked.tar.gz" -C "$dir"
  while IFS=$'\t' read -r sha path; do
    git -C "$dir" update-index --add --cacheinfo "160000,$sha,$path"
  done <"$b/gitlinks"

  # Log what actually changed: the checked-out ref, then each file whose index
  # entry or content differs from before (every snapshot file for a fresh clone).
  echo "==> $rel" >&2
  prefix=
  [[ $rel != . ]] && prefix=$rel/
  if [[ -e $b/before ]]; then
    ref=$(ref_name "$dir")
    if [[ $ref != "$(<"$b/ref-before")" ]]; then
      echo "    checked out $ref (was $(<"$b/ref-before"))" >&2
    fi
    path_states "$dir" <"$b/paths" >"$b/after"
    changed=$(awk -F'|' 'NR == FNR { before[$1] = $0; next } before[$1] != $0 { print $1 }' \
      "$b/before" "$b/after")
  else
    changed=$(candidate_paths "$dir" "$b")
  fi
  if [[ -n $changed ]]; then
    while IFS= read -r f; do printf '    %s%s\n' "$prefix" "$f" >&2; done <<<"$changed"
  fi
done 3<"$payload/manifest"

# Repo config is never cloned: register the textconv driver that .gitattributes
# uses so `git diff restore.sh` shows the unpacked payload. This runs before the
# submodule housekeeping below so a failure there can never skip it.
if [[ -x $target/textconv-payload.sh ]]; then
  git -C "$target" config diff.payload.textconv "$target/textconv-payload.sh"
fi
# Same for `git difftool`, which ignores textconv: a repo-local kdiff3 command
# that unpacks payload files before showing them.
if [[ -x $target/difftool-payload.sh ]]; then
  git -C "$target" config difftool.kdiff3.cmd \
    "\"$target/difftool-payload.sh\" \"\$LOCAL\" \"\$REMOTE\" \"\$MERGED\""
fi

# Register submodules and move their .git dirs under the superproject's .git/modules.
git -C "$target" submodule init -q
git -C "$target" submodule foreach -q --recursive 'git submodule init -q'
# Cosmetic: a failure here (e.g. a submodule that already has a non-empty dir
# under .git/modules) must not abort the restore, but must not be silent either.
if ! absorb_out=$(git -C "$target" submodule absorbgitdirs 2>&1); then
  echo "warning: git submodule absorbgitdirs failed; some submodules keep their own .git dir:" >&2
  printf '%s\n' "$absorb_out" | awk '{ print "    " $0 }' >&2
fi

if [[ $restored == 1 ]]; then
  echo "Restored into $target" >&2
else
  echo "$target already matches the snapshot, nothing restored" >&2
fi
exit 0
RESTORE
  echo __PAYLOAD_BELOW__
  tgz -C "$work/payload" --mtime=@0 .
} >"$out.new"
# Replace the output in one step, so an interrupted run never leaves it half written.
chmod +x "$out.new"
mv -f "$out.new" "$out"

echo "Wrote $out ($(du -h "$out" | awk '{print $1}'))" >&2
