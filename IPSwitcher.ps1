<#
.SYNOPSIS
    本机 IPv4 配置（IP / 子网掩码 / 网关 / DNS）查看与修改工具，内置网络测试功能。

.DESCRIPTION
    - 图形界面列出本机所有网卡，显示当前 IP、掩码、网关、DNS、DHCP 状态。
    - 支持「自动获取 (DHCP)」与「手动设置 (静态)」两种模式，点「应用并保存」立即生效。
    - 应用前自动备份上一次配置，可一键恢复。
    - 内置 Ping、路由跟踪、端口探测、DNS 解析、路由表、邻居表、全部配置查看。

.NOTES
    需要管理员权限运行；脚本会自动请求提权（UAC）。
    适用环境：Windows 10 / 11 + Windows PowerShell 5.1 及以上。
#>

[CmdletBinding()]
param(
    [switch]$SelfTest
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Core

$ErrorActionPreference = 'Stop'

# 因为窗口是以隐藏方式启动的，未捕获的异常不会有任何可见输出，这里统一落盘 + 弹框
function Write-FatalLog {
    param([string]$Text)
    try {
        $p = Join-Path $env:TEMP 'IPSwitcher_error.log'
        Add-Content -LiteralPath $p -Value ("[" + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + "] " + $Text) -Encoding UTF8
    }
    catch { }
}

trap {
    $msg = $_.Exception.Message
    Write-FatalLog ($msg + "`r`n" + $_.InvocationInfo.PositionMessage)
    try {
        [void][System.Windows.Forms.MessageBox]::Show(($msg + "`r`n`r`n详细信息已写入：`r`n" + (Join-Path $env:TEMP 'IPSwitcher_error.log')), 'IP 配置工具启动失败', 'OK', 'Error')
    }
    catch { }
    exit 1
}

# ============================================================
# 1. 管理员权限（自动提权）
# ============================================================
function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $SelfTest -and -not (Test-IsAdmin)) {
    if ($PSCommandPath) {
        $argList = @(
            '-NoProfile'
            '-ExecutionPolicy'; 'Bypass'
            '-STA'
            '-WindowStyle'; 'Hidden'
            '-File'
            ('"{0}"' -f $PSCommandPath)
        )
        try {
            Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs | Out-Null
        }
        catch {
            [void][System.Windows.Forms.MessageBox]::Show("修改 IP 配置需要管理员权限。`r`n请右键脚本 / 启动器，选择「以管理员身份运行」。", '权限不足', 'OK', 'Warning')
        }
    }
    exit
}

# 高 DPI 适配
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
}
'@ -ErrorAction Stop
    [void][DpiHelper]::SetProcessDPIAware()
}
catch { }

# 原生程序（netsh / ipconfig）输出按系统 ANSI 代码页解码，避免出现乱码
$script:ConsoleEncodingFixed = $false
try {
    $acp = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\CodePage' -Name ACP -ErrorAction Stop).ACP
    [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding([int]$acp)
    $script:ConsoleEncodingFixed = $true
}
catch {
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(936)
        $script:ConsoleEncodingFixed = $true
    }
    catch { }
}

# ============================================================
# 2. 通用工具函数
# ============================================================
function Test-IPv4 {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $ip = [System.Net.IPAddress]::Any
    if (-not [System.Net.IPAddress]::TryParse($Text.Trim(), [ref]$ip)) { return $false }
    return ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork)
}

function Convert-MaskToPrefix {
    param([string]$Mask)
    if (-not (Test-IPv4 $Mask)) { return -1 }
    $bits = ''
    foreach ($b in ([System.Net.IPAddress]::Parse($Mask)).GetAddressBytes()) {
        $bits += [Convert]::ToString($b, 2).PadLeft(8, '0')
    }
    if ($bits -notmatch '^1*0*$') { return -1 }
    return ($bits.ToCharArray() | Where-Object { $_ -eq '1' }).Count
}

function Convert-PrefixToMask {
    param([int]$Prefix)
    if ($Prefix -lt 0 -or $Prefix -gt 32) { return '' }
    $bits = ('1' * $Prefix).PadRight(32, '0')
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 4; $i++) {
        if ($i -gt 0) { [void]$sb.Append('.') }
        [void]$sb.Append([Convert]::ToInt32($bits.Substring($i * 8, 8), 2))
    }
    return $sb.ToString()
}

function Test-InSubnet {
    param([string]$Ip, [string]$Mask, [string]$Gateway)
    $i = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    $m = ([System.Net.IPAddress]::Parse($Mask)).GetAddressBytes()
    $g = ([System.Net.IPAddress]::Parse($Gateway)).GetAddressBytes()
    for ($k = 0; $k -lt 4; $k++) {
        if (($i[$k] -band $m[$k]) -ne ($g[$k] -band $m[$k])) { return $false }
    }
    return $true
}

function Get-StatusText {
    param([string]$Status)
    switch ($Status) {
        'Up' { return '已连接' }
        'Disconnected' { return '未连接' }
        'Disabled' { return '已禁用' }
        'NotPresent' { return '不存在' }
        default { return $Status }
    }
}

function Get-AdapterInfo {
    $result = New-Object System.Collections.ArrayList
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    foreach ($a in $adapters) {
        if ($a.Status -eq 'NotPresent') { continue }
        $idx = $a.ifIndex

        $ipAll = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue)
        $ipMain = $ipAll | Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if (-not $ipMain) { $ipMain = $ipAll | Select-Object -First 1 }

        $dhcpState = 'Disabled'
        try {
            $ipif = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ipif) { $dhcpState = [string]$ipif.Dhcp }
        }
        catch { }

        $gw = ''
        try {
            $route = Get-NetRoute -InterfaceIndex $idx -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
                Sort-Object -Property RouteMetric | Select-Object -First 1
            if ($route) { $gw = [string]$route.NextHop }
        }
        catch { }

        $dnsList = @()
        try {
            $dnsList = @((Get-DnsClientServerAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
        }
        catch { }
        $dnsList = @($dnsList | Where-Object { $_ })

        $ipText = ''
        $prefix = 0
        $mask = ''
        if ($ipMain) {
            $ipText = [string]$ipMain.IPAddress
            $prefix = [int]$ipMain.PrefixLength
            $mask = Convert-PrefixToMask -Prefix $prefix
        }

        $speed = ''
        if ($a.LinkSpeed) { $speed = [string]$a.LinkSpeed }

        [void]$result.Add([pscustomobject]@{
            Index     = $idx
            Name      = $a.Name
            Desc      = $a.InterfaceDescription
            Status    = [string]$a.Status
            StatusTxt = (Get-StatusText ([string]$a.Status))
            Speed     = $speed
            Mac       = [string]$a.MacAddress
            Dhcp      = ($dhcpState -eq 'Enabled')
            DhcpState = $dhcpState
            IPAddress = $ipText
            Prefix    = $prefix
            Mask      = $mask
            Gateway   = $gw
            Dns       = $dnsList
        })
    }
    return $result
}

# ============================================================
# 3. 网络测试实现（.NET 原生，避免中文控制台编码问题）
# ============================================================
function Resolve-Target {
    param([string]$Target)
    if ([string]::IsNullOrWhiteSpace($Target)) { return $null }
    $t = $Target.Trim()
    $ip = [System.Net.IPAddress]::Any
    if ([System.Net.IPAddress]::TryParse($t, [ref]$ip)) { return $ip }
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($t)
        $v4 = $addrs | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1
        if ($v4) { return $v4 }
        return ($addrs | Select-Object -First 1)
    }
    catch {
        return $null
    }
}

