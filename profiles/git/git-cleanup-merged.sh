#!/bin/sh
# Usage:
#   git-cleanup-merged.sh [target] [flags]
#
#   target       : branch to check merges against (default: repo default, else main)
#   --delete, -d : actually delete; omitted = preview only
#   --force, -f  : also remove worktrees holding uncommitted/untracked files, and
#                  locked worktrees. Without it those are reported and skipped.
#   --worktrees  : also remove *detached* worktrees whose HEAD is merged into target.
#                  They hold no branch, so the branch scan never sees them — they
#                  accumulate forever (PR-review worktrees are the usual source).
#   --orphans    : also delete orphaned worktree *directories* — dirs sitting under a
#                  worktree root that git has no record of at all. `worktree prune`
#                  cannot reach these; only a directory delete clears them.
#
# A branch checked out in a worktree cannot be deleted with `git branch -D`; the
# worktree has to go first. This script pairs the two, and refuses to touch the
# worktree it is being run from.

target=""
do_delete=0
do_force=0
do_worktrees=0
do_orphans=0

# Parse args in any order: a flag is a leading-dash token, anything else is the target.
for arg in "$@"; do
  case "$arg" in
    --delete|-d)    do_delete=1 ;;
    --preview|-p)   do_delete=0 ;;
    --force|-f)     do_force=1 ;;
    --worktrees|-w) do_worktrees=1 ;;
    --orphans|-o)   do_orphans=1 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *)  target="$arg" ;;
  esac
done

git rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repository" >&2; exit 1; }

# Resolve target if not supplied: remote default branch, then main.
if [ -z "$target" ]; then
  target=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')
  target=${target:-main}
fi

# Sanity: target must exist as a local branch.
if ! git show-ref --verify --quiet "refs/heads/$target"; then
  echo "target branch '$target' not found locally" >&2
  exit 1
fi

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT INT TERM
TAB=$(printf '\t')

mode=preview
[ "$do_delete" = 1 ] && mode=DELETE
echo "Checking branches merged into '$target' (mode: $mode)"
echo

# --- Drop worktree records whose directory is already gone -------------------
# A vanished-but-registered worktree still blocks `git branch -D` on the branch it
# claimed, so this has to happen before any delete. Only in delete mode: preview
# must not modify anything, so it reports these from the `prunable` marker instead.
if [ "$do_delete" = 1 ]; then
  pruned=$(git worktree prune -v 2>&1)
  if [ -n "$pruned" ]; then
    echo "Pruned stale worktree records:"
    echo "$pruned" | sed 's/^/  /'
    echo
  fi
fi

# --- Snapshot the worktrees: path <TAB> branch <TAB> detached locked prunable is_main
# A detached worktree has no branch, but the field must not be empty: tab counts as
# IFS whitespace, so `read` would collapse the empty field and shift the rest left.
git worktree list --porcelain 2>/dev/null | awk '
  function emit() {
    if (path != "") { n++; printf "%s\t%s\t%d\t%d\t%d\t%d\n", path, (br == "" ? "-" : br), det, lock, prun, (n == 1) }
    path = ""; br = ""; det = 0; lock = 0; prun = 0
  }
  /^worktree /  { emit(); path = substr($0, 10); next }
  /^branch /    { br = substr($0, 8); sub(/^refs\/heads\//, "", br); next }
  /^detached/   { det = 1; next }
  /^locked/     { lock = 1; next }
  /^prunable/   { prun = 1; next }
  END           { emit() }
' > "$tmp/worktrees"

# In preview, surface what the prune above would have dropped.
if [ "$do_delete" = 0 ]; then
  stale=$(awk -F"$TAB" '$5 == 1 { print $1 }' "$tmp/worktrees")
  if [ -n "$stale" ]; then
    echo "Stale worktree records ($(echo "$stale" | wc -l | tr -d ' ')) — directory already gone, pruned automatically on --delete:"
    echo "$stale" | sed 's/^/  /'
    echo
  fi
fi

# The worktree we are standing in must never be removed (git refuses anyway, and on
# Windows it fails halfway with a permission error after clobbering files).
self=$(git rev-parse --show-toplevel 2>/dev/null)

# Protected branches: the target, the usual trunks, and whatever HEAD points at here.
head_branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)
is_protected() {
  case "$1" in
    "$target") return 0 ;;
    main|master|develop|dev) return 0 ;;
  esac
  [ -n "$head_branch" ] && [ "$1" = "$head_branch" ] && return 0
  return 1
}

