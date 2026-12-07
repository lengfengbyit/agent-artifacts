#!/usr/bin/env bash
# agent-new.sh — 从一句话目标创建一个流水线任务
#
# 用法：
#   agent-new.sh <repo-path> "<目标>" --accept "<验收1>" [--accept "<验收2>"] [选项]
#
# 选项：
#   --accept <text>        验收标准，可重复，至少一条
#   --constraint <text>    额外约束，可重复（默认已含「不 commit」「不乱加文件」）
#   --out-of-scope <text>  明确不做什么，可重复，来自需求澄清
#   --assumption <text>    需求里的已知假设，可重复，来自需求澄清
#   --base <branch>        基线分支，默认 main，其次 master，再否则当前分支
#   --risk <low|high>      默认 low；high 会自动加 Trae 二审
#   --second               强制加 Trae 二审
#   --chain "<a b c>"      fallback_chain，默认 "opencode codebuddy trae"
#   --budget <tokens>      token 上限，默认 2000000
#   --id <task-id>         指定任务 ID，默认 task-YYYYMMDD-NNN
#   --branch <name>        指定分支名，默认 task/<日期-序号>
#
# 做的事：建分支 + worktree、写 task.json、生成两个 prompt、在 Orca 建 Task。
# 不做的事：不派发、不评审、不合并——那是 agent-orca.sh 的活。
#
# 退出码：0 成功；1 环境错误；2 参数错误；3 目标仓库/分支有问题

set -euo pipefail

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_LIB="${AGENT_LIB:-$AGENT_BIN/agent-lib.sh}"
[ -f "$AGENT_LIB" ] || { echo "missing $AGENT_LIB" >&2; exit 1; }
# shellcheck source=agent-lib.sh
source "$AGENT_LIB"

usage() {
  cat >&2 <<'EOF'
usage: agent-new.sh <repo-path> "<goal>" --accept "<criterion>" [--accept ...] [options]

  --accept <text>       验收标准，可重复，至少一条
  --constraint <text>   额外约束，可重复
  --out-of-scope <text> 明确不做什么，可重复
  --assumption <text>   已知假设，可重复
  --base <branch>       基线分支（默认 main / master / 当前分支）
  --risk <low|high>     默认 low，high 会加 Trae 二审
  --second              强制加 Trae 二审
  --chain "<a b c>"     fallback_chain，默认 "opencode codebuddy trae"
  --budget <tokens>     token 上限，默认 2000000
  --id <task-id>        指定任务 ID
  --branch <name>       指定分支名
EOF
}

repo=""
goal=""
base=""
risk="low"
second=0
chain="opencode codebuddy trae"
budget="2000000"
id=""
branch=""
accepts=()
constraints=("不执行 git commit" "不修改 MEMORY.md" "不新增与任务无关的文件")
out_of_scope=()
assumptions=()

while [ $# -gt 0 ]; do
  case "$1" in
    --accept)     [ $# -ge 2 ] || { usage; exit 2; }; accepts+=("$2"); shift 2 ;;
    --constraint) [ $# -ge 2 ] || { usage; exit 2; }; constraints+=("$2"); shift 2 ;;
    --out-of-scope) [ $# -ge 2 ] || { usage; exit 2; }; out_of_scope+=("$2"); shift 2 ;;
    --assumption) [ $# -ge 2 ] || { usage; exit 2; }; assumptions+=("$2"); shift 2 ;;
    --base)       [ $# -ge 2 ] || { usage; exit 2; }; base="$2"; shift 2 ;;
    --risk)       [ $# -ge 2 ] || { usage; exit 2; }; risk="$2"; shift 2 ;;
    --second)     second=1; shift ;;
    --chain)      [ $# -ge 2 ] || { usage; exit 2; }; chain="$2"; shift 2 ;;
    --budget)     [ $# -ge 2 ] || { usage; exit 2; }; budget="$2"; shift 2 ;;
    --id)         [ $# -ge 2 ] || { usage; exit 2; }; id="$2"; shift 2 ;;
    --branch)     [ $# -ge 2 ] || { usage; exit 2; }; branch="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    -*)           echo "unknown flag: $1" >&2; usage; exit 2 ;;
    *)
      if [ -z "$repo" ]; then
        repo="$1"
      elif [ -z "$goal" ]; then
        goal="$1"
      else
        echo "unexpected argument: $1" >&2; usage; exit 2
      fi
      shift ;;
  esac