function New-PingBuffer {
    return [System.Text.Encoding]::ASCII.GetBytes('0123456789abcdefghijklmnopqrstuv')
}

function Invoke-PingTest {
    param([string]$Target, [int]$Count, [bool]$Continuous)

    $addr = Resolve-Target $Target
    if (-not $addr) { Write-OutputLine "无法解析目标：$Target" 'Err'; return }

    Write-OutputLine "正在 Ping $addr （数据 32 字节）..." 'Info'
    $ping = New-Object System.Net.NetworkInformation.Ping
    $buffer = New-PingBuffer

    $sent = 0
    $recv = 0
    $times = New-Object System.Collections.ArrayList

    while ($true) {
        if ($script:StopRequested) { break }
        $sent++
        try {
            $reply = $ping.Send($addr, 2000, $buffer)
            switch ([string]$reply.Status) {
                'Success' {
                    $recv++
                    $ms = [int]$reply.RoundtripTime
                    [void]$times.Add($ms)
                    $ttl = ''
                    if ($reply.Options) { $ttl = $reply.Options.Ttl }
                    Write-OutputLine ("  来自 {0} 的回复: 字节={1} 时间={2}ms TTL={3}" -f $reply.Address, $buffer.Length, $ms, $ttl)
                }
                'TimedOut' {
                    Write-OutputLine "  请求超时。" 'Warn'
                }
                default {
                    Write-OutputLine ("  失败：{0}" -f $reply.Status) 'Err'
                }
            }
        }
        catch {
            Write-OutputLine ("  出错：{0}" -f $_.Exception.Message) 'Err'
        }

        if (-not $Continuous -and $sent -ge $Count) { break }

        $wait = 900
        while ($wait -gt 0 -and -not $script:StopRequested) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
            $wait -= 100
        }
        if ($script:StopRequested) { break }
    }

    if ($sent -gt 0) {
        $loss = [math]::Round(100 * ($sent - $recv) / $sent)
        Write-OutputLine ''
        Write-OutputLine ("{0} 的 Ping 统计信息：" -f $addr) 'Info'
        Write-OutputLine ("  数据包: 已发送 = {0}，已接收 = {1}，丢失 = {2}（{3}% 丢失）" -f $sent, $recv, ($sent - $recv), $loss)
        if ($times.Count -gt 0) {
            $stat = $times | Measure-Object -Minimum -Maximum -Average
            Write-OutputLine ("  往返时间: 最短 = {0}ms，最长 = {1}ms，平均 = {2}ms" -f $stat.Minimum, $stat.Maximum, [math]::Round($stat.Average))
        }
    }
    Write-OutputLine ''
}

function Invoke-TraceTest {
    param([string]$Target, [int]$MaxHop = 30)

    $addr = Resolve-Target $Target
    if (-not $addr) { Write-OutputLine "无法解析目标：$Target" 'Err'; return }

    Write-OutputLine "通过最多 $MaxHop 个跃点跟踪到 $addr 的路由：" 'Info'
    $ping = New-Object System.Net.NetworkInformation.Ping
    $buffer = New-PingBuffer
    $opt = New-Object System.Net.NetworkInformation.PingOptions(1, $false)
    $reached = $false

    for ($ttl = 1; $ttl -le $MaxHop; $ttl++) {
        if ($script:StopRequested) { break }
        $opt.Ttl = $ttl
        $reply = $null
        for ($probe = 0; $probe -lt 2; $probe++) {
            try {
                $r = $ping.Send($addr, 1200, $buffer, $opt)
                if ($r.Status -ne 'TimedOut') { $reply = $r; break }
            }
            catch { }
            [System.Windows.Forms.Application]::DoEvents()
        }

        if (-not $reply) {
            Write-OutputLine ("  {0,2}     *        请求超时。" -f $ttl) 'Warn'
        }
        elseif ([string]$reply.Status -eq 'Success') {
            Write-OutputLine ("  {0,2}    {1,4} ms    {2}" -f $ttl, $reply.RoundtripTime, $reply.Address) 'Ok'
            $reached = $true
            break
        }
        else {
            Write-OutputLine ("  {0,2}    {1,4} ms    {2}" -f $ttl, $reply.RoundtripTime, $reply.Address)
        }
        [System.Windows.Forms.Application]::DoEvents()
    }

    if ($reached) { Write-OutputLine '跟踪完成。' 'Ok' } else { Write-OutputLine '跟踪结束（未到达目标）。' 'Warn' }
    Write-OutputLine ''
}

function Invoke-PortTest {
    param([string]$Target, [int]$Port)

    $addr = Resolve-Target $Target
    if (-not $addr) { Write-OutputLine "无法解析目标：$Target" 'Err'; return }

    Write-OutputLine "正在测试 $addr : $Port ..." 'Info'
    $client = New-Object System.Net.Sockets.TcpClient
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $iar = $client.BeginConnect($addr, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(3000, $false)
        if ($ok) {
            $client.EndConnect($iar)
            Write-OutputLine ("端口 {0} 已开放（连接成功，耗时 {1} ms）。" -f $Port, $sw.ElapsedMilliseconds) 'Ok'
        }
        else {
            Write-OutputLine ("端口 {0} 连接超时（可能被防火墙丢弃）。" -f $Port) 'Warn'
        }
    }
    catch {
        $msg = $_.Exception.Message
        if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        Write-OutputLine ("端口 {0} 关闭或被拒绝：{1}" -f $Port, $msg) 'Err'
    }
    finally {
        $client.Close()
    }
    Write-OutputLine ''
}

function Invoke-DnsTest {
    param([string]$Target)
    if ([string]::IsNullOrWhiteSpace($Target)) { Write-OutputLine '请填写要解析的域名。' 'Warn'; return }

    Write-OutputLine "解析 $Target ..." 'Info'
    try {
        $entry = [System.Net.Dns]::GetHostEntry($Target)
        Write-OutputLine ("  主机名: {0}" -f $entry.HostName) 'Ok'
        foreach ($a in $entry.AddressList) {
            Write-OutputLine ("  地址:   {0}" -f $a)
        }
    }
    catch {
        Write-OutputLine ("  系统解析失败：{0}" -f $_.Exception.Message) 'Err'
    }

    if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
        Write-OutputLine ''
        Write-OutputLine '--- Resolve-DnsName 明细 ---' 'Info'
        try {
            $rows = Resolve-DnsName -Name $Target -ErrorAction Stop | Select-Object -First 20
            $text = ($rows | Format-Table -AutoSize | Out-String -Width 200)
            foreach ($line in ($text -split "`r?`n")) {
                if ($line.Trim()) { Write-OutputLine ('  ' + $line.TrimEnd()) }
            }
        }
        catch {
            Write-OutputLine ("  查询失败：{0}" -f $_.Exception.Message) 'Err'
        }
    }
    Write-OutputLine ''
}

function Invoke-RouteTest {
    Write-OutputLine '--- IPv4 路由表 ---' 'Info'
    try {
        $rows = Get-NetRoute -AddressFamily IPv4 -ErrorAction Stop | Sort-Object -Property RouteMetric
        $text = ($rows | Format-Table ifIndex, DestinationPrefix, NextHop, RouteMetric, InterfaceAlias -AutoSize | Out-String -Width 200)
        foreach ($line in ($text -split "`r?`n")) {
            if ($line.Trim()) { Write-OutputLine ('  ' + $line.TrimEnd()) }
        }
    }
    catch {
        Write-OutputLine ("  查询失败：{0}" -f $_.Exception.Message) 'Err'
    }
    Write-OutputLine ''
}

