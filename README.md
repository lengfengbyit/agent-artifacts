# agent-artifacts — 多 agent 流水线

Orca 负责调度和审计，OpenCode / CodeBuddy / Trae 是平级 worker。代码走 Git 分支，评审由独立会话完成，合并必须过人审 Gate。

整个项目可以放在任意目录：`AGENT_ARTIFACTS` 默认就是项目根目录，脚本用自身位置解析依赖，不依赖固定路径。

> 如果配置环境的是另一个 AI agent，让它直接读 `AGENTS.md`；那份是按 agent 执行习惯写的，包含预检、安装、自检和回报格式。

## 目录结构

```
agent-artifacts/
  bin/                    流水线脚本（建议加入 PATH）
    agent-lib.sh          公共函数：认领、调用/解析 agent、额度检测、MEMORY.md、超时
    agent-new.sh          从一句话目标建任务
    agent-dispatch.sh     派发 + 额度耗尽自动交接
    agent-review.sh       独立评审 + Trae 二审
    agent-gate.sh         人审合并 + 写回 MEMORY.md
    agent-orca.sh         Orca Run/Task/Gate 桥接
    agent-run.py          带超时的命令执行器
    agent-extract-json.py 从 agent 输出里提取 JSON
    agent-doctor.sh       依赖和配置自检
  templates/
    task.json             手工建任务时的模板
    pipeline.md           OpenCode `/pipeline` 命令模板
  tasks/<task-id>/        账本（每任务一个目录）
  worktrees/              任务用的 git worktree（运行时生成）
  orca-run.json           当前 Orca Run ID（运行时生成）
```

## 前置依赖

### 必需

| 依赖 | 版本 | 用途 | 检查 |
|---|---|---|---|
| bash | 3.2+ | 脚本运行时，macOS 自带即可 | `bash --version` |
| git | 2.x | worktree、分支、合并 | `git --version` |
| jq | 1.6+ | 读写 `task.json` | `jq --version` |
| python3 | 3.8+ | 超时执行器、JSON 提取 | `python3 --version` |

### 可选

| 依赖 | 用途 | 不装的后果 |
|---|---|---|
| `orca` | 审计平面：Run / Task / Gate | 流水线照常跑，只是没有 Orca 记录 |
| `opencode` | 默认 worker，也是评审者 | 不能派发到 opencode |
| `codebuddy` | 消耗额度、留凭证的 worker | 不能派发到 codebuddy |
| `traecli` | 高风险任务的二审 | 二审降级为 `unavailable` |

这些 CLI 都需要先登录一次。Orca 还需要启动 runtime 并配对（如果跨机）。

## 安装

### 1. 放到任意目录

```sh
git clone <your-repo> ~/Documents/agent-artifacts
# 或者直接拷贝整个目录
chmod +x ~/Documents/agent-artifacts/bin/*
```

放哪都行，下面的命令以 `~/Documents/agent-artifacts` 为例。

### 2. 把 `bin/` 加进 PATH

zsh（推荐，非交互 zsh 也会读）：

```sh
# ~/.zshenv
export PATH="$HOME/Documents/agent-artifacts/bin:$PATH"
```

bash：

```sh
# ~/.bash_profile
export PATH="$HOME/Documents/agent-artifacts/bin:$PATH"
```

不加 PATH 也能用，直接敲绝对路径即可。

### 3. 可选：安装 `/pipeline` 命令

```sh
mkdir -p ~/.config/opencode/commands
cp ~/Documents/agent-artifacts/templates/pipeline.md \
   ~/.config/opencode/commands/pipeline.md
```

之后在任意 OpenCode session 输入 `/pipeline <需求>` 即可。

### 4. 自检

```sh
agent-doctor.sh
```

会检查必需命令、`bin/` 可执行权限、账本目录可写、Orca 是否可达。

## 配置

所有配置都是环境变量，默认值保证「拷到哪都能跑」。

