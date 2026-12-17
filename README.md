# Token Monitor

A tiny native macOS menu bar app that shows how much of your **Claude**, **Codex** and **Gemini (Antigravity)** quota is left: the 5-hour window in the menu bar, and weekly limits, Claude's per-model weekly limit (e.g. Fable) and running agent sessions in the menu. It reads each tool's own local data or usage endpoint directly. No third-party app, no telemetry, and it writes no files.

一个原生的 macOS 菜单栏小程序，显示 Claude、Codex、Gemini 的 5 小时剩余额度。点开后可以看到：
- 1 周剩余额度
- Claude 按模型的周额度（如 Fable）
- 正在跑的项目

```
▮▮▮ C 25% · X 52% · G 63%
```

C = Claude，X = Codex，G = Gemini。剩余低于 20% 时加粗，取不到数据显示「—」。菜单栏背景会随壁纸变色，彩色字容易撞色看不清，所以这里不用彩色。

## 要求

- macOS 14+，Apple Silicon 或 Intel
- Swift 6 工具链。装 Xcode 或只装 Command Line Tools 都可以（`xcode-select --install`）
- 想显示哪一家，就要装哪一家并登录过：[Claude Code](https://docs.anthropic.com/en/docs/claude-code)、[Codex CLI](https://github.com/openai/codex)、Antigravity CLI（`agy`）。没装的那家显示「—」，不影响其他两家
- 菜单栏程序不继承终端的 PATH，`agy` 只在 `~/.local/bin/agy`、`/opt/homebrew/bin/agy`、`/usr/local/bin/agy` 这三处找

## 安装 / 更新

```
git clone https://github.com/zhiweiwang0707/token-monitor.git
cd token-monitor
./build.sh          # 编译、打包成 ~/Applications/TokenMonitor.app，ad-hoc 签名后启动
```

开机启动：在菜单里勾选「开机启动」。用的是系统登录项（SMAppService），不另写启动项文件。

其他命令：

```
./build.sh test                                       # 跑测试（全部用假数据）
.build/debug/TokenMonitor --dump                      # 不开界面，把菜单内容打印成文字
open ~/Applications/TokenMonitor.app --args --show-menu   # 启动 10 秒后自己弹出菜单、8 秒后收起，方便截图
```

`--show-menu` 只在启动时生效，程序已经在运行的话，先从菜单里「退出」再执行。

## 数据从哪来

| 显示 | 源头 | 频率 |
|---|---|---|
| Claude 5 小时 / 1 周 / 按模型周额度 | `GET https://api.anthropic.com/api/oauth/usage` 返回的 `limits[]`（Claude Code `/usage` 用的同一个接口）。凭证用 `/usr/bin/security` 从钥匙串「Claude Code-credentials」读，这也是 Claude Code 自己读写这条凭证的方式 | 5 分钟 |
| Codex 5 小时 / 1 周 | `~/.codex/sessions/**/rollout-*.jsonl` 里最后一条 `rate_limits`（`primary` 是 5 小时，`secondary` 是 1 周） | 1 分钟，点开菜单时也读 |
| Gemini 5 小时 / 1 周 | `agy usage --json` 里的「Gemini Models」组 | 5 分钟 |
| 正在跑的 Claude 会话 | `~/.claude/sessions/<pid>.json` 里 `status` 为 `busy` 的 | 1 分钟，点开菜单时也读 |
| 正在跑的 Antigravity IDE / App / CLI 会话 | 从本地会话摘要读取执行状态，核对仍被持有的会话锁；显示工作区文件夹名 | 1 分钟，点开菜单时也读 |
| 正在跑的本机 Codex 会话 | 检查 Codex 进程持有的可写会话记录，读取回合开始和结束事件；从本地元数据取工作区和模型 | 1 分钟，点开菜单时也读 |
| 正在跑的派出任务（可选） | `~/.collab/.active/*.json`：作者自己的多代理协作脚本登记的任务。没有这个目录就不显示 | 1 分钟，点开菜单时也读 |

Claude 和协作脚本登记的进程判活：pid 活着，并且进程启动时间不晚于登记时间 + 2 分钟。这样残留的登记文件即使 pid 被别的程序重新占用，也不会误显示。原生会话和协作脚本登记按会话 ID 去重，保留脚本提供的任务名。

运行列表覆盖这台 Mac 能读到执行状态的会话。只保存在其他设备或云端的任务，以及关闭本地会话记录的 Codex 任务，无法从这些数据源发现。Antigravity 只读取状态、工作区和时间字段，显示模型取决于数据源是否提供对应字段。

取数方法参考了 [CodexBar](https://github.com/steipete/CodexBar)（MIT），只借鉴了思路，没有用它的代码，也不需要安装它。

## 隐私

- Claude 凭证只在内存里用：不刷新、不写盘、不打印，只发给 `api.anthropic.com`。
- 网络请求用 ephemeral 会话，不写 HTTP 缓存，有测试守着。系统默认会话会把带凭证的请求写进 `~/Library/Caches/<bundle id>/Cache.db`。
- 程序不写任何文件，没有统计上报。
- 如果钥匙串还没信任 `security`，第一次读取时 macOS 会弹窗，点「始终允许」即可。

## 已知限制

- Codex 的数字截至最近一次 Codex 运行，菜单里会标出数据时间。窗口过了重置时间显示「已重置」。
- Claude 用量接口不是公开接口，字段变了会显示「返回里没有额度字段」，需要改 `Claude.parse`。
- Claude 凭证过期（Claude Code 一段时间没用）时显示「凭证过期」。用一下 Claude Code 就会自动刷新，本程序不替它刷新。
- Gemini 只统计 Antigravity 账号额度里的「Gemini Models」组，不含同一账号下的「Claude and GPT models」组。
- 界面文字目前只有中文。

## License

MIT