function Invoke-ArpTest {
    Write-OutputLine '--- IPv4 邻居表（ARP）---' 'Info'
    try {
        $rows = Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.State -ne 'Unreachable' }
        $text = ($rows | Format-Table InterfaceAlias, IPAddress, LinkLayerAddress, State -AutoSize | Out-String -Width 200)
        foreach ($line in ($text -split "`r?`n")) {
            if ($line.Trim()) { Write-OutputLine ('  ' + $line.TrimEnd()) }
        }
    }
    catch {
        Write-OutputLine ("  查询失败：{0}" -f $_.Exception.Message) 'Err'
    }
    Write-OutputLine ''
}

function Invoke-AllConfigTest {
    Write-OutputLine '--- 本机全部 IPv4 配置 ---' 'Info'
    try {
        $cfgs = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True' -ErrorAction Stop
        foreach ($c in $cfgs) {
            Write-OutputLine ("[ {0} ]" -f $c.Description) 'Info'
            Write-OutputLine ("  MAC           : {0}" -f $c.MACAddress)
            Write-OutputLine ("  IP 地址       : {0}" -f (($c.IPAddress) -join ', '))
            Write-OutputLine ("  子网掩码      : {0}" -f (($c.IPSubnet) -join ', '))
            Write-OutputLine ("  默认网关      : {0}" -f (($c.DefaultIPGateway) -join ', '))
            Write-OutputLine ("  DNS 服务器    : {0}" -f (($c.DNSServerSearchOrder) -join ', '))
            Write-OutputLine ("  DHCP 已启用   : {0}" -f $c.DHCPEnabled)
            if ($c.DHCPEnabled) {
                Write-OutputLine ("  DHCP 服务器   : {0}" -f $c.DHCPServer)
                Write-OutputLine ("  租约取得时间  : {0}" -f $c.DHCPLeaseObtained)
                Write-OutputLine ("  租约到期时间  : {0}" -f $c.DHCPLeaseExpires)
            }
            Write-OutputLine ''
        }
    }
    catch {
        Write-OutputLine ("  查询失败：{0}" -f $_.Exception.Message) 'Err'
    }
}

# ============================================================
# 4. 应用配置
# ============================================================
function Get-BackupPath {
    param([string]$AdapterName)
    $dir = Join-Path $env:APPDATA 'IPSwitcher'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $safe = ($AdapterName -replace '[\\/:*?"<>| ]', '_')
    return (Join-Path $dir ("backup_{0}.json" -f $safe))
}

function Save-ConfigBackup {
    param($Adapter)
    $path = Get-BackupPath -AdapterName $Adapter.Name
    $data = [pscustomobject]@{
        Time      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Adapter   = $Adapter.Name
        Dhcp      = $Adapter.Dhcp
        IPAddress = $Adapter.IPAddress
        Mask      = $Adapter.Mask
        Gateway   = $Adapter.Gateway
        Dns       = @($Adapter.Dns)
    }
    $data | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $path -Encoding UTF8
    return $path
}

function Get-OemEncoding {
    try {
        return [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
    }
    catch {
        return [System.Text.Encoding]::GetEncoding(936)
    }
}

function Convert-BytesToText {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    # 先按 UTF-8 严格解码（多数新系统 / UTF-8 模式下原生程序输出为 UTF-8）
    try {
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        return $strict.GetString($Bytes)
    }
    catch {
        # 失败说明是本地代码页（如 GBK），按 OEM 代码页解码
        return (Get-OemEncoding).GetString($Bytes)
    }
}

function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $quoted = @()
    foreach ($a in $Arguments) {
        if ($a -match '\s') { $quoted += ('"' + $a + '"') } else { $quoted += $a }
    }
    $psi.Arguments = ($quoted -join ' ')

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $msOut = New-Object System.IO.MemoryStream
        $msErr = New-Object System.IO.MemoryStream
        $taskErr = $proc.StandardError.BaseStream.CopyToAsync($msErr)
        $proc.StandardOutput.BaseStream.CopyTo($msOut)
        [void]$taskErr.Wait(5000)
        [void]$proc.WaitForExit(20000)

        $outText = Convert-BytesToText $msOut.ToArray()
        $errText = Convert-BytesToText $msErr.ToArray()
        $text = (@($outText, $errText) | Where-Object { $_ }) -join "`r`n"
        return [pscustomobject]@{ Code = $proc.ExitCode; Output = $text.Trim() }
    }
    catch {
        return [pscustomobject]@{ Code = -1; Output = $_.Exception.Message }
    }
}

function Set-NetshAddress {
    param([string]$AdapterName, [string]$Ip, [string]$Mask, [string]$Gateway)
    $netshArgs = @('interface', 'ipv4', 'set', 'address', "name=$AdapterName", 'source=static', "address=$Ip", "mask=$Mask")
    if ($Gateway) { $netshArgs += "gateway=$Gateway" } else { $netshArgs += 'gateway=none' }
    return (Invoke-Native -FilePath 'netsh.exe' -Arguments $netshArgs)
}

function Set-NetshDhcp {
    param([string]$AdapterName)
    $r1 = Invoke-Native -FilePath 'netsh.exe' -Arguments @('interface', 'ipv4', 'set', 'address', "name=$AdapterName", 'source=dhcp')
    $r2 = Invoke-Native -FilePath 'netsh.exe' -Arguments @('interface', 'ipv4', 'set', 'dnsservers', "name=$AdapterName", 'source=dhcp')
    $code = 0
    if ($r1.Code -ne 0) { $code = $r1.Code }
    elseif ($r2.Code -ne 0) { $code = $r2.Code }
    return [pscustomobject]@{ Code = $code; Output = ((@($r1.Output, $r2.Output) | Where-Object { $_ }) -join "`r`n") }
}

function Set-DnsServers {
    param($Adapter, [string[]]$Dns)
    $list = @($Dns | Where-Object { $_ })
    $name = $Adapter.Name

    # 首选 CIM 接口，失败（如 CIM/WMI 异常）时回退到 netsh
    try {
        if ($list.Count -gt 0) {
            Set-DnsClientServerAddress -InterfaceIndex $Adapter.Index -ServerAddresses $list -ErrorAction Stop
        }
        else {
            Set-DnsClientServerAddress -InterfaceIndex $Adapter.Index -ResetServerAddresses -ErrorAction Stop
        }
        return $list
    }
    catch {
        $cimError = $_.Exception.Message
    }

    if ($list.Count -eq 0) {
        $netshArgs = @('interface', 'ipv4', 'set', 'dnsservers', "name=$name", 'source=static', 'address=none', 'register=primary', 'validate=no')
        $r = Invoke-Native -FilePath 'netsh.exe' -Arguments $netshArgs
        if ($r.Code -ne 0) { throw "清空 DNS 失败：$($r.Output) （CIM 错误：$cimError）" }
        return @()
    }

    $netshArgs = @('interface', 'ipv4', 'set', 'dnsservers', "name=$name", 'source=static', ("address=" + $list[0]), 'register=primary', 'validate=no')
    $r = Invoke-Native -FilePath 'netsh.exe' -Arguments $netshArgs
    if ($r.Code -ne 0) { throw "设置首选 DNS 失败：$($r.Output) （CIM 错误：$cimError）" }

    for ($i = 1; $i -lt $list.Count; $i++) {
        $netshArgs = @('interface', 'ipv4', 'add', 'dnsservers', "name=$name", ("address=" + $list[$i]), ("index=" + ($i + 1)), 'validate=no')
        $r = Invoke-Native -FilePath 'netsh.exe' -Arguments $netshArgs
        if ($r.Code -ne 0) { throw "添加备用 DNS 失败：$($r.Output)" }
    }
    return $list
}

