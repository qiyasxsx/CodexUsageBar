# CodexUsageBar

CodexUsageBar v0.3.0 是一个 macOS 菜单栏额度显示器，也可以在用户明确开启后托管 Codex 主任务的下一回合。菜单栏默认显示最长额度窗口的剩余百分比，例如 `w25`；点开菜单可查看账户实际返回的全部 Codex 额度窗口、重置时间和当前托管状态。

## 一键托管开关

菜单顶部的 **“托管自动切换”** 是持久化总开关，默认关闭：

- 关闭：关闭全部自动动作，仍可查看额度、刷新任务目录和编辑登记；绝不切换设置、排队新回合或自动续跑。
- 开启：只有额度、任务状态、Desktop 控制器校准和安全门禁都可验证时，才会在任务的回合/检查点边界准备并排队下一回合。
- 再次关闭：立即阻止尚未发出的托管动作；已经在 Codex 中运行的回合不会被强制终止。
- 开启后还可以选择 **“暂停托管 30 分钟”**，无需改变长期总开关。

首次使用时按下面的顺序操作：

1. 打开菜单，在“托管任务”下勾选要交给调度器续跑的具体任务；总开关关闭时也可以登记或取消登记。首次勾选表示你确认该任务当前没有尚待回答的问题或审批，并明确允许从当前已结束的检查点启动一次托管回合。
2. 确认任务标题和末尾短 ID 后，再打开“托管自动切换”。没有显式勾选的任务永远不会被自动认领。
3. 不想继续托管时，直接关闭总开关。已登记列表会保留，方便以后恢复，但关闭期间不会执行任何新动作；也可以只取消某一个任务的勾选。

托管回合之后必须通过已确认落盘的检查点报告决定下一步；`complete`、`blocked` 或 `needs-user` 会自动取消该任务登记，只有 `continue` 才可能创建下一回合。

开关不会在进行中的回合中途更换模型、推理档位或 Fast 状态。每次动作都先通过 Desktop 的语义控件设置并现场回读下一回合，再向同一个任务排队；回合结束后还会用本次唯一 run marker、设置事件和同一 turn ID 的终止事件做落盘复核。设置失配会清除当前版本的控制器校准并进入 Hold。

## 调度规则

主任务固定使用 `gpt-5.6-sol`，额度只决定 Standard/Fast 和允许的活动任务数，不会为了省额度把主任务降到 Terra 或 Luna。

| 状态 | 条件概念 | 下一回合 | 活动任务上限 |
|---|---|---|---:|
| Hold | 全局数据、权限、校准或安全余量不可满足 | 不启动 | 0 |
| Conserve | 实际消耗明显快于计划 | Sol Standard | 1 |
| Normal | 实际消耗接近计划 | Sol Standard | 1 |
| Boost | 额度消耗落后于计划 | Sol Fast | 2 |
| Sprint | 明显落后，或临近重置仍有较多额度 | Sol Fast | 3 |

推理档位由检查点报告的任务复杂度决定：`routine/normal -> medium`、`hard -> high`、`extreme -> ultra`。调度器通过 canonical Git worktree 根去重，不让同一工作树的多个主任务同时自动续跑；v0.3 只托管能安全解析 Git worktree 根的任务，非 Git 目录或身份无法解析的路径保持 Hold。

### 多窗口与安全余量

CodexUsageBar 不假定账户一定存在某种固定时长窗口。它从 `rateLimitsByLimitId["codex"]` 保留账户声明的全部主额度窗口（包括未来新增的窗口键），并由**最紧张的窗口**决定最终状态；Spark 等独立额度池不会混入 Codex 主额度。任何一个已声明窗口字段缺失、数值无效、过期或已经越过重置点时都会整体 Hold，不能用另一个正常窗口掩盖它。

每个窗口按其自然进度规划最多使用 97.5%，即保留 2.5% 的最终余量。真正停止新回合的 floor 会根据历史单回合消耗自校准：

```text
单回合保守成本 = 有效样本不少于 5 个时取当前窗口 P90，否则取 4%
floor = max(4%, 2.5% + 单回合保守成本)
```

