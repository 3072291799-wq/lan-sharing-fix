<#
.SYNOPSIS
    一键修复 Windows 局域网互联互通、网络发现、文件和打印机共享。

.DESCRIPTION
    适用系统：Windows 10 / Windows 11（含 24H2）/ Windows Server 2016 及以上。
    需要管理员权限（脚本会自动请求提权）。

    执行内容：
      1  环境检查（系统版本、计算机名、工作组、网卡）
      2  创建系统还原点（可跳过）
      3  网络位置切换为「专用网络」
      4  修复并启动网络发现 / 文件共享 / 打印相关系统服务
      5  打开 Windows 防火墙中「网络发现」「文件和打印机共享」全部规则
      6  补齐 SMB / NetBIOS / WSD / SSDP / mDNS / RPC / ICMP 所需端口
      7  修正共享策略：来宾访问、经典身份验证、空密码、匿名枚举
      8  修正安全策略：把 Guest 从「拒绝从网络访问」中移除
      9  配置 SMB 服务端 / 客户端（含老设备兼容包）
     10  启用 NetBIOS over TCP/IP 并刷新 DNS / ARP / NetBIOS 缓存
     11  修复打印机共享：打印后台、RPC 隐私级别、Point and Print 驱动限制
     12  按需自动共享本机打印机（-SharePrinters）
     13  按需创建共享文件夹并放开 Everyone 读写（-ShareFolder）
     14  可选：重置网络协议栈（-ResetNetwork，重启后生效）
     15  输出诊断报告，日志保存到桌面

.PARAMETER NoGuest
    不开启来宾（Guest）免密访问，保持「密码保护共享」。

.PARAMETER MaxCompatibility
    老设备兼容包：启用 SMB1、关闭 SMB 签名要求。
    适用于老 NAS、老打印机、Windows 7 / XP、部分网络扫描仪。

.PARAMETER SharePrinters
    把本机所有未共享的打印机自动设为共享（共享名自动生成 ASCII 名称）。

.PARAMETER ResetNetwork
    执行 winsock / ip 重置，修复顽固的协议栈故障。执行后需要重启。

.PARAMETER SkipRestorePoint
    跳过创建系统还原点（速度更快）。

.PARAMETER DiagnoseOnly
    只输出诊断信息，不做任何修改。

.PARAMETER PeerIP
    可选：填写对端电脑或打印服务器的 IP，额外测试连通性（ICMP + 445/139/135 端口）。

.PARAMETER ShareFolder
    可选：把一个目录建成共享（不存在会自动创建），并授予 Everyone 读写权限。

.PARAMETER ShareName
    配合 -ShareFolder 使用的共享名，不填则取目录名。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-LAN-Sharing.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-LAN-Sharing.ps1 -MaxCompatibility -SharePrinters -PeerIP 192.168.1.20

.NOTES
    仅用于可信内网。开启来宾免密共享会降低本机安全性，公网 / 不可信网络请勿使用。