function Test-AppliedConfig {
    param([string]$AdapterName, [bool]$Dhcp, [string]$Ip, [string]$Mask, [string]$Gateway, [string[]]$Dns)

    Start-Sleep -Milliseconds 700
    Update-AdapterList
    $a = $script:Adapters | Where-Object { $_.Name -eq $AdapterName } | Select-Object -First 1
    if (-not $a) { return $false }

    if ($Dhcp) {
        if ($a.Dhcp) {
            Write-OutputLine ("回读校验：当前已切换为 DHCP 自动获取（IP {0}）" -f $(if ($a.IPAddress) { $a.IPAddress } else { '待分配' })) 'Ok'
            return $true
        }
        Write-OutputLine ("回读校验：仍是静态 IP {0}，切换 DHCP 未生效。" -f $a.IPAddress) 'Err'
        return $false
    }

    $problems = @()
    if ($a.IPAddress -ne $Ip) { $problems += ("IP 期望 {0}，实际 {1}" -f $Ip, $a.IPAddress) }
    if ($Mask -and $a.Mask -ne $Mask) { $problems += ("掩码期望 {0}，实际 {1}" -f $Mask, $a.Mask) }
    if ($Gateway -and $a.Gateway -ne $Gateway) { $problems += ("网关期望 {0}，实际 {1}" -f $Gateway, $a.Gateway) }
    $actualDns = @($a.Dns)
    if ($Dns.Count -gt 0) {
        if (($actualDns -join ',') -ne ($Dns -join ',')) {
            $problems += ("DNS 期望 {0}，实际 {1}" -f ($Dns -join ', '), ($actualDns -join ', '))
        }
    }

    if ($problems.Count -eq 0) {
        Write-OutputLine ("回读校验：{0}/{1} 网关 {2} DNS {3}" -f $a.IPAddress, $a.Prefix, $(if ($a.Gateway) { $a.Gateway } else { '无' }), $(if ($actualDns.Count -gt 0) { $actualDns -join ', ' } else { '无' })) 'Ok'
        return $true
    }
    foreach ($p in $problems) { Write-OutputLine ('回读校验：' + $p) 'Err' }
    return $false
}

# ============================================================
# 5. 界面
# ============================================================
$script:Adapters = @()
$script:CurrentName = ''
$script:Loading = $false
$script:StopRequested = $false
$script:Busy = $false
$script:rtOut = $null

$fontUI = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$fontMono = New-Object System.Drawing.Font('Consolas', 9)

$colorOk = [System.Drawing.Color]::FromArgb(0, 128, 80)
$colorErr = [System.Drawing.Color]::FromArgb(190, 40, 40)
$colorWarn = [System.Drawing.Color]::FromArgb(190, 110, 0)
$colorInfo = [System.Drawing.Color]::FromArgb(30, 90, 170)

function Write-OutputLine {
    param([string]$Text, [string]$Kind = 'Normal')
    if ($null -eq $script:rtOut) { Write-Host $Text; return }
    $color = $script:rtOut.ForeColor
    switch ($Kind) {
        'Ok' { $color = $script:colorOk }
        'Err' { $color = $script:colorErr }
        'Warn' { $color = $script:colorWarn }
        'Info' { $color = $script:colorInfo }
    }
    $script:rtOut.SelectionStart = $script:rtOut.TextLength
    $script:rtOut.SelectionLength = 0
    $script:rtOut.SelectionColor = $color
    $script:rtOut.AppendText($Text + "`r`n")
    $script:rtOut.SelectionColor = $script:rtOut.ForeColor
    $script:rtOut.ScrollToCaret()
}

[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = 'IP 配置工具 · 查看 / 修改 / 测试'
if (-not (Test-IsAdmin)) { $form.Text = 'IP 配置工具（非管理员 · 只能查看）' }
$form.Size = New-Object System.Drawing.Size(1030, 730)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = $fontUI
$form.BackColor = [System.Drawing.Color]::FromArgb(247, 248, 250)

# ---------- 顶部：网卡选择 ----------
$lblAdapter = New-Object System.Windows.Forms.Label
$lblAdapter.Text = '网卡'
$lblAdapter.Location = New-Object System.Drawing.Point(14, 18)
$lblAdapter.AutoSize = $true

$cbAdapter = New-Object System.Windows.Forms.ComboBox
$cbAdapter.Location = New-Object System.Drawing.Point(56, 14)
$cbAdapter.Size = New-Object System.Drawing.Size(440, 25)
$cbAdapter.DropDownStyle = 'DropDownList'
$cbAdapter.FlatStyle = 'System'

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '刷新'
$btnRefresh.Location = New-Object System.Drawing.Point(506, 13)
$btnRefresh.Size = New-Object System.Drawing.Size(70, 27)
$btnRefresh.FlatStyle = 'System'

$lblTopStatus = New-Object System.Windows.Forms.Label
$lblTopStatus.Location = New-Object System.Drawing.Point(588, 18)
$lblTopStatus.AutoSize = $true
$lblTopStatus.ForeColor = [System.Drawing.Color]::FromArgb(90, 95, 105)

$form.Controls.AddRange(@($lblAdapter, $cbAdapter, $btnRefresh, $lblTopStatus))

# ---------- 左：IP 配置 ----------
$grpConfig = New-Object System.Windows.Forms.GroupBox
$grpConfig.Text = 'IPv4 配置'
$grpConfig.Location = New-Object System.Drawing.Point(12, 50)
$grpConfig.Size = New-Object System.Drawing.Size(478, 600)

function New-FieldLabel {
    param([string]$Text, [int]$X, [int]$Y)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.AutoSize = $true
    return $l
}

$rbDhcp = New-Object System.Windows.Forms.RadioButton
$rbDhcp.Text = '自动获取 (DHCP)'
$rbDhcp.Location = New-Object System.Drawing.Point(16, 28)
$rbDhcp.AutoSize = $true
$rbDhcp.Checked = $true

$rbStatic = New-Object System.Windows.Forms.RadioButton
$rbStatic.Text = '手动设置 (静态)'
$rbStatic.Location = New-Object System.Drawing.Point(190, 28)
$rbStatic.AutoSize = $true

$tbIP = New-Object System.Windows.Forms.TextBox
$tbIP.Location = New-Object System.Drawing.Point(120, 62)
$tbIP.Size = New-Object System.Drawing.Size(240, 25)

$tbMask = New-Object System.Windows.Forms.TextBox
$tbMask.Location = New-Object System.Drawing.Point(120, 96)
$tbMask.Size = New-Object System.Drawing.Size(240, 25)

$tbGateway = New-Object System.Windows.Forms.TextBox
$tbGateway.Location = New-Object System.Drawing.Point(120, 130)
$tbGateway.Size = New-Object System.Drawing.Size(240, 25)

$tbDns1 = New-Object System.Windows.Forms.TextBox
$tbDns1.Location = New-Object System.Drawing.Point(120, 164)
$tbDns1.Size = New-Object System.Drawing.Size(240, 25)

$tbDns2 = New-Object System.Windows.Forms.TextBox
$tbDns2.Location = New-Object System.Drawing.Point(120, 198)
$tbDns2.Size = New-Object System.Drawing.Size(240, 25)

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = '提示：IP 可写 192.168.1.88/24，掩码会自动换算；DNS 留空表示清空。'
$lblHint.Location = New-Object System.Drawing.Point(16, 232)
$lblHint.Size = New-Object System.Drawing.Size(440, 20)
$lblHint.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)

