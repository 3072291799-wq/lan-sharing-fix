# 局域网互联互通 · 网络发现 · 打印机共享 一键修复

Windows 10 / 11（含 24H2）、Windows Server 2016+ 通用。双击 `.bat` 即可，脚本会自己申请管理员权限，全程自动，最后给出一份诊断报告。

## 怎么用（三步）

1. **每台电脑都各运行一次**（修复的是本机侧配置，共享是双向的，两台都要跑）。
2. 双击 `一键修复局域网共享.bat`，UAC 弹窗点「是」。
3. 跑完后重启一次电脑（打印共享、SMB1 等改动重启后最稳），然后验证：
   - 资源管理器地址栏输入 `\\对方IP`，能打开共享文件夹即通；
   - 加打印机：设置 → 打印机和扫描仪 → 添加 → 手动输入 `\\共享电脑IP\打印机共享名`。

遇到老设备（Windows 7 / XP、老 NAS、老网络打印机、部分扫描仪）连不上，改用 `一键修复-兼容老设备.bat`，它会额外开启 SMB1、关闭 SMB 签名要求，并把本机打印机自动设成共享。

## 关于编码（重要）

请**用 `.bat` 启动**，不要直接右键运行 `.ps1`。

从网页或复制粘贴保存的 `.ps1` 常常丢掉 UTF-8 BOM，Windows PowerShell 5.1 会按 GBK 解码，导致中文提示变成乱码、个别情况下直接报语法错。两个 `.bat` 已在调用前自动做一次「按 UTF-8 读取 → 写成带 BOM 的临时脚本 → 运行 → 清理」，所以双击 bat 一定正常。

如果一定要单独运行脚本，先把它另存为「UTF-8 带 BOM」编码，例如在 PowerShell 里执行：

```powershell
$p = '.\Fix-LAN-Sharing.ps1'
[IO.File]::WriteAllText($p, [IO.File]::ReadAllText($p,[Text.Encoding]::UTF8), (New-Object Text.UTF8Encoding $true))
```

## 脚本到底改了什么

| # | 处理项 | 解决的问题 |
|---|--------|-----------|
| 1 | 环境体检 | 计算机名、工作组、IP、169.254 无效地址提示 |
| 2 | 创建还原点 | 出问题可一键回滚（可加 `-SkipRestorePoint` 跳过） |
| 3 | 网络位置改「专用」 | 公用网络下系统默认禁止发现和共享 |
| 4 | 修复 8 个核心服务 | Server / Workstation / 网络发现发布 / SSDP / UPnP / 打印后台 / NetBIOS Helper 等被优化软件禁用 |
| 5 | 放通防火墙规则组 | 「网络发现」「文件和打印机共享」全部规则启用，公用/专用/域三套配置都开 |
| 6 | 补端口 | 445、139、137/138、1900、3702、5353、5357、5358、135、ICMP |
| 7 | 共享策略 | 允许来宾登录、经典身份验证、空密码登录、允许匿名枚举 |
| 8 | 安全策略 | 把 Guest 从「拒绝从网络访问这台计算机」里移除（这一步是免密共享失败的隐形大坑） |
| 9 | SMB 配置 | 启用 SMB2/SMB3；兼容模式再开 SMB1、放开签名 |
| 10 | NetBIOS + 缓存 | 启用 NetBIOS over TCP/IP，刷新 DNS / ARP / NetBIOS 缓存 |
| 11 | 打印机共享 | 打印后台、`RpcAuthnLevelPrivacyEnabled=0`、放宽 Point and Print 驱动安装限制 |
| 12 | 自动共享打印机 | `-SharePrinters` 时把未共享的打印机全部设为共享（共享名自动转 ASCII） |
| 13 | 创建共享文件夹 | `-ShareFolder` 时新建目录、建共享并给 Everyone 读写权限 |
| 14 | 协议栈重置 | `-ResetNetwork` 时执行 winsock / ip reset，治顽固故障 |
| 15 | 诊断报告 | 共享列表、打印机状态、防火墙、服务状态、可选对端连通性测试 |

