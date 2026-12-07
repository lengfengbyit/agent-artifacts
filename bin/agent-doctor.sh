#!/usr/bin/env bash
# agent-doctor.sh — 检查流水线依赖、目录和 agent 可用性
#
# 用法：agent-doctor.sh
# 退出码：0 必需项就绪；1 有必需项缺失或目录不可写

set -u

AGENT_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_HOME="$(cd "$AGENT_BIN/.." && pwd -P)"
AGENT_ARTIFACTS="${AGENT_ARTIFACTS:-$AGENT_HOME}"
ORCA_ENV="${ORCA_ENV:-local}"

fail=0

section() { printf '\n== %s ==\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

version_of() {
  case "$1" in
    git)       git --version 2>/dev/null | head -1 ;;
    jq)        jq --version 2>/dev/null | head -1 ;;
    python3)   python3 --version 2>/dev/null | head -1 ;;
    bash)      bash --version 2>/dev/null | head -1 ;;
    orca)      orca --version 2>/dev/null | head -1 ;;
    opencode)  opencode --version 2>/dev/null | head -1 ;;
    codebuddy) codebuddy --version 2>/dev/null | head -1 ;;
    traecli)   traecli --version 2>/dev/null | head -1 ;;
    *)         echo "" ;;
  esac
}

section "必需依赖"
for c in bash git jq python3; do
  if have "$c"; then
    printf '  %-10s OK   %s\n' "$c" "$(version_of "$c")"
  else
    printf '  %-10s MISSING\n' "$c"
    fail=1
  fi
done

section "可选 agent"
for c in orca opencode codebuddy traecli; do
  if have "$c"; then
    printf '  %-10s OK   %s\n' "$c" "$(version_of "$c")"
  else
    printf '  %-10s -    未安装（可跳过）\n' "$c"
  fi
done

section "项目目录"
printf '  project: %s\n' "$AGENT_HOME"
printf '  ledger:  %s\n' "$AGENT_ARTIFACTS"
if mkdir -p "$AGENT_ARTIFACTS/tasks" 2>/dev/null && [ -w "$AGENT_ARTIFACTS/tasks" ]; then
  printf '  ledger writable: OK\n'
else
  printf '  ledger writable: FAIL\n'
  fail=1
fi

missing=0
for f in agent-lib.sh agent-new.sh agent-dispatch.sh agent-review.sh \
         agent-gate.sh agent-orca.sh agent-run.py agent-extract-json.py; do
  if [ ! -x "$AGENT_BIN/$f" ]; then
    printf '  %-24s NOT EXECUTABLE\n' "$f"
    missing=1
  fi
done
if [ "$missing" -eq 0 ]; then
  printf '  bin scripts: OK\n'
else
  fail=1
fi

section "Orca（可选）"
if have orca; then
  if orca orchestration run-list --environment "$ORCA_ENV" --json >/dev/null 2>&1; then
    printf '  runtime: OK (environment=%s)\n' "$ORCA_ENV"
  else
    printf '  runtime: 不可达（Orca 未启动或未配对；不用 Orca 可忽略）\n'
  fi
else
  printf '  orca CLI 未安装；agent-orca.sh 会跳过 Orca 同步\n'
fi

section "结论"
if [ "$fail" -eq 0 ]; then
  printf '  必需项就绪，可以开始。\n'
else
  printf '  有必需项缺失，请按上面的提示处理。\n'
fi
exit "$fail"