$chkFlush = New-Object System.Windows.Forms.CheckBox
$chkFlush.Text = '应用后刷新 DNS 缓存'
$chkFlush.Location = New-Object System.Drawing.Point(16, 258)
$chkFlush.AutoSize = $true
$chkFlush.Checked = $true

$chkRestart = New-Object System.Windows.Forms.CheckBox
$chkRestart.Text = '应用后重启网卡（会断网约 3~8 秒）'
$chkRestart.Location = New-Object System.Drawing.Point(16, 284)
$chkRestart.AutoSize = $true

$btnApply = New-Object System.Windows.Forms.Button
$btnApply.Text = '应用并保存'
$btnApply.Location = New-Object System.Drawing.Point(16, 318)
$btnApply.Size = New-Object System.Drawing.Size(140, 38)
$btnApply.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
$btnApply.ForeColor = [System.Drawing.Color]::White
$btnApply.FlatStyle = 'Flat'
$btnApply.FlatAppearance.BorderSize = 0
$btnApply.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '恢复上次配置'
$btnRestore.Location = New-Object System.Drawing.Point(166, 318)
$btnRestore.Size = New-Object System.Drawing.Size(136, 38)
$btnRestore.FlatStyle = 'System'

$btnNetConn = New-Object System.Windows.Forms.Button
$btnNetConn.Text = '网络连接面板'
$btnNetConn.Location = New-Object System.Drawing.Point(312, 318)
$btnNetConn.Size = New-Object System.Drawing.Size(140, 38)
$btnNetConn.FlatStyle = 'System'

$grpCurrent = New-Object System.Windows.Forms.GroupBox
$grpCurrent.Text = '当前 IPv4 配置'
$grpCurrent.Location = New-Object System.Drawing.Point(16, 372)
$grpCurrent.Size = New-Object System.Drawing.Size(444, 218)

$tbCurrent = New-Object System.Windows.Forms.TextBox
$tbCurrent.Location = New-Object System.Drawing.Point(14, 24)
$tbCurrent.Size = New-Object System.Drawing.Size(414, 180)
$tbCurrent.Multiline = $true
$tbCurrent.ReadOnly = $true
$tbCurrent.ScrollBars = 'Vertical'
$tbCurrent.BorderStyle = 'FixedSingle'
$tbCurrent.BackColor = [System.Drawing.Color]::White
$tbCurrent.Font = $fontMono
$grpCurrent.Controls.Add($tbCurrent)

$grpConfig.Controls.AddRange(@(
        $rbDhcp, $rbStatic,
        (New-FieldLabel -Text 'IP 地址' -X 16 -Y 66), $tbIP,
        (New-FieldLabel -Text '子网掩码' -X 16 -Y 100), $tbMask,
        (New-FieldLabel -Text '默认网关' -X 16 -Y 134), $tbGateway,
        (New-FieldLabel -Text '首选 DNS' -X 16 -Y 168), $tbDns1,
        (New-FieldLabel -Text '备用 DNS' -X 16 -Y 202), $tbDns2,
        $lblHint, $chkFlush, $chkRestart,
        $btnApply, $btnRestore, $btnNetConn, $grpCurrent
    ))
$form.Controls.Add($grpConfig)

# ---------- 右：网络测试 ----------
$grpTest = New-Object System.Windows.Forms.GroupBox
$grpTest.Text = '网络测试'
$grpTest.Location = New-Object System.Drawing.Point(502, 50)
$grpTest.Size = New-Object System.Drawing.Size(500, 600)

$lblTool = New-Object System.Windows.Forms.Label
$lblTool.Text = '测试类型'
$lblTool.Location = New-Object System.Drawing.Point(16, 26)
$lblTool.AutoSize = $true

$lblTarget = New-Object System.Windows.Forms.Label
$lblTarget.Text = '目标 / 域名'
$lblTarget.Location = New-Object System.Drawing.Point(180, 26)
$lblTarget.AutoSize = $true

$lblCount = New-Object System.Windows.Forms.Label
$lblCount.Text = '次数'
$lblCount.Location = New-Object System.Drawing.Point(372, 26)
$lblCount.AutoSize = $true

$lblPort = New-Object System.Windows.Forms.Label
$lblPort.Text = '端口'
$lblPort.Location = New-Object System.Drawing.Point(426, 26)
$lblPort.AutoSize = $true

$cbTool = New-Object System.Windows.Forms.ComboBox
$cbTool.Location = New-Object System.Drawing.Point(16, 44)
$cbTool.Size = New-Object System.Drawing.Size(152, 25)
$cbTool.DropDownStyle = 'DropDownList'
[void]$cbTool.Items.AddRange(@('Ping', '路由跟踪', '端口探测', 'DNS 解析', '路由表', '邻居表 (ARP)', '全部配置'))
$cbTool.SelectedIndex = 0

$tbTarget = New-Object System.Windows.Forms.TextBox
$tbTarget.Location = New-Object System.Drawing.Point(180, 44)
$tbTarget.Size = New-Object System.Drawing.Size(186, 25)
$tbTarget.Text = '223.5.5.5'

$nudCount = New-Object System.Windows.Forms.NumericUpDown
$nudCount.Location = New-Object System.Drawing.Point(372, 44)
$nudCount.Size = New-Object System.Drawing.Size(48, 24)
$nudCount.Minimum = 1
$nudCount.Maximum = 9999
$nudCount.Value = 4

$nudPort = New-Object System.Windows.Forms.NumericUpDown
$nudPort.Location = New-Object System.Drawing.Point(426, 44)
$nudPort.Size = New-Object System.Drawing.Size(56, 24)
$nudPort.Minimum = 1
$nudPort.Maximum = 65535
$nudPort.Value = 80

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '开始测试'
$btnStart.Location = New-Object System.Drawing.Point(16, 80)
$btnStart.Size = New-Object System.Drawing.Size(92, 30)
$btnStart.FlatStyle = 'System'

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(116, 80)
$btnStop.Size = New-Object System.Drawing.Size(70, 30)
$btnStop.Enabled = $false
$btnStop.FlatStyle = 'System'

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = '清空'
$btnClear.Location = New-Object System.Drawing.Point(194, 80)
$btnClear.Size = New-Object System.Drawing.Size(70, 30)
$btnClear.FlatStyle = 'System'

$chkContinuous = New-Object System.Windows.Forms.CheckBox
$chkContinuous.Text = '持续 Ping'
$chkContinuous.Location = New-Object System.Drawing.Point(276, 86)
$chkContinuous.AutoSize = $true

$chkResolve = New-Object System.Windows.Forms.CheckBox
$chkResolve.Text = '先解析域名'
$chkResolve.Location = New-Object System.Drawing.Point(368, 86)
$chkResolve.AutoSize = $true
$chkResolve.Checked = $true