#>
[CmdletBinding()]
param(
    [switch]$NoGuest,
    [switch]$MaxCompatibility,
    [switch]$SharePrinters,
    [switch]$ResetNetwork,
    [switch]$SkipRestorePoint,
    [switch]$DiagnoseOnly,
    [string]$PeerIP,
    [string]$ShareFolder,
    [string]$ShareName
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:StepIndex = 0
$script:OkCount   = 0
$script:FailCount = 0
$script:Issues    = New-Object System.Collections.ArrayList
$script:NeedReboot = $false

$desktop = [Environment]::GetFolderPath('Desktop')
if (-not (Test-Path -LiteralPath $desktop)) { $desktop = $env:TEMP }
$script:LogPath = Join-Path $desktop ('LAN-Fix-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))

# ============================================================
# 输出工具
# ============================================================
function Write-Log {
    param([string]$Text)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0:HH:mm:ss}  {1}' -f @((Get-Date), $Text)) -Encoding UTF8 } catch { }
}

function Write-Head {
    param([string]$Text)
    $script:StepIndex++
    $line = '[{0}] {1}' -f @($script:StepIndex, $Text)
    Write-Host ''
    Write-Host $line -ForegroundColor Cyan
    Write-Log $line
}

function Write-Item {
    param([string]$Text, [ValidateSet('OK', 'WARN', 'FAIL', 'INFO')][string]$Level = 'OK')
    switch ($Level) {
        'OK'   { $prefix = '  [OK]  '; $color = 'Green' }
        'WARN' { $prefix = '  [!!]  '; $color = 'Yellow' }
        'FAIL' { $prefix = '  [XX]  '; $color = 'Red' }
        default { $prefix = '  [--]  '; $color = 'Gray' }
    }
    Write-Host ($prefix + $Text) -ForegroundColor $color
    Write-Log ($prefix + $Text)
}

function Invoke-Step {
    param([string]$Title, [scriptblock]$Body)
    Write-Head $Title
    try {
        & $Body
        $script:OkCount++
    }
    catch {
        $script:FailCount++
        $msg = $_.Exception.Message
        Write-Item $msg 'FAIL'
        [void]$script:Issues.Add(('{0}：{1}' -f @($Title, $msg)))
    }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ============================================================
# 提权
# ============================================================
if (-not (Test-IsAdmin)) {
    Write-Host '正在请求管理员权限，请在弹窗中点击「是」...' -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [switch] -and $v.IsPresent) { $argList += ('-{0}' -f $k) }
        elseif ($v -is [string] -and $v) { $argList += ('-{0}' -f $k); $argList += ('"{0}"' -f $v) }
    }
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs
    }
    catch {
        Write-Host '提权失败。请右键点击脚本 / 批处理文件，选择「以管理员身份运行」。' -ForegroundColor Red
        Read-Host '按回车键退出'
    }
    return
}

# ============================================================
# 横幅
# ============================================================
Write-Host ''
Write-Host '  ==========================================================' -ForegroundColor DarkCyan
Write-Host '    局域网互联互通 · 网络发现 · 打印机共享   一键修复' -ForegroundColor White
Write-Host '    Windows 10 / 11 / Server   |   需管理员权限' -ForegroundColor DarkGray
Write-Host '  ==========================================================' -ForegroundColor DarkCyan
Write-Host ('  日志：' + $script:LogPath) -ForegroundColor DarkGray
$paramLog = '参数：NoGuest={0} MaxCompatibility={1} SharePrinters={2} ResetNetwork={3} DiagnoseOnly={4} PeerIP={5}' -f @(
    $NoGuest.IsPresent, $MaxCompatibility.IsPresent, $SharePrinters.IsPresent,
    $ResetNetwork.IsPresent, $DiagnoseOnly.IsPresent, $PeerIP)
Write-Log $paramLog

# ============================================================
# 1. 环境检查
# ============================================================
Invoke-Step '环境检查' {
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    Write-Item ('系统：{0}（{1}）' -f @($os.Caption, $os.Version)) 'INFO'
    Write-Item ('计算机名：{0}    PowerShell {1}' -f @($cs.Name, $PSVersionTable.PSVersion)) 'INFO'
    if ($cs.PartOfDomain) { Write-Item ('域：{0}' -f $cs.Domain) 'INFO' }
    else { Write-Item ('工作组：{0}（同一局域网内所有电脑建议使用同一工作组）' -f $cs.Workgroup) 'INFO' }

    $nics = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up'
    foreach ($n in $nics) {
        $ip = Get-NetIPAddress -InterfaceIndex $n.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if ($ip) { Write-Item ('网卡：{0}  IP {1}/{2}' -f @($n.Name, $ip.IPAddress, $ip.PrefixLength)) 'INFO' }
        else { Write-Item ('网卡：{0} 未获取到有效 IPv4（检查网线 / Wi-Fi / DHCP）' -f $n.Name) 'WARN' }
    }
    $apipa = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -like '169.254.*' }
    if ($apipa) { Write-Item '存在 169.254.x.x 地址：说明未能从路由器获取 IP，请先修复物理网络或 DHCP' 'WARN' }
}

