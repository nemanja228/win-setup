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
#   --unproven, -u : with --worktrees, also remove detached worktrees whose merge
#                  state could not be established at all. Never touches ones known
#                  to belong to an open PR — unknown is not the same as unmerged.
#   --orphans    : also delete orphaned worktree *directories* — dirs sitting under a
#                  worktree root that git has no record of at all. `worktree prune`
#                  cannot reach these; only a directory delete clears them.
#
# A branch checked out in a worktree cannot be deleted with `git branch -D`; the
# worktree has to go first. This script pairs the two, and refuses to touch the
# worktree it is being run from.
#
# Detached worktrees need more than git can answer. A review worktree sits at the sha
# that existed when the review ran, and commits pushed afterwards move the PR head past
# it — so its content never matches what landed, however the merge was done. Git is
# asked first; when it cannot prove anything and the remote is on GitHub, `gh` is asked
# whether the sha belongs to a merged PR.

target=""
do_delete=0
do_force=0
do_worktrees=0
do_orphans=0
do_unproven=0

# Parse args in any order: a flag is a leading-dash token, anything else is the target.
for arg in "$@"; do
  case "$arg" in
    --delete|-d)    do_delete=1 ;;
    --preview|-p)   do_delete=0 ;;
    --force|-f)     do_force=1 ;;
    --worktrees|-w) do_worktrees=1 ;;
    --orphans|-o)   do_orphans=1 ;;
    --unproven|-u)  do_unproven=1 ;;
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

# --- Ask GitHub about a commit the content proof could not settle ------------
# owner/repo is parsed out of the origin URL rather than matched against a hostname:
# an SSH alias host (github-me:me/repo.git) is still GitHub, and no *github.com*
# pattern would see it. Anything that is not GitHub simply fails the first call and
# latches the lookup off, which is the same outcome as not having gh at all.
gh_ok=-1      # -1 untried, 1 usable, 0 unavailable (latched after one failure)
gh_slug=""

