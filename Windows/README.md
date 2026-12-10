# Windows x64 工作台

双击 `dist/GankWorkbench/GankWorkbench.exe`。移动应用时请复制整个 `GankWorkbench` 目录，里面包含 Debian 模板、QEMU 和桌面程序的运行库。应用数据保存在当前用户的 `%LOCALAPPDATA%\GankWorkbench`。

- **Claude 桌面版**需要在工作区填写 HTTP CONNECT 代理，例如本机代理软件提供的 `http://127.0.0.1:端口`。点击「绑定桌面出口 IP」，核对并确认检测到的 IPv4，再点击「打开 Claude 桌面版」。登录与 Chat、Code 均在 Debian 桌面内进行。首次登录可能要求设置客机钥匙环密码。
- **桌面任务栏**可恢复已最小化的窗口。关闭最后一个 Claude 窗口后，点击左下角「打开 Claude」即可重新打开。已有工作区在下次启动时加载新版任务栏。
- **Claude Code 和 Linux 终端**允许离线启动。在线登录使用同一客机内的 Chromium。退出 Claude Code 会回到 Linux Shell，输入 `exit` 可结束会话。
- **本机项目**为可选项。要在 Claude 桌面版的 Code 页打开 Windows 上的项目，点击「选择文件夹…」，再在 Debian 中打开界面显示的 `/mnt/host-project/<文件夹原名>`。普通名称也会出现在客机主目录下。新选择的文件夹按只读方式共享，包含隐藏文件。要让 Claude 编辑或删除 Windows 原件，请在工作区停止时点击「允许直接写入…」并确认。也可以恢复只读、更换文件夹或取消共享。共享目录在启动前校验文件标识，移动或替换后需重新选择。
- **命令行项目副本**在工作区停止时通过「命令行」菜单导入、导出，作用于命令行系统盘。导出会在目标目录新建子文件夹。副本按现有过滤规则和容量限制传输，在 NTFS 上往返时保留 Unix 文件的可执行标志。
- **网络规则**按工作区保存。命令行版支持固定 IP、国家或地区、州省、城市和不限地区。桌面版须手动绑定固定 IPv4，Windows 核对出口后，Debian 会通过工作区代理向两个独立服务查询。两项结果均与绑定值一致才开放应用联网。运行中每 60 秒复查，Windows 网络路径发生变化、出口不符或 90 秒许可到期时会关闭代理连接。工作虚拟机只有回环网卡。
- **系统盘**在桌面版和命令行版之间独立，均从 x64 Debian 模板创建。默认 2 核、4096 MiB，可在工作区调整。初始逻辑容量为 8 GiB，QCOW2 按写入分配空间。低空间或低 inode 时按 2 GiB 扩容，宿主保留 2 GiB 余量。
- **剪贴板**默认在 Debian 桌面窗口处于前台时双向同步文字和图片。可以在桌面窗口临时取消「同步剪贴板」，或在工作区设置中关闭并保存。已有工作区升级后默认开启。
- **文件附件**可从资源管理器拖到 Claude 的附件输入区。每批最多 16 个本机普通文件，合计 100 MiB。只传入所选文件的副本。目标未接受时，在 Debian 的文件选择器中按 Ctrl+L，输入 `/run/gank-inbox/latest/` 选择最近一批文件。临时副本随客机关机清理。

运行环境为 Windows x64，当前在 Windows 11 上构建。优先使用 Windows Hypervisor Platform（WHPX），未启用时自动使用 QEMU 软件模拟。在嵌套虚拟机中遇到 WHPX 启动失败时，可在启动前设置环境变量 `WORKBENCH_QEMU_ACCEL=tcg` 来使用软件模拟。软件模拟启动和运行 Electron 会较慢。正常使用无需安装 WSL、Docker、Go 或 Python。

## 从源码构建

构建需要带 Tk 的 Python 3.11+、Go 1.25+、Windows x64 QEMU（已使用 10.2.0）、Windows 自带的 curl，以及下载 Debian 和 Claude 软件包的网络连接。示例使用 PowerShell，在仓库根目录执行。

```powershell
py -3 -m venv .guest-build\win-venv
& .\.guest-build\win-venv\Scripts\python.exe -m pip install -r Windows\requirements.txt
& .\.guest-build\win-venv\Scripts\python.exe Windows\build.py --qemu "C:\Program Files\qemu"
```

构建脚本校验 Debian 云镜像、Claude Desktop 和 Claude Code 的固定摘要，在一次性构建虚拟机内通过 Debian 的签名软件源安装依赖。构建软件包需要本机代理时可附加 `--build-proxy http://127.0.0.1:端口`。构建虚拟机的网络配置仅在准备系统模板时使用。正式工作区使用独立的会话盘和无网卡启动参数。

## 验证

```powershell
& .\.guest-build\win-venv\Scripts\python.exe tests\test_windows_host.py
& .\.guest-build\win-venv\Scripts\python.exe tests\smoke_windows.py --mode all
```

实机测试会创建临时工作区，检查客机窗口、项目读写、客机浏览器回调、磁盘扩容和网络隔离。桌面测试默认在本机启动 HTTPS 测试服务和代理，使用 OpenSSL 生成临时证书（可使用 Git for Windows 自带的版本）。单测桌面版可传 `--mode desktop`，需要验证自己的代理时再加 `--proxy http://127.0.0.1:端口`。启动排错可查看工作区目录下的 `session.log`、`runner.log` 和 `boot.log`。
