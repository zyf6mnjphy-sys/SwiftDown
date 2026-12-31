# SwiftDown

**Windows 10/11 x64** · [下载 Windows 版](https://github.com/zyf6mnjphy-sys/SwiftDown/releases?q=windows-) · [构建记录](https://github.com/zyf6mnjphy-sys/SwiftDown/actions/workflows/windows-release.yml)

解压 SwiftDown-windows-x64.zip 后双击 Install.cmd，安装到当前用户。需要 .NET Framework 4.8。主窗口或托盘面板按 Ctrl+Shift+U 手动检查更新。运行中每日匿名检查，确认后核对 GitHub 资产大小与 SHA-256，退出、安装并重启。请先保存工作并等待任务结束。安装包未做 Authenticode 签名。

**SwiftDown · macOS**　[下载 Apple Silicon 版](https://github.com/zyf6mnjphy-sys/SwiftDown/releases/latest) · [检查更新与发布说明](MacUpdates.md) · [自动构建](https://github.com/zyf6mnjphy-sys/SwiftDown/actions/workflows/mac-release.yml)

## Windows 10 / 11 x64

Windows 版在 `windows/`，使用 .NET Framework 4.8 和系统编译器。仓库根目录执行以下 PowerShell 命令。第二条会重新构建、测试并安装到当前用户的开始菜单。

```powershell
& .\windows\build.ps1 -Test
& .\windows\install.ps1 -Launch
```

粘贴 HTTP / HTTPS 链接，按 Enter 下载。双击任务在资源管理器定位文件。关闭窗口后任务会在托盘继续运行。ToolHub 或命令行可用 `--show`、`--tray`、`--pause`、`--resume`、`--quit`。退出后重新启动会恢复未完成任务。

新版下载窗口支持拖入链接、指定文件名和按完成状态筛选。选中多条任务可一起暂停、继续或移除。右上角「下载设置」可更换新任务的保存目录、调整并行下载数与单文件最大分片数（均为 1 至 8），以及配置 Chrome 接管。调低并行数不会中断当前传输，已有任务沿用创建时的分片设置。

悬停托盘图标可查看最近 30 秒的传输速度、任务计数和总进度，预览不会展示文件名或下载链接。单击打开下载面板，最多显示六项任务，优先显示正在传输的任务。点击文件名可定位文件或打开保存目录，也可直接暂停、继续、重试或清理记录。点击「粘贴链接并确认」才会读取剪贴板，仍需按 Enter 确认下载。

无参数运行、传入 `--panel` 或点击 ToolHub 中的工具名称会打开托盘面板。开始菜单、`--show` 或 ToolHub 右侧箭头会打开完整窗口。

- 默认同时处理 3 个任务。对支持 Range 和稳定 ETag 或 Last-Modified 的资源，按文件大小使用至多 8 个分片，按实际落盘长度续传。缺少校验依据时重新下载完整文件。HTTP 429 遵循 Retry-After 或逐步退避，自动重试至多 4 次。
- 选择本地 NTFS 下载目录。分片、合并文件都放在该目录，大文件合并时可能需要两倍空间。完成后写入 Windows Internet 区域标记。同名文件自动编号。移除任务会清理未完成分片，保留已完成文件。
- **Chrome 接管默认关闭**。已安装官方 FDM 扩展时，可在「下载设置」开启 Chrome FDM 接管并保存，然后重新启用扩展。仅注册当前用户的 Chrome Native Messaging 主机，拒绝覆盖已有的其他主机，关闭开关并保存可撤销。支持公开的 HTTP / HTTPS GET 下载及扩展建议文件名、Referer、User-Agent。不会转发 Cookie，登录、POST 及受限下载请使用浏览器。扩展与程序通过标准输入输出和当前用户加密的本地队列通信，Windows 版没有 macOS 的 HTTP 健康检查端口。
- 任务、链接和扩展设置由 Windows DPAPI 加密后放在 `%LOCALAPPDATA%\SwiftDown`。从托盘退出后，运行 `windows\uninstall.ps1` 或在系统设置里卸载。用户数据及下载文件会保留。

`-Test` 运行临时目录内的回环 HTTP 测试、限流、分片中断恢复、整文件字节比对、文件名冲突、加密存储、模拟 FDM 握手和窗体启动检查，不注册浏览器助手。

## macOS

一款轻量原生的 macOS 多线程下载管理器（Swift + SwiftUI + Network.framework），直接兼容 Chrome 官方 **Free Download Manager（FDM）** 浏览器扩展协议（`org.freedownloadmanager.fdm5.cnh`），用于替代常驻内存较高的 FDM 客户端。

## 核心特性

- **极低常驻内存**：纯原生 Swift/SwiftUI，无 Qt / Electron / WebKit，常驻约 30–45 MB。
- **直接接入 Chrome 官方 FDM 插件**：
  - 内置 `swiftdown-native-host` 完整实现 FDM Native Messaging v2 协议，无需额外安装自制插件；
  - 浏览器触发下载时自动透传 `Cookie` / `Referer` / `User-Agent`，即使 `SwiftDown.app` 未运行也会自动后台拉起接管。
- **多线程分片加速 & 断点续传**：
  - 自动探测 `Accept-Ranges` / `Content-Length` / `Content-Disposition`，大于 2 MB 的文件自动拆分为最多 8 线程并发下载；
  - 未完成文件直接保存在下载目录中（`<文件名>.swdownload`），完成后原地重命名，支持暂停/恢复与重启断点续传。
  - 同一目录内自动跳过重复下载，支持 GitHub Release、S3 / GCS / OSS / COS 签名链接轮换、并发重定向和浏览器批量重复请求；已完成文件被删除后可重新下载。
- **紧凑状态栏 & 静默后台下载**：
  - 默认静默后台下载不打断当前窗口；
  - 始终在菜单栏独立显示，不受 ToolHub 合并图标模式影响；本次运行成功完成下载后显示红点，打开面板、主窗口或清除已完成记录时消除；
  - 顶部菜单栏下载中显示超紧凑上下堆叠样式（`10.5pt` 图标 + `8.5pt` 速率）；
  - 点击菜单栏图标在正下方弹出 `320pt` 高密度卡片，支持单任务暂停/恢复/重试/移除、一键粘贴下载以及点击文件直达 Finder 定位。

## 安装和更新

在装有 Xcode 的 Apple 芯片 Mac 上，进入仓库根目录运行以下命令。应用最低支持 macOS 14。

```bash
./build.sh
```

`build.sh` 会编译、签名并验证 `SwiftDown.app` 和浏览器助手 `swiftdown-native-host`。首次安装时，脚本把应用放在 `/Applications/SwiftDown.app` 并在后台启动。更新时，`Scripts/install-bundle.sh` 会在目标磁盘上验证新包，再原子交换新旧应用目录。

- 正在运行的 SwiftDown 会继续处理下载，主窗口更新在下次启动时生效。
- Chrome 已打开的连接继续使用原助手，新连接使用新版。要立即切换，可以在 Chrome 的扩展管理页停用再启用 FDM 扩展，或保存浏览器中的工作后完全退出并重新打开 Chrome。
- 已指向 SwiftDown 的 Chrome 通信配置会原样保留。首次替换其他程序的配置时，脚本会将原文件备份到 `~/Library/Application Support/SwiftDown/org.freedownloadmanager.fdm5.cnh.json.fdm-backup`，已有备份不会被覆盖。

## 故障排查和恢复

**遇到 HTTP 429 时**，下载站正在限制请求频率。SwiftDown 会在菜单栏和主窗口显示下次重试时间，等待期间会让出下载名额。服务器提供 `Retry-After` 时按指定的秒数或日期等待，否则依次等待 5、10、20、40 秒。连续 4 次自动重试仍被限流时，可稍后手动重试。

重试时，本任务改用单连接。若服务器支持断点续传，SwiftDown 会逐个补齐未完成的分片。旧版显示「HTTP 错误 429」的任务也可以直接点重试，无需删除记录或 `.swdownload` 文件。等待期间可以暂停任务，恢复时仍会遵守服务器指定的等待时间。

**Chrome 没有接管下载时**，先确认 FDM 扩展已启用，再检查本地服务、Chrome 配置和最近的连接记录。

```bash
curl -fsS http://127.0.0.1:17823/health
plutil -extract path raw "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/org.freedownloadmanager.fdm5.cnh.json"
grep -E 'recv type=(handshake|query_settings) ' "$HOME/Library/Application Support/SwiftDown/native-host.log" | tail -n 6
```

健康检查只反映 SwiftDown 主程序的本地服务状态。配置路径应为 `/Applications/SwiftDown.app/Contents/MacOS/swiftdown-native-host`。重新连接扩展后，检查日志中是否出现时间对应的握手和读取设置记录。若之前使用其他下载器，要恢复原配置，可先确认备份指向的程序仍可用，再将备份复制回上面的 Chrome 配置路径并重连扩展。

**安装报错时**，检查脚本输出。新包未通过签名校验时，原安装保持不变。若交换后验证失败，脚本会尝试换回原包。若换回失败，终端会打印保留旧包的路径。成功更新后临时目录会被清理，如需保留历史版本，请在更新前另行备份应用包。要从已解压的备份恢复，可在仓库根目录执行以下命令，将第一项路径换成实际备份位置。

```bash
./Scripts/install-bundle.sh "/path/to/backup/SwiftDown.app" "/Applications/SwiftDown.app"
```

## 隔离测试

```bash
python3 -B -m unittest discover -s Tests -p 'test_*.py' -v
```

测试使用临时目录和本地服务，无需打开 Chrome 或提交外网下载。下载测试模拟 HTTP 429，验证重试时间、次数上限、暂停、排队、旧版分片续传及文件内容。去重测试覆盖签名链接轮换、并发重定向、空文件名回退、失败重试、断点续传、浏览器批量重复请求及 HTTP 200 接管响应，并检查限流等待期间的去重、红点生命周期、浅色/深色图标像素和 ToolHub 独立显示标记。协议测试覆盖握手、设置读写、异常消息恢复和不完整消息断开。内存测试在预热后分别发送 5 万条网络通知和 1 万条视频检测消息，要求各组常驻内存采样峰值比预热值增长不到 24 MiB。安装测试验证旧连接在更新后仍可使用、新连接使用新版，以及签名损坏或应用标识不符时原安装仍然完好。