# ============================================================
# 2. 系统还原点
# ============================================================
if (-not $DiagnoseOnly -and -not $SkipRestorePoint) {
    Invoke-Step '创建系统还原点（可跳过）' {
        try {
            Enable-ComputerRestore -Drive ($env:SystemDrive + '\') -ErrorAction Stop
        } catch { }
        try {
            Checkpoint-Computer -Description 'LAN Sharing Fix' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
            Write-Item '已创建还原点：LAN Sharing Fix' 'OK'
        }
        catch {
            Write-Item ('跳过还原点：' + $_.Exception.Message) 'WARN'
        }
    }
}

# ============================================================
# 3. 网络位置 -> 专用
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '将网络位置设为「专用网络」' {
        $profiles = Get-NetConnectionProfile -ErrorAction SilentlyContinue
        if (-not $profiles) { Write-Item '未检测到网络连接配置文件' 'WARN'; return }
        foreach ($p in $profiles) {
            if ($p.NetworkCategory -eq 'DomainAuthenticated') {
                Write-Item ('{0}：域网络，保持不变' -f $p.Name) 'INFO'
                continue
            }
            if ($p.NetworkCategory -ne 'Private') {
                try {
                    Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private -ErrorAction Stop
                    Write-Item ('{0}：公用 -> 专用' -f $p.Name) 'OK'
                }
                catch { Write-Item ('{0}：切换失败 - {1}' -f @($p.Name, $_.Exception.Message)) 'WARN' }
            }
            else { Write-Item ('{0}：已是专用网络' -f $p.Name) 'OK' }
        }
    }
}

# ============================================================
# 4. 系统服务
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '修复网络发现 / 文件共享 / 打印相关服务' {
        $specs = @(
            @{ Name = 'LanmanWorkstation'; Startup = 'Automatic' },
            @{ Name = 'LanmanServer';      Startup = 'Automatic' },
            @{ Name = 'RpcSs';             Startup = 'Automatic' },
            @{ Name = 'RpcEptMapper';      Startup = 'Automatic' },
            @{ Name = 'Dnscache';          Startup = 'Automatic' },
            @{ Name = 'NlaSvc';            Startup = 'Automatic' },
            @{ Name = 'lmhosts';           Startup = 'Automatic' },
            @{ Name = 'fdPHost';           Startup = 'Automatic' },
            @{ Name = 'FDResPub';          Startup = 'Automatic' },
            @{ Name = 'SSDPSRV';           Startup = 'Automatic' },
            @{ Name = 'upnphost';          Startup = 'Automatic' },
            @{ Name = 'Spooler';           Startup = 'Automatic' },
            @{ Name = 'DeviceAssociationService'; Startup = 'Manual' },
            @{ Name = 'Browser';           Startup = 'Automatic' }
        )

        foreach ($s in $specs) {
            $svc = Get-Service -Name $s.Name -ErrorAction SilentlyContinue
            if (-not $svc) { Write-Item ('服务不存在，已跳过：' + $s.Name) 'INFO'; continue }
            try { Set-Service -Name $s.Name -StartupType $s.Startup -ErrorAction Stop } catch { }
        }

        # 按依赖顺序启动
        foreach ($s in $specs) {
            $svc = Get-Service -Name $s.Name -ErrorAction SilentlyContinue
            if (-not $svc) { continue }
            if ($svc.Status -ne 'Running') {
                try {
                    Start-Service -Name $s.Name -ErrorAction Stop
                    Write-Item ('已启动：{0}' -f $s.Name) 'OK'
                }
                catch { Write-Item ('启动失败：{0} - {1}' -f @($s.Name, $_.Exception.Message)) 'WARN' }
            }
            else { Write-Item ('运行中：{0}' -f $s.Name) 'OK' }
        }
    }
}

# ============================================================
# 5. 防火墙规则组
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '放通防火墙「网络发现」「文件和打印机共享」规则' {
        foreach ($prof in @('Domain', 'Private', 'Public')) {
            try {
                $p = Get-NetFirewallProfile -Name $prof -ErrorAction Stop
                if ($p.Enabled -eq 'False') {
                    Set-NetFirewallProfile -Name $prof -Enabled True -ErrorAction Stop
                    Write-Item ('防火墙 {0} 配置已开启（此前被关闭）' -f $prof) 'WARN'
                }
            } catch { }
        }

        $groupNames = @('File and Printer Sharing', 'Network Discovery', '文件和打印机共享', '网络发现')
        $rules = Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -match '^(FPS-|NETDIS-|WSD-|SSDP-|mDNS-)') -or
            ($groupNames -contains $_.DisplayGroup) -or
            ($_.DisplayName -match '网络发现|文件和打印机共享')
        }
        if (-not $rules) { Write-Item '未找到相关防火墙规则，改用第 6 步的端口规则' 'WARN'; return }

        $enabled = 0
        foreach ($r in $rules) {
            if ($r.Enabled -ne 'True') {
                try { $r | Enable-NetFirewallRule -ErrorAction Stop; $enabled++ } catch { }
            }
        }
        Write-Item ('匹配规则 {0} 条，新启用 {1} 条' -f @($rules.Count, $enabled)) 'OK'
    }
}