$rtOut = New-Object System.Windows.Forms.RichTextBox
$rtOut.Location = New-Object System.Drawing.Point(16, 120)
$rtOut.Size = New-Object System.Drawing.Size(468, 462)
$rtOut.ReadOnly = $true
$rtOut.BackColor = [System.Drawing.Color]::FromArgb(252, 252, 253)
$rtOut.BorderStyle = 'FixedSingle'
$rtOut.Font = $fontMono
$rtOut.WordWrap = $false
$rtOut.ScrollBars = 'Both'
$rtOut.DetectUrls = $false
$script:rtOut = $rtOut

$grpTest.Controls.AddRange(@(
        $lblTool, $lblTarget, $lblCount, $lblPort,
        $cbTool, $tbTarget, $nudCount, $nudPort,
        $btnStart, $btnStop, $btnClear, $chkContinuous, $chkResolve, $rtOut
    ))
$form.Controls.Add($grpTest)

# ---------- 底部状态栏 ----------
$status = New-Object System.Windows.Forms.StatusStrip
$status.SizingGrip = $false
$lblFooter = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblFooter.Text = '就绪'
$lblFooter.Spring = $true
$lblFooter.TextAlign = 'MiddleLeft'
[void]$status.Items.Add($lblFooter)
$form.Controls.Add($status)

# ============================================================
# 6. 界面逻辑
# ============================================================
function Set-Footer {
    param([string]$Text, [string]$Kind = 'Normal')
    $lblFooter.Text = $Text
    switch ($Kind) {
        'Ok' { $lblFooter.ForeColor = $colorOk }
        'Err' { $lblFooter.ForeColor = $colorErr }
        'Warn' { $lblFooter.ForeColor = $colorWarn }
        default { $lblFooter.ForeColor = [System.Drawing.Color]::FromArgb(60, 65, 75) }
    }
}

function Set-StaticFieldsEnabled {
    param([bool]$Enabled)
    foreach ($c in @($tbIP, $tbMask, $tbGateway, $tbDns1, $tbDns2)) {
        $c.Enabled = $Enabled
        $c.BackColor = $(if ($Enabled) { [System.Drawing.Color]::White } else { [System.Drawing.Color]::FromArgb(240, 240, 243) })
    }
}

function Get-SelectedAdapter {
    if ($cbAdapter.SelectedIndex -lt 0 -or $cbAdapter.SelectedIndex -ge $script:Adapters.Count) { return $null }
    return $script:Adapters[$cbAdapter.SelectedIndex]
}

function Update-AdapterList {
    $script:Loading = $true
    $keepName = $script:CurrentName
    $script:Adapters = @(Get-AdapterInfo)
    $cbAdapter.Items.Clear()
    foreach ($a in $script:Adapters) {
        $ipTxt = '无 IPv4'
        if ($a.IPAddress) { $ipTxt = '{0}/{1}' -f $a.IPAddress, $a.Prefix }
        $label = '{0}  ·  {1}  ·  {2}' -f $a.Name, $a.StatusTxt, $ipTxt
        [void]$cbAdapter.Items.Add($label)
    }
    $target = 0
    if ($keepName) {
        for ($i = 0; $i -lt $script:Adapters.Count; $i++) {
            if ($script:Adapters[$i].Name -eq $keepName) { $target = $i; break }
        }
    }
    if ($cbAdapter.Items.Count -gt 0) {
        $cbAdapter.SelectedIndex = $target
    }
    $script:Loading = $false
    Load-AdapterToForm
}

function Load-AdapterToForm {
    $a = Get-SelectedAdapter
    if (-not $a) {
        $tbCurrent.Text = '未检测到可用网卡。'
        $lblTopStatus.Text = ''
        return
    }
    $script:CurrentName = $a.Name
    $script:Loading = $true

    if ($a.Dhcp) { $rbDhcp.Checked = $true } else { $rbStatic.Checked = $true }
    $tbIP.Text = $a.IPAddress
    $tbMask.Text = $a.Mask
    $tbGateway.Text = $a.Gateway
    if ($a.Dns.Count -gt 0) { $tbDns1.Text = $a.Dns[0] } else { $tbDns1.Text = '' }
    if ($a.Dns.Count -gt 1) { $tbDns2.Text = $a.Dns[1] } else { $tbDns2.Text = '' }

    Set-StaticFieldsEnabled ($rbStatic.Checked)

    $modeTxt = 'DHCP'
    if (-not $a.Dhcp) { $modeTxt = '静态' }
    $lblTopStatus.Text = '{0}{1}{2}' -f $a.StatusTxt, $(if ($a.Speed) { ' · ' + $a.Speed } else { '' }), (' · ' + $modeTxt)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('网卡    : ' + $a.Name)
    [void]$sb.AppendLine('描述    : ' + $a.Desc)
    [void]$sb.AppendLine('状态    : ' + $a.StatusTxt + '   速率: ' + $a.Speed)
    [void]$sb.AppendLine('MAC     : ' + $a.Mac)
    [void]$sb.AppendLine('IP 地址 : ' + $(if ($a.IPAddress) { $a.IPAddress } else { '（无）' }))
    [void]$sb.AppendLine('子网掩码: ' + $(if ($a.Mask) { $a.Mask + '  (/' + $a.Prefix + ')' } else { '（无）' }))
    [void]$sb.AppendLine('默认网关: ' + $(if ($a.Gateway) { $a.Gateway } else { '（无）' }))
    $dnsTxt = '（无）'
    if ($a.Dns.Count -gt 0) { $dnsTxt = ($a.Dns -join ', ') }
    [void]$sb.AppendLine('DNS     : ' + $dnsTxt)
    [void]$sb.AppendLine('获取方式: ' + $(if ($a.Dhcp) { 'DHCP 自动' } else { '静态手动' }))
    [void]$sb.Append('索引    : ' + $a.Index)
    $tbCurrent.Text = $sb.ToString()

    $script:Loading = $false
}

# ---------- 读取并校验表单 ----------
function Read-FormConfig {
    $res = @{ Ok = $false; Message = ''; Dhcp = $false; IP = ''; Mask = ''; Prefix = 0; Gateway = ''; Dns = @() }

    $a = Get-SelectedAdapter
    if (-not $a) { $res.Message = '请先选择一个网卡。'; return $res }

    if ($rbDhcp.Checked) {
        $res.Ok = $true
        $res.Dhcp = $true
        return $res
    }

    $ipText = $tbIP.Text.Trim()
    $maskText = $tbMask.Text.Trim()
    $prefixInput = -1

    if ($ipText.Contains('/')) {
        $parts = $ipText.Split('/')
        $ipText = $parts[0].Trim()
        $p = 0
        if ([int]::TryParse($parts[1].Trim(), [ref]$p)) { $prefixInput = $p }
        else { $res.Message = 'IP 后面的 /xx 不是有效的前缀长度。'; return $res }
    }

    if (-not (Test-IPv4 $ipText)) { $res.Message = 'IP 地址格式不正确，例如 192.168.1.88。'; return $res }

    if ($maskText) {
        $prefix = Convert-MaskToPrefix $maskText
        if ($prefix -lt 0) { $res.Message = '子网掩码无效（需为连续掩码，如 255.255.255.0）。'; return $res }
    }
    elseif ($prefixInput -ge 0) {
        $prefix = $prefixInput
        if ($prefix -lt 1 -or $prefix -gt 32) { $res.Message = '前缀长度需在 1~32 之间。'; return $res }
        $maskText = Convert-PrefixToMask -Prefix $prefix
    }
    else {
        $res.Message = '请填写子网掩码，或在 IP 后加 /24 这样的前缀。'
        return $res
    }

    $gateway = $tbGateway.Text.Trim()
    if ($gateway -and -not (Test-IPv4 $gateway)) { $res.Message = '默认网关格式不正确。'; return $res }

    $dnsList = @()
    foreach ($d in @($tbDns1.Text.Trim(), $tbDns2.Text.Trim())) {
        if ($d) {
            if (-not (Test-IPv4 $d)) { $res.Message = "DNS 地址格式不正确：$d"; return $res }
            $dnsList += $d
        }
    }

    $res.Ok = $true
    $res.IP = $ipText
    $res.Mask = $maskText
    $res.Prefix = $prefix
    $res.Gateway = $gateway
    $res.Dns = $dnsList
    if ($gateway -and -not (Test-InSubnet -Ip $ipText -Mask $maskText -Gateway $gateway)) {
        $res.Message = 'warn-subnet'
    }
    return $res
}

