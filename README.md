# CodexUsageBar

macOS 顶部菜单栏 Codex Usage 极简显示器。

当前版本按需求文档的第一阶段实现，顶部状态栏使用系统原生字体显示：

- 菜单栏常驻显示：`w数字`
- 点击显示 Usage 详情
- 支持手动刷新
- 支持打开官方 Usage 页面
- 支持退出
- 读取 Codex 官方 App Server 的周额度；不可用时显示 `w--`

## 构建

```bash
./scripts/build.sh
```

构建产物在：

```text
build/CodexUsageBar.app
```

## 安装并启动

```bash
./scripts/install.sh
```

默认安装到：

```text
~/Applications/CodexUsageBar.app
```

插件只允许一个运行实例；请从上面的安装路径启动，不要直接打开 `build/` 下的构建产物。

如需改安装目录：

```bash
INSTALL_DIR=/Applications ./scripts/install.sh
```

## 数据源说明

插件启动一个长驻的只读 `codex app-server` 连接，先完成 `initialize`、`account/read`，再读取官方 `account/rateLimits/read`。之后接收 `account/rateLimits/updated` 的稀疏变更并合并到最近快照；点开菜单或每 5 分钟做一次低频快照校正。

优先使用 `rateLimitsByLimitId["codex"]` 中明确标识的默认额度池；旧版 Codex 才回退到兼容的 `rateLimits` 字段。只取窗口时长不小于 `10079` 分钟的周窗口，忽略 Spark 等独立额度。状态栏显示周额度的剩余百分比，即 `100 - used-percent`，格式为 `w25`。官方接口失败、超时或未登录时直接显示 `w--`，不回退到旧会话日志或历史缓存。

App Server 读取的是账户额度元数据，不启动模型对话；插件不读取 `auth.json`、浏览器 Cookie 或浏览器数据库，也不需要 Apple Events、浏览器 JavaScript 权限或重启 Codex。

## 打包发布

```bash
./scripts/package.sh
```

发布包会生成到：

```text
build/CodexUsageBar-v0.1.0.zip
```

## 刷新频率

App 启动时做一次官方快照，此后主要依靠 App Server 推送；每 5 分钟做一次兜底快照，点击状态栏菜单时也会立即刷新一次。

## 隐私边界

本项目只通过本机官方 App Server 读取当前账户的额度元数据，不读取 `auth.json`、浏览器 Cookie 或浏览器数据库，不模拟登录，不上传用户数据。