因此样本不足时 floor 为 6.5%，不是 4%。只有当全局没有其他活动/保留回合且本批只启动一个托管回合时，该回合增量才可归因并用于 P90；并发回合共享同一快照基线，仍会逐窗口结算，但不会把重叠的累计增量误学成多个单回合成本。Boost/Sprint 的 2/3 个名义槽位还会被每个额度窗口能完整承担的回合数再次封顶：当前所有活跃/已保留回合和本批新回合都会逐个占用一份保守成本，不能重复使用同一段剩余额度。状态变化还需要连续确认并带迟滞，额度推送、定时刷新或手动刷新都不会清空该观察状态；真实窗口重置或窗口集合变化才会立即重算。

以下任一全局情况都会 fail closed 到 Hold，不会猜测并继续消耗额度：

- 额度窗口缺失、无效、超过 10 分钟未更新或账户已触及限制；
- Desktop 未运行或存在多个可能受控的 ChatGPT/Codex Desktop 进程；
- 辅助功能权限缺失，或当前 Codex Desktop 版本尚未完成隔离校准；
- 实际模型、推理档位或 Standard/Fast 与请求设置不一致；
- 队列命令已经启动，但退出、超时或取消结果无法确认；这类状态会持久化且绝不自动重试。先关闭总开关，在菜单选择对应的“核验或隔离未确认回合…”：只有本次唯一 marker 的确切完成/中止证据才会释放；没有确切证据时只会取消登记并转换成 canonical Git 工作树隔离锁，同项目继续冻结，但不再占用其他项目的全局活动槽。若它是已报告回合的 prepared 后继，隔离事务会同时消费旧报告并移除旧 pending 屏障，避免留下不可见的全局槽。无法解析唯一工作树时仍保持全局 Hold；
- `codex queue` 已明确成功返回或已经收到持久化检查点报告的 queued 回合不能降级成轻量隔离锁；在本次 marker 和 terminal 尚未闭合时，它始终保留正常全局活动槽，防止迟到的 `task_started` 与后来任务叠加。即使切换账号，这类回合也会继续显示在菜单中；关闭托管后可执行终态核验，只有 exact verified/aborted 才会原子消费报告并释放；
- 剩余额度已到该窗口的安全 floor。
- 当前任务不是可解析的 Git worktree、旧版在途回合的项目键无法与当前 canonical worktree 对应，或同一工作树已有其他活跃/待确认任务。

普通目标 rollout 仍活跃或不可核验时，只会冻结该任务及其项目并占用一个活动槽；已经由用户明确转换成隔离锁的未知回合仍冻结项目，但不占全局活动槽，其他项目可使用剩余安全槽位。活动中的用户输入与审批等待不会被当成可续跑检查点。

## Desktop 控制边界

额度和可登记任务目录通过一个串行、只读的官方 `codex app-server` 连接获取。App Server 的 `thread.status` 不能单独证明任务空闲，但目录中所有任务（包括未登记主任务和非 root 任务）的 active、systemError、unknown、等待审批或等待用户输入都会作为全局 fail-closed 占用证据，不能被稍旧的 terminal rollout 覆盖；这类正向活动若无法解析到唯一工作树则全局 Hold。CodexUsageBar 同时只读查询 `~/.codex/state_5.sqlite` 的任务元数据，并仅对最近 24 小时、已登记任务及其相关项目做 64 KiB 分块、每个 rollout 最多 128 MiB 的有界生命周期扫描。terminal 必须与最近有效 `task_started` 的 `turn_id` 配对，生命周期 ordinal 必须沿文件严格递增；缺字段、错 turn、重复/逆序 ordinal、嵌套 start 或无法在上限内建立可信边界一律视为 unknown。只有 rollout 明确 terminal 且 App Server 没有更保守信号时才可能续跑。

对于由 Codex Desktop 持有的任务，CodexUsageBar 不会再启动第二个 App Server owner 去 `thread/resume` 接管任务；模型、推理档位和 Standard/Fast 只通过实际 Desktop 编辑器中的语义化辅助功能控件设置。排队前以锁定窗口内的现场语义回读核验，回合结束后以 rollout 中本次唯一 marker 前的设置事件复核。准备记录写入后，应用还会在 `codex queue` 进程启动前同步复核 rollout 的路径、inode、device 与精确字节偏移；观察到任何追加或替换都会取消启动并移除 prepared 记录。

这两个最终检查能显著缩短竞态窗口，但 Codex Desktop 的手动发送和账号切换并不共享 CodexUsageBar 的进程锁，公开接口也没有 `expected-rollout-offset` 或 `expected-account` 的原子排队前置条件。因此，托管开启时不要手动发送已登记任务、切换 Codex 账号或改动其模型设置；需要人工操作时先一键关闭“托管自动切换”。关闭动作若在外部进程真正启动前被观察到，会阻止该动作；已由 Codex 接受的回合不会被强杀。

