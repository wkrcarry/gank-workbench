# Gank 工作台

## Windows x64

Windows 版入口是 `dist/GankWorkbench/GankWorkbench.exe`。选择工作区后可打开 Claude 桌面版、Claude Code 或 Linux 终端。发行目录包含 QEMU 和 Debian 系统模板，初次打开某个工作区时会创建独立系统盘。Windows 版的运行条件和构建步骤见 [Windows 使用说明](Windows/README.md)。

## 双平台测试和发布

Mac 0.7.1 和 Windows 均支持在前台的 Debian 桌面双向复制文字、图片，以及从 Finder 或资源管理器拖入文件。两端共用 Debian 附件接收程序，每批最多 16 个文件、合计 100 MiB。未被输入区接收的文件可从 `/run/gank-inbox/latest/` 选择。

Mac 和 Windows 从同一份 [Go 出口检测代码](ExitPolicyGo/probe.go) 构建各自的 `exit-policy`。两端运行同一组 Go 测试，覆盖公网 IP 双来源核对、地理位置和时区一致性检查，以及工作区的出口范围判定。工作区设置和系统盘保存在使用它们的设备上。

仓库使用一个 [GitHub Actions 工作流](.github/workflows/release.yml)。

| 触发方式 | 执行内容 | 产物 |
| --- | --- | --- |
| 拉取请求或推送到 `main` | 在 Mac 和 Windows 上运行公共检测测试及各自的主机测试 | 两端测试结果 |
| Actions 中手动运行 **Test and release** | 在 GitHub 托管的 Mac 和 Windows 上从同一提交构建桌面应用，Windows 运行客机测试 | Mac 桌面 ZIP、Windows ZIP 及各自的 SHA-256 |
| 手动运行时勾选自托管 Apple Silicon 测试 | Mac 额外运行完整虚拟机测试并构建命令行版，Windows 执行相同流程 | 两个 Mac ZIP、一个 Windows ZIP 及各自的 SHA-256 |
| 推送 `v*` 标签 | 执行上述完整构建与测试，核对标签提交和三个包的摘要 | 同一条 GitHub Release，含三个 ZIP、`SHA256SUMS` 和记录提交的 `BUILD-INFO.txt` |

完整 Mac 测试需要注册带有 `self-hosted`、`macOS`、`ARM64` 标签的 Apple Silicon 运行器。使用支持 Apple Virtualization 的 macOS 14 或更高版本，在已登录的图形会话中运行 Actions runner，准备好 Xcode Command Line Tools、Python 3.11+、Homebrew、GnuPG 和 NSS。Windows 流程使用托管的 x64 运行器，自动获取并校验 QEMU。

## Apple Silicon 本机版

双击 `dist/Gank 工作台.app` 可进入 Debian 桌面工作台。命令行版的入口是 `dist/本地工作台.app`。应用会创建默认工作区，使用 macOS 的虚拟化框架，无需安装 Docker、Lima 或额外的后台服务。当前构建面向 Apple Silicon 的 macOS 14 及以上，本次实机为 macOS 27。

## Debian 版 Claude 桌面客户端

打开 `Gank 工作台.app`，在所选工作区保存 HTTP 代理，检测并确认绑定出口 IPv4，再点击「打开 Claude 桌面版」。Mac 先通过指定代理核对绑定，随后 Debian 通过客机代理向两个独立服务查询自己的公网 IPv4。两个结果都与工作区绑定一致时，才会启动 Claude 及其登录流程。工作台显示绑定值、客机检测结果及失败原因。首次启动从应用包解压 Debian 和 Claude，后续启动复用同一张系统盘。

首次打开时，Debian 可能提示 “Choose password for new keyring”。在 **Password** 和 **Confirm** 两栏输入同一个自设的钥匙环密码，点 **Continue**。这个密码用于保护沙盒里保存的登录凭据。重启后如果提示解锁，请输入同一个密码。

登录浏览器在 Debian 内打开，与 Claude 共用工作区的代理。Mac 工作台随时可以打开来修改设置。Debian 桌面的网络仅通过配置的代理连接。

打开 Debian 后，默认可以和 Mac 双向复制文字和图片。在 Mac 用 ⌘C 和 ⌘V，在 Debian 用 Ctrl+C 和 Ctrl+V。只有位于前台的 Debian 窗口会同步剪贴板。窗口标题栏可以临时暂停同步，也可以在工作区的「编辑设置」中关闭，工作台会记住选择。

可从 Finder 把普通文件直接拖到 Claude 的附件输入区。工作台只传所选文件的副本，每批最多 16 个文件、合计 100 MiB。如果窗口没有接收拖放，在 Claude 的附件选择器中按 Ctrl+L，输入 `/run/gank-inbox/latest/` 即可找到最近一批文件。关机后会清理这些临时副本。

在工作台选择一个本机项目文件夹，例如 `~/Projects/demo`，然后在 Claude 的 Code 页打开 Debian 中的 `~/demo`。选中的目录默认只读，Mac 上新增或修改的文件仍会直接出现在 Debian 中。要让 Claude 直接编辑本机原件，先停止沙盒，在「本机项目」点击「允许直接写入…」并确认。以前选择的文件夹升级后也按只读打开，更换文件夹需重新授权写入。