| 变量 | 默认 | 说明 |
|---|---|---|
| `AGENT_ARTIFACTS` | 项目根目录 | 账本和 worktree 的根 |
| `AGENT_TASKS` | `$AGENT_ARTIFACTS/tasks` | 任务目录 |
| `AGENT_BIN` | `bin/` 实际路径 | 脚本目录 |
| `AGENT_HOME` | `AGENT_BIN/..` | 项目根 |
| `AGENT_RUNNER` | `$AGENT_BIN/agent-run.py` | 超时执行器 |
| `AGENT_TIMEOUT_OPENCODE` | `600` | 秒 |
| `AGENT_TIMEOUT_CODEBUDDY` | `900` | 秒 |
| `AGENT_TIMEOUT_TRAE` | `180` | 秒 |
| `AGENT_APPROVER` | `$USER` | Gate 记录里的批准人 |
| `ORCA_ENV` | `local` | Orca environment（本地或已配对的名字） |

持久化示例（`~/.zshenv`）：

```sh
export AGENT_TIMEOUT_TRAE=300
# export AGENT_ARTIFACTS="$HOME/agent-ledger"   # 账本放别处
```

## 五分钟跑通

```sh
# 1. 准备一个一次性仓库
rm -rf /tmp/agent-demo && mkdir -p /tmp/agent-demo
cd /tmp/agent-demo && git init -q
git config user.email demo@local && git config user.name demo
printf 'hello\n' > a.txt
printf 'keep\n' > b.txt
git add . && git commit -qm init && git branch -M main

# 2. 建任务（验收标准要能判定真假）
agent-new.sh /tmp/agent-demo "把 a.txt 改成 hello world" \
  --accept "a.txt 的内容是 hello world" \
  --accept "b.txt 保持不变" \
  --chain "opencode"

# 3. 派发（task-id 用上一步输出的）
agent-orca.sh dispatch task-20261207-001

# 4. 评审
agent-orca.sh review task-20261207-001

# 5. review pass 后合并
agent-orca.sh gate task-20261207-001 --yes
```

跑完检查：

```sh
git -C /tmp/agent-demo log --oneline -3
cat /tmp/agent-demo/MEMORY.md
```

## 命令参考

### 推荐入口

```sh
agent-new.sh <repo> "<目标>" --accept "<验收>" [选项]
agent-orca.sh create   <task-id>                 # 在 Orca 建 Run/Task
agent-orca.sh dispatch <task-id>                 # 派发 + 同步状态
agent-orca.sh review   <task-id>                 # 评审 + 同步状态
agent-orca.sh gate     <task-id> [--yes]         # 建 Gate、合并、解 Gate
agent-orca.sh status   <task-id>                 # 账本 + Orca 状态
agent-doctor.sh                                  # 自检
```

`agent-new.sh` 常用选项：

| 选项 | 说明 |
|---|---|
| `--accept` | 验收标准，可重复，至少一条 |
| `--out-of-scope` | 明确不做什么，可重复 |
| `--assumption` | 已知假设，可重复 |
| `--risk low\|high` | `high` 自动加 Trae 二审 |
| `--second` | 强制二审 |
| `--chain "a b c"` | 额度耗尽时的交接顺序，默认 `opencode codebuddy trae` |
| `--base` | 基线分支，默认 `main` → `master` → 当前分支 |
| `--budget` | token 上限，默认 2000000 |
| `--id` / `--branch` | 指定任务 ID / 分支名 |

### 底层脚本

```sh
agent-dispatch.sh <task-id>
agent-dispatch.sh <task-id> --simulate-quota codebuddy   # 测试交接
agent-review.sh <task-id>
agent-gate.sh <task-id> [--yes]
```

## 需求澄清

澄清发生在对话层（`/pipeline` 命令），不放进脚本：脚本一跑就会建分支和 worktree，没法回头。

派发前确认五件事，缺一件就先问：

1. 改哪个仓库 / 目录 / 文件；
2. 期望行为是什么，且只有一种合理解释；
3. 验收标准能用文件内容或命令结果判断；
4. 不在范围内的事；
5. 已知假设和风险级别。