托管动作只续跑已有主任务及其原目标，不创建为了消耗额度而存在的新项目。它不会修改 `~/.codex/config.toml` 或其他全局配置，不读取或保存 API Key、账号密码、`auth.json`、浏览器 Cookie，也不模拟登录。

由于当前 Desktop 没有公开的逐回合 Fast 写接口，设置动作会在检查点短暂把 Codex 窗口带到前台，通过锁定窗口内的语义控件完成设置，随后尽力恢复此前的任务和 App；如果用户在此期间手动切换任务、窗口或焦点，动作会立即失败并进入 Hold。它是无人值守的回合边界切换，但不是不可见的后台配置改写。

## 安装要求

- macOS 13 或更高版本，Apple Silicon。
- 已安装并登录可用的 ChatGPT/Codex Desktop。
- 从源码构建时需要 Xcode Command Line Tools。
- 只显示额度不需要辅助功能权限；开启托管并准备第一项动作时，需要在“系统设置 -> 隐私与安全性 -> 辅助功能”中允许已安装的 `CodexUsageBar.app`。

实际唯一运行的 ChatGPT/Codex Desktop 身份/build、当前 CodexUsageBar 版本与可执行文件 SHA-256、当前 ChatGPT 账号 owner 指纹，以及最终执行 `codex queue` 的 CLI canonical 路径与 SHA-256，必须一起通过隔离任务校准，托管才会解除安全锁。owner 指纹是 `type + email + planType` 的本机 SHA-256，不保存明文；旧版 v1 指纹不会被 v2 自动接受。任一账号/套餐、客户端/CLI、内容或版本变化、UsageBar 重编译/重签名或同时运行多个支持的 Desktop 都会让旧校准失效并保持 Hold。当前协议未暴露稳定 workspace ID，因此同邮箱、同 planType 的不同 workspace 无法再细分；切换这类 workspace 前也应先关闭托管并重新校准。排队前会做一次新鲜 `account/read`，并重新核验源 CLI，再复制到应用私有的 `VerifiedCLI/codex-current`、复核副本 SHA-256 并以只读可执行权限启动；缓存始终只保留一个当前副本。

安装后校准一次：

1. 在 Codex 中创建一个标题严格为 `CodexUsageBar 控制器隔离校准` 的专用空任务，等它结束并复制任务 UUID；同名未归档任务必须只有一个。
2. 在“系统设置 -> 隐私与安全性 -> 辅助功能”中允许已安装的 CodexUsageBar。
3. 运行随 App 打包的校准器：

```bash
~/Applications/CodexUsageBar.app/Contents/Resources/calibrate-controller.sh <任务UUID>
```

脚本会从自身所在 App bundle 推导安装位置，因此安装到 `/Applications` 时直接运行该 bundle 内的同名脚本即可；从源码目录运行时可用 `APP_PATH=/自定义位置/CodexUsageBar.app` 明确指定。它用互斥锁阻止并发校准，先停止所有同 bundle 的菜单栏实例并强制保持总开关关闭，再锁定唯一运行 Desktop 的身份、build 与进程，对专用任务各执行一次 Standard -> Fast -> Standard。每阶段都用新增 ordinal 边界和同一 turn ID 绑定设置、`task_started` 与 `task_complete`，且阶段前后复核 Desktop 进程未变化。只有三阶段全部通过才写入校准标记，随后只重新启动指定安装位置的菜单栏 App。任一结果不确定都会停止，不自动重试，并保持托管关闭。

## 测试与构建

在项目根目录运行：

```bash
./scripts/test-policy.sh
./scripts/test-core.sh
./scripts/test-rollout-activity.sh
./scripts/test-governor.sh
./scripts/build.sh
```

构建产物位于：

```text
build/CodexUsageBar.app
```

测试整体覆盖多窗口最紧约束、逐窗口 exact-once 延迟结算与三次新鲜零读数的保守 censored 释放、完整读取串行化、通知/账号会话代际淘汰、账号隔离、累计额度槽位、Hold/floor/近重置迟滞、极值窗口、CLI 身份启动边界、持久化开关与幂等检查点、canonical Git worktree、WAL 生命周期有界扫描/增量缓存/畸形行/乱序与嵌套 start，以及一键关闭/取消登记、prepared/未知结果隔离、已报告回合恢复、唯一 run marker、审批等待、两源状态竞态、旧项目键和单次续跑。