# --- Is a commit already contained in target? -------------------------------
# Ancestry catches real merges and fast-forwards. Squash- and rebase-merges rewrite
# the commit, so compare content instead: replay the tree onto the merge base and ask
# `git cherry` whether that patch is already upstream.
is_merged_commit() {
  git merge-base --is-ancestor "$1" "$target" 2>/dev/null && return 0
  _mb=$(git merge-base "$target" "$1" 2>/dev/null) || return 1   # unrelated histories
  [ -n "$_mb" ] || return 1
  _t=$(git rev-parse "$1^{tree}" 2>/dev/null) || return 1
  _c=$(git commit-tree "$_t" -p "$_mb" -m _ 2>/dev/null) || return 1
  [ "$(git cherry "$target" "$_c" | head -c1)" = "-" ]
}

# --- Method 1: ancestry (standard merges, fast-forwards) ---------------------
ancestry=$(git for-each-ref --merged "$target" refs/heads/ --format='%(refname:short)')

# --- Method 2: patch-id (squash / rebase / single-commit) --------------------
patchid=""
for b in $(git for-each-ref refs/heads/ --format='%(refname:short)'); do
  is_protected "$b" && continue
  if is_merged_commit "$b"; then
    patchid="$patchid$b
"
  fi
done

# --- Union, deduped, minus protected ----------------------------------------
printf '%s\n%s\n' "$ancestry" "$patchid" | sed '/^$/d' | sort -u > "$tmp/all"
: > "$tmp/merged"
while IFS= read -r b; do
  is_protected "$b" || echo "$b" >> "$tmp/merged"
done < "$tmp/all"

merged_n=$(wc -l < "$tmp/merged" | tr -d ' ')

# --- Look up the worktree (if any) holding a branch -------------------------
# Sets: wt_path wt_locked
wt_lookup() {
  wt_path=""; wt_locked=0; wt_prunable=0
  while IFS="$TAB" read -r p br det lock prun ismain; do
    [ "$br" = "-" ] && continue
    if [ "$br" = "$1" ]; then
      wt_path="$p"; wt_locked="$lock"; wt_prunable="$prun"; return 0
    fi
  done < "$tmp/worktrees"
  return 1
}

is_dirty() {
  [ -n "$(git -C "$1" status --porcelain 2>/dev/null)" ]
}

deleted=0
skipped=0

if [ "$merged_n" = 0 ]; then
  echo "No merged branches found."
else
  echo "Merged branches ($merged_n):"
  while IFS= read -r b; do
    wt_lookup "$b"

    # --- plain branch, no worktree involved ---
    if [ -z "$wt_path" ]; then
      if [ "$do_delete" = 1 ]; then
        if git branch -D "$b" >/dev/null 2>&1; then
          echo "  deleted  $b"; deleted=$((deleted+1))
        else
          echo "  FAILED   $b"; skipped=$((skipped+1))
        fi
      else
        echo "  would delete  $b"
      fi
      continue
    fi

    # --- branch held by a worktree ---
    # Preview only: a stale record still names a directory that no longer exists.
    # The prune on --delete clears it, so nothing has to be removed for this one.
    if [ "$wt_prunable" = 1 ]; then
      echo "  would delete  $b  (stale worktree record, pruned automatically)"
      continue
    fi

    note=""
    blocked=""
    [ "$wt_path" = "$self" ] && blocked="current worktree"
    if [ -z "$blocked" ] && [ "$wt_locked" = 1 ]; then
      note="locked"
      [ "$do_force" = 1 ] || blocked="locked (use --force)"
    fi
    if [ -z "$blocked" ] && is_dirty "$wt_path"; then
      note="dirty"
      [ "$do_force" = 1 ] || blocked="uncommitted changes (use --force)"
    fi

    if [ -n "$blocked" ]; then
      echo "  SKIP     $b  <- worktree $wt_path  [$blocked]"
      skipped=$((skipped+1))
      continue
    fi

    if [ "$do_delete" = 0 ]; then
      echo "  would delete  $b  <- removes worktree $wt_path${note:+  [$note, --force]}"
      continue
    fi

    # Locked worktrees need -f twice; a single --force only covers dirty ones.
    if [ "$wt_locked" = 1 ]; then
      git worktree remove --force --force "$wt_path" >/dev/null 2>&1
      rc=$?
    elif [ "$do_force" = 1 ]; then
      git worktree remove --force "$wt_path" >/dev/null 2>&1
      rc=$?
    else
      git worktree remove "$wt_path" >/dev/null 2>&1
      rc=$?
    fi

    if [ "$rc" -ne 0 ]; then
      echo "  FAILED   $b  <- could not remove worktree $wt_path"
      skipped=$((skipped+1))
      continue
    fi

    if git branch -D "$b" >/dev/null 2>&1; then
      echo "  deleted  $b  (+ worktree $wt_path)"
      deleted=$((deleted+1))
    else
      echo "  PARTIAL  $b  worktree removed, branch delete failed"
      skipped=$((skipped+1))
    fi
  done < "$tmp/merged"
fi

