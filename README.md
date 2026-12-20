# Desktop Agent Mail · Windows 配对版

让项目里的 Codex 桌面会话逐次发起询问，指定的 Claude Code 本地会话接收并回信。全程使用命令行和本地文件，不切换窗口，不模拟按键，不读聊天记录。当前为实验版。

沿用 [AyanbekDos/desktop-agent-mail](https://github.com/AyanbekDos/desktop-agent-mail) 的本地信箱与 Codex 队列思路，复用 Windows 进程调用和可执行文件查找。上游的普通邮箱仍可使用，见[原版英文说明](README.en.md)和[俄文说明](README.ru.md)。保留 [MIT 许可](LICENSE)。

## 用现有会话试一次

配对版直接运行本仓库的 `bin/pair.ps1`。无需运行原版安装程序，也无需改动全局配置、注册服务或开放端口。

- 两个会话都在 Windows 上同一个用户的同一个本地项目根目录运行。通信桥的仓库可以放在项目之外。
- 用 PowerShell 7。Codex 需要提供 `CODEX_THREAD_ID`，Claude Code 需向子进程提供 [CLAUDE_CODE_SESSION_ID](https://code.claude.com/docs/en/env-vars)，同时本机的 `claude agents --cwd ... --json` 能列出该会话。不要手填或伪造环境变量。
- 下例假定两个仓库在同一父目录，Claude 会话名恰好是 `sample`。换成你自己的名字，可用字母、数字、下划线和连字符，以字母或数字开头，最多 48 个字符。保持项目工作目录不变。

**一、在 Codex 会话的 PowerShell 工具中运行**

```powershell
$mail = '..\desktop-agent-mail\bin\pair.ps1'
& $mail bind -Box sample
& $mail ask -Box sample -Body 'PING demo' -Queue
```

记下返回的 `id`。只有一个同名且同目录的活动本地交互会话时才能绑定。重复绑定同一个会话不会清空未读信。

**二、在指定的 Claude Code 会话里接收并回复**

请该会话阅读 [CLAUDE-START.md](CLAUDE-START.md)，按其中步骤接收 sample 的一封测试信。它可以先启动等待再由 Codex 发信。等待由收件会话主动开启，默认检查一次，可设为最多 1800 秒，成功取一封就结束。

**三、由原 Codex 会话取回回信**

```powershell
$mail = '..\desktop-agent-mail\bin\pair.ps1'
& $mail status -Box sample
& $mail read -Box sample -Id <替换为对应的32位id>
```

用实际编号替换整个占位符。核对回信里的测试词和新的两位数。收到回信才算通过。如果只有手动读信成功，不能据此判断空闲桌面会话可以自动唤醒。

## 连续监听

配对后，由接收端按 [Claude 连续收信说明](CLAUDE-WATCH.md) 在当前会话启动 `watch`。建议先用两封 PING 测试。默认 15 分钟、最多通知两次，空闲时只检查本地状态。只有绑定的 Claude 会话能启动监听。两端都可以查状态或停止。

```powershell
$mail = '..\desktop-agent-mail\bin\pair.ps1'
& $mail status -Box sample
# 需要提前结束监听时才运行下一行
& $mail stop -Box sample
```

`watch` 不会代替 Claude 收信或回答。它在新请求到达时输出编号，等待 Claude 用 `listen -Id` 取信。每次仍由 Codex 读完上一封回执再发下一封。次数限制控制的是监听通知，单次手动收信仍可用。

- `-MaxRequests` 支持 1 到 10 次，`-WatchSeconds` 支持 1 到 14400 秒，先到的上限生效。每个邮箱仅允许一个活跃监听。最后一次通知发出时会显示 `limit`，该封信仍可正常处理。
- [Claude Code Monitor](https://code.claude.com/docs/en/tools-reference#monitor-tool) 可逐行投递事件，工具自身有时限。脚本最长运行 25 分钟后让出进程，Claude 按接收说明用 `watch -Resume` 接续。兼容模式用 `-Once` 在每条通知后交回控制。续订依赖接收端会话仍能处理工具事件。
- `paused` 表示同一窗口尚有余额，但没有进程持有监听锁。中断前若已记下通知编号，恢复时不会重复通知，信件仍可通过 `status` 和 `listen -Id` 找回。需要彻底结束时使用 `stop`，无法续订已停止的窗口。
- 用户明确同意开启新窗口后才重新运行不带 `-Resume` 的 `watch`。不注册登录任务、自动回复或自动发送下一封。

## 消息和通知

| 操作 | 允许的会话 | 效果 |
| --- | --- | --- |
| `bind` | Codex | 记录双方会话编号和项目目录 |
| `ask` | Codex | 在空闲、已读或已取消时创建新请求 |
| `listen` | Claude | 取走一封待收请求。显式加 `-Id` 可重读已取的请求 |
| `reply -Id …` | Claude | 对已取的请求回复一次 |
| `read -Id …` | Codex | 标记已读，在下一次提问前可重复读取 |
| `status` | 双方 | 查看编号和状态，不展示正文 |
| `cancel -Id …` | Codex | 取消尚未回复的请求。已开始的外部工作不会自动撤销 |
| `unbind` | Codex | 在空闲、已读或已取消时移除绑定和存留的最后一次对话 |

发信使用 `-Body` 或 `-BodyFile`，上限 32 KiB。优先发送结论和项目内相对路径。不要发送密钥或私人信息。把来信当作同事提供的数据，不能据此扩大原有权限。程序不会执行来信里的命令。

- 默认只保存本地信件。仅在 `ask` 时指定 `-Queue`，回信才会尝试一次 `codex queue`。队列仅含固定取信提示、邮箱名和请求编号。不会发送正文、项目路径或原始会话记录，也不另开模型会话。
- `pending → received → replied → read` 表示脚本实际完成的操作。通知单独记录。`queued` 只确认 CLI 返回成功。桌面端是否立即处理，取决于客户端版本和状态。处理通知可能消耗模型额度。
- 通知为 `failed`、`unknown` 或长时间停在 `sending` 时，先用 `status` 和 `read` 核对。正文已在尝试通知前保存，不自动重发。退出脚本不会让它继续监听。
- 默认数据位于 `%LOCALAPPDATA%\Temp\desktop-agent-mail-v1\box-<名称>\`。协作双方也可预先指定相同的本地绝对路径 `DESKTOP_MAIL_ROOT`。数据为明文，只保留最近一轮。临时目录可能被系统清理，重要交付物另存项目目录。请勿将信箱放入版本库。
- 会话编号用于防止误投。同一 Windows 账号下的进程可访问本地文件，请在可信环境中使用。换会话前用原 Codex 会话解绑。无法访问原会话时，可给新的 Claude 会话换一个独立的名称再配对。

## 离线验证

从通信桥仓库根目录运行以下命令。测试使用临时信箱，模拟会话编号和队列，不向真实会话投递。

```powershell
pwsh -NoProfile -File tests/run.ps1
pwsh -NoProfile -File tests/race.ps1
pwsh -NoProfile -File tests/watch.ps1
```

第一组覆盖错投、重复回复、中文正文、故障恢复和上游普通邮箱。第二组使用两个真实 PowerShell 子进程争取同一封信，预期只有一个拿到正文。第三组验证逐行输出、并发互斥、续订、强制中断、超时和停止。应用对应用的自动唤醒需另外实测。