# ============================================================
# 6. 端口与协议放行（幂等）
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '放行 SMB / NetBIOS / WSD / SSDP / mDNS / RPC / ICMP 端口' {
        $portRules = @(
            @{ Name = 'LANFix-SMB-TCP';        Proto = 'TCP'; Ports = @(139, 445);         Desc = 'SMB 文件共享' },
            @{ Name = 'LANFix-NetBIOS-UDP';    Proto = 'UDP'; Ports = @(137, 138);         Desc = 'NetBIOS 名称 / 浏览' },
            @{ Name = 'LANFix-Discovery-UDP';  Proto = 'UDP'; Ports = @(1900, 3702, 5353); Desc = 'SSDP / WS-Discovery / mDNS' },
            @{ Name = 'LANFix-WSD-TCP';        Proto = 'TCP'; Ports = @(5357, 5358);       Desc = 'WSD 设备发现' },
            @{ Name = 'LANFix-RPC-TCP';        Proto = 'TCP'; Ports = @(135);              Desc = 'RPC 端点映射（打印共享必需）' },
            @{ Name = 'LANFix-Spooler-RPC';    Proto = 'TCP'; Ports = @(49152);           Desc = '打印后台 RPC 动态端口兜底' }
        )
        foreach ($r in $portRules) {
            try {
                Get-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
                New-NetFirewallRule -Name $r.Name -DisplayName ('LAN Fix - ' + $r.Desc) -Direction Inbound `
                    -Action Allow -Protocol $r.Proto -LocalPort ([UInt16[]]$r.Ports) -Profile Any -Enabled True -ErrorAction Stop | Out-Null
                Write-Item ($r.Desc + ' 已放行') 'OK'
            }
            catch { Write-Item ($r.Desc + ' 放行失败：' + $_.Exception.Message) 'WARN' }
        }

        try {
            Get-NetFirewallRule -Name 'LANFix-ICMPv4' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
            New-NetFirewallRule -Name 'LANFix-ICMPv4' -DisplayName 'LAN Fix - ICMPv4 Echo Request' -Direction Inbound `
                -Action Allow -Protocol ICMPv4 -IcmpType 8 -Profile Any -Enabled True -ErrorAction Stop | Out-Null
            Write-Item 'ICMP（允许对方 ping 通本机）已放行' 'OK'
        }
        catch { Write-Item ('ICMP 放行失败：' + $_.Exception.Message) 'WARN' }
    }
}

# ============================================================
# 7. 共享相关注册表策略
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '修正共享策略（来宾登录 / 经典验证 / 空密码 / 匿名枚举）' {
        $ops = @(
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'; Name = 'LimitBlankPasswordUse'; Value = 0 },
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'; Name = 'ForceGuest';            Value = 0 },
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'; Name = 'RestrictAnonymous';     Value = 0 },
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'; Name = 'RestrictAnonymousSAM';  Value = 1 },
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters'; Name = 'RestrictNullSessAccess'; Value = 0 },
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters'; Name = 'AllowInsecureGuestAuth'; Value = 1 },
            @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'; Name = 'LocalAccountTokenFilterPolicy'; Value = 1 }
        )
        foreach ($o in $ops) {
            try {
                if (-not (Test-Path $o.Path)) { New-Item -Path $o.Path -Force | Out-Null }
                Set-ItemProperty -Path $o.Path -Name $o.Name -Value $o.Value -Type DWord -ErrorAction Stop
                Write-Item ('{0} = {1}' -f @($o.Name, $o.Value)) 'OK'
            }
            catch { Write-Item ('{0} 设置失败：{1}' -f @($o.Name, $_.Exception.Message)) 'WARN' }
        }

        if (-not $NoGuest) {
            $guest = Get-LocalUser -Name 'Guest' -ErrorAction SilentlyContinue
            if ($guest) {
                if (-not $guest.Enabled) {
                    try { Enable-LocalUser -Name 'Guest' -ErrorAction Stop; Write-Item '已启用 Guest 来宾账户（免密共享）' 'OK' }
                    catch { Write-Item ('启用 Guest 失败：' + $_.Exception.Message) 'WARN' }
                }
                else { Write-Item 'Guest 来宾账户已启用' 'OK' }
            }
            else { Write-Item '系统未内置 Guest 账户（部分精简系统），跳过' 'WARN' }
        }
        else { Write-Item '按参数要求保持「密码保护共享」' 'INFO' }
    }
}