# ============================================================
# 7. 事件
# ============================================================
$cbAdapter.add_SelectedIndexChanged({
        if ($script:Loading) { return }
        Load-AdapterToForm
    })

$btnRefresh.add_Click({
        Set-Footer '正在读取网卡信息...'
        try {
            Update-AdapterList
            Set-Footer '网卡信息已刷新'
        }
        catch {
            Set-Footer ('刷新失败：' + $_.Exception.Message) 'Err'
        }
    })

$rbDhcp.add_CheckedChanged({
        if ($script:Loading) { return }
        Set-StaticFieldsEnabled ($rbStatic.Checked)
    })

$rbStatic.add_CheckedChanged({
        if ($script:Loading) { return }
        Set-StaticFieldsEnabled ($rbStatic.Checked)
        if ($rbStatic.Checked -and -not $tbMask.Text -and $tbIP.Text) {
            $tbMask.Text = '255.255.255.0'
        }
    })

$btnNetConn.add_Click({
        Start-Process 'ncpa.cpl' | Out-Null
    })

$btnRestore.add_Click({
        $a = Get-SelectedAdapter
        if (-not $a) { return }
        $path = Get-BackupPath -AdapterName $a.Name
        if (-not (Test-Path -LiteralPath $path)) {
            [void][System.Windows.Forms.MessageBox]::Show('还没有备份记录。每次点「应用并保存」时,会自动把修改前的配置存一份。', '无备份', 'OK', 'Information')
            return
        }
        $bak = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        $desc = "备份时间：$($bak.Time)`r`n`r`n将恢复为：`r`n  模式：$(if ($bak.Dhcp) { '自动获取 (DHCP)' } else { '静态' })`r`n  IP：$($bak.IPAddress)`r`n  掩码：$($bak.Mask)`r`n  网关：$($bak.Gateway)`r`n  DNS：$($bak.Dns -join ', ')"
        $r = [System.Windows.Forms.MessageBox]::Show($desc + "`r`n`r`n确认恢复这张网卡的配置吗？", '恢复上次配置', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }

        Set-Footer '正在恢复配置...'
        try {
            if (-not $bak.Dhcp -and $bak.IPAddress) {
                $out = Set-NetshAddress -AdapterName $a.Name -Ip $bak.IPAddress -Mask $bak.Mask -Gateway $bak.Gateway
                Write-OutputLine ("恢复静态 IP：{0}/{1} 网关 {2}（netsh 退出码 {3}）" -f $bak.IPAddress, $bak.Mask, $bak.Gateway, $out.Code) $(if ($out.Code -eq 0) { 'Ok' } else { 'Err' })
                [void](Set-DnsServers -Adapter $a -Dns @($bak.Dns))
            }
            else {
                $out = Set-NetshDhcp -AdapterName $a.Name
                Write-OutputLine ("恢复 DHCP（netsh 退出码 {0}）" -f $out.Code) $(if ($out.Code -eq 0) { 'Ok' } else { 'Err' })
            }
            Start-Sleep -Milliseconds 800
            Update-AdapterList
            Set-Footer '已恢复上次配置' 'Ok'
        }
        catch {
            Write-OutputLine ('恢复失败：' + $_.Exception.Message) 'Err'
            Set-Footer ('恢复失败：' + $_.Exception.Message) 'Err'
        }
    })

$btnApply.add_Click({
        $a = Get-SelectedAdapter
        if (-not $a) { return }

        $cfg = Read-FormConfig
        if (-not $cfg.Ok) {
            [void][System.Windows.Forms.MessageBox]::Show($cfg.Message, '输入有误', 'OK', 'Warning')
            return
        }
        if ($cfg.Message -eq 'warn-subnet') {
            $r = [System.Windows.Forms.MessageBox]::Show("默认网关 $($cfg.Gateway) 不在 $($cfg.IP)/$($cfg.Prefix) 这个网段里，通常会导致无法上网。`r`n`r`n仍要继续吗？", '网段不匹配', 'YesNo', 'Warning')
            if ($r -ne 'Yes') { return }
        }

        $summary = ''
        if ($cfg.Dhcp) {
            $summary = "网卡：$($a.Name)`r`n模式：自动获取 (DHCP)"
        }
        else {
            $dnsTxt = '（清空）'
            if ($cfg.Dns.Count -gt 0) { $dnsTxt = ($cfg.Dns -join ', ') }
            $summary = "网卡：$($a.Name)`r`nIP 地址：$($cfg.IP)`r`n子网掩码：$($cfg.Mask)  (/$($cfg.Prefix))`r`n默认网关：$(if ($cfg.Gateway) { $cfg.Gateway } else { '（无）' })`r`nDNS：$dnsTxt"
        }
        $r = [System.Windows.Forms.MessageBox]::Show("将应用以下配置：`r`n`r`n$summary`r`n`r`n确认修改并立即生效吗？", '确认修改', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }

        $btnApply.Enabled = $false
        Set-Footer '正在应用配置...'
        try {
            $bakFile = Save-ConfigBackup -Adapter $a
            Write-OutputLine '' 
            Write-OutputLine ("===== {0} 应用配置 =====" -f (Get-Date).ToString('HH:mm:ss')) 'Info'
            Write-OutputLine ("已备份原配置到：$bakFile")

            $ok = $true
            if ($cfg.Dhcp) {
                $res = Set-NetshDhcp -AdapterName $a.Name
                if ($res.Code -ne 0) { $ok = $false }
                Write-OutputLine ("netsh 切换 DHCP，退出码 {0}" -f $res.Code) $(if ($res.Code -eq 0) { 'Ok' } else { 'Err' })
                if ($res.Output) { Write-OutputLine ('  ' + $res.Output) $(if ($res.Code -eq 0) { 'Normal' } else { 'Err' }) }
            }
            else {
                $res = Set-NetshAddress -AdapterName $a.Name -Ip $cfg.IP -Mask $cfg.Mask -Gateway $cfg.Gateway
                if ($res.Code -ne 0) { $ok = $false }
                Write-OutputLine ("netsh 设置静态 IP，退出码 {0}" -f $res.Code) $(if ($res.Code -eq 0) { 'Ok' } else { 'Err' })
                if ($res.Output) { Write-OutputLine ('  ' + $res.Output) $(if ($res.Code -eq 0) { 'Normal' } else { 'Err' }) }

                try {
                    $dnsSet = Set-DnsServers -Adapter $a -Dns $cfg.Dns
                    $dnsShow = '（已清空）'
                    if ($dnsSet.Count -gt 0) { $dnsShow = ($dnsSet -join ', ') }
                    Write-OutputLine ("DNS 已设置为：$dnsShow") 'Ok'
                }
                catch {
                    $ok = $false
                    Write-OutputLine ('DNS 设置失败：' + $_.Exception.Message) 'Err'
                }
            }

            if ($chkFlush.Checked) {
                try {
                    Clear-DnsClientCache -ErrorAction Stop
                    Write-OutputLine 'DNS 缓存已刷新。' 'Ok'
                }
                catch {
                    & ipconfig.exe /flushdns | Out-Null
                    Write-OutputLine 'DNS 缓存已刷新 (ipconfig)。' 'Ok'
                }
            }

            if ($ok -and $chkRestart.Checked) {
                Write-OutputLine '正在重启网卡，请稍候...' 'Info'
                try {
                    Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop
                    Start-Sleep -Seconds 2
                    Write-OutputLine '网卡已重启。' 'Ok'
                }
                catch {
                    Write-OutputLine ('重启网卡失败：' + $_.Exception.Message + '（配置本身已生效，可忽略）') 'Warn'
                }
            }

            if ($ok) {
                $verified = Test-AppliedConfig -AdapterName $a.Name -Dhcp $cfg.Dhcp -Ip $cfg.IP -Mask $cfg.Mask -Gateway $cfg.Gateway -Dns $cfg.Dns
                if (-not $verified) { $ok = $false }
            }
            else {
                Write-OutputLine '常见原因：没有以管理员身份运行，或网卡驱动/系统服务拒绝了该参数。' 'Warn'
                Write-OutputLine '请关闭程序，用「启动.bat」（或右键 → 以管理员身份运行）重新打开后再试。' 'Warn'
                Start-Sleep -Milliseconds 500
                Update-AdapterList
            }

            if ($ok) {
                Set-Footer '配置已应用并生效' 'Ok'
                Write-OutputLine '配置已应用。' 'Ok'
                Write-OutputLine ''
            }
            else {
                Set-Footer '应用过程中出现错误，请查看右侧日志' 'Err'
            }
        }
        catch {
            Write-OutputLine ('应用失败：' + $_.Exception.Message) 'Err'
            Set-Footer ('应用失败：' + $_.Exception.Message) 'Err'
            [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '应用失败', 'OK', 'Error')
        }
        finally {
            $btnApply.Enabled = $true
        }
    })

