#!/usr/bin/env bash
# agent-orca.sh — 把 agent-artifacts 流水线接到 Orca 的 Run / Task / Gate
#
# 用法：
#   agent-orca.sh create   <task-id>
#   agent-orca.sh dispatch <task-id> [--simulate-quota <agent>]
#   agent-orca.sh review   <task-id>
#   agent-orca.sh gate     <task-id> [--yes]
#   agent-orca.sh status   <task-id>
#
# Orca 是审计平面：Run、Task、Gate 都能在 Orca 里看到；
# 真正的执行仍由 agent-dispatch.sh / agent-review.sh / agent-gate.sh 完成，
# 这样额度交接、证据核对这些 Orca 原生不做的细节不会被丢掉。

set -euo pipefail

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_LIB="${AGENT_LIB:-$AGENT_BIN/agent-lib.sh}"
[ -f "$AGENT_LIB" ] || { echo "missing $AGENT_LIB" >&2; exit 1; }
# shellcheck source=agent-lib.sh
source "$AGENT_LIB"

ORCA_ENV="${ORCA_ENV:-local}"

usage() {
  cat >&2 <<'EOF'
usage: agent-orca.sh <command> <task-id> [options]

  create   <task-id>                        在 Orca 里建 Run/Task
  dispatch <task-id> [--simulate-quota <a>] 派发并同步 Orca 状态
  review   <task-id>                        评审并同步 Orca 状态
  gate     <task-id> [--yes]                建 Gate、合并、解 Gate
  status   <task-id>                        查看账本与 Orca 状态
EOF
}

ensure_run() {
  local f="$AGENT_ARTIFACTS/orca-run.json" rid out
  if [ -f "$f" ]; then
    rid="$(jq -r '.run_id // empty' "$f")"
    if [ -n "$rid" ] \
      && orca orchestration run-list --environment "$ORCA_ENV" --json 2>/dev/null \
        | jq -e --arg r "$rid" '.result.runs[]? | select(.id == $r)' >/dev/null 2>&1; then
      printf '%s\n' "$rid"
      return 0
    fi
  fi
  out="$(orca orchestration run-create --objective "agent-artifacts pipeline" \
    --environment "$ORCA_ENV" --json)"
  rid="$(jq -r '.result.runId // empty' <<<"$out")"
  [ -n "$rid" ] || { echo "run-create failed: $out" >&2; return 1; }
  jq -n --arg r "$rid" --arg at "$(agent_now)" \
    '{run_id:$r, created_at:$at}' > "$f"
  printf '%s\n' "$rid"
}

ensure_task() {
  local id="$1" dir otid run spec out
  dir="$(agent_task_dir "$id")"
  otid="$(jq -r '.orca.task_id // empty' "$dir/task.json")"
  if [ -n "$otid" ]; then
    printf '%s\n' "$otid"
    return 0
  fi
  run="$(ensure_run)" || return 1
  spec="$(mktemp)"
  {
    printf 'Goal: %s\n\n' "$(agent_get "$id" '.goal // ""')"
    printf 'Acceptance:\n'
    agent_get "$id" '.acceptance[]?' | sed 's/^/- /'
    printf '\nWorktree: %s\n' "$(agent_get "$id" '.worktree // ""')"
    printf 'Branch: %s\n' "$(agent_get "$id" '.branch // ""')"
  } > "$spec"
  out="$(orca orchestration task-create --spec-file "$spec" \
    --task-title "$(agent_get "$id" '.goal // ""')" \
    --run "$run" --environment "$ORCA_ENV" --json)"
  rm -f "$spec"
  otid="$(jq -r '.result.taskId // empty' <<<"$out")"
  [ -n "$otid" ] || { echo "task-create failed: $out" >&2; return 1; }
  agent_set "$id" --arg r "$run" --arg t "$otid" \
    '.orca = {run_id:$r, task_id:$t, gate_id:null}'
  printf '%s\n' "$otid"
}

