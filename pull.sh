#!/usr/bin/env bash
# Bring this checkout up to date with everything fetch.sh fetched. Ends with
#   original/master + your local commit(s) + one commit holding restore.sh
#
#   1. rebase the top-level commits onto original/master (the restore.sh commit
#      is replayed too and refreshed in step 3)
#   2. pull every submodule
#   3. regenerate restore.sh when its snapshot changed and store it in the last
#      commit: amended if that commit only holds restore.sh, otherwise a new one
#
# Nothing is pushed; finish with: git push --force-with-lease origin master

base=original/master

die() {
  printf '\e[31merror:\e[0m %s\n' "$*" >&2
  exit 1
}

step() { printf '\n\e[1m==> %s\e[0m\n' "$*"; }

in_rebase() {
  [[ -d $(git rev-parse --git-path rebase-merge) || -d $(git rev-parse --git-path rebase-apply) ]]
}

# Script part of a restore script: everything before the payload.
restore_script() { awk '/^__PAYLOAD_BELOW__$/ { exit } { print }' "$1"; }

# Per-repo snapshot fingerprints stored in the payload of a restore script.
restore_states() {
  local start
  start=$(awk '/^__PAYLOAD_BELOW__$/ { print NR + 1; exit }' "$1")
  tail -n +"$start" "$1" | tar -xzO --wildcards './*/state'
}

# Local commits that bump a submodule pointer conflict with upstream bumping the
# same pointer to a commit that does not descend from it. The pointers are only
# bookkeeping (submodules are pulled below), so take upstream's side (stage 2
# while rebasing) and carry on. Any other conflict is left to the user.
resolve_gitlinks() {
  local zero unmerged path sha
  zero=$(printf '%040d' 0)
  while in_rebase; do
    unmerged=$(git ls-files -u)
    [[ -n $unmerged ]] || return 1
    awk '$1 != "160000" { bad = 1 } END { exit bad }' <<<"$unmerged" || return 1
    while IFS= read -r path; do
      sha=$(awk -F'\t' -v p="$path" '$2 == p { split($1, m, " "); if (m[3] == 2) print m[2] }' <<<"$unmerged")
      [[ -n $sha ]] || return 1
      # mode 0 drops every conflict stage of the path, then stage 0 is added
      printf '0 %s\t%s\n160000 %s 0\t%s\n' "$zero" "$path" "$sha" "$path" |
        git update-index --index-info || return 1
      echo "  $path: kept upstream's pointer ${sha:0:10}"
    done < <(awk -F'\t' '{ print $2 }' <<<"$unmerged" | sort -u)
    GIT_EDITOR=true git rebase --continue || true
  done
}

rebase_top() {
  local files=() stashed=

  git rev-parse -q --verify "$base^{commit}" >/dev/null || die "$base not found, run fetch.sh first"
  in_rebase && die "a rebase is already in progress: finish or abort it, then rerun pull.sh"

  # restore.sh is regenerated below, so a local modification of it is not kept.
  if git ls-files --error-unmatch restore.sh &>/dev/null; then
    git restore -q --source=HEAD --staged --worktree -- restore.sh
  fi

  # Set aside tracked changes (not submodule pointers, which a stash would carry
  # along and conflict with upstream's) so the rebase starts from a clean tree.
  mapfile -d '' -t files < <(git diff -z --no-renames --name-only --ignore-submodules=all HEAD)
  if ((${#files[@]})); then
    git stash push -q -- "${files[@]}" || die "could not stash local changes"
    stashed=1
  fi
  local hint=${stashed:+" (your uncommitted changes are in 'git stash': 'git stash pop --index' brings them back)"}

  if ! git rebase "$base"; then
    resolve_gitlinks
  fi
  if in_rebase; then
    die "the rebase stopped on a conflict only you can resolve: fix it, run 'git rebase --continue', then rerun pull.sh$hint"
  fi
  git merge-base --is-ancestor "$base" HEAD || die "the rebase onto $base failed$hint"

  if [[ -n $stashed ]]; then
    git stash pop -q --index || die "your uncommitted changes conflict with $base; they are kept in 'git stash'"
  fi
}

# Regenerate restore.sh. It is only kept when the script or a snapshot
# fingerprint changed, so a run with nothing new does not rewrite the commit.
refresh_restore() {
  local old
  bash ./make-restore.sh -o restore.sh || die "make-restore.sh failed"

  if git cat-file -e HEAD:restore.sh 2>/dev/null; then
    old=$(mktemp)
    git show HEAD:restore.sh >"$old"
    if [[ $(restore_script "$old") == "$(restore_script restore.sh)" &&
      $(restore_states "$old") == "$(restore_states restore.sh)" ]]; then
      rm -f "$old"
      git restore -q --source=HEAD --staged --worktree -- restore.sh
      echo "restore.sh is up to date"
      return
    fi
    rm -f "$old"
  fi

  git add restore.sh
  if [[ $(git diff-tree --no-commit-id --name-only -r HEAD) == restore.sh ]]; then
    git commit -q --amend --no-edit -- restore.sh
    echo "restore.sh updated (amended the last commit)"
  else
    git commit -q -m "chore: add restore.sh" -- restore.sh
    echo "restore.sh added in a new commit"
  fi
}

main() {
  local conflicted count

  step "top level: rebase onto $base"
  rebase_top

  step "submodules: pull"
  # notop=1: the top level was rebased above, not pulled
  # nonested=1: nested submodules are set by the submodule update below, not pulled
  command="echo ""; /usr/bin/bash -c 'git stash -q; ~/go/bin/ftty git pull; git stash pop -q'" nonested=1 notop=1 ./common.sh
  git submodule foreach --recursive git submodule update
  conflicted=$(git submodule foreach --quiet --recursive 'test -z "$(git ls-files -u)" || echo "$displaypath"')
  [[ -z $conflicted ]] || die "unresolved conflicts in: ${conflicted//$'\n'/, } (fix them, then rerun pull.sh)"

  step "restore.sh"
  refresh_restore

  step "result"
  git log --oneline "$base..HEAD"
  count=$(git rev-list --count "$base..HEAD")
  if [[ $count != 2 ]]; then
    echo "note: $count commits on top of $base (expected your changes + restore.sh)"
  fi
  echo "push with: git push --force-with-lease origin master"
}

# Run only when executed, so the helpers above can be sourced for testing.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  cd "$(dirname "$(realpath "$0")")" || exit 1
  main 2>&1 | less +F -R -X -F --exit-follow-on-close
  exit "${PIPESTATUS[0]}"
fi
