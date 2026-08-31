# CodexUsageBar v0.3.0

v0.3.0 在原有菜单栏额度显示基础上增加了可选择的 Codex 主任务托管调度器。托管默认关闭，额度显示与自动动作彼此独立。

## 新增

- 菜单顶部新增持久化 **“托管自动切换”** 开关，默认关闭；关闭时仍可查看额度和登记任务，但绝不启动新的设置、排队或续跑动作。
- 新增“暂停托管 30 分钟/立即恢复托管”，不改变长期总开关。
- 新增逐任务显式登记：总开关关闭时也可勾选或取消；首次勾选是“当前无需先回答/审批并允许启动一次”的明确确认。只有已勾选任务会被自动续跑，取消后已启动回合只收尾、不再创建下一回合。
- 新增 Hold、Conserve、Normal、Boost、Sprint 五档策略：主任务固定 Sol；Normal/Conserve 使用 Standard，Boost/Sprint 使用 Fast。
- 新增按 canonical Git worktree 去重的活动任务上限：五档名义上限依次为 0、1、1、2、3；非 Git 或无法解析的项目身份保持 Hold。
- 读取 Codex 账户实际返回的全部主额度窗口，并由最紧张窗口约束最终状态；不再假定固定时长窗口。
- 保留未来新增的窗口键；任一已声明窗口缺字段、无效、过期或越过重置点都会全局 Hold，窗口集合变化立即重算、不沿用旧 Sprint。
- 以 2.5% 为计划最终余量；有效样本不足 5 个时按 4% 保守单回合成本形成 6.5% floor，样本充分后用 `max(4%, 2.5% + 单回合消耗 P90)` 自校准。只有全局唯一、可归因的托管回合才训练 P90；并发批次共享快照基线，照常结算但不把重叠累计增量写成多个成本样本。并发批次按所有在途和拟启动回合累计预留，不能让多个槽位重复花同一段 headroom。
- 新增检查点报告、pending run、显式登记任务和同窗口单回合消耗的原子持久化；登记、run、校准和额度历史均绑定 `type + email + planType` 的 v2 SHA-256 owner，不保存邮箱明文，旧 v1 owner 不会自动继承。
- 新增登录时启动菜单项；从 Applications 目录首次运行且用户从未选择时会尝试注册，用户明确关闭后不会在下次手动启动时自动恢复。
- 新增有界诊断日志：2 MiB 轮转、只保留一个 `.1` 文件，并脱敏常见 token/Cookie/Authorization 形式。

## 安全与控制

- 自动切换只发生在回合/检查点边界，不在进行中的回合里中途换模型或 Fast 状态。
- Desktop-owned 任务继续由真实 Codex Desktop 持有；设置通过编辑器的语义化辅助功能控件完成，不启动第二个 App Server owner 接管任务。
- App Server 用于额度与可登记任务目录，并把全部目录任务（含未登记或非 root）的 active/systemError/unknown/等待审批或用户输入作为全局 fail-closed 占用证据；正向活动的工作树身份无法解析时全局 Hold。运行结束仍须由 WAL 感知的只读任务数据库元数据和相关 rollout 的 64 KiB 分块、单文件 128 MiB 有界扫描共同核验。生命周期要求严格递增 ordinal，并按同一 turn ID 成对闭合；缺字段、错配、重排、嵌套 start 或达不到可信边界都视为 unknown。
- 每次排队前通过锁定 Desktop 编辑器的语义控件现场回读 model、reasoning effort 和 service tier；回合结束后以本次唯一 run marker、marker 前设置事件和同一 turn ID 的 terminal 事件复核。任何相关畸形 rollout 行都会 fail closed。
- 额度缺失/过期、触及限制、剩余量到 floor、Desktop 不可用/不唯一、辅助功能权限缺失或控制器未校准时，全局 fail closed 到 Hold；单个任务状态未知时只冻结该任务/项目并占用容量。
- 不修改 `~/.codex/config.toml` 或其他全局配置，不读取或保存凭据、`auth.json`、浏览器 Cookie，不模拟登录。
- “托管自动切换”关闭后立即阻止尚未发出的托管动作；已在 Codex 内运行的回合不会被强制结束。
- Desktop 设置会在回合边界短暂前置 Codex 窗口并恢复原 App；用户手动改变任务、窗口或焦点时立即 Hold，不伪装成完全不可见的后台切换。
- `codex queue` 进程启动后的非零退出、超时或取消一律记录为结果未知，不自动重试可能已经生效的排队。启动前同步复核 rollout 路径/inode/device/精确偏移、账号 owner、Desktop/CLI/UsageBar 身份和一键开关；观察到变化即取消 prepared 动作。
- prepared/outcome-unknown 无唯一完成证据时，菜单在总开关关闭后二次确认并转换为 canonical 项目隔离锁，同时取消任务登记；同项目保持冻结，但不占其他项目的全局槽位。若它替代了已报告 source，隔离事务会原子消费 source report 并移除旧 pending 屏障。无法解析工作树时保持全局 Hold；之后可从菜单逐个重新核验全部隔离项。
- 已明确成功返回或已收到持久化检查点报告的 queued 回合只允许用本次唯一 marker 的 verified/aborted terminal 释放；证据 pending/invalid 时不能降级隔离，继续占用正常全局活动槽。所有这类回合都会显示手动核验入口，账号切换也不会制造不可恢复的隐藏 Hold。
- 检查点报告必须通过菜单栏进程的持久化 ACK 才返回成功；`complete/blocked/needs-user` 自动取消任务登记。`continue` 只在 rollout 终止并取得延迟后的完整额度快照后续跑：每个窗口的正增量会立即 exact-once settle，但只有全局唯一、可归因且没有未解除隔离锁的回合才训练 P90；并发批次只结算、不训练。连续三次不同时间的新鲜完整读取仍为零时按保守 censored 结算，不记录零样本并继续使用默认回合成本，避免永久占槽。
- 同一 run 的等价报告可在 ACK 丢失后幂等重发；状态或内容冲突的第二份报告会被拒绝，不能覆盖首份报告或重复记账。