sync_status() {
  local id="$1" st="$2" res="${3:-}" otid
  otid="$(jq -r '.orca.task_id // empty' "$(agent_task_dir "$id")/task.json")"
  [ -n "$otid" ] || return 0
  if [ -n "$res" ]; then
    orca orchestration task-update --id "$otid" --status "$st" --result "$res" \
      --environment "$ORCA_ENV" --json >/dev/null \
      || echo "!! orca task-update failed ($st)" >&2
  else
    orca orchestration task-update --id "$otid" --status "$st" \
      --environment "$ORCA_ENV" --json >/dev/null \
      || echo "!! orca task-update failed ($st)" >&2
  fi
}

cmd="${1:-}"
[ -n "$cmd" ] || { usage; exit 2; }
shift || true

case "$cmd" in
  create)
    id="${1:-}"
    [ -n "$id" ] || { usage; exit 2; }
    otid="$(ensure_task "$id")"
    echo "orca task: $otid"
    ;;
  dispatch)
    id="${1:-}"
    [ -n "$id" ] || { usage; exit 2; }
    shift || true
    otid="$(ensure_task "$id")"
    echo "orca task: $otid"
    # Orca 的 dispatched 状态要求存在真实 Dispatch（worker-start）。
    # 这里的 worker 由脚本直接拉起，所以保持 ready，不去伪造 dispatched。
    rc=0
    "$AGENT_BIN/agent-dispatch.sh" "$id" "$@" || rc=$?
    case "$rc" in
      0) sync_status "$id" ready "handed back" ;;
      3) sync_status "$id" blocked "budget exhausted" ;;
      4) sync_status "$id" failed "quota exhausted, no fallback" ;;
      5) sync_status "$id" failed "worker error" ;;
      6) sync_status "$id" failed "no handback" ;;
      *) sync_status "$id" failed "dispatch error $rc" ;;
    esac
    exit "$rc"
    ;;
  review)
    id="${1:-}"
    [ -n "$id" ] || { usage; exit 2; }
    ensure_task "$id" >/dev/null
    rc=0
    "$AGENT_BIN/agent-review.sh" "$id" || rc=$?
    if [ "$rc" -eq 0 ]; then
      sync_status "$id" ready "review passed"
    else
      sync_status "$id" blocked "changes requested"
    fi
    exit "$rc"
    ;;
  gate)
    id="${1:-}"
    [ -n "$id" ] || { usage; exit 2; }
    shift || true
    otid="$(ensure_task "$id")"
    out="$(orca orchestration gate-create --task "$otid" \
      --question "approve merge for $id?" --options '["approve","reject"]' \
      --environment "$ORCA_ENV" --json)"
    gid="$(jq -r '.result.gateId // empty' <<<"$out")"
    [ -n "$gid" ] && agent_set "$id" --arg g "$gid" '.orca.gate_id = $g'
    rc=0
    "$AGENT_BIN/agent-gate.sh" "$id" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
      [ -n "$gid" ] && orca orchestration gate-resolve --id "$gid" --resolution "approve" \
        --environment "$ORCA_ENV" --json >/dev/null || true
      sync_status "$id" completed "merged"
    else
      [ -n "$gid" ] && orca orchestration gate-resolve --id "$gid" --resolution "reject" \
        --environment "$ORCA_ENV" --json >/dev/null || true
      sync_status "$id" blocked "rejected at gate"
    fi
    exit "$rc"
    ;;
  status)
    id="${1:-}"
    [ -n "$id" ] || { usage; exit 2; }
    echo "ledger status: $(agent_get "$id" '.status // "?"')"
    otid="$(jq -r '.orca.task_id // empty' "$(agent_task_dir "$id")/task.json")"
    if [ -n "$otid" ]; then
      run="$(jq -r '.orca.run_id // empty' "$(agent_task_dir "$id")/task.json")"
      echo "orca task: $otid"
      orca orchestration task-list --run "$run" --environment "$ORCA_ENV" --json \
        | jq -r --arg t "$otid" '.result.tasks[]? | select(.id == $t) | "orca status: \(.status)"'
    else
      echo "orca task: (not created)"
    fi
    ;;
  *)
    usage
    exit 2
    ;;
esac