发布前还应运行只读真实环境探针：

```bash
./scripts/test-core.sh --real-thread-catalog
./scripts/test-core.sh --real-account-shape
./scripts/test-rollout-activity.sh --real-snapshot
```

## 安装并启动

```bash
./scripts/install.sh
```

默认安装到：

```text
~/Applications/CodexUsageBar.app
```

安装脚本会构建、临时签名、用安装/校准互斥锁阻断自动动作、先关闭“托管自动切换”并清除旧校准，再保留失败回滚路径、替换已安装版本，并确认只有一个已安装实例在运行。请从安装路径启动，不要同时打开 `build/` 下的构建产物。每次二进制更新或重签名后都必须重新运行隔离校准；安装完成时托管保持关闭。

如需改安装目录：

```bash
INSTALL_DIR=/Applications ./scripts/install.sh
```

安装到 Applications 目录后，App 仅在你从未明确选择过登录项时尝试首次注册“登录时启动”；可以随时在菜单中一键开关。关闭选择会持久保留，之后手动启动 App 不会偷偷重新开启。若 macOS 显示“需要批准”，请到“系统设置 -> 通用 -> 登录项”确认。

## 菜单与刷新

菜单提供：

- “托管自动切换”和 30 分钟临时暂停；
- 当前 Hold/Conserve/Normal/Boost/Sprint、Standard/Fast、额度偏差和并发上限；不确定队列存在时提供关闭总开关后的二次确认恢复入口；
- 所有实际返回的额度窗口、重置时间、账户类型和最近主任务状态；
- 手动刷新、登录时启动、打开官方 Usage、打开诊断日志和退出。

App 启动、唤醒或打开菜单时会刷新。运行期间把 App Server 的稀疏额度通知仅作为刷新信号：通知到达后立即递增快照代、作废旧调度快照和进行中的启动授权，再合并去重地执行一次完整、前后账号一致的额度读取。通知刷新、手动刷新和定时刷新共用同一个完整读取串行门，旧请求不能在新请求之后完成并反向覆盖；登录、退出、账号更新和 App Server 重启也会推进授权代与独立账号会话代，`account/read` 只有在会话代仍相同时才可在同一临界区提交身份，失效前发出的旧响应不能把已清空账号写回。突发通知期间返回的旧代读取会在发布端和状态仓两次拒绝，最终 `Process.run` 锁内也会直接比较 provider 当前代，因此不依赖主线程通知是否已经显示。最新快照会立即重算托管状态，另每 5 分钟做一次完整校正；失效通知会释放旧 loading owner，不会阻塞后续刷新。检查点报告也会先触发完整读取再决定是否续跑；正增量逐窗口立即 exact-once settle，只有全局唯一、可归因的隔离回合才把它写入 P90，任何并发批次或未解除的隔离锁都不训练。连续三次不同时间的新鲜完整读取仍为零时则把该窗口标为 censored、不记录零样本，并继续使用保守默认回合成本，避免永久占槽。

## 状态与日志

托管总开关、临时暂停、登录项显式选择和账号绑定的控制器校准版本保存在本机偏好设置中。显式任务登记、托管检查点、待处理 run 和窗口消耗样本都绑定不可逆账号指纹，并保存在：

```text
~/Library/Application Support/CodexUsageBar/governor-state.json
```

诊断日志位于同一目录。单个日志达到 2 MiB 时轮转为一个 `.1` 文件，并对常见 token、Cookie 和 Authorization 形式做脱敏；菜单中的“打开诊断日志”可以直接定位该文件。

## 打包发布

```bash
./scripts/package.sh
```

发布包生成到：

```text
build/CodexUsageBar-v0.3.0.zip
```

## 隐私与安全摘要

CodexUsageBar 只在本机工作。额度显示使用官方本机 App Server；Desktop 设置核验只接受并保留模型、推理档位、service tier、不可逆账号 owner 和必要任务状态等白名单字段，不把邮箱明文、提示词、回复、凭据或 Cookie 写入诊断日志。未知任务不会被调度；普通未知状态占用对应任务/项目容量，用户确认的 canonical 隔离仅保留项目锁。额度过期、权限不足、持久化失败或设置失配则进入全局 Hold，不会降低安全标准继续运行。
