#!/bin/sh
# Usage:
#   git-cleanup-merged.sh [target] [--delete]
#   target   : branch to check merges against (default: repo default, else main)
#   --delete : actually delete; omitted = preview only

target=""
do_delete=0

# Parse args in any order: a flag is --delete/-d, anything else is the target.
for arg in "$@"; do
  case "$arg" in
    --delete|-d) do_delete=1 ;;
    --preview|-p) do_delete=0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *)  target="$arg" ;;
  esac
done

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

echo "Checking branches merged into '$target' (mode: $([ "$do_delete" = 1 ] && echo DELETE || echo preview))"
echo

# --- Method 1: ancestry (standard merges, fast-forwards) ---
ancestry=$(git for-each-ref --merged "$target" refs/heads/ --format='%(refname:short)' \
  | grep -v "^$target$")

# --- Method 2: patch-id (squash / rebase / single-commit) ---
patchid=""
for b in $(git for-each-ref refs/heads/ --format='%(refname:short)' | grep -v "^$target$"); do
  mb=$(git merge-base "$target" "$b")
  t=$(git rev-parse "$b^{tree}")
  c=$(git commit-tree "$t" -p "$mb" -m _)
  if [ "$(git cherry "$target" "$c" | head -c1)" = "-" ]; then
    patchid="$patchid$b
"
  fi
done

# --- Union, deduped ---
merged=$(printf '%s\n%s\n' "$ancestry" "$patchid" | sed '/^$/d' | sort -u)

if [ -z "$merged" ]; then
  echo "No merged branches found."
  exit 0
fi

echo "$merged" | while IFS= read -r b; do
  if [ "$do_delete" = 1 ]; then
    git branch -D "$b"
  else
    echo "would delete: $b"
  fi
done

[ "$do_delete" = 0 ] && echo "
Preview only. Re-run with --delete to remove these."
