# AGENTS.md — 环境配置与操作手册（给 AI agent）

你可能是被要求「在这台机器上配置 agent-artifacts 流水线」的 agent。按顺序执行：

1. 只读预检，记录结果；
2. 缺必需依赖先装；
3. 获取项目、配 PATH；
4. 跑自检；
5. 需要登录 / 浏览器 / 密钥的操作交给人类；
6. 按固定格式回报。

所有命令默认幂等，可以重复执行。遇到 `FAIL` 就停下并报告，不要猜测、不要跳过。

## 0. 边界

- 不删除用户已有文件；不改与本次配置无关的 shell 配置。
- 不 `git push --force`，不改写历史。
- 不把 token、密码写进任何文件或聊天记录。
- 不替用户登录；不猜测登录参数。
- 没有明确要求时，不跑真实任务（会消耗额度）。
- 不把旧机器拷来的历史任务直接 `dispatch`（绝对路径会失效）。

## 1. 预检（只读）

```sh
uname -s
bash --version | head -1
git --version
jq --version
python3 --version
for c in orca opencode codebuddy traecli; do
  printf '%-10s ' "$c"
  command -v "$c" || echo missing
done
```

判断：

| 结果 | 动作 |
|---|---|
| `Darwin` 或 `Linux` | 继续 |
| Windows 且不在 WSL | 停止，要求改用 WSL |
| bash < 3.2 | 停止，报告需要升级 bash |
| `git` / `jq` / `python3` 缺失 | 进入第 2 步安装 |
| agent CLI 缺失 | 记为可选缺失，继续 |

把预检原始输出保留下来，最后写进报告。

## 2. 安装必需依赖

macOS：

```sh
brew install jq
# python3 通常由 Xcode Command Line Tools 提供；没有就：
brew install python
```

Debian / Ubuntu：

```sh
sudo apt-get update
sudo apt-get install -y git jq python3
```

Fedora：

```sh
sudo dnf install -y git jq python3
```

装完重跑第 1 步，确认 `git`、`jq`、`python3` 三个都在。

## 3. 获取项目

```sh
# 私有仓库，需要先有 GitHub 凭据
gh auth status
```

如果 `gh` 未登录，**停下来让人类执行 `gh auth login`**，不要自己跑交互式登录。凭据就绪后再：

```sh
git clone https://github.com/lengfengbyit/agent-artifacts.git \
  ~/Documents/agent-artifacts
```

仓库已存在时不要重新克隆：

```sh
git -C ~/Documents/agent-artifacts pull --ff-only
```

没有 `gh` 时，让人类提供已授权的 clone URL 或配好 SSH，不要索要密码或 token。

## 4. 权限与 PATH

```sh
chmod +x ~/Documents/agent-artifacts/bin/*
```

先看命令是否已经能解析，能解析就跳过，避免重复写 PATH：

```sh
zsh -c 'command -v agent-doctor.sh' >/dev/null 2>&1 && echo "PATH already OK"
```

zsh（macOS 默认）：

```sh
if ! zsh -c 'command -v agent-doctor.sh' >/dev/null 2>&1; then
  line='export PATH="$HOME/Documents/agent-artifacts/bin:$PATH"'
  grep -qxF "$line" ~/.zshenv 2>/dev/null || printf '\n%s\n' "$line" >> ~/.zshenv
fi
```

bash：

```sh
if ! bash -c 'command -v agent-doctor.sh' >/dev/null 2>&1; then
  line='export PATH="$HOME/Documents/agent-artifacts/bin:$PATH"'
  grep -qxF "$line" ~/.bash_profile 2>/dev/null || printf '\n%s\n' "$line" >> ~/.bash_profile
fi
```

非交互 zsh 不读 `~/.zshrc`，所以 zsh 必须写进 `~/.zshenv`；否则 agent 的 shell 找不到命令。

验证：

```sh
zsh -c 'command -v agent-doctor.sh'   # bash 用户用 bash -c
```

## 5. 自检

```sh
agent-doctor.sh; echo "exit=$?"
```

期望 `exit=0`，且必需依赖全部 `OK`。

- Orca 不可达：可接受，除非用户明确要求 Orca。
- 可选 agent 缺失：可接受，只是对应派发目标不可用。
- `bin scripts: NOT EXECUTABLE`：回到第 4 步。

## 6. 登录（人类操作）

下面这些命令会启动交互式界面，**由人类在终端执行，agent 不要运行**：

| CLI | 人类执行 | 说明 |
|---|---|---|
| opencode | `opencode` | 按提示登录或配置 provider |
| codebuddy | `codebuddy` | 按提示登录 |
| traecli | `traecli` | 按提示登录 |
| orca | `orca open` | 启动 runtime；跨机再配对 |

出现浏览器或 API key 提示时，等待人类完成。不要假设登录参数，也不要保存任何凭据。

## 7. 可选：安装 `/pipeline` 命令

仅 OpenCode 需要：

```sh
mkdir -p ~/.config/opencode/commands
cp ~/Documents/agent-artifacts/templates/pipeline.md \
   ~/.config/opencode/commands/pipeline.md
```