$btnClear.add_Click({
        $rtOut.Clear()
    })

$btnStop.add_Click({
        $script:StopRequested = $true
        Set-Footer '正在停止...'
    })

$btnStart.add_Click({
        if ($script:Busy) { return }
        if ($cbTool.SelectedIndex -lt 0) { return }

        $script:Busy = $true
        $script:StopRequested = $false
        $btnStart.Enabled = $false
        $btnStop.Enabled = $true
        Set-Footer '测试进行中...'

        try {
            $tool = [string]$cbTool.SelectedItem
            $target = $tbTarget.Text.Trim()
            $count = [int]$nudCount.Value
            $port = [int]$nudPort.Value

            switch ($tool) {
                'Ping' {
                    if (-not $target) { Write-OutputLine '请填写目标地址或域名。' 'Warn' }
                    else { Invoke-PingTest -Target $target -Count $count -Continuous $chkContinuous.Checked }
                }
                '路由跟踪' {
                    if (-not $target) { Write-OutputLine '请填写目标地址或域名。' 'Warn' }
                    else { Invoke-TraceTest -Target $target }
                }
                '端口探测' {
                    if (-not $target) { Write-OutputLine '请填写目标地址或域名。' 'Warn' }
                    else { Invoke-PortTest -Target $target -Port $port }
                }
                'DNS 解析' { Invoke-DnsTest -Target $target }
                '路由表' { Invoke-RouteTest }
                '邻居表 (ARP)' { Invoke-ArpTest }
                '全部配置' { Invoke-AllConfigTest }
            }
        }
        catch {
            Write-OutputLine ('测试出错：' + $_.Exception.Message) 'Err'
        }
        finally {
            $script:Busy = $false
            $script:StopRequested = $false
            $btnStart.Enabled = $true
            $btnStop.Enabled = $false
            Set-Footer '就绪'
        }
    })

$cbTool.add_SelectedIndexChanged({
        $tool = [string]$cbTool.SelectedItem
        $needTarget = @('Ping', '路由跟踪', '端口探测', 'DNS 解析') -contains $tool
        $tbTarget.Enabled = $needTarget
        $chkContinuous.Enabled = ($tool -eq 'Ping')
        $chkResolve.Enabled = ($tool -eq 'Ping')
        if ($tool -eq '端口探测') {
            $nudPort.Enabled = $true
        }
        else {
            $nudPort.Enabled = $false
        }
        $nudCount.Enabled = ($tool -eq 'Ping')
        if ($tool -eq 'DNS 解析' -and $tbTarget.Text -match '^\d+\.\d+\.\d+\.\d+$') {
            $tbTarget.Text = 'www.baidu.com'
        }
    })

# ============================================================
# 8. 启动
# ============================================================
if ($SelfTest) {
    $script:rtOut = $null
    "=== 适配器 ==="
    Get-AdapterInfo | Format-List Index, Name, StatusTxt, Dhcp, IPAddress, Prefix, Mask, Gateway, Dns | Out-String
    "=== 掩码换算 ==="
    "24 -> $(Convert-PrefixToMask -Prefix 24)"
    "255.255.255.0 -> $(Convert-MaskToPrefix -Mask '255.255.255.0')"
    "255.255.0.0 -> $(Convert-MaskToPrefix -Mask '255.255.0.0')"
    "255.0.255.0 -> $(Convert-MaskToPrefix -Mask '255.0.255.0')"
    "同网段 192.168.1.88/24 gw 192.168.1.1 -> $(Test-InSubnet -Ip '192.168.1.88' -Mask '255.255.255.0' -Gateway '192.168.1.1')"
    "同网段 192.168.1.88/24 gw 192.168.2.1 -> $(Test-InSubnet -Ip '192.168.1.88' -Mask '255.255.255.0' -Gateway '192.168.2.1')"
    "=== Ping 自测 ==="
    Invoke-PingTest -Target '127.0.0.1' -Count 2 -Continuous $false
    "=== DNS 自测 ==="
    Invoke-DnsTest -Target 'www.baidu.com'
    exit
}

$cbTool.SelectedIndex = 0
$cbTool.SelectedIndex = -1
$cbTool.SelectedIndex = 0

try {
    Update-AdapterList
    Set-Footer '就绪。选择网卡 → 修改参数 → 应用并保存，立即生效。'
    if (Test-IsAdmin) {
        Write-OutputLine 'IP 配置工具已启动（管理员权限），可以修改并立即生效。' 'Ok'
    }
    else {
        Write-OutputLine '当前不是管理员权限：只能查看和测试，修改会失败。' 'Err'
        Write-OutputLine '请关闭本窗口，用同目录的「启动.bat」重新打开（会自动请求管理员权限）。' 'Warn'
    }
    Write-OutputLine '左侧可查看并修改 IP / 掩码 / 网关 / DNS；右侧可直接做 Ping、路由跟踪、端口探测等测试。'
    Write-OutputLine ''
}
catch {
    Write-OutputLine ('初始化失败：' + $_.Exception.Message) 'Err'
}

[void]$form.ShowDialog()
$form.Dispose()