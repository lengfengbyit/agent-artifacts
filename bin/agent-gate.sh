#!/usr/bin/env bash
# agent-gate.sh — 人审 Gate：确认 review 通过后合并分支并清理 worktree
#
# 用法：
#   agent-gate.sh <task-id> [--yes]
#
# 只有 review.verdict == pass 才允许合并。--yes 用于无人值守，默认交互确认。
#
# 退出码：0 已合并；1 review 未通过或被拒绝；2 参数错误

set -euo pipefail

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_LIB="${AGENT_LIB:-$AGENT_BIN/agent-lib.sh}"
[ -f "$AGENT_LIB" ] || { echo "missing $AGENT_LIB" >&2; exit 1; }
# shellcheck source=agent-lib.sh
source "$AGENT_LIB"

id=""
yes=0
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) yes=1; shift ;;
    -h|--help) echo "usage: agent-gate.sh <task-id> [--yes]"; exit 0 ;;
    -*) echo "unknown flag: $1" >&2; exit 2 ;;
    *) id="$1"; shift ;;
  esac
done
[ -n "$id" ] || { echo "usage: agent-gate.sh <task-id> [--yes]" >&2; exit 2; }
agent_task_exists "$id" || { echo "task not found: $id" >&2; exit 1; }

dir="$(agent_task_dir "$id")"
[ -f "$dir/review.json" ] || { echo "review missing; run agent-review.sh first" >&2; exit 1; }

verdict="$(jq -r '.verdict // "fail"' "$dir/review.json")"
echo "review verdict: $verdict"
[ "$verdict" = "pass" ] || { echo "review not passed; refusing to merge" >&2; exit 1; }

worktree="$(agent_get "$id" '.worktree // empty')"
main_repo="$(agent_get "$id" '.main_repo // empty')"
base="$(agent_get "$id" '.base // "main"')"
branch="$(agent_get "$id" '.branch // empty')"
goal="$(agent_get "$id" '.goal // "agent task"')"
[ -n "$worktree" ] && [ -d "$worktree" ] || { echo "worktree missing: ${worktree:-<unset>}" >&2; exit 1; }
[ -n "$main_repo" ] || { echo "task.main_repo missing" >&2; exit 1; }
[ -n "$branch" ] || { echo "task.branch missing" >&2; exit 1; }

echo "=== diff ==="
git -C "$worktree" --no-pager diff --stat

if [ "$yes" -ne 1 ]; then
  printf 'approve? [y/N] '
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "rejected by gate"; agent_set "$id" '.status = "rejected"'; exit 1 ;;
  esac
fi

# 未提交则提交
if [ -n "$(git -C "$worktree" status --porcelain)" ]; then
  git -C "$worktree" add -A
  git -C "$worktree" -c user.name="Orca" -c user.email="orca@local" \
    commit -m "task $id: $goal" >/dev/null
fi

# 合并
git -C "$main_repo" merge --no-ff "$branch" -m "merge $id: $goal"
merge_commit="$(git -C "$main_repo" rev-parse HEAD)"

# 机制 5：把本次结论写回仓库记忆
files="$(jq -r '(.files // []) | join(", ")' "$dir/handback.json" 2>/dev/null || true)"
worker="$(agent_get "$id" '.worker // "?"')"
agent_memory_append "$main_repo" "$id" "$goal" "${files:-（未记录）}" "$worker"
if [ -n "$(git -C "$main_repo" status --porcelain -- MEMORY.md 2>/dev/null)" ]; then
  git -C "$main_repo" add MEMORY.md
  git -C "$main_repo" -c user.name="Orca" -c user.email="orca@local" \
    commit -m "chore(memory): $id" >/dev/null
fi

# 清理 worktree + 分支
if orca worktree show --worktree "path:$worktree" --json >/dev/null 2>&1; then
  orca worktree rm --worktree "path:$worktree" --delete-branch --json >/dev/null
else
  git -C "$main_repo" worktree remove "$worktree" --force
  git -C "$main_repo" branch -d "$branch" >/dev/null
fi

agent_set "$id" --arg mc "$merge_commit" --arg at "$(agent_now)" \
  --arg approver "${AGENT_APPROVER:-${USER:-human}}" --arg into "$base" \
  '.status = "merged"
   | .gate = {approver:$approver, decision:"approve", at:$at,
              merged_into:$into, merge_commit:$mc,
              branch_deleted:true, pushed:false}'

echo "==> merged: $merge_commit"
echo "==> worktree removed, branch $branch deleted"
