#!/usr/bin/env bash
# agent-lib.sh — Orca 多 agent 流水线公共函数
#
# 用法：
#   source "<项目目录>/bin/agent-lib.sh"
#
# 依赖：jq、git、python3
# 目录约定：
#   $AGENT_ARTIFACTS/tasks/<task-id>/task.json
#   AGENT_ARTIFACTS 默认就是本项目根目录，所以整个项目可以整体搬走。
#
# 本文件不设置 set -e，调用方自行决定。

# 本文件所在目录；不依赖 PATH，也不依赖调用方的当前目录。
AGENT_BIN="${AGENT_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)}"
AGENT_HOME="${AGENT_HOME:-$(cd "$AGENT_BIN/.." && pwd -P)}"

AGENT_ARTIFACTS="${AGENT_ARTIFACTS:-$AGENT_HOME}"
AGENT_TASKS="${AGENT_TASKS:-$AGENT_ARTIFACTS/tasks}"

# ---------- 基础 ----------

agent_task_dir() { printf '%s/%s\n' "$AGENT_TASKS" "$1"; }

agent_now() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

agent_epoch() { date +%s; }

agent_iso_epoch() {
  # 把 epoch 秒格式化成 ISO8601 UTC；兼容 BSD date（macOS）和 GNU date（Linux）。
  local e="$1"
  date -u -r "$e" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null \
    || date -u -d "@$e" +"%Y-%m-%dT%H:%M:%SZ"
}

agent_task_exists() { [ -f "$(agent_task_dir "$1")/task.json" ]; }

agent_get() {
  # agent_get <task-id> <jq-filter>
  jq -r "$2" "$(agent_task_dir "$1")/task.json"
}

agent_set() {
  # agent_set <task-id> [jq-args...] <jq-filter>
  # 约定：最后一个参数是 filter，前面的都是 jq 参数。
  local id="$1"; shift
  [ $# -ge 1 ] || { echo "agent_set: missing jq filter" >&2; return 2; }
  local filter="${!#}"
  set -- "${@:1:$#-1}"
  local f tmp
  f="$(agent_task_dir "$id")/task.json"
  tmp="$(mktemp)"
  jq "$@" "$filter" "$f" > "$tmp" && mv "$tmp" "$f"
}

# ---------- 认领锁（机制 4） ----------

agent_claim() {
  # agent_claim <task-id> [by]
  # 原子创建 .claim 目录；租约 30 分钟；过期可抢占。
  local id="$1" by="${2:-$(whoami)@$(hostname -s)}"
  local dir lock now lease old
  dir="$(agent_task_dir "$id")"
  lock="$dir/.claim"
  now="$(agent_epoch)"
  lease=$((now + 1800))

  if ! mkdir "$lock" 2>/dev/null; then
    old="$(jq -r '.lease_epoch // 0' "$lock/claim.json" 2>/dev/null || echo 0)"
    if [ "${old:-0}" -lt "$now" ]; then
      rm -rf "$lock"
      mkdir "$lock" 2>/dev/null || { echo "claim race lost: $id" >&2; return 1; }
    else
      echo "task $id already claimed by $(jq -r '.by // "?"' "$lock/claim.json" 2>/dev/null)" >&2
      return 1
    fi
  fi

  jq -n --arg by "$by" --arg at "$(agent_now)" \
    --arg lu "$(agent_iso_epoch "$lease")" --argjson le "$lease" \
    '{by:$by, at:$at, lease_until:$lu, lease_epoch:$le}' > "$lock/claim.json"
  agent_set "$id" --argjson c "$(cat "$lock/claim.json")" '.claim = $c'
}

agent_release() {
  rm -rf "$(agent_task_dir "$1")/.claim"
}

# ---------- 仓库记忆（机制 5） ----------

agent_memory_path() {
  printf '%s/MEMORY.md\n' "$1"
}

agent_memory_block() {
  # agent_memory_block <main-repo> -> 输出给 worker 的记忆段（无文件则空）
  local p
  p="$(agent_memory_path "$1")"
  [ -f "$p" ] || return 0
  printf '## 仓库记忆（MEMORY.md，启动必读，不要修改）\n\n'
  cat "$p"
  printf '\n---\n\n'
}

agent_memory_append() {
  # agent_memory_append <main-repo> <task-id> <goal> <files> <worker>
  local p lines
  p="$(agent_memory_path "$1")"
  [ -f "$p" ] || printf '# MEMORY\n\n本文件记录跨任务复用的决策、坑和约定。\n' > "$p"
  {
    printf '\n## %s %s\n' "$(date +%Y-%m-%d)" "$2"
    printf -- '- 目标：%s\n' "$3"
    printf -- '- 改动：%s\n' "$4"
    printf -- '- worker：%s\n' "$5"
  } >> "$p"
  lines="$(wc -l < "$p" | tr -d ' ')"
  if [ "$lines" -gt 200 ]; then
    echo "!! MEMORY.md 已 $lines 行（>200），建议压缩" >&2
  fi
}

# ---------- agent 调用 ----------

agent_bin() {
  case "$1" in
    opencode) echo opencode ;;
    codebuddy) echo codebuddy ;;
    trae) echo traecli ;;
    *) return 1 ;;
  esac
}