done

[ -n "$repo" ] || { usage; exit 2; }
[ -n "$goal" ] || { usage; exit 2; }
[ "${#accepts[@]}" -ge 1 ] || {
  echo "!! 至少给一条 --accept；没有验收标准 reviewer 无从核对" >&2
  usage
  exit 2
}
case "$risk" in low|high) ;; *) echo "--risk must be low or high" >&2; exit 2 ;; esac
case "$budget" in ''|*[!0-9]*) echo "--budget must be a number" >&2; exit 2 ;; esac

# 验收标准太模糊时提醒（不阻断）
for a in "${accepts[@]}"; do
  if printf '%s' "$a" | grep -Eq '正常|可用|合理|优化|完善|好看|没问题|尽量|差不多|等等|之类'; then
    echo "!! 验收标准可能不可判定：$a" >&2
    echo "   建议改成能用文件内容或命令结果判断的句子" >&2
  fi
done

# ---------- 校验仓库 ----------
[ -d "$repo" ] || { echo "repo not found: $repo" >&2; exit 3; }
repo="$(cd "$repo" && pwd -P)"
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || { echo "not a git repo: $repo" >&2; exit 3; }

if [ -z "$base" ]; then
  if git -C "$repo" show-ref --verify --quiet refs/heads/main; then
    base="main"
  elif git -C "$repo" show-ref --verify --quiet refs/heads/master; then
    base="master"
  else
    base="$(git -C "$repo" symbolic-ref --short HEAD 2>/dev/null || true)"
  fi
fi
[ -n "$base" ] && git -C "$repo" rev-parse --verify "$base^{commit}" >/dev/null 2>&1 \
  || { echo "base branch not found: ${base:-<empty>}" >&2; exit 3; }

# ---------- 任务 ID / 分支 ----------
if [ -z "$id" ]; then
  day="$(date +%Y%m%d)"
  n=1
  while [ -d "$AGENT_TASKS/task-$day-$(printf '%03d' "$n")" ]; do n=$((n + 1)); done
  id="task-$day-$(printf '%03d' "$n")"
fi
agent_task_exists "$id" && { echo "task already exists: $id" >&2; exit 2; }
[ -n "$branch" ] || branch="task/${id#task-}"

if git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
  echo "branch already exists: $branch" >&2
  exit 3
fi

# ---------- worktree ----------
wt_root="$AGENT_ARTIFACTS/worktrees"
wt="$wt_root/$id"
mkdir -p "$wt_root"
[ -e "$wt" ] && { echo "worktree path already exists: $wt" >&2; exit 3; }

git -C "$repo" worktree add -q -b "$branch" "$wt" "$base" \
  || { echo "git worktree add failed" >&2; exit 3; }

# ---------- task.json ----------
dir="$(agent_task_dir "$id")"
mkdir -p "$dir/evidence"

json_array() {
  if [ "$#" -eq 0 ]; then printf '[]\n'; return 0; fi
  printf '%s\n' "$@" | jq -R . | jq -s .
}

accept_json="$(printf '%s\n' "${accepts[@]}" | jq -R . | jq -s .)"
constraint_json="$(printf '%s\n' "${constraints[@]}" | jq -R . | jq -s .)"
oos_json="$(json_array ${out_of_scope[@]+"${out_of_scope[@]}"})"
assumption_json="$(json_array ${assumptions[@]+"${assumptions[@]}"})"
chain_json="$(printf '%s\n' $chain | jq -R . | jq -s .)"