## 额度显示与数据源

- 复用一个串行、只读的官方 `codex app-server` 会话，遵循 `initialize -> initialized` 后再读取账户和额度。
- 优先读取 `rateLimitsByLimitId["codex"]`，避免把 Spark 等独立额度池混入主额度。
- 稀疏 `account/rateLimits/updated` 会递增单调通知代并立即作废旧快照与启动授权，再触发合并去重的完整 `account/read -> rateLimits/read -> account/read`；通知、手动和定时完整读取共用串行门。账号登录/退出/更新及 App Server 重启还推进独立账号会话代，旧 `account/read` 响应无法在失效后重新写回身份。旧代额度读取会在 provider 与状态仓双重拒绝，最终队列启动锁内还会精确比较当前代，不依赖 MainActor 投递时序。失效会释放旧 loading owner，后续刷新不会卡死。额度刷新不清除连续确认/迟滞，窗口重置或集合变化仍立即重算。
- 官方额度不可读时显示 `w--`，不会回退到历史会话日志冒充当前额度。

## 安装与验证

```bash
./scripts/test-policy.sh
./scripts/test-core.sh
./scripts/test-rollout-activity.sh
./scripts/test-governor.sh
./scripts/build.sh
./scripts/install.sh
```

打包命令：

```bash
./scripts/package.sh
```

产物为 `build/CodexUsageBar-v0.3.0.zip`。

## 启用前须知

- 只显示额度无需辅助功能权限；托管动作需要在 macOS“系统设置 -> 隐私与安全性 -> 辅助功能”中允许已安装的 CodexUsageBar。
- 控制器校准同时绑定唯一运行的 ChatGPT/Codex Desktop bundle/build、CodexUsageBar 版本/可执行 SHA-256、账号 owner，以及最终 `codex queue` CLI 的 canonical 路径/SHA-256。排队前再做一次新鲜 `account/read`，并重新核验源文件、制作和复核有界只读的私有 `codex-current` 副本。客户端、账号、套餐或 CLI 切换/变化，UsageBar 重编译/重签名、多个受控进程或未校准版本保持 Hold，不会自动继承旧结论。
- Desktop 的手动发送与账号切换不共享本进程锁，公开接口也没有原子 `expected-rollout-offset/account` 条件；因此托管开启时不得手动操作已登记任务或切号，人工操作前应先一键关闭。最终同步复核会缩短并检测已观察到的变化，但不宣称与外部 Desktop 完全原子。
- 最终安装版内置 `Contents/Resources/calibrate-controller.sh` 并从自身位置识别安装 bundle；它不依赖 `jq`，以互斥锁停止其他同 bundle 实例并锁定唯一 Desktop 进程与账号 owner，只在专用唯一标题任务中各执行一次 Standard -> Fast -> Standard。每阶段以 ordinal 区间和同一 turn ID 绑定设置、开始和完成事件，且阶段前后复核账号；三阶段全部通过后才写入身份、build 与账号校准标记。
- 安装同样持有校准互斥锁，替换前强制关闭托管并清除校准；每次安装新版或重新签名后均需重新校准，安装结束不会自动恢复托管。