agent_run() {
  # agent_run <agent> <workdir> <prompt-file> <out-prefix>
  # stdout -> <out-prefix>，stderr -> <out-prefix>.err
  # 带超时；超时返回 124。可用 AGENT_TIMEOUT_<AGENT> 覆盖。
  local agent="$1" wd="$2" pf="$3" out="$4"
  local prompt tmo runner
  local -a cmd
  prompt="$(cat "$pf")"
  runner="${AGENT_RUNNER:-$AGENT_BIN/agent-run.py}"

  case "$agent" in
    opencode)
      tmo="${AGENT_TIMEOUT_OPENCODE:-600}"
      cmd=(opencode run --format json "$prompt")
      ;;
    codebuddy)
      tmo="${AGENT_TIMEOUT_CODEBUDDY:-900}"
      cmd=(codebuddy -p "$prompt" --output-format json --permission-mode acceptEdits --max-turns 24)
      ;;
    trae)
      tmo="${AGENT_TIMEOUT_TRAE:-180}"
      cmd=(traecli exec "$prompt")
      ;;
    *)
      echo "unknown agent: $agent" >&2
      return 2
      ;;
  esac

  python3 "$runner" "$tmo" "$wd" "$out" "$out.err" -- "${cmd[@]}"
}

agent_parse() {
  # agent_parse <agent> <out-prefix> -> 规范化 JSON
  # {text,input,output,reasoning,cache_read,error}
  local agent="$1" out="$2"
  case "$agent" in
    opencode)
      jq -s '{
        text: ([.[] | select(.type=="text") | .part.text] | join("\n")),
        input: ([.[] | select(.type=="step_finish") | (.part.tokens.input // 0)] | add // 0),
        output: ([.[] | select(.type=="step_finish") | (.part.tokens.output // 0)] | add // 0),
        reasoning: ([.[] | select(.type=="step_finish") | (.part.tokens.reasoning // 0)] | add // 0),
        cache_read: ([.[] | select(.type=="step_finish") | (.part.tokens.cache.read // 0)] | add // 0),
        error: ([.[] | select(.type=="error") | (.part.error.message // .error.message // "error")] | join("; "))
      }' "$out" 2>/dev/null \
        || printf '%s\n' '{"text":"","input":0,"output":0,"reasoning":0,"cache_read":0,"error":"parse_error"}'
      ;;
    codebuddy)
      jq '{
        text: ([.[] | select(.type=="result") | .result] | last // ""),
        input: ([.[] | select(.type=="result") | (.usage.input_tokens // 0)] | last // 0),
        output: ([.[] | select(.type=="result") | (.usage.output_tokens // 0)] | last // 0),
        reasoning: ([.[] | select(.type=="result") | (.usage.output_tokens_details.reasoning_tokens // 0)] | last // 0),
        cache_read: ([.[] | select(.type=="result") | (.usage.cache_read_input_tokens // 0)] | last // 0),
        error: (([.[] | select(.type=="result") | select(.is_error==true) | .result] | last) // "")
      }' "$out" 2>/dev/null \
        || printf '%s\n' '{"text":"","input":0,"output":0,"reasoning":0,"cache_read":0,"error":"parse_error"}'
      ;;
    trae)
      local text tokens
      text="$(cat "$out" 2>/dev/null || true)"
      tokens="$(printf '%s\n' "$text" | grep -A1 -i '^tokens used' | tail -1 | tr -cd '0-9')"
      jq -n --arg t "$text" --argjson n "${tokens:-0}" \
        '{text:$t,input:$n,output:0,reasoning:0,cache_read:0,error:""}'
      ;;
    *)
      printf '%s\n' '{"text":"","input":0,"output":0,"reasoning":0,"cache_read":0,"error":"unknown_agent"}'
      ;;
  esac
}

agent_quota_hit() {
  # 额度/限流信号
  printf '%s' "$1" | grep -Eiq 'rate.?limit|quota|insufficient|credit|429|too many requests|usage limit|额度|积分|限流|余额不足'
}

# ---------- 小工具 ----------

agent_next_in_chain() {
  # agent_next_in_chain <chain-space-separated> <agent>
  printf '%s\n' $1 | awk -v a="$2" 'f{print; exit} $0==a{f=1}'
}
