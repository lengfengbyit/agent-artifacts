#!/usr/bin/env bash
# agent-dispatch.sh — 领取任务、按 fallback_chain 派发、额度耗尽自动交接
#
# 用法：
#   agent-dispatch.sh <task-id> [--simulate-quota <agent>]
#
# 机制 1：解析 worker 输出，命中 rate limit / quota 就把任务交给链上下一个 agent，
#         并在 task.json 的 handoff[] 里留痕。
# 机制 3：派发前检查 budget.limit_tokens，跑完累计 spent_tokens，80% 预警。
# 机制 4：用 .claim 目录做原子认领，租约 30 分钟。
#
# 退出码：
#   0 成功交回 handback
#   1 参数/环境错误
#   3 预算熔断
#   4 额度耗尽且没有下一个 agent
#   5 worker 非额度类失败
#   6 所有 agent 都没交回

set -euo pipefail

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_LIB="${AGENT_LIB:-$AGENT_BIN/agent-lib.sh}"
[ -f "$AGENT_LIB" ] || { echo "missing $AGENT_LIB" >&2; exit 1; }
# shellcheck source=agent-lib.sh
source "$AGENT_LIB"

usage() {
  cat >&2 <<'EOF'
usage: agent-dispatch.sh <task-id> [--simulate-quota <agent>]

  --simulate-quota <agent>  仅用于测试：让指定 agent 伪造一次额度耗尽
EOF
}

id=""
simulate=""
while [ $# -gt 0 ]; do
  case "$1" in
    --simulate-quota)
      [ $# -ge 2 ] || { usage; exit 1; }
      simulate="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown flag: $1" >&2; usage; exit 1 ;;
    *) id="$1"; shift ;;
  esac
done
[ -n "$id" ] || { usage; exit 1; }
agent_task_exists "$id" || { echo "task not found: $id" >&2; exit 1; }

dir="$(agent_task_dir "$id")"
worktree="$(agent_get "$id" '.worktree // empty')"
[ -n "$worktree" ] && [ -d "$worktree" ] || { echo "worktree missing: ${worktree:-<unset>}" >&2; exit 1; }

prompt_file="$dir/prompt-worker.md"
[ -f "$prompt_file" ] || { echo "missing $prompt_file" >&2; exit 1; }

# ---------- 预算熔断 ----------
limit="$(agent_get "$id" '.budget.limit_tokens // 0')"
spent="$(agent_get "$id" '.budget.spent_tokens // 0')"
if [ "$limit" -gt 0 ] && [ "$spent" -ge "$limit" ]; then
  echo "budget hard stop: spent $spent >= limit $limit" >&2
  agent_set "$id" '.status = "blocked" | .blocked_reason = "budget_exhausted"'
  exit 3
fi

# ---------- 认领 ----------
agent_claim "$id" || exit 1
trap 'agent_release "$id"' EXIT
agent_set "$id" '.status = "dispatching"'

chain="$(agent_get "$id" '.fallback_chain // ["opencode"] | join(" ")')"
mkdir -p "$dir/evidence"

# 机制 5：把仓库记忆拼进 worker 的 prompt
main_repo="$(agent_get "$id" '.main_repo // empty')"
effective="$dir/evidence/prompt-effective.md"
{
  if [ -n "$main_repo" ]; then agent_memory_block "$main_repo"; fi
  cat "$prompt_file"
} > "$effective"

ok=0
for agent in $chain; do
  next="$(agent_next_in_chain "$chain" "$agent")"
  out="$dir/evidence/worker-$agent.out"
  echo "==> dispatch to $agent"

  rc=0
  if [ "$simulate" = "$agent" ]; then
    printf '%s\n' '[{"type":"result","is_error":true,"result":"Error: insufficient_quota - simulated for handoff test","usage":{"input_tokens":0,"output_tokens":0}}]' > "$out"
    : > "$out.err"
    rc=1
  else
    agent_run "$agent" "$worktree" "$effective" "$out" || rc=$?
  fi

  parsed="$(agent_parse "$agent" "$out")"
  text="$(jq -r '.text' <<<"$parsed")"
  err="$(jq -r '.error' <<<"$parsed")"
  in="$(jq -r '.input' <<<"$parsed")"
  outp="$(jq -r '.output' <<<"$parsed")"
  reason="$(jq -r '.reasoning' <<<"$parsed")"
  cache="$(jq -r '.cache_read' <<<"$parsed")"

  # 记账（按 token）
  agent_set "$id" --argjson n "$((in + outp))" \
    '.budget.spent_tokens = ((.budget.spent_tokens // 0) + $n)'

  # ---------- 额度交接 ----------
  quota=0
  if [ "$rc" -ne 0 ] || [ -n "$err" ]; then
    if agent_quota_hit "$text $err $(cat "$out.err" 2>/dev/null || true)"; then
      quota=1
    fi
  fi

  if [ "$quota" -eq 1 ]; then
    echo "!! quota/rate limit hit on $agent" >&2
    if [ -n "$next" ]; then
      agent_set "$id" --arg from "$agent" --arg to "$next" --arg at "$(agent_now)" \
        '.handoff += [{from:$from,to:$to,at:$at,reason:"quota_exceeded"}]'
      echo "==> handoff: $agent -> $next"
      continue
    fi
    agent_set "$id" '.status = "failed" | .failed_reason = "quota_exhausted_no_fallback"'
    exit 4
  fi

  if [ "$rc" -ne 0 ]; then
    echo "worker failed ($agent, rc=$rc): $err" >&2
    agent_set "$id" --arg a "$agent" --arg e "$err" \
      '.status = "failed" | .failed_reason = "worker_error" | .failed_agent = $a | .failed_detail = $e'
    exit 5
  fi

  # ---------- 交回 ----------
  git -C "$worktree" diff > "$dir/evidence/diff.patch"
  files_json="$(git -C "$worktree" diff --name-only | jq -R -s 'split("\n") | map(select(length > 0))')"
  printf '%s\n' "$text" > "$dir/evidence/worker-notes.md"

  jq -n --arg id "$id" --arg agent "$agent" --argjson files "$files_json" \
    --argjson in "$in" --argjson out "$outp" --argjson reason "$reason" --argjson cache "$cache" \
    --arg at "$(agent_now)" \
    '{task_id:$id, worker:$agent, commit:null, files:$files,
      evidence:[
        {item:"diff", type:"diff", ref:"evidence/diff.patch"},
        {item:"worker notes", type:"note", ref:"evidence/worker-notes.md"}
      ],
      usage:{input_tokens:$in, output_tokens:$out, reasoning_tokens:$reason, cache_read_input_tokens:$cache},
      at:$at}' > "$dir/handback.json"

  agent_set "$id" --arg w "$agent" --arg at "$(agent_now)" \
    '.status = "handed_back" | .handback = "handback.json" | .worker = $w | .handed_back_at = $at'
  echo "==> handback: $dir/handback.json"
  ok=1
  break
done

[ "$ok" -eq 1 ] || { echo "no agent produced a handback" >&2; exit 6; }

# ---------- 预算预警 ----------
limit="$(agent_get "$id" '.budget.limit_tokens // 0')"
spent="$(agent_get "$id" '.budget.spent_tokens // 0')"
if [ "$limit" -gt 0 ]; then
  if [ "$(jq -n --argjson l "$limit" --argjson s "$spent" '$s >= ($l * 0.8)')" = "true" ]; then
    echo "!! budget warning: $spent / $limit tokens" >&2
  fi
fi

echo "done: $id"