# ============================================================
# 8. 安全策略：Guest 网络访问权限
# ============================================================
if (-not $DiagnoseOnly -and -not $NoGuest) {
    Invoke-Step '修正安全策略：允许 Guest 从网络访问本机' {
        $inf = Join-Path $env:TEMP 'lanfix_secpol.inf'
        $sdb = Join-Path $env:TEMP 'lanfix_secpol.sdb'
        Remove-Item -LiteralPath $inf, $sdb -Force -ErrorAction SilentlyContinue

        & secedit.exe /export /cfg $inf /areas SECURITYPOLICY 2>&1 | Out-Null
        if (-not (Test-Path -LiteralPath $inf)) { throw '无法导出本地安全策略（secedit 失败）' }

        $guestSid = '*S-1-5-32-546'
        $content  = Get-Content -LiteralPath $inf -Encoding Unicode
        $changed  = $false
        $newLines = New-Object System.Collections.ArrayList

        foreach ($line in $content) {
            if ($line -match '^SeDenyNetworkLogonRight\s*=') {
                $vals = ($line -split '=', 2)[1].Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                if ($vals -contains $guestSid) {
                    $vals = @($vals | Where-Object { $_ -ne $guestSid })
                    $changed = $true
                }
                [void]$newLines.Add('SeDenyNetworkLogonRight = ' + ($vals -join ','))
            }
            elseif ($line -match '^SeNetworkLogonRight\s*=') {
                $vals = ($line -split '=', 2)[1].Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
                if ($vals -notcontains $guestSid) {
                    $vals = @($vals) + $guestSid
                    $changed = $true
                }
                [void]$newLines.Add('SeNetworkLogonRight = ' + ($vals -join ','))
            }
            else { [void]$newLines.Add($line) }
        }

        if (-not $changed) {
            Write-Item '安全策略已是允许状态，无需修改' 'OK'
            return
        }

        $newLines | Set-Content -LiteralPath $inf -Encoding Unicode
        & secedit.exe /configure /db $sdb /cfg $inf /areas SECURITYPOLICY /quiet 2>&1 | Out-Null
        Write-Item '已将 Guest 从「拒绝从网络访问」移除，并加入「从网络访问」' 'OK'
    }
}

# ============================================================
# 9. SMB 服务端 / 客户端
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '配置 SMB 服务（SMB2/SMB3，兼容包按需启用 SMB1）' {
        try {
            Set-SmbServerConfiguration -EnableSMB2Protocol $true -Force -Confirm:$false -ErrorAction Stop
            Write-Item 'SMB2 / SMB3 已启用' 'OK'
        } catch { Write-Item ('SMB2 设置失败：' + $_.Exception.Message) 'WARN' }

        try {
            Set-SmbClientConfiguration -EnableInsecureGuestLogons $true -Force -Confirm:$false -ErrorAction Stop
            Write-Item '客户端已允许「不安全的来宾登录」' 'OK'
        } catch { Write-Item ('来宾登录策略设置失败：' + $_.Exception.Message) 'WARN' }

        if ($MaxCompatibility) {
            try {
                $f = Get-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -ErrorAction Stop
                if ($f.State -ne 'Enabled') {
                    Enable-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -All -NoRestart -ErrorAction Stop | Out-Null
                    $script:NeedReboot = $true
                    Write-Item 'SMB1 协议组件已安装（重启后生效）' 'OK'
                }
                else { Write-Item 'SMB1 协议组件已启用' 'OK' }
            } catch { Write-Item ('SMB1 组件安装失败：' + $_.Exception.Message) 'WARN' }

            try { Set-SmbServerConfiguration -EnableSMB1Protocol $true -Force -Confirm:$false -ErrorAction Stop
                  Write-Item '服务端 SMB1 已开启（兼容老设备）' 'OK' } catch { }
            try { Set-SmbClientConfiguration -RequireSecuritySignature $false -Force -Confirm:$false -ErrorAction Stop
                  Write-Item '客户端 SMB 签名要求已关闭（24H2 连老设备必需）' 'OK' } catch { }
            try { Set-SmbServerConfiguration -RequireSecuritySignature $false -Force -Confirm:$false -ErrorAction Stop } catch { }
        }
        else {
            Write-Item '未启用 SMB1（老设备连不上时请用「兼容老设备」版脚本）' 'INFO'
        }
    }
}