# --- Detached worktrees whose HEAD is already merged ------------------------
# These hold no branch at all, so nothing above can ever see them.
: > "$tmp/detached"
while IFS="$TAB" read -r p br det lock prun ismain; do
  [ "$det" = 1 ] || continue
  [ "$ismain" = 1 ] && continue
  [ "$p" = "$self" ] && continue
  sha=$(git -C "$p" rev-parse HEAD 2>/dev/null) || continue
  if is_merged_commit "$sha"; then
    printf '%s\t%s\t%s\n' "$p" "$sha" "$lock" >> "$tmp/detached"
  fi
done < "$tmp/worktrees"

det_n=$(wc -l < "$tmp/detached" | tr -d ' ')
if [ "$det_n" != 0 ]; then
  echo
  echo "Detached worktrees already merged into '$target' ($det_n) — no branch, so the scan above misses them:"
  while IFS="$TAB" read -r p sha lock; do
    if [ "$do_worktrees" = 1 ] && [ "$do_delete" = 1 ]; then
      if [ "$lock" = 1 ] && [ "$do_force" != 1 ]; then
        echo "  SKIP     $p  [locked (use --force)]"; skipped=$((skipped+1)); continue
      fi
      if is_dirty "$p" && [ "$do_force" != 1 ]; then
        echo "  SKIP     $p  [uncommitted changes (use --force)]"; skipped=$((skipped+1)); continue
      fi
      if [ "$lock" = 1 ]; then
        git worktree remove --force --force "$p" >/dev/null 2>&1
      else
        git worktree remove --force "$p" >/dev/null 2>&1
      fi
      if [ $? -eq 0 ]; then
        echo "  removed  $p"; deleted=$((deleted+1))
      else
        echo "  FAILED   $p"; skipped=$((skipped+1))
      fi
    elif [ "$do_worktrees" = 1 ]; then
      echo "  would remove  $p"
    else
      echo "  $p  ($(echo "$sha" | cut -c1-9))"
    fi
  done < "$tmp/detached"
  [ "$do_worktrees" = 1 ] || echo "  -> pass --worktrees to clean these up"
fi

# Detached worktrees that could NOT be proven merged are left alone, but say they
# exist — old review worktrees drift too far behind target to be provable by content,
# and otherwise they never show up in any cleanup output.
det_all=$(awk -F"$TAB" '$3 == 1 && $6 != 1 { n++ } END { print n+0 }' "$tmp/worktrees")
det_other=$((det_all - det_n))
if [ "$det_other" -gt 0 ]; then
  echo
  echo "$det_other other detached worktree(s) could not be proven merged into '$target' — left alone."
  echo "  Their content diverges too far to verify by patch-id; check them by PR state, not git ancestry:"
  echo "  git worktree list | grep detached"
fi

# --- Orphaned worktree directories ------------------------------------------
# Dirs living under a worktree root that git has no record of (no .git entry).
# `git worktree prune` cannot see them; only a directory delete clears them.
roots=$(awk -F"$TAB" '$6 != 1 { print $1 }' "$tmp/worktrees" | sed 's@/[^/]*$@@' | sort -u)
if [ -n "$self" ] && [ -d "$self/.claude/worktrees" ]; then
  roots="$roots
$self/.claude/worktrees"
fi
roots=$(echo "$roots" | sed '/^$/d' | sort -u)

: > "$tmp/orphans"
for root in $roots; do
  [ -d "$root" ] || continue
  for d in "$root"/*/; do
    d=${d%/}
    [ -d "$d" ] || continue
    [ -e "$d/.git" ] && continue                                # a live worktree
    grep -qF "$d$TAB" "$tmp/worktrees" 2>/dev/null && continue  # registered with git
    [ "$d" = "$self" ] && continue
    echo "$d" >> "$tmp/orphans"
  done
done
[ -s "$tmp/orphans" ] && sort -u -o "$tmp/orphans" "$tmp/orphans"

orph_n=$(wc -l < "$tmp/orphans" | tr -d ' ')
if [ "$orph_n" != 0 ]; then
  echo
  echo "Orphaned worktree directories ($orph_n) — git has no record of these, prune cannot reach them:"
  while IFS= read -r d; do
    if [ "$do_orphans" = 1 ] && [ "$do_delete" = 1 ]; then
      if rm -rf "$d"; then
        echo "  removed  $d"; deleted=$((deleted+1))
      else
        echo "  FAILED   $d"; skipped=$((skipped+1))
      fi
    elif [ "$do_orphans" = 1 ]; then
      echo "  would remove  $d"
    else
      echo "  $d"
    fi
  done < "$tmp/orphans"
  [ "$do_orphans" = 1 ] || echo "  -> pass --orphans to delete these directories"
fi

# --- Summary -----------------------------------------------------------------
echo
if [ "$do_delete" = 1 ]; then
  echo "Done: $deleted removed, $skipped skipped."
else
  echo "Preview only. Re-run with --delete to remove these."
fi
