#!/usr/bin/env bash
# agent-review.sh — 独立 reviewer 按 acceptance[] 逐条核对 handback
#
# 用法：
#   agent-review.sh <task-id>
#
# 机制 2：worker 只交 diff + evidence；review 由本脚本用独立 OpenCode 会话生成，
#         worker 的 prompt 里不含 review 写入权限。verdict 写回 task.json。
#
# 退出码：0 pass；1 fail/changes_requested；2 参数错误；3 reviewer 输出无法解析

set -euo pipefail

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_LIB="${AGENT_LIB:-$AGENT_BIN/agent-lib.sh}"
[ -f "$AGENT_LIB" ] || { echo "missing $AGENT_LIB" >&2; exit 1; }
# shellcheck source=agent-lib.sh
source "$AGENT_LIB"

id="${1:-}"
[ -n "$id" ] || { echo "usage: agent-review.sh <task-id>" >&2; exit 2; }
agent_task_exists "$id" || { echo "task not found: $id" >&2; exit 1; }

dir="$(agent_task_dir "$id")"
[ -f "$dir/handback.json" ] || { echo "handback missing; run agent-dispatch.sh first" >&2; exit 1; }
worktree="$(agent_get "$id" '.worktree // empty')"
[ -n "$worktree" ] && [ -d "$worktree" ] || { echo "worktree missing: ${worktree:-<unset>}" >&2; exit 1; }

prompt_file="$dir/prompt-reviewer.md"
[ -f "$prompt_file" ] || { echo "missing $prompt_file" >&2; exit 1; }

# 只允许本脚本写 review.json
rm -f "$dir/review.json"
out="$dir/evidence/reviewer.out"
echo "==> review by opencode (read-only)"

rc=0
agent_run opencode "$worktree" "$prompt_file" "$out" || rc=$?

tmp_review="$dir/evidence/review.raw.json"
AGENT_EXTRACT="${AGENT_EXTRACT:-$AGENT_BIN/agent-extract-json.py}"
python3 "$AGENT_EXTRACT" "$out" "$tmp_review" || exit 3

[ -f "$tmp_review" ] || { echo "reviewer did not return JSON" >&2; exit 3; }
cp "$tmp_review" "$dir/review.json"

# ---------- 机制 2 二审：高风险任务让 Trae 再看一遍 ----------
second=0
if [ "$(agent_get "$id" '.review_second // false')" = "true" ] \
  || [ "$(agent_get "$id" '.risk // "low"')" = "high" ]; then
  second=1
fi

if [ "$second" -eq 1 ]; then
  tout="$dir/evidence/reviewer-trae.out"
  trae_json="$dir/review-trae.json"
  rm -f "$trae_json"
  echo "==> second opinion by trae (read-only)"
  second_status="unparsed"
  trc=0
  agent_run trae "$worktree" "$prompt_file" "$tout" || trc=$?
  if [ "$trc" -eq 124 ]; then
    second_status="timeout"
    echo "!! trae second opinion timed out; keeping primary verdict" >&2
  elif python3 "$AGENT_EXTRACT" "$tout" "$trae_json" 2>/dev/null; then
    second_status="ok"
    jq --slurpfile s "$trae_json" \
      '.second_opinion = $s[0]
       | .verdict = (if (.verdict == "pass" and $s[0].verdict == "pass") then "pass" else "fail" end)' \
      "$dir/review.json" > "$dir/review.tmp" && mv "$dir/review.tmp" "$dir/review.json"
    echo "==> trae verdict: $(jq -r '.verdict // "fail"' "$trae_json")"
  else
    echo "!! trae second opinion unparseable; keeping primary verdict" >&2
  fi
fi

verdict="$(jq -r '.verdict // "fail"' "$dir/review.json")"
agent_set "$id" --arg v "$verdict" --arg at "$(agent_now)" \
  '.review = {reviewer:"opencode", verdict:$v, ref:"review.json", at:$at}
   | .status = (if $v == "pass" then "reviewed" else "changes_requested" end)'

if [ -f "$dir/review-trae.json" ]; then
  agent_set "$id" --argjson s "$(cat "$dir/review-trae.json")" \
    '.review.second = {reviewer:"trae", verdict:($s.verdict // "fail"), ref:"review-trae.json"}'
elif [ "$second" -eq 1 ]; then
  agent_set "$id" --arg v "${second_status:-unavailable}" \
    '.review.second = {reviewer:"trae", verdict:$v, ref:"evidence/reviewer-trae.out"}'
fi

echo "==> verdict: $verdict"
[ "$verdict" = "pass" ] || exit 1