# ============================================================
# 10. NetBIOS + 缓存刷新
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '启用 NetBIOS over TCP/IP 并刷新缓存' {
        $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces'
        $count = 0
        Get-ChildItem -Path $key -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                Set-ItemProperty -Path $_.PSPath -Name 'NetbiosOptions' -Value 1 -Type DWord -ErrorAction Stop
                $count++
            } catch { }
        }
        Write-Item ('已在 {0} 个网卡接口上启用 NetBIOS' -f $count) 'OK'

        & ipconfig.exe /flushdns 2>&1 | Out-Null
        Write-Item 'DNS 缓存已刷新' 'OK'
        & arp.exe -d * 2>&1 | Out-Null
        Write-Item 'ARP 缓存已清理' 'OK'
        & nbtstat.exe -R 2>&1 | Out-Null
        Write-Item 'NetBIOS 名称缓存已重载' 'OK'
    }
}

# ============================================================
# 11. 打印机共享
# ============================================================
if (-not $DiagnoseOnly) {
    Invoke-Step '修复打印机共享（打印后台 / RPC 隐私级别 / 驱动安装限制）' {
        $printOps = @(
            @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print'; Name = 'RpcAuthnLevelPrivacyEnabled'; Value = 0 },
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\PointAndPrint'; Name = 'RestrictDriverInstallationToAdministrators'; Value = 0 },
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\PointAndPrint'; Name = 'TrustedServers'; Value = 1 },
            @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Printers\PointAndPrint'; Name = 'Restricted'; Value = 0 }
        )
        foreach ($o in $printOps) {
            try {
                if (-not (Test-Path $o.Path)) { New-Item -Path $o.Path -Force | Out-Null }
                Set-ItemProperty -Path $o.Path -Name $o.Name -Value $o.Value -Type DWord -ErrorAction Stop
                Write-Item ('{0} = {1}' -f @($o.Name, $o.Value)) 'OK'
            }
            catch { Write-Item ('{0} 设置失败：{1}' -f @($o.Name, $_.Exception.Message)) 'WARN' }
        }

        $spooler = Get-Service Spooler -ErrorAction SilentlyContinue
        if ($spooler) {
            try {
                if ($spooler.Status -ne 'Running') { Start-Service Spooler -ErrorAction Stop }
                Write-Item ('打印后台 Spooler：' + (Get-Service Spooler).Status) 'OK'
            } catch { Write-Item ('启动 Spooler 失败：' + $_.Exception.Message) 'WARN' }
        }
        Write-Item '提示：共享端还需在「打印机属性 - 共享」里勾选共享，脚本 12 步可自动完成' 'INFO'
    }
}