## 参数

```powershell
# 最常用：直接跑（免密码共享 + 全部基础修复）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-LAN-Sharing.ps1

# 老设备兼容 + 自动共享打印机 + 顺便测一下对端通不通
.\Fix-LAN-Sharing.ps1 -MaxCompatibility -SharePrinters -PeerIP 192.168.1.20

# 顺便建一个公共共享盘给所有电脑用（Everyone 读写）
.\Fix-LAN-Sharing.ps1 -ShareFolder D:\公共共享 -ShareName Share

# 只体检，不改任何设置
.\Fix-LAN-Sharing.ps1 -DiagnoseOnly

# 保持「密码保护共享」（更安全，需要输入账号密码）
.\Fix-LAN-Sharing.ps1 -NoGuest
```

| 参数 | 作用 |
|------|------|
| `-NoGuest` | 不开来宾免密，保持密码保护共享 |
| `-MaxCompatibility` | 启用 SMB1、关闭 SMB 签名要求（老设备兼容包） |
| `-SharePrinters` | 自动把本机打印机设为共享 |
| `-ResetNetwork` | 重置 winsock / TCP/IP 栈，需重启 |
| `-SkipRestorePoint` | 不建还原点，跑得更快 |
| `-DiagnoseOnly` | 只输出诊断，不做修改 |
| `-PeerIP <IP>` | 额外测试对端 ping、445、139、135 端口 |
| `-ShareFolder <路径>` | 把指定目录建成共享，Everyone 可读写（目录不存在会自动创建） |
| `-ShareName <名称>` | 配合 `-ShareFolder` 指定共享名，不填则用目录名 |

## 对应常见报错

| 报错 | 原因 | 本脚本对应处理 |
|------|------|--------------|
| 0x80070035 找不到网络路径 | 445 被拦 / 网络是公用 / Server 服务停了 | 第 3、4、5、6 步 |
| 0x80004005 未指定错误 | 系统禁止不安全的来宾登录 | 第 7、9 步 |
| 「组织的安全策略阻止未经身份验证的来宾访问」 | Win10/11 默认关来宾登录 | 第 7、9 步（AllowInsecureGuestAuth + 客户端策略） |
| 0x80070005 拒绝访问 | 权限 / 密码保护共享 / Guest 被拒 | 第 7、8 步 |
| 网络里看不到其他电脑 | 网络发现服务 + 防火墙规则 + 公用网络 | 第 3、4、5、6 步 |
| 0x0000011b 打印机报错 | Windows 补丁强制打印 RPC 加密 | 第 11 步（RpcAuthnLevelPrivacyEnabled=0） |
| 0x00000bcb 无法安装打印机驱动 | Point and Print 驱动安装限制 | 第 11 步 |
| ping 不通但共享也没开 | 对方防火墙禁 ICMP | 第 6 步放行 ICMPv4 |

## 注意事项

- **仅限可信内网**。默认开启来宾免密共享会降低本机安全性，公司外网 / 公共 Wi-Fi 环境请加 `-NoGuest`。
- 第三方安全软件（360、火绒、电脑管家、企业 EDR）会独立拦截局域网共享，脚本改不动它们，需要在它们自己的「网络防护 / 局域网共享」里放行。
- 路由器如果开了 **AP 隔离 / 访客网络**，或者两台电脑在不同网段、不同 VLAN，任何本机设置都救不了，要先在网络设备上放开。
- 公司域环境下，组策略可能覆盖本脚本的注册表设置，需要 IT 在域策略层放行。
- 日志自动存到桌面：`LAN-Fix-日期-时间.log`，排障时直接看这个文件。
- 建议两台（或多台）电脑都跑一遍，不要只修共享端。

## 文件说明

```
Fix-LAN-Sharing.ps1          主脚本（核心逻辑，可单独调用）
一键修复局域网共享.bat       双击入口，标准修复
一键修复-兼容老设备.bat      双击入口，SMB1 + 自动共享打印机
README.md                    本说明
```