确认结果通过 `--accept` / `--out-of-scope` / `--assumption` 固化进 `task.json`，同时写进 worker 和 reviewer 的 prompt，两边看到同一份契约。

## 迁移到另一台电脑

### 只迁工具（推荐）

```sh
rsync -a bin templates README.md user@newmac:~/Documents/agent-artifacts/
```

然后在新机器上：

1. 装必需依赖：`git`、`jq`、`python3`；
2. 把 `bin/` 加进 `~/.zshenv`（或 `~/.bash_profile`）；
3. 登录要用的 agent CLI；
4. 需要 Orca 就启动并配对，`ORCA_ENV` 指向对应 environment；
5. 跑 `agent-doctor.sh`；
6. 用「五分钟跑通」里的 demo 验证一遍。

### 连历史账本一起迁

可以迁，但注意：

- `tasks/` 里的 `main_repo`、`worktree` 是**绝对路径**，换机器后旧任务不能直接 `dispatch`；
- 建议只把历史任务当样例，新任务重新 `agent-new.sh`；
- `orca-run.json` 里的 Run ID 属于旧机器，删掉或让它自动重建；
- `worktrees/` 不要迁，git 会认为它是旧路径。

### 跨平台

- macOS 和 Linux 都可以，`date` 的 BSD/GNU 差异已做兼容；
- Windows 原生不支持，需要 WSL；
- `agent-run.py` 用进程组做超时清理，Windows 需要改实现。

## 任务状态机

```
created
  -> dispatching
  -> handed_back
  -> reviewed            (review pass)
  -> merged              (gate approve)
  -> changes_requested   (review fail)
  -> failed              (worker error / quota 无兜底)
  -> blocked             (budget 熔断)
  -> rejected            (gate 拒绝)
```

## 红线

- worker 不执行 `git commit`；只有 `agent-gate.sh` 在批准后提交并合并。
- worker 不能写 `review.json`；只有 `agent-review.sh` 写。
- 合并、删除、部署必须过人审 Gate。
- 需求没确认就派发，是流程错误，不是速度。

## 已知限制

- **额度检测是启发式**：正则匹配 `rate limit / quota / 429 / insufficient / 额度` 等，真实额度耗尽还没实测。
- **Trae 排队严重**：二审可能超时，超时标记 `timeout`，保留 OpenCode 一审结论。
- **评审只读是 prompt 约束**，不是沙箱；worker 以 `acceptEdits` 权限运行，能改工作区文件。
- **单次基线 token 高**：CodeBuddy 一次简单调用约 2.4 万 input token，小任务建议合并派发。
- **CodeBuddy 的 `--bg` / daemon / scheduled tasks 不使用**，只允许一次性 `-p`。

## 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `task not found` | task-id 错，或 `AGENT_ARTIFACTS` 指错 | `agent-doctor.sh` 看 ledger 路径 |
| `worktree missing` | worktree 被删，或从旧机器拷了任务 | 重新 `agent-new.sh` |
| `missing .../agent-lib.sh` | `bin/` 不完整 | 确认 8 个脚本都在 |
| `jq: command not found` | 没装 jq | `brew install jq` 或官方包 |
| `python3: command not found` | 没装 Python | 装 Python 3，或 Xcode CLT |
| `task_not_startable` | Orca 要求真实 Dispatch | 正常现象，桥接不伪造 `dispatched` |
| Trae 二审 `timeout` | 服务排队 | 调大 `AGENT_TIMEOUT_TRAE` 或忽略 |
| `no agent produced a handback` | 所有 agent 都失败 | 看 `evidence/worker-*.out.err` |
| `run-create failed` | Orca 没启动 / 没配对 | 启动 Orca，或 `ORCA_ENV` 指对 |

## 分享前注意

- `tasks/` 里有代码 diff、绝对路径和 agent 原始输出，分享前清理或只保留脱敏样例；
- `orca-run.json` 是机器相关的，不要一起分享；
- 脚本会用你已登录的 agent 账号跑任务，别人复用时需要用自己的账号。