gh_init() {
  [ "$gh_ok" = -1 ] || return 0
  gh_ok=0
  command -v gh >/dev/null 2>&1 || return 0
  _url=$(git remote get-url origin 2>/dev/null) || return 0
  _url=${_url%/}; _url=${_url%.git}
  _repo=${_url##*/}
  _rest=${_url%/*}
  _owner=${_rest##*[:/]}                      # handles scp-style, alias hosts and https
  [ -n "$_owner" ] && [ -n "$_repo" ] && [ "$_owner" != "$_url" ] || return 0
  gh_slug="$_owner/$_repo"
  gh_ok=1
}

# Sets gh_state (merged|open|unknown) and gh_detail. Memoised per sha — sibling
# worktrees routinely share one.
gh_verdict() {
  gh_state=unknown
  gh_detail="not provable locally"
  gh_init
  [ "$gh_ok" = 1 ] || { gh_detail="no GitHub lookup available"; return 0; }

  _cache="$tmp/gh.$1"
  if [ -f "$_cache" ]; then
    gh_state=$(sed -n 1p "$_cache")
    gh_detail=$(sed -n 2p "$_cache")
    return 0
  fi

  _out=$(gh api "repos/$gh_slug/commits/$1/pulls" \
           --jq '.[] | "\(.number) \(.merged_at != null)"' 2>"$tmp/gh.err")
  if [ $? -ne 0 ]; then
    # A 404 is an answer about this sha (never pushed), not a broken lookup — only a
    # transport/auth failure latches gh off for the rest of the run.
    if grep -qi 'no commit found\|not found\|404' "$tmp/gh.err"; then
      gh_state=unknown
      gh_detail="commit not on GitHub"
    else
      gh_ok=0
      gh_detail="GitHub lookup failed"
      return 0
    fi
  else
    # A sha can sit on several PRs; one merged PR containing it is enough.
    _merged=$(printf '%s\n' "$_out" | awk '$2 == "true" { print $1; exit }')
    if [ -n "$_merged" ]; then
      gh_state=merged
      gh_detail="merged in PR #$_merged"
    elif [ -n "$_out" ]; then
      gh_state=open
      gh_detail="PR #$(printf '%s\n' "$_out" | awk 'NR == 1 { print $1 }') not merged"
    else
      gh_state=unknown
      gh_detail="on GitHub, but no PR references it"
    fi
  fi

  printf '%s\n%s\n' "$gh_state" "$gh_detail" > "$_cache"
}

# --- Method 1: ancestry (standard merges, fast-forwards) ---------------------
ancestry=$(git for-each-ref --merged "$target" refs/heads/ --format='%(refname:short)')

# --- Method 2: patch-id (squash / rebase / single-commit) --------------------
patchid=""
for b in $(git for-each-ref refs/heads/ --format='%(refname:short)'); do
  is_protected "$b" && continue
  # Fully qualified: a branch literally named `heads/foo` makes the short name
  # ambiguous, and rev-parse can then resolve the wrong ref.
  if is_merged_commit "refs/heads/$b"; then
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

# --- Detached worktrees: merged / open / unknown ----------------------------
# These hold no branch at all, so nothing above can ever see them. Content proof
# settles the ones still sitting on the commit that landed; for the rest only the
# forge knows (see the note at the top of the file).
: > "$tmp/detached"
while IFS="$TAB" read -r p br det lock prun ismain; do
  [ "$det" = 1 ] || continue
  [ "$ismain" = 1 ] && continue
  [ "$p" = "$self" ] && continue
  sha=$(git -C "$p" rev-parse HEAD 2>/dev/null) || continue
  if is_merged_commit "$sha"; then
    verdict=merged; detail="content already in $target"
  else
    gh_verdict "$sha"
    verdict="$gh_state"; detail="$gh_detail"
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "$p" "$sha" "$lock" "$detail" >> "$tmp/detached"
done < "$tmp/worktrees"

det_merged=$(awk -F"$TAB" '$1 == "merged"  { n++ } END { print n+0 }' "$tmp/detached")
det_open=$(awk   -F"$TAB" '$1 == "open"    { n++ } END { print n+0 }' "$tmp/detached")
det_unknown=$(awk -F"$TAB" '$1 == "unknown" { n++ } END { print n+0 }' "$tmp/detached")
det_n=$((det_merged + det_open + det_unknown))

if [ "$det_n" != 0 ]; then
  echo
  echo "Detached worktrees ($det_n: $det_merged merged, $det_open open, $det_unknown unknown) — no branch, so the scan above misses them:"
  candidates=0
  while IFS="$TAB" read -r verdict p sha lock detail; do
    short=$(echo "$sha" | cut -c1-9)

    # Merged is the only verdict that clears a worktree on its own. Unknown joins it
    # under --unproven; open never does, which is the whole reason unknown and open
    # are kept apart rather than lumped into "not proven merged".
    removable=0
    [ "$verdict" = merged ] && removable=1
    [ "$verdict" = unknown ] && [ "$do_unproven" = 1 ] && removable=1

    if [ "$removable" = 0 ]; then
      echo "  keep     $p  ($short)  [$verdict: $detail]"
      continue
    fi
    candidates=$((candidates+1))

    if [ "$do_worktrees" != 1 ]; then
      echo "  $p  ($short)  [$verdict: $detail]"
      continue
    fi
    if [ "$do_delete" != 1 ]; then
      echo "  would remove  $p  ($short)  [$verdict: $detail]"
      continue
    fi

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
      echo "  removed  $p  [$verdict]"; deleted=$((deleted+1))
    else
      echo "  FAILED   $p"; skipped=$((skipped+1))
    fi
  done < "$tmp/detached"

  [ "$candidates" -gt 0 ] && [ "$do_worktrees" != 1 ] && \
    echo "  -> pass --worktrees to clean these up"
  [ "$det_unknown" -gt 0 ] && [ "$do_unproven" != 1 ] && \
    echo "  -> $det_unknown unknown; add --unproven to --worktrees to remove those too"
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