# ============================================================
# 12. 自动共享打印机
# ============================================================
if (-not $DiagnoseOnly -and $SharePrinters) {
    Invoke-Step '自动共享本机打印机' {
        $printers = Get-Printer -ErrorAction SilentlyContinue
        if (-not $printers) { Write-Item '本机未安装打印机' 'WARN'; return }

        $usedNames = @()
        $usedNames += (Get-SmbShare -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $usedNames += ($printers | Where-Object { $_.Shared } | Select-Object -ExpandProperty ShareName)
        $i = 0

        foreach ($p in $printers) {
            $i++
            if ($p.Shared) { Write-Item ('已共享：{0} -> \\{1}\{2}' -f @($p.Name, $env:COMPUTERNAME, $p.ShareName)) 'OK'; continue }

            $shareName = ($p.Name -replace '[\\/:*?"<>|\s]', '_')
            if ($shareName -match '[^\x20-\x7E]') { $shareName = 'Printer' + $i }
            if ($shareName.Length -gt 60) { $shareName = $shareName.Substring(0, 60) }
            $base = $shareName; $n = 1
            while ($usedNames -contains $shareName) { $shareName = $base + '_' + $n; $n++ }

            try {
                Set-Printer -Name $p.Name -Shared $true -ShareName $shareName -ErrorAction Stop
                $usedNames += $shareName
                Write-Item ('已共享：{0} -> \\{1}\{2}' -f @($p.Name, $env:COMPUTERNAME, $shareName)) 'OK'
            }
            catch { Write-Item ('共享失败：{0} - {1}' -f @($p.Name, $_.Exception.Message)) 'WARN' }
        }
    }
}

# ============================================================
# 13. 创建共享文件夹（可选）
# ============================================================
if (-not $DiagnoseOnly -and $ShareFolder) {
    Invoke-Step ('创建共享文件夹：' + $ShareFolder) {
        if (-not (Test-Path -LiteralPath $ShareFolder)) {
            New-Item -ItemType Directory -Path $ShareFolder -Force -ErrorAction Stop | Out-Null
            Write-Item ('已创建目录：' + $ShareFolder) 'OK'
        }

        $name = $ShareName
        if (-not $name) { $name = Split-Path -Leaf $ShareFolder }
        $name = ($name -replace '[\\/:*?"<>|\s]', '_')
        if ($name.Length -gt 60) { $name = $name.Substring(0, 60) }

        if (Get-SmbShare -Name $name -ErrorAction SilentlyContinue) {
            Write-Item ('同名共享已存在：\\{0}\{1}' -f @($env:COMPUTERNAME, $name)) 'INFO'
        }
        else {
            try {
                New-SmbShare -Name $name -Path $ShareFolder -FullAccess 'Everyone' -ErrorAction Stop | Out-Null
                Write-Item ('已创建共享：\\{0}\{1}  ->  {2}' -f @($env:COMPUTERNAME, $name, $ShareFolder)) 'OK'
            }
            catch { Write-Item ('创建共享失败：' + $_.Exception.Message) 'WARN' }
        }

        try {
            & icacls.exe $ShareFolder /grant '*S-1-1-0:(OI)(CI)F' /T /C 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Item 'NTFS 权限已放开给 Everyone（可读可写）' 'OK' }
            else { Write-Item 'NTFS 权限未完全放开，可在文件夹「安全」选项卡手动添加 Everyone' 'WARN' }
        }
        catch { }
    }
}

# ============================================================
# 14. 网络协议栈重置（可选）
# ============================================================
if (-not $DiagnoseOnly -and $ResetNetwork) {
    Invoke-Step '重置网络协议栈（winsock / ip）' {
        & netsh.exe winsock reset 2>&1 | Out-Null
        Write-Item 'Winsock 已重置' 'OK'
        & netsh.exe int ip reset 2>&1 | Out-Null
        Write-Item 'TCP/IP 栈已重置' 'OK'
        $script:NeedReboot = $true
    }
}

# ============================================================
# 15. 诊断报告
# ============================================================
Write-Head '诊断报告'
Write-Host ''

$cs = Get-CimInstance Win32_ComputerSystem
Write-Item ('计算机名：{0}   工作组/域：{1}' -f @($cs.Name, $(if ($cs.PartOfDomain) { $cs.Domain } else { $cs.Workgroup }))) 'INFO'

Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4Address } | ForEach-Object {
    $gw = ($_.IPv4DefaultGateway | Select-Object -First 1).NextHop
    Write-Item ('{0}  IP {1}  网关 {2}' -f @($_.InterfaceAlias, ($_.IPv4Address.IPAddress -join ', '), $gw)) 'INFO'
}

$smb = Get-SmbServerConfiguration -ErrorAction SilentlyContinue
if ($smb) {
    Write-Item ('SMB1={0}  SMB2={1}  需要签名={2}' -f @($smb.EnableSMB1Protocol, $smb.EnableSMB2Protocol, $smb.RequireSecuritySignature)) 'INFO'
}