共享目录中的隐藏文件和硬链接内容对客机可见。开启读写后，删除文件会影响 Mac 原件，修改硬链接也会改动目录外指向同一文件的内容。在 Claude 的 Code 页可进一步设置操作审批。

工作台会记住所选目录。共享目录始终可以通过 `/mnt/host-project/<文件夹原名>` 打开。如果原名以点开头、属于工作台保留名称，或 Debian 主目录已有同名文件，请使用这条路径。停止沙盒后可更换或取消共享。未授权本机目录时，`~/项目` 仍用于沙盒自己的工作目录或上次导入的副本。此构建面向 Chat 和 Code。[Claude Desktop 的 Linux 系统要求](https://code.claude.com/docs/en/desktop-linux)

每个 Debian 工作区都有独立的 `desktop.img` 稀疏磁盘。文件系统起始约 5 GB，工作区里的「系统盘」显示实际占用的 Mac 空间。运行中可用空间低于 1.5 GiB，或可创建的文件数不足 32,768 个时，文件系统每次最多增加 2 GiB。扩容前会检查 Mac 可用空间并为宿主预留 2 GiB 的增长余量。旧工作区在下次启动时沿用原盘和原有文件。若 Mac 空间不足，腾出空间后会再次尝试。应用包和其他工作区的占用另计。

## 项目副本与资源

希望先审阅改动时，可以在工作区停止后，把本机目录导入为独立副本。在 Debian 的文件选择器按 Ctrl+L，输入 `/run/工作副本`，即可打开当前副本。即使同时共享了只读目录，在这里编辑的文件也会保存在沙盒磁盘里。完成后停止工作区，把副本导出到 Mac 的新目录，对照原项目查看并选取需要的变更。导入和导出都保留 Mac 原项目。命令行版也支持在停止后导入和导出。

导入会保留子目录、普通文件的内容和可执行标志。会跳过符号链接、多重硬链接、特殊文件、版本库元数据（例如 `.git`）、`.env` 及部分常见凭据。单次最多 1 GiB 内容、100,000 个条目。文件正文和媒体内嵌的元数据随内容传入，提交前仍需自行检查。每次导入都会保留旧副本，当前副本可直接导出；以前的副本可从客机内的 `~/workspace-imports` 访问。不同敏感级别的项目请分别建立沙盒。

副本的导入与导出使用临时数据盘。Debian 桌面版对授权目录使用独立的 virtiofs 共享，无需在 Mac 上开启 SSH 服务。

默认 2 个 vCPU、4096 MiB 内存，工作区设置可修改。命令行版的每个沙盒有 2.5 GiB 逻辑容量的稀疏磁盘，随写入占用空间。返回工作台后点“查看资源占用”，可以分别查看应用及全部沙盒分配的实际空间。配置与虚拟磁盘存放在 `~/Library/Application Support/ClaudeSandbox/`。退出 Claude Code 会回到客机终端，输入 `exit` 或点击“停止沙盒”后可导出文件。

## 网络、时区与登录

Mac 桌面版的「网络代理 → 一键配置代理」支持两种方式。选「已有本机代理」可复用正在监听的 `127.0.0.1:17868`。选「供应商账号」可粘贴 `主机:端口:用户名:密码`，选择 HTTP 或 SOCKS5。工作台通过已安装的 ClashX Meta 核心启动本机转发，凭据存入 Mac 钥匙串。需要经过已运行的 ClashX 中转时，勾选本机 7890 端口选项。配置经出口检测后保存，打开工作区时会自动连接。

也可以在「网络代理」直接填写无需密码的本地或远程 HTTP CONNECT 地址。命令行版可离线使用，离线时区为 UTC。

桌面工作区只使用一个经用户确认的固定 IPv4，更换代理地址或端口仍沿用该绑定。首次使用或升级旧工作区时，需要预览出口并确认；确认时会重新检测。更换绑定前先停止该工作区。命令行版仍按代理地址保存规则，允许固定 IP、同一国家或地区、同一州或省、同一城市或不限地区。

Mac 每次复查都通过指定代理向 icanhazip 和 ipify 查询公网 IPv4，两者必须返回同一地址。ipwho.is 和 IP.SB 还须就该地址的国家和时区达成一致；指向同一 IANA 时区的别名视为一致。同一 Mac 用户的工作区可以复用同一个 IP 最近 15 分钟内核验过的地理信息。缓存到期后必须重新核验。地理服务返回 429 时，工作台按服务指定的时间重试。原有中国大陆网段和地区限制仍适用。

首次启动和断网恢复时，Mac 核验通过后，只向客机开放上述两家 IP 检测服务。Debian 通过应用使用的代理分别查询，两者均与绑定 IP 相符后才开放应用联网。运行中 Mac 约每分钟复查，检测失败或发现主机网络路径变化时切断已有连接。工作区会显示阻断原因和恢复状态，启动时测得的 Debian IP 单独标注。若运行中的客机需要采用新时区，请保存工作并重启。IP 核对反映检测请求经过的出口。按目的地分流的代理可能为其他请求分配不同出口，住宅线路归属也需要独立凭据核验。

出口判定直接编译自 Super Cage v0.1.38 的 `internal/exitpolicy/policy.go` 与 `country.go`。固定 IP 和地区比较、初次绑定、中国大陆出口判定由上游代码执行。两端随包的 `exit-policy` 包含网段表，并负责通过指定代理查询出口。各平台保存工作区设置并控制客机网络。上游源码固定在提交 `16de33bee979943fcb327803849a418ee00540af`，随包附有项目与数据的 MIT 许可。

客机没有公网网卡。Claude Code 和登录浏览器通过同一个客机代理端口与上游通信，代理失效时无法直连互联网。使用本人账号时在 Claude Code 内发起登录，或在客机终端运行 `claude auth login`，然后点终端右上方“客机登录窗口”。授权页在客机 Chromium 内打开，Mac 窗口接收画面并发送输入；OAuth 的本机回调地址指向客机自己的回环接口。临时浏览器资料在客机内，关闭客机登录浏览器或关机后清理，CLI 自己保存的授权留在该沙盒的持久盘。授权方式和实际可用性以所用账号和服务为准。[Claude Code 认证](https://code.claude.com/docs/en/authentication)

## 在 GitHub 构建 Mac 应用

在仓库的 **Actions → Build macOS** 中选择 **Run workflow**。任务结束后，下载 **Artifacts** 中的 `Gank-macOS-arm64`，解压后可看到应用压缩包 `Gank-macOS-arm64.zip` 和对应的 SHA-256 文件。新构建包沿用仓库的 Actions 保留期，当前为 90 天；每个包的到期时间可在对应构建记录中查看。解压应用压缩包即可得到适用于 Apple Silicon 的 `Gank 工作台.app`。

工作流在 GitHub 托管的 Mac 上编译当前提交的 Swift 和 Go 源码，并从本仓库的 `macos-runtime-v1` 预发布版本取得经 SHA-256 锁定的启动资源和 Debian 基础镜像。更新基础镜像时，可以用 `scripts/export-macos-runtime.py` 从已验证的应用包导出构建资源，再发布新资源版本并更新工作流的版本和哈希。

默认构建使用临时签名，适合开发自测。从 GitHub 下载后 macOS 可能提示无法验证开发者。

面向普通用户发布时，在 `main` 的 **Run workflow** 面板勾选 **使用 Minifold Developer ID 签名并提交 Apple 公证**。工作流会为工作台及两个辅助程序签名，保留虚拟机启动权限。Apple 接受公证、完成票据装订并通过 Gatekeeper 校验后，方会上传 `Gank-macOS-arm64-notarized`，其中的同名 ZIP 是可交付文件。[Apple 站外分发说明](https://developer.apple.com/developer-id/)

签名管理员需在本仓库 **Settings → Environments → macos-release** 中配置以下环境 Secrets，发布分支限定为 `main`。

| 名称 | 内容 |
| --- | --- |
| `CSC_LINK` | 团队 Developer ID Application 证书及配套私钥导出的 .p12，使用 Base64 编码 |
| `CSC_KEY_PASSWORD` | .p12 的导出密码 |
| `APPLE_ID` | 有权代表该团队提交公证的 Apple 账户 |
| `APPLE_PASSWORD` | 该账户的应用专用密码 |

正式发布绑定 Minifold 团队 `5362N878N7`。证书及公证凭据由团队管理员管理。[GitHub 环境 Secrets](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets)

## 从源码构建

需要 Apple Silicon Mac、可用的 Xcode Command Line Tools、Python 3、Go SDK（本次使用 Go 1.26.10）和首次准备 Linux 资源时的互联网连接。可用 `WORKBENCH_GO` 指定本机 Go 可执行文件。最终用户无需安装 Go。

在本目录执行 `./scripts/build.sh`，完成后打开 `dist/本地工作台.app`。本机脚本使用临时签名，正式签名和 Apple 公证可按上文通过 Build macOS 工作流完成。xterm.js 6.0.0 的许可证随应用终端资源附带。

也可用 `open "dist/本地工作台.app" --args --shell` 直接进入默认工作区的 Linux 终端；换为 `--claude` 启动原版 CLI。已经运行的应用请使用窗口里的按钮。


构建 Debian 桌面版需要上述基础应用、Python 3.11+ 和 `gpg`。在项目根目录执行以下命令。

```sh
python3 scripts/prepare-debian-desktop.py
./scripts/build.sh --desktop .guest-build/debian/debian-rootfs.tgz
```

构建程序在一次性 ARM64 虚拟机里安装 Debian 和 Claude Desktop。Mac 下载软件包，虚拟机内的 apt 校验签名及包内容。输出为 `dist/Gank 工作台.app`。在 Mac 上运行打好的应用无需安装这些构建工具。桌面镜像的应用版本、基础层摘要和签名密钥指纹见 [构建脚本](scripts/prepare-debian-desktop.py)。