jq -n \
  --arg id "$id" --arg goal "$goal" --arg repo "local:$repo" \
  --arg main_repo "$repo" --arg worktree "$wt" --arg branch "$branch" \
  --arg base "$base" --arg risk "$risk" --argjson second "$second" \
  --argjson accept "$accept_json" --argjson constraints "$constraint_json" \
  --argjson oos "$oos_json" --argjson assumptions "$assumption_json" \
  --argjson chain "$chain_json" --argjson budget "$budget" \
  --arg at "$(date +%Y-%m-%dT%H:%M:%S%z)" \
  '{
    id:$id, from:"agent-new", created_at:$at, goal:$goal, repo:$repo,
    main_repo:$main_repo, worktree:$worktree, branch:$branch, base:$base,
    risk:$risk, review_second:($second == 1),
    acceptance:$accept, constraints:$constraints,
    out_of_scope:$oos, assumptions:$assumptions, fallback_chain:$chain,
    budget:{limit_tokens:$budget, spent_tokens:0, warn_at:0.8, hard_stop:true},
    claim:null, handoff:[], handback:null, review:null, status:"created"
  }' > "$dir/task.json"

# ---------- prompts ----------
accept_bullets="$(printf -- '- %s\n' "${accepts[@]}")"
constraint_bullets="$(printf -- '- %s\n' "${constraints[@]}")"
oos_bullets=""
if [ "${#out_of_scope[@]}" -gt 0 ]; then
  oos_bullets="$(printf -- '- %s\n' "${out_of_scope[@]}")"
fi
assumption_bullets=""
if [ "${#assumptions[@]}" -gt 0 ]; then
  assumption_bullets="$(printf -- '- %s\n' "${assumptions[@]}")"
fi

cat > "$dir/prompt-worker.md" <<EOF
你在任务分支上完成下面这件事。

## 目标

$goal

## 验收标准

$accept_bullets

## 约束

$constraint_bullets

## 不在范围内

${oos_bullets:-（未声明；按目标做最小改动，不要顺手重构）}

## 已知假设

${assumption_bullets:-（无）}

## 任务记录

- 任务文件：$dir/task.json
- 不要写 review，也不要执行 git commit；只改代码。

只修改达成目标所需的文件。完成后用中文简述改了什么、涉及哪些文件。
EOF

cat > "$dir/prompt-reviewer.md" <<EOF
你是独立 reviewer。你没有参与这次修改，也不允许修改任何文件。只读。

根据下面的验收标准逐条核对 worker 的改动，每条都要指出证据在哪。

## 目标

$goal

## 验收标准

$accept_bullets

## 不在范围内

${oos_bullets:-（未声明）}

## 已知假设

${assumption_bullets:-（无）}

## 文件

- 任务：$dir/task.json
- 交回：$dir/handback.json
- 证据：$dir/evidence/diff.patch
- 现状：当前工作目录

## 输出

只输出一个 JSON 对象，不要输出其他文字：

\`\`\`json
{
  "reviewer": "opencode",
  "verdict": "pass" | "fail",
  "per_item": [
    {"item": "验收标准原文", "pass": true, "why": "证据：..."}
  ],
  "extra_findings": [
    {"severity": "high|medium|low", "note": "..."}
  ]
}
\`\`\`
EOF

# ---------- Orca Task（可选） ----------
orca_status="skipped"
if [ -x "$AGENT_BIN/agent-orca.sh" ]; then
  if "$AGENT_BIN/agent-orca.sh" create "$id" >/dev/null 2>&1; then
    orca_status="created"
  else
    orca_status="unavailable"
  fi
fi

cat <<EOF
task:      $id
goal:      $goal
repo:      $repo
base:      $base
branch:    $branch
worktree:  $wt
accept:    ${#accepts[@]} 条
out-of-scope: ${#out_of_scope[@]} 条
assumptions:  ${#assumptions[@]} 条
risk:      $risk$([ "$second" -eq 1 ] && echo " (+second opinion)")
chain:     $chain
orca:      $orca_status

next:
  agent-orca.sh dispatch $id
  agent-orca.sh review   $id
  agent-orca.sh gate     $id --yes
EOF