$shares = Get-SmbShare -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*$' }
if ($shares) {
    foreach ($s in $shares) { Write-Item ('共享：\\{0}\{1}  ({2})' -f @($env:COMPUTERNAME, $s.Name, $s.Path)) 'INFO' }
}
else { Write-Item '本机没有对外共享文件夹（可右键文件夹 - 属性 - 共享 添加）' 'WARN' }

$printers = Get-Printer -ErrorAction SilentlyContinue
if ($printers) {
    foreach ($p in $printers) {
        $state = if ($p.Shared) { '共享为 ' + $p.ShareName } else { '未共享' }
        Write-Item ('打印机：{0}  [{1}]  端口 {2}' -f @($p.Name, $state, $p.PortName)) 'INFO'
    }
}
else { Write-Item '本机未安装打印机' 'WARN' }

$profState = Get-NetFirewallProfile -ErrorAction SilentlyContinue | ForEach-Object { '{0}={1}' -f @($_.Name, $_.Enabled) }
Write-Item ('防火墙：' + ($profState -join '  ')) 'INFO'

foreach ($name in @('LanmanServer', 'LanmanWorkstation', 'FDResPub', 'fdPHost', 'SSDPSRV', 'upnphost', 'Spooler', 'lmhosts')) {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($svc) {
        $lvl = 'INFO'; if ($svc.Status -ne 'Running') { $lvl = 'WARN' }
        Write-Item ('服务 {0}：{1} / {2}' -f @($name, $svc.Status, $svc.StartType)) $lvl
    }
}

if ($PeerIP) {
    Write-Head ('连通性测试 -> ' + $PeerIP)
    $ping = Test-Connection -ComputerName $PeerIP -Count 2 -Quiet -ErrorAction SilentlyContinue
    Write-Item ('ICMP ping：' + $(if ($ping) { '通' } else { '不通（可能是对方禁 ping，不代表共享不可用）' })) $(if ($ping) { 'OK' } else { 'WARN' })
    foreach ($port in @(445, 139, 135)) {
        $r = Test-NetConnection -ComputerName $PeerIP -Port $port -WarningAction SilentlyContinue -ErrorAction SilentlyContinue
        $ok = $false; if ($r) { $ok = [bool]$r.TcpTestSucceeded }
        Write-Item ('TCP {0}：{1}' -f @($port, $(if ($ok) { '通' } else { '不通' }))) $(if ($ok) { 'OK' } else { 'WARN' })
    }
}

# ============================================================
# 汇总
# ============================================================
Write-Host ''
Write-Host '  ----------------------------------------------------------' -ForegroundColor DarkCyan
if ($DiagnoseOnly) {
    Write-Host '  诊断完成（仅体检，未修改任何设置）' -ForegroundColor Green
}
else {
    Write-Host ('  完成 {0} 项，失败 {1} 项' -f @($script:OkCount, $script:FailCount)) -ForegroundColor Green
}
if ($script:Issues.Count -gt 0) {
    Write-Host '  需要留意：' -ForegroundColor Yellow
    foreach ($i in $script:Issues) { Write-Host ('   - ' + $i) -ForegroundColor Yellow }
}
if ($script:NeedReboot) {
    Write-Host ''
    Write-Host '  ** 部分修改需要重启后生效，请重启电脑 **' -ForegroundColor Magenta
}
Write-Host ('  日志：' + $script:LogPath) -ForegroundColor DarkGray
Write-Host ''
Write-Host '  验证方法：' -ForegroundColor White
Write-Host '   1) 本机：在资源管理器地址栏输入 \\本机IP ，能看到共享文件夹即正常' -ForegroundColor Gray
Write-Host '   2) 对端：输入 \\本机IP 或 \\本机计算机名 ，能打开共享即正常' -ForegroundColor Gray
Write-Host '   3) 打印机：控制面板 / 设置 - 打印机和扫描仪 - 添加打印机 - 按名称选择，' -ForegroundColor Gray
Write-Host '      输入 \\共享电脑IP\共享打印机名' -ForegroundColor Gray
Write-Host ''
Write-Log ('结束：完成 {0} 项，失败 {1} 项，需重启={2}' -f @($script:OkCount, $script:FailCount, $script:NeedReboot))