## 8. 验证安装（不消耗额度）

```sh
agent-new.sh --help
```

再用一次性账本验证脚手架，避免污染真实账本：

```sh
rm -rf /tmp/agent-setup-check /tmp/agent-setup-ledger
mkdir -p /tmp/agent-setup-check
cd /tmp/agent-setup-check
git init -q
git config user.email setup@local
git config user.name setup
printf 'x\n' > x.txt
git add . && git commit -qm init && git branch -M main

AGENT_ARTIFACTS=/tmp/agent-setup-ledger \
  agent-new.sh /tmp/agent-setup-check "把 x.txt 改成 y" \
  --accept "x.txt 内容是 y" --chain "opencode"
```

确认输出里有 `task:`、`branch:`、`worktree:`，并且：

```sh
ls /tmp/agent-setup-ledger/tasks/*/task.json
```

验证完清理：

```sh
rm -rf /tmp/agent-setup-check /tmp/agent-setup-ledger
```

到这里配置完成。不要为了「验证」去跑 `dispatch`，那会消耗真实额度。

## 9. 操作流水线

### 派发前澄清

确认五件事，缺一件就先问用户：

1. 改哪个仓库 / 目录 / 文件；
2. 期望行为，且只有一种合理解释；
3. 验收标准能用文件内容或命令结果判断；
4. 不在范围内的事；
5. 已知假设和风险级别。

### 建任务

```sh
agent-new.sh <repo> "<目标>" \
  --accept "<验收1>" --accept "<验收2>" \
  [--out-of-scope "<不做什么>"] [--assumption "<已知假设>"] \
  [--risk high] [--chain "opencode codebuddy trae"]
```

`--accept` 至少一条；没有验收标准不要建任务。

### 派发、评审、合并

```sh
agent-orca.sh dispatch <task-id>
agent-orca.sh review   <task-id>
agent-orca.sh gate     <task-id> --yes
```

`gate --yes` 只能在用户明确同意合并后执行。默认流程是：评审通过 → 报告结果 → 等用户确认 → 合并。

### 红线

- worker 不执行 `git commit`；只有 `agent-gate.sh` 在批准后提交并合并。
- 不手写 `review.json`；只有 `agent-review.sh` 写。
- 需求没确认就派发，是流程错误。
- 不跳过评审直接合并。

## 10. 故障处理

| 现象 | 先查 | 处理 |
|---|---|---|
| `command not found: agent-new.sh` | `zsh -c 'command -v agent-doctor.sh'` | 回到第 4 步配 PATH |
| `missing .../agent-lib.sh` | `ls bin/` | `git pull --ff-only` 或重新克隆 |
| `task not found` | `agent-doctor.sh` 的 ledger 路径 | 检查 `AGENT_ARTIFACTS` 和 task-id |
| `worktree missing` | `task.json` 里的 `worktree` | 旧机器任务不能续跑，新建任务 |
| `jq: command not found` | 第 1 步 | 装 jq |
| `python3: command not found` | 第 1 步 | 装 Python 3 |
| `task_not_startable` | 是否用了 `agent-orca.sh dispatch` | 正常现象，桥接不伪造 `dispatched` |
| Trae 二审 `timeout` | `AGENT_TIMEOUT_TRAE` | 调大超时或接受降级 |
| `run-create failed` | `orca status` | 启动 Orca 或配对；不用 Orca 可忽略 |
| `no agent produced a handback` | `evidence/worker-*.out.err` | 查看失败原因并报告 |

## 11. 回报格式

配置完成后，按这个格式回复：

```
环境: <macOS/Linux 版本，架构>
项目: <绝对路径>
必需依赖: git <版本> / jq <版本> / python3 <版本>
PATH: <写入了 ~/.zshenv 或 ~/.bash_profile>
Orca: <reachable / 未安装 / 不可达>
agent: opencode <OK/missing> / codebuddy <OK/missing> / traecli <OK/missing>
自检: agent-doctor.sh exit=<0/1>
脚手架验证: <通过/失败，原因>
结论: <ready / blocked>
```

`blocked` 时必须写清：卡在哪一步、缺什么、需要人类做什么。

## 12. 架构速览

```
用户 / Orca coordinator
        |
        v
   agent-new.sh  ---- 建 task.json / worktree / prompts
        |
        v
 agent-dispatch.sh ---- 认领锁 / fallback_chain / token 预算
        |              额度耗尽自动交接给下一个 agent
        v
  handback.json  ---- diff + evidence，不含 commit
        |
        v
 agent-review.sh ---- 独立 OpenCode 会话 + 可选 Trae 二审
        |
        v
  agent-gate.sh  ---- 人审后提交、合并、写 MEMORY.md、清理 worktree
        |
        v
   agent-orca.sh ---- 把 Run / Task / Gate 同步到 Orca（可选）
```

账本在 `tasks/<task-id>/`，代码始终走 Git 分支。`tasks/`、`worktrees/`、`orca-run.json` 是机器相关的，不随仓库分发。
