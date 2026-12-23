<#
.SYNOPSIS
    NodeCheck：节点 / 本机 体检报告生成器（PowerShell 版）
    支持三种模式：本机、节点（SOCKS5）、本机+节点对比；输出 HTML 风格长图。

.DESCRIPTION
    -Node     1.2.3.4:8080:user:pass   或   socks5h://user:pass@1.2.3.4:8080
    -Local    本机模式；与 -Node 同时给出时进入对比模式
    -Sections IPQuality,NetQuality,BackrouteTrace,Leak  （缺省交互式询问）

    检测项：
      IPQuality       出口身份 / 多库地理 / 风险评分 / 流媒体与 AI 解锁
      NetQuality      三网 TCP 延迟 31省×3、BGP 信息、测速（尽力）
      BackrouteTrace  本版未内置回程逐跳，仅保留命令行说明
      Leak            DNS 泄露（bash.ws）、WebRTC 泄露（仅本机）

    所有临时文件（HTML、截图、浏览器临时配置目录）在结束时删除。

.EXAMPLE
    .\Invoke-NodeReport.ps1
    .\Invoke-NodeReport.ps1 -Node 192.0.2.1:8080:user:pass
    .\Invoke-NodeReport.ps1 -Node 192.0.2.1:8080:user:pass -Local
#>
[CmdletBinding()]
param(
    [string]$Node,
    [switch]$Local,
    [string[]]$Sections,
    [int]$TimeoutSec = 12,
    [string]$OutDir,
    [switch]$NoImage,
    [switch]$Json,
    [int]$Width = 900,
    [string]$KeyFile,
    [switch]$Wizard,
    [switch]$NoDownload,
    [ValidateSet('IPv4','IPv6','Both')][string]$AddressFamily,
    [Alias('h')][switch]$Help
)

if ($Help) {
    Write-Host @"
NodeCheck - 节点 / 本机体检报告生成器（Windows PowerShell 5.1 或 PowerShell 7）

用法：
  .\Invoke-NodeReport.ps1                              启动中文向导（也可双击 NodeCheck.cmd）
  .\Invoke-NodeReport.ps1 -Local                       本机模式
  .\Invoke-NodeReport.ps1 -Node 1.2.3.4:8080:u:p       节点模式（SOCKS5，格式 ip:port:user:pass）
  .\Invoke-NodeReport.ps1 -Node socks5h://u:p@1.2.3.4:8080
  .\Invoke-NodeReport.ps1 -Node 1.2.3.4:8080:u:p -Local   本机 + 节点 对比
  .\Invoke-NodeReport.ps1 -Sections All                跳过交互，检测全部可用出口
  .\Invoke-NodeReport.ps1 -Sections All -AddressFamily IPv6
  .\Invoke-NodeReport.ps1 -h                           显示本帮助

参数：
  -Node <spec>        节点地址：ip:port:user:pass 或 socks5(h)://user:pass@ip:port
  -Local              本机模式；与 -Node 同时使用进入对比模式
  -Sections <names>   检测段，逗号分隔：IPQuality,NetQuality,BackrouteTrace,Leak,All
                      不给则交互式逐项询问
  -Wizard             打开中文向导，可搭配 -OutDir
  -AddressFamily      IPv4、IPv6 或 Both。向导在双栈时询问，非交互默认检测全部可用出口。
  -NoDownload         缺少 curl 时只使用本机兼容模式，不下载便携组件
  -OutDir <dir>       输出目录，向导默认在桌面，命令行模式默认当前目录
  -NoImage            不截图，只跑检测并打印文本报告
  -Json               额外导出 JSON 摘要
  -Width <px>         截图宽度，默认 900（高度自动）
  -TimeoutSec <n>     单个网络请求超时秒数，默认 12
  -KeyFile <path>     额外 API Key 文件（JSON：{ "ipinfo": ["..."], ... }）
  -h / -Help          显示本帮助

检测段：
  IPQuality       出口身份 / 多库地理 / 风险评分 / 流媒体与 AI 解锁 / 邮局连通性
  NetQuality      三网 TCP 延迟 31省×3 / BGP 信息 / 测速
  BackrouteTrace  本版未内置回程逐跳，仅保留命令行说明
  Leak            DNS 泄露（bash.ws）/ WebRTC（仅本机）

依赖：
  Windows PowerShell 5.1 或 PowerShell 7。节点和测速需要 curl.exe。
  缺少 Chrome 或 Edge 时输出 HTML。向导默认保存到桌面的 NodeCheck 文件夹。
  脚本可以单独运行，个人 API Key 请使用 -KeyFile 单独加载。

输出：
  nodeck-<local|node>-<ipv4|ipv6>-<时间戳>.png（或 .html），每个出口单独保存
"@ -ForegroundColor Cyan
    return
}

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Wizard = $Wizard -or $PSBoundParameters.Count -eq 0
$CurlPath = (Get-Command curl.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
$NUL = if ($env:OS -eq 'Windows_NT') { 'NUL' } else { '/dev/null' }
$UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$API = 'https://ipinfo.check.place'
$TempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$RunDir = Join-Path $TempRoot ('NodeCheck-' + [guid]::NewGuid().ToString('N'))
$sessionDir = $null

function Remove-NodeCheckRun {
    param([string]$Path)
    # 仅处理临时目录直系子目录，拒绝联接、符号链接及无本次工具标记的目录。
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    $dir = Get-Item -LiteralPath $Path -Force
    if ($dir.Name -cnotmatch '^NodeCheck-[0-9a-f]{32}$' -or
        $dir.Parent.FullName -ne ([IO.DirectoryInfo]$TempRoot).FullName.TrimEnd('\') -or
        ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    $marker = Join-Path $dir.FullName '.nodecheck'
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { return }
    $stampFile = Get-Item -LiteralPath $marker -Force
    if (($stampFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $stampFile.Length -ne $dir.Name.Length -or [IO.File]::ReadAllText($marker) -cne $dir.Name) { return }
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($dir.FullName)
    while ($pending.Count) {
        foreach ($entry in (Get-ChildItem -LiteralPath $pending.Pop() -Force)) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
            if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
        }
    }
    foreach ($item in (Get-ChildItem -LiteralPath $Path -Force)) {
        if ($item.Name -ne '.nodecheck') { Remove-Item -LiteralPath $item.FullName -Force -Recurse -ErrorAction Stop }
    }
    [IO.File]::Delete($marker)
    [IO.Directory]::Delete($Path)
}

function Get-PortableCurl {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    # 版本和两个摘要必须同时更新，来源 https://curl.se/windows/
    switch ($arch) {
        'AMD64' { $target = 'win64'; $expected = 'bb0c8b1cfd86738ec66486a307f03b3cdeb0ec22483136e108816a391d5840a5' }
        'ARM64' { $target = 'win64a'; $expected = 'de86e1a70460eebc7880f913d1e278c42cc277924452709d57531c6b4a3b7793' }
        default { throw '便携版仅支持 Windows x64 和 ARM64。' }
    }
    $build = '8.24.0_3'
    $name = "curl-$build-$target-mingw"
    $zip = Join-Path $RunDir 'curl.zip'
    $exe = Join-Path $RunDir 'curl.exe'
    Write-Host '  未找到 curl，正在从 curl.se 下载便携版（约 8 MB），退出时删除。' -ForegroundColor Cyan
    $tls = [Net.ServicePointManager]::SecurityProtocol
    try {
        if ($PSVersionTable.PSVersion.Major -eq 5) {
            [Net.ServicePointManager]::SecurityProtocol = $tls -bor [Net.SecurityProtocolType]::Tls12
        }
        Invoke-WebRequest -UseBasicParsing -Uri "https://curl.se/windows/dl-$build/$name.zip" -OutFile $zip -TimeoutSec 90 -ErrorAction Stop
    } finally {
        if ($PSVersionTable.PSVersion.Major -eq 5) { [Net.ServicePointManager]::SecurityProtocol = $tls }
    }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw '下载包校验失败，已停止使用该文件。' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $entry = $archive.GetEntry("$name/bin/curl.exe")
        if (-not $entry) { throw '下载包中没有预期的 curl.exe。' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $exe)
    } finally { $archive.Dispose() }
    [IO.File]::Delete($zip)
    $version = & $exe -q --version
    if ($LASTEXITCODE -ne 0 -or $version[0] -notlike 'curl 8.24.0 *') { throw '便携版未能正常启动。' }
    Write-Host '  curl 已通过 SHA-256 校验，本次运行可用。' -ForegroundColor Green
    return $exe
}

try {
    $expired = [DateTime]::UtcNow.AddDays(-1)
    foreach ($old in (Get-ChildItem -LiteralPath $TempRoot -Filter 'NodeCheck-*' -Directory -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTimeUtc -lt $expired) {
            try { Remove-NodeCheckRun $old.FullName } catch { Write-Verbose '旧临时目录仍在使用。' }
        }
    }
    $sessionDir = New-Item -Path $RunDir -ItemType Directory -ErrorAction Stop
    [IO.File]::WriteAllText((Join-Path $RunDir '.nodecheck'), $sessionDir.Name)
    if (-not $CurlPath -and -not $NoDownload) {
        try { $CurlPath = Get-PortableCurl }
        catch { Write-Host ("  无法准备便携版 curl。{0}" -f $_.Exception.Message) -ForegroundColor Yellow }
    }

# ---------------- 模式解析 ----------------
function ConvertTo-Proxy {
    param([string]$Spec)
    if (-not $Spec) { return $null }
    $m = [regex]::Match($Spec.Trim(), '(?i)^(?<sch>socks5h?|http)://(?:(?<u>[^:@/]+):(?<p>[^@/]*)@)?(?<h>[\w.-]+):(?<port>[0-9]{1,5})/?$')
    $scheme = 'socks5h'
    if ($m.Success) {
        $scheme = $m.Groups['sch'].Value.ToLowerInvariant()
    } else {
        $m = [regex]::Match($Spec.Trim(), '^(?<h>[\w.-]+):(?<port>[0-9]{1,5}):(?<u>[^:]+):(?<p>.+)$')
    }
    $port = [int]$m.Groups['port'].Value
    if (-not $m.Success -or $port -lt 1 -or $port -gt 65535 -or
        $Spec -match '[\x00-\x1f]' -or [uri]::CheckHostName($m.Groups['h'].Value) -eq 'Unknown') {
        throw '请检查地址和端口（1 到 65535）。格式为 IP:端口:用户名:密码 或 socks5h://用户名:密码@地址:端口'
    }
    return [pscustomobject]@{ Scheme = $scheme; Host = $m.Groups['h'].Value; Port = [int]$m.Groups['port'].Value
        User = $m.Groups['u'].Value; Pass = $m.Groups['p'].Value
        Label = "$($m.Groups['h'].Value):$($m.Groups['port'].Value)"; Mode = 'node' }
}

# 仅用于展示，网络请求和节点认证始终使用原始值。
function Format-PrivateAddress {
    param([string]$Address)
    if ([string]::IsNullOrWhiteSpace($Address)) { return '—' }
    $ipValue = $null
    if (-not [Net.IPAddress]::TryParse($Address.Trim(), [ref]$ipValue)) { return '***' }
    if ($ipValue.IsIPv4MappedToIPv6) { $ipValue = $ipValue.MapToIPv4() }
    $bytes = $ipValue.GetAddressBytes()
    if ($bytes.Length -eq 4) { return ('{0}.{1}.*.*' -f $bytes[0], $bytes[1]) }
    $first = 256 * $bytes[0] + $bytes[1]
    $second = 256 * $bytes[2] + $bytes[3]
    return ('{0:x}:{1:x}:*:*:*:*:*:*' -f $first, $second)
}

function Format-PrivateEndpoint {
    param($Proxy)
    if (-not $Proxy) { return '' }
    $portText = [string]$Proxy.Port
    $portMask = if ($portText.Length -ge 4) {
        $portText.Substring(0, 2) + ('*' * ($portText.Length - 2))
    } else { '*' * $portText.Length }
    return ('{0}:{1}' -f (Format-PrivateAddress $Proxy.Host), $portMask)
}

function Format-PrivatePrefix {
    param([string]$Route)
    if ($Route -notmatch '^([^/]+)/([0-9]{1,3})$') { return '—' }
    return ('{0}/{1}' -f (Format-PrivateAddress $Matches[1]), $Matches[2])
}

function Read-MenuChoice {
    param([string]$Prompt, [string[]]$Options, [string]$Default)
    while ($true) {
        $value = Read-Host $Prompt
        if ($null -eq $value) { return '0' }
        $value = $value.Trim()
        if (-not $value) { return $Default }
        if ($value -in $Options) { return $value }
        Write-Host ("请输入 " + ($Options -join '、') + ' 中的一个数字。') -ForegroundColor Yellow
    }
}

function Read-CheckSections {
    Write-Host ''
    Write-Host '  第 2 步   选择检测项目（可多选，用空格分隔）' -ForegroundColor Cyan
    Write-Host '  [1] IP 质量    IPQuality    风险评分、流媒体解锁、邮局连通性'
    Write-Host '  [2] 网络质量   NetQuality   三网延迟、BGP 信息、下载测速'
    Write-Host '  [3] 泄露检测   Leak         DNS，本机可加测 WebRTC'
    Write-Host '  [4] 完整检测                全选 1 2 3' -ForegroundColor Green
    Write-Host '  [0] 返回上一步'
    Write-Host '  本版暂不支持回程追踪（Backroute Trace），完整检测也不包含此项。' -ForegroundColor DarkGray
    if ($CurlPath) { Write-Host '  选择网络质量时，每份报告的下载测速最多使用约 25 MB 流量。' }
    while ($true) {
        $answer = Read-Host '  输入编号，例如 1 2，直接回车默认 1 3'
        if ($null -eq $answer -or $answer.Trim() -eq '0') { return }
        $digits = $answer -replace '\s+', ''
        if (-not $digits) { $digits = '13' }
        if ($digits -eq '4') { $digits = '123' }
        if ($digits -notmatch '^[123]+$') {
            Write-Host '  请选择 1、2、3 中的一项或多项。全选请单独输入 4，返回请单独输入 0。' -ForegroundColor Yellow
            continue
        }
        if ($digits.Contains('1')) { 'IPQuality' }
        if ($digits.Contains('2')) { 'NetQuality' }
        if ($digits.Contains('3')) { 'Leak' }
        return
    }
}

$sectionNames = @{ IPQuality = 'IP 质量'; NetQuality = '网络质量'; Leak = '泄露检测' }

function Read-NodeWizard {
    Write-Host ''
    Write-Host '  NodeCheck  |  网络体检' -ForegroundColor Cyan
    Write-Host '  ----------------------------------------------'
    Write-Host "  PowerShell $($PSVersionTable.PSVersion)   $(if ($CurlPath) { 'curl 已就绪' } else { '本机兼容模式' })"
    Write-Host ''
    if (-not $CurlPath) {
        Write-Host '  没有找到 curl.exe，仍可检测本机，跳过下载测速和 DNS 黑名单查询。' -ForegroundColor Yellow
    }
    while ($true) {
        Write-Host '  第 1 步   想检查什么？' -ForegroundColor Cyan
        Write-Host '  [1] 本机网络     检查这台电脑的网络（默认）'
        if ($CurlPath) {
            Write-Host '  [2] SOCKS5 节点  使用你提供的代理地址'
            Write-Host '  [3] 两者对比     分别生成本机和节点报告'
        }
        Write-Host '  [0] 退出'
        $choice = Read-MenuChoice '  输入数字，直接回车选 1' @('1','2','3','0') '1'
        if ($choice -eq '0') { return }
        $proxy = $null
        if ($choice -ne '1') {
            if (-not $CurlPath) {
                Write-Host '  节点检测需要 curl.exe。请先安装 Windows 版 curl 并重新打开向导。' -ForegroundColor Yellow
                continue
            }
            Write-Host '  请粘贴 IP:端口:用户名:密码，或 socks5h://用户名:密码@地址:端口'
            Write-Host '  用户名和密码会明文显示，请勿截屏或共享屏幕。' -ForegroundColor Yellow
            Write-Host '  核对无误后按回车。留空回车可返回上一步。'
            while ($true) {
                $nodeInput = Read-Host '  节点信息'
                if ([string]::IsNullOrWhiteSpace($nodeInput)) { break }
                try {
                    $proxy = ConvertTo-Proxy $nodeInput
                    break
                } catch {
                    Write-Host '  地址无效。请检查格式和端口（1 到 65535），然后重新粘贴。' -ForegroundColor Yellow
                } finally { $nodeInput = $null }
            }
            if (-not $proxy) { continue }
        }
        $modeName = @{'1'='本机';'2'='节点';'3'='本机和节点对比'}[$choice]
        while ($true) {
            $items = @(Read-CheckSections)
            if (-not $items.Count) { break }
            $scopeName = ($items | ForEach-Object { $sectionNames[$_] }) -join '、'
            if ($items.Count -eq 3) { $scopeName = "完整检测（$scopeName）" }
            Write-Host ''
            Write-Host "  确认设置  $modeName · $scopeName  $(Format-PrivateEndpoint $proxy)" -ForegroundColor Green
            Write-Host "  报告目录  $OutDir"
            Write-Host '  检测会访问第三方服务，部分请求由本机直连。报告已隐藏部分 IP，分享前请检查位置等信息。'
            $start = Read-MenuChoice '  回车查询可用出口，输入 2 重选项目，输入 0 退出' @('0','1','2') '1'
            if ($start -eq '2') { continue }
            if ($start -eq '0') { return }
            return @{ Proxy = $proxy; IncludeLocal = ($choice -ne '2'); Items = $items }
        }
    }
}

if (-not $OutDir) {
    if ($Wizard) {
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        if (-not $desktop) { $desktop = $HOME }
        $OutDir = Join-Path $desktop 'NodeCheck'
    } else { $OutDir = (Get-Location).Path }
}
$PX = $null
if ($Wizard) {
    if ($Node -or $Local -or $Sections) { throw '向导模式不能同时指定 -Node、-Local 或 -Sections。' }
    $selection = Read-NodeWizard
    if (-not $selection) { return }
    $PX = $selection.Proxy
    $Local = $selection.IncludeLocal
    $Sections = $selection.Items
}
if ($Node) { $PX = ConvertTo-Proxy $Node }
if ($PX -and -not $CurlPath) { throw '节点模式需要 curl.exe，已停止检测。' }
if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$OutDir = (Get-Item -LiteralPath $OutDir).FullName
$MODE = if ($PX -and $Local) { 'compare' } elseif ($PX) { 'node' } else { 'local' }

$allSections = @('IPQuality', 'NetQuality', 'Leak')
if (-not $Sections -or $Sections.Count -eq 0) {
    Write-Host ''
    Write-Host (' 模式：' + $(switch ($MODE) { 'local' { '本机' } 'node' { '节点' } 'compare' { '本机 + 节点 对比' } })) -ForegroundColor Cyan
    Write-Host ' 选择要执行的检测项（直接回车 = 执行）：' -ForegroundColor Cyan
    $secLabel = @{
        'IPQuality'      = 'IP 质量检测（地理 / 风险评分 / 流媒体解锁）'
        'NetQuality'     = '网络质量检测（三网延迟 / BGP / 测速）'
        'Leak'           = '泄露检测（DNS / WebRTC）'
    }
    $Sections = @()
    foreach ($s in $allSections) {
        Write-Host ('   [{0}] {1}' -f $s, $secLabel[$s]) -NoNewline
        $a = Read-Host '  [Y/n]'
        if ($a -match '^(y|yes|1|)$') { $Sections += $s }
    }
    if ($Sections.Count -eq 0) { throw '没有选择任何段。' }
} elseif ($Sections -contains 'All') { $Sections = $allSections }

# ---------------- API Key 池（直接在脚本里填） ----------------
# 服务名：ipinfo / abuseipdb / ip2location / ipapi_is / ipregistry / ipdata
# 每个服务可填多个 Key，脚本自动轮询；失败的 Key 冷却 15 分钟后重试；留空则走免 Key 源
$KEY_POOL = @{
    ipinfo      = @('61ff729b829617')
    abuseipdb   = @('f0739372fa1a3f551666943989df6605eb96398596849133f7bdbc45f73dac43ae5a1e8dca48646e')
    ip2location = @('')
    ipapi_is    = @('1cfa7f6c7ca9a532205a')
    ipregistry  = @('ira_mH8FrPHLGuiUSUmW1e9PfBqrEqbWX53PUlIR')
    ipdata      = @('f812e3af78ef942c67868a11ba3dc8d5d40011c8b5f17c71bcffec6c')
    vpnapi      = @('e12289ed242341d9af96cea21c2f8b31')
}
$KEYS = @{}
$KEYSTATE = @{}
foreach ($svc in $KEY_POOL.Keys) {
    $vals = @($KEY_POOL[$svc] | ForEach-Object { if ($null -ne $_) { ([string]$_).Trim() } } | Where-Object { $_ -ne '' })
    if ($vals.Count -gt 0) { $KEYS[$svc] = $vals }
}
if ($KeyFile -and (Test-Path $KeyFile)) {
    try {
        $rawKeys = Get-Content $KeyFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($pr in $rawKeys.PSObject.Properties) { if ($pr.Value) { $KEYS[$pr.Name] = @($pr.Value) } }
    } catch { Write-Host ("Key 文件解析失败：" + $_.Exception.Message) -ForegroundColor Yellow }
}
if ($KEYS.Count -gt 0) { Write-Host ("[*] 已载入 Key 池：" + (($KEYS.Keys | ForEach-Object { "$_×$($KEYS[$_].Count)" }) -join ' ')) -ForegroundColor DarkGray }

function Next-Key {
    param([string]$svc)
    $list = $KEYS[$svc]
    if (-not $list -or $list.Count -eq 0) { return $null }
    if (-not $KEYSTATE.ContainsKey($svc)) { $KEYSTATE[$svc] = @{ idx = 0; bad = @{} } }
    $st = $KEYSTATE[$svc]
    for ($i = 0; $i -lt $list.Count; $i++) {
        $k = $list[($st.idx + $i) % $list.Count]
        if (-not $st.bad.ContainsKey($k) -or $st.bad[$k] -lt (Get-Date)) {
            $st.idx = ($st.idx + $i + 1) % $list.Count
            return $k
        }
    }
    return $null
}
function Set-KeyBad {
    param([string]$svc, [string]$k, [int]$Min = 15)
    if (-not $KEYSTATE.ContainsKey($svc)) { $KEYSTATE[$svc] = @{ idx = 0; bad = @{} } }
    $KEYSTATE[$svc].bad[$k] = (Get-Date).AddMinutes($Min)
}

# ---------------- HTTP ----------------
function Invoke-NodeCurl {
    param([string[]]$Arguments, $Proxy, [string]$Family)
    # SOCKS5h 的目标域名由代理解析。对代理入口指定 -6 可能切断 IPv4 入口。
    if (-not $Proxy -and $Family) {
        if ($Family -eq 'IPv4') { $Arguments += '--ipv4' }
        elseif ($Family -eq 'IPv6') { $Arguments += '--ipv6' }
    }
    if ($Proxy) {
        if ($Proxy.Scheme -eq 'socks5h') { $Arguments += @('--socks5-hostname', $Proxy.Label) }
        elseif ($Proxy.Scheme -eq 'socks5') { $Arguments += @('--socks5', $Proxy.Label) }
        else { $Arguments += @('--proxy', "$($Proxy.Scheme)://$($Proxy.Label)") }
    }
    # 原生程序输出按控制台编码解码；不切到 UTF-8 时含中文的 JSON 会被截坏，导致解析失败。
    $prevEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
        if (-not $Proxy) { return & $CurlPath -q @Arguments 2>$null }
        if ($Proxy.User) {
            # 只通过标准输入传递认证信息，避免密码出现在 curl 的进程参数中。
            $OutputEncoding = New-Object Text.UTF8Encoding $false
            $auth = "$($Proxy.User):$($Proxy.Pass)".Replace('\','\\').Replace('"','\"')
            return ('proxy-user = "' + $auth + '"' | & $CurlPath -q --config - @Arguments 2>$null)
        }
        return (& $CurlPath -q @Arguments 2>$null)
    } finally {
        [Console]::OutputEncoding = $prevEnc
    }
}

function Invoke-Curl {
    param([string]$Url, $Proxy, [switch]$NoFollow, [switch]$PlainUA, [int]$Timeout = 0, [hashtable]$Headers, [string]$Family)
    if (-not $Timeout) { $Timeout = $TimeoutSec }
    $agent = if ($PlainUA -or $Url -match 'ipinfo\.check\.place|bash\.ws') { 'curl/8.13.0' } else { $UA }
    if (-not $CurlPath) {
        if ($Proxy) { throw '节点请求需要 curl.exe。' }
        $request = @{ Uri = $Url; TimeoutSec = $Timeout; UserAgent = $agent; UseBasicParsing = $true }
        if ($NoFollow) { $request.MaximumRedirection = 0 }
        if ($Headers) { $request.Headers = $Headers }
        try {
            $content = (Invoke-WebRequest @request -ErrorAction Stop).Content
            if ($content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($content) }
            return $content
        } catch { return $null }
    }
    $a = @('-s', '--max-time', "$Timeout", '-A', $agent)
    if (-not $NoFollow) { $a += '-L' }
    if ($Headers) { foreach ($h in $Headers.Keys) { $a += @('-H', ("{0}: {1}" -f $h, $Headers[$h])) } }
    $a += $Url
    $o = Invoke-NodeCurl -Arguments $a -Proxy $Proxy -Family $Family
    if ($null -eq $o) { return $null }
    $s = ($o -join "`n")
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    return $s
}
function Get-JsonC {
    param([string]$Url, $Proxy, [switch]$NoFollow, [int]$Timeout = 0, [hashtable]$Headers)
    $t = Invoke-Curl -Url $Url -Proxy $Proxy -NoFollow:$NoFollow -Timeout $Timeout -Headers $Headers
    if (-not $t) { return $null }
    try { return ($t | ConvertFrom-Json) } catch { return $null }
}

function Get-JsonRetry {
    # 带 Key 的源偶发 429/瞬断时补一次，避免整行缺失。
    param([string]$Url, $Proxy, [int]$Timeout = 15, [hashtable]$Headers, [int]$Tries = 2, [int]$GapMs = 500)
    for ($i = 0; $i -lt $Tries; $i++) {
        $j = Get-JsonC -Url $Url -Proxy $Proxy -Timeout $Timeout -Headers $Headers
        if ($j) { return $j }
        if ($i -lt $Tries - 1) { Start-Sleep -Milliseconds $GapMs }
    }
    return $null
}

# ---------------- SOCKS5 建连计时 ----------------
function Measure-Socks5Tcp {
    param($Sock, [string]$Target, [int]$Port, [int]$TimeoutMs = 3000)
    # 去掉 IPv6 字面量的 %scope 后缀，SOCKS5 请求里不能带。
    $Target = ($Target -split '%')[0]
    $c = New-Object Net.Sockets.TcpClient; $c.NoDelay = $true
    try { $c.Connect($Sock.Host, $Sock.Port) } catch { return $null }
    try {
        $s = $c.GetStream(); $s.ReadTimeout = $TimeoutMs; $s.WriteTimeout = $TimeoutMs
        $b = New-Object byte[] 2
        if ($Sock.User) {
            $s.Write([byte[]](5, 2, 0, 2), 0, 4)
            if ($s.Read($b, 0, 2) -lt 2 -or $b[1] -ne 2) { return $null }
            $ub = [Text.Encoding]::ASCII.GetBytes($Sock.User); $pb = [Text.Encoding]::ASCII.GetBytes($Sock.Pass)
            $ab = New-Object byte[] (3 + $ub.Length + $pb.Length)
            $ab[0] = 1; $ab[1] = [byte]$ub.Length; [Array]::Copy($ub, 0, $ab, 2, $ub.Length)
            $ab[2 + $ub.Length] = [byte]$pb.Length; [Array]::Copy($pb, 0, $ab, 3 + $ub.Length, $pb.Length)
            $s.Write($ab, 0, $ab.Length)
            if ($s.Read($b, 0, 2) -lt 2 -or $b[1] -ne 0) { return $null }
        } else {
            $s.Write([byte[]](5, 1, 0), 0, 3)
            if ($s.Read($b, 0, 2) -lt 2 -or $b[1] -ne 0) { return $null }
        }
        $ipo = $null
        $parsed = [Net.IPAddress]::TryParse($Target, [ref]$ipo)
        if ($parsed -and $ipo.IsIPv4MappedToIPv6) { $ipo = $ipo.MapToIPv4() }
        if ($parsed -and $ipo.AddressFamily -eq 'InterNetworkV6') {
            # IPv6 字面量用 ATYP=4，后接 16 字节地址。
            $ib = $ipo.GetAddressBytes(); $req = New-Object byte[] 22
            $req[0] = 5; $req[1] = 1; $req[2] = 0; $req[3] = 4
            [Array]::Copy($ib, 0, $req, 4, 16)
            $req[20] = [byte][math]::Floor($Port / 256); $req[21] = [byte]($Port -band 255)
        } elseif ($parsed) {
            $ib = $ipo.GetAddressBytes(); $req = New-Object byte[] 10
            $req[0] = 5; $req[1] = 1; $req[2] = 0; $req[3] = 1
            $req[4] = $ib[0]; $req[5] = $ib[1]; $req[6] = $ib[2]; $req[7] = $ib[3]
            $req[8] = [byte][math]::Floor($Port / 256); $req[9] = [byte]($Port -band 255)
        } else {
            $db = [Text.Encoding]::ASCII.GetBytes($Target); $req = New-Object byte[] (7 + $db.Length)
            $req[0] = 5; $req[1] = 1; $req[2] = 0; $req[3] = 3; $req[4] = [byte]$db.Length
            [Array]::Copy($db, 0, $req, 5, $db.Length)
            $req[5 + $db.Length] = [byte][math]::Floor($Port / 256); $req[6 + $db.Length] = [byte]($Port -band 255)
        }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $s.Write($req, 0, $req.Length)
        $resp = New-Object byte[] 260
        $n = $s.Read($resp, 0, 260)
        $sw.Stop()
        if ($n -lt 2 -or $resp[1] -ne 0) { return $null }
        return [int]$sw.ElapsedMilliseconds
    } catch { return $null } finally { $c.Close() }
}

# =====================================================================
#  采集
# =====================================================================
$PROVS = @(
    @{c='bj';s='北京'},@{c='tj';s='天津'},@{c='he';s='河北'},@{c='sx';s='山西'},@{c='nm';s='内蒙古'},
    @{c='ln';s='辽宁'},@{c='jl';s='吉林'},@{c='hl';s='黑龙江'},@{c='sh';s='上海'},@{c='js';s='江苏'},
    @{c='zj';s='浙江'},@{c='ah';s='安徽'},@{c='fj';s='福建'},@{c='jx';s='江西'},@{c='sd';s='山东'},
    @{c='ha';s='河南'},@{c='hb';s='湖北'},@{c='hn';s='湖南'},@{c='gd';s='广东'},@{c='gx';s='广西'},
    @{c='hi';s='海南'},@{c='cq';s='重庆'},@{c='sc';s='四川'},@{c='gz';s='贵州'},@{c='yn';s='云南'},
    @{c='xz';s='西藏'},@{c='sn';s='陕西'},@{c='gs';s='甘肃'},@{c='qh';s='青海'},@{c='nx';s='宁夏'},@{c='xj';s='新疆'}
)

function Read-AddressFamilies {
    Write-Host '  选择要检测的出口（每个出口单独生成报告）' -ForegroundColor Cyan
    Write-Host '  [1] IPv4    [2] IPv6    [3] 全选    [0] 退出'
    while ($true) {
        $answer = Read-Host '  输入编号，可用空格多选，例如 1 2，回车全选'
        if ($null -eq $answer) { return }
        $digits = $answer -replace '\s+', ''
        if ($digits -eq '0') { return }
        if (-not $digits -or $digits -eq '3') { $digits = '12' }
        if ($digits -match '^[12]+$') {
            if ($digits.Contains('1')) { 'IPv4' }
            if ($digits.Contains('2')) { 'IPv6' }
            return
        }
        Write-Host '  请输入 1、2、1 2，或单独输入 3 全选、0 退出。' -ForegroundColor Yellow
    }
}

function Get-ExitAddress {
    param($Proxy, [ValidateSet('IPv4','IPv6')][string]$Family)
    $url = if ($Family -eq 'IPv4') { 'https://api.ipify.org' } else { 'https://api6.ipify.org' }
    $expected = if ($Family -eq 'IPv4') { 'InterNetwork' } else { 'InterNetworkV6' }
    foreach ($endpoint in @($url, 'https://www.cloudflare.com/cdn-cgi/trace')) {
        try {
            $raw = Invoke-Curl -Url $endpoint -Proxy $Proxy -Family $Family -Timeout ([Math]::Min(5, $TimeoutSec))
            if (-not $raw) { continue }
            if ($endpoint -ne $url) {
                if ($raw -notmatch '(?m)^ip=([^\r\n]+)') { continue }
                $raw = $Matches[1]
            }
            $value = $raw.Trim()
            if ($value -notmatch '^(?:[0-9]{1,3}\.){3}[0-9]{1,3}$' -and $value -notmatch ':') { continue }
            $parsed = $null
            if (-not [Net.IPAddress]::TryParse($value, [ref]$parsed)) { continue }
            if ($parsed.IsIPv4MappedToIPv6) { $parsed = $parsed.MapToIPv4() }
            if ($parsed.AddressFamily.ToString() -eq $expected -and
                -not [Net.IPAddress]::IsLoopback($parsed) -and -not $parsed.IsIPv6LinkLocal -and
                $parsed.ToString() -notin @('0.0.0.0','::')) { return $parsed.ToString() }
        } catch { continue }
    }
    return $null
}

function Get-Identity {
    param($Proxy, [string]$ip)
    $o = [ordered]@{ ip = $ip; asn = ''; asnNum = ''; asnOrg = ''; city = ''; country = ''; countryCode = ''; tz = ''; useCC = ''; useCN = ''; reg = ''; regCN = ''; lat = $null; lon = $null }

    $w = Get-JsonC "https://ipwho.is/$ip" -Proxy $Proxy -Timeout 15
    if ($w -and $w.success) {
        $o.city = [string]$w.city; $o.country = [string]$w.country; $o.countryCode = [string]$w.country_code
        $o.tz = [string]$w.timezone.id; $o.asnNum = [string]$w.connection.asn; $o.asnOrg = [string]$w.connection.isp
        if ($w.latitude) { $o.lat = [double]$w.latitude; $o.lon = [double]$w.longitude }
        $o.asn = ('AS{0} {1}' -f $w.connection.asn, $w.connection.isp)
    }
    $ii = Get-JsonC "https://ipinfo.io/$ip/json" -Proxy $Proxy -Timeout 12
    if ($ii -and $ii.ip) {
        if (-not $o.city -and $ii.city) { $o.city = [string]$ii.city }
        if (-not $o.tz -and $ii.timezone) { $o.tz = [string]$ii.timezone }
        if ($ii.org) { $o.asn = [string]$ii.org; if ($ii.org -match 'AS(\d+)') { $o.asnNum = $Matches[1] } }
    }
    $ia = Get-JsonC "http://ip-api.com/json/$ip`?fields=status,country,countryCode,city,isp,org,as,timezone" -Proxy $Proxy -Timeout 12
    if ($ia -and $ia.status -eq 'success') {
        if (-not $o.city -and $ia.city) { $o.city = [string]$ia.city }
        $o.useCC = [string]$ia.countryCode; $o.useCN = [string]$ia.country
        if (-not $o.tz -and $ia.timezone) { $o.tz = [string]$ia.timezone }
        if (-not $o.asn -and $ia.as) { $o.asn = [string]$ia.as }
        if (-not $o.asnOrg) { $o.asnOrg = [string]$ia.isp }
    }
    $mm = Get-JsonC "$API/$ip`?lang=cn" -Proxy $Proxy -NoFollow -Timeout 15
    if ($mm -and $mm.ASN) {
        if ($mm.ASN.AutonomousSystemNumber) { $o.asnNum = [string]$mm.ASN.AutonomousSystemNumber }
        if ($mm.ASN.AutonomousSystemOrganization) { $o.asnOrg = [string]$mm.ASN.AutonomousSystemOrganization }
        if ($mm.City.Name) { $o.city = [string]$mm.City.Name }
        if ($mm.Country.IsoCode) { $o.useCC = [string]$mm.Country.IsoCode; $o.useCN = [string]$mm.Country.Name }
        if ($mm.Country.RegisteredCountry.IsoCode) { $o.reg = [string]$mm.Country.RegisteredCountry.IsoCode; $o.regCN = [string]$mm.Country.RegisteredCountry.Name }
        if ($mm.City.Location.TimeZone) { $o.tz = [string]$mm.City.Location.TimeZone }
    }
    # 聚合站不可用时用 ipinfo Lite 补身份；带 Token 才有稳定额度。
    $infoKey = Next-Key 'ipinfo'
    if ($infoKey) {
        $li = Get-JsonRetry -Url "https://api.ipinfo.io/lite/$ip" -Proxy $Proxy -Timeout 15 -Headers @{ Authorization = "Bearer $infoKey" }
        if ($li -and ($li.country_code -or $li.asn)) {
            if (-not $o.useCC -and $li.country_code) { $o.useCC = [string]$li.country_code }
            if (-not $o.useCN -and $li.country) { $o.useCN = [string]$li.country }
            if (-not $o.asnNum -and $li.asn) { $o.asnNum = ([string]$li.asn -replace '^AS', '') }
            if ($li.as_name) {
                if (-not $o.asnOrg) { $o.asnOrg = [string]$li.as_name }
                if (-not $o.asn -and $o.asnNum) { $o.asn = ('AS{0} {1}' -f $o.asnNum, $li.as_name) }
            }
        } else { Set-KeyBad 'ipinfo' $infoKey }
    }
    # 注册地兜底：RIPE Stat 的 whois 聚合覆盖五大 RIR，免 Key，比 RDAP 字段稳定。
    if (-not $o.reg) {
        $ws = Get-JsonRetry -Url "https://stat.ripe.net/data/whois/data.json?resource=$ip" -Proxy $Proxy -Timeout 15
        if ($ws -and $ws.data -and $ws.data.records) {
            foreach ($rec in @($ws.data.records)) {
                foreach ($a in @($rec)) {
                    if ($a -and ([string]$a.key -match '^country$') -and $a.value) { $o.reg = ([string]$a.value).ToUpperInvariant(); break }
                }
                if ($o.reg) { break }
            }
            if ($o.reg) { $o.regCN = $o.reg }
        }
    }
    if (-not $o.useCC) { $o.useCC = $o.countryCode }
    if (-not $o.useCN) { $o.useCN = $o.country }
    if ($o.asn -match 'AS(\d+)') { $o.asnNum = $Matches[1] }
    if (-not $o.asnOrg -and $o.asn) { $o.asnOrg = ($o.asn -replace '^AS\d+\s+', '') }
    return $o
}
function Get-Risk {
    param($Proxy, [string]$ip, $id)
    $r = [ordered]@{ rows = @(); factors = @{}; sources = @() }
    $srcState = New-Object 'System.Collections.Generic.List[object]'

    # ---- 免 Key / 聚合源：能拿到就用，拿不到不阻塞后面的直连源 ----
    $i2 = Get-JsonC "$API/$ip`?db=ip2location" -Proxy $Proxy -NoFollow
    $sc = Get-JsonC "$API/$ip`?db=scamalytics" -Proxy $Proxy -NoFollow
    $ap = Get-JsonC "$API/$ip`?db=ipapi" -Proxy $Proxy -NoFollow
    $ab = Get-JsonC "$API/$ip`?db=abuseipdb" -Proxy $Proxy -NoFollow
    $ir = Get-JsonC "$API/$ip`?db=ipregistry" -Proxy $Proxy -NoFollow
    $wid = Get-JsonC "https://ipinfo.io/widget/demo/$ip" -Proxy $Proxy
    $srcState.Add(@{ name = '聚合站'; ok = [bool]($i2 -or $sc -or $ap -or $ab -or $ir) })

    # ---- 直连源（带 Key 轮询；失败冷却 15 分钟）----
    if (-not $i2) {
        $k = Next-Key 'ip2location'
        if ($k) {
            $r2 = Get-JsonRetry -Url "https://api.ip2location.io/?key=$k&ip=$ip" -Proxy $Proxy -Timeout 20
            if ($r2 -and $r2.ip) { $i2 = [pscustomobject]@{ fraud_score = $r2.fraud_score; usage_type = $r2.usage_type; as_info = [pscustomobject]@{ as_usage_type = $r2.usage_type }; is_proxy = $r2.is_proxy; is_vpn = $null; is_datacenter = $null; is_abuser = $null; is_tor = $null; is_crawler = $null; country_code = $r2.country_code } }
            else { Set-KeyBad 'ip2location' $k }
        }
    }
    # ipapi.is：聚合站缺失时直连；无 Key 也能拿精简结果。
    $apKey = Next-Key 'ipapi_is'
    if (-not $ap -or -not $ap.ip) {
        $hd = @{}
        if ($apKey) { $hd['Authorization'] = "Bearer $apKey" }
        $d = Get-JsonRetry -Url "https://api.ipapi.is/?q=$ip" -Proxy $Proxy -Timeout 20 -Headers $hd
        if ($d -and $d.ip) { $ap = $d } elseif ($apKey) { Set-KeyBad 'ipapi_is' $apKey }
    }
    $srcState.Add(@{ name = 'ipapi.is'; ok = [bool]($ap -and $ap.ip) })

    if (-not $ab) {
        $k = Next-Key 'abuseipdb'
        if ($k) {
            $r2 = Get-JsonRetry -Url "https://api.abuseipdb.com/api/v2/check?ipAddress=$ip&maxAgeInDays=90" -Proxy $Proxy -Timeout 20 -Headers @{ Key = $k; Accept = 'application/json' }
            if ($r2 -and $r2.data) { $ab = [pscustomobject]@{ data = [pscustomobject]@{ abuseConfidenceScore = $r2.data.abuseConfidenceScore; usageType = $r2.data.usageType } } }
            else { Set-KeyBad 'abuseipdb' $k }
        }
    }
    $srcState.Add(@{ name = 'AbuseIPDB'; ok = [bool]($ab -and $null -ne $ab.data.abuseConfidenceScore) })

    # ipdata：威胁标记较全，免费档禁止商用。
    $ipd = $null
    $k = Next-Key 'ipdata'
    if ($k) {
        $ipd = Get-JsonRetry -Url "https://api.ipdata.co/$ip`?api-key=$k" -Proxy $Proxy -Timeout 20
        if ($ipd -and -not $ipd.ip) { $ipd = $null; Set-KeyBad 'ipdata' $k }
    }
    $srcState.Add(@{ name = 'ipdata'; ok = [bool]$ipd })

    if (-not $ir) {
        $key = Next-Key 'ipregistry'
        if ($key) {
            $ir = Get-JsonRetry -Url "https://api.ipregistry.co/${ip}?hostname=true&key=$key" -Proxy $Proxy -Timeout 15
            if (-not $ir) { Set-KeyBad 'ipregistry' $key }
        }
    }
    $srcState.Add(@{ name = 'ipregistry'; ok = [bool]$ir })

    # vpnapi.io：只判 VPN/代理/Tor，响应小、速度快。
    $vp = $null
    $k = Next-Key 'vpnapi'
    if ($k) {
        $vp = Get-JsonRetry -Url "https://vpnapi.io/api/$ip`?key=$k" -Proxy $Proxy -Timeout 15
        if ($vp -and -not $vp.ip) { $vp = $null; Set-KeyBad 'vpnapi' $k }
    }
    $srcState.Add(@{ name = 'vpnapi.io'; ok = [bool]$vp })

    # ---- 风险评分行：每个源独立判断，缺谁都不影响其他行 ----
    $rows = @()
    if ($i2 -and $null -ne $i2.fraud_score) { $rows += @{ n = 'IP2Location'; score = "$([int]$i2.fraud_score)"; lvl = 'low'; proxy = $i2.is_proxy; vpn = $i2.is_vpn; dc = $i2.is_datacenter; abuse = $i2.is_abuser } }
    if ($sc -and $null -ne $sc.scamalytics.scamalytics_score) { $rows += @{ n = 'Scamalytics'; score = "$([int]$sc.scamalytics.scamalytics_score)"; lvl = 'low'; proxy = $sc.external_datasources.firehol.is_proxy; vpn = $sc.scamalytics.scamalytics_proxy.is_vpn; dc = $sc.scamalytics.scamalytics_proxy.is_datacenter; abuse = $sc.scamalytics.is_blacklisted_external } }
    if ($ap -and $ap.company -and $null -ne $ap.company.abuser_score) {
        $scoreTxt = ('{0:N2}%' -f [double]([string]$ap.company.abuser_score -replace '[^0-9.]', ''))
        $rows += @{ n = 'ipapi.is'; score = $scoreTxt; lvl = 'low'; proxy = $ap.is_proxy; vpn = $ap.is_vpn; dc = $ap.is_datacenter; abuse = $ap.is_abuser }
    } elseif ($ap -and $null -ne $ap.is_proxy) {
        $rows += @{ n = 'ipapi.is'; score = '—'; lvl = 'na'; proxy = $ap.is_proxy; vpn = $ap.is_vpn; dc = $ap.is_datacenter; abuse = $ap.is_abuser }
    }
    if ($ab -and $null -ne $ab.data.abuseConfidenceScore) { $rows += @{ n = 'AbuseIPDB'; score = "$([int]$ab.data.abuseConfidenceScore)"; lvl = 'low'; proxy = $wid.data.privacy.proxy; vpn = $wid.data.privacy.vpn; dc = $wid.data.privacy.hosting; abuse = $null } }
    if ($ipd -and $ipd.threat) { $rows += @{ n = 'ipdata'; score = '—'; lvl = 'na'; proxy = $ipd.threat.is_proxy; vpn = $ipd.threat.is_vpn; dc = $ipd.threat.is_datacenter; abuse = $ipd.threat.is_known_abuser } }
    if ($vp -and $vp.security) { $rows += @{ n = 'VPNAPI'; score = '—'; lvl = 'na'; proxy = $vp.security.proxy; vpn = $vp.security.vpn; dc = $null; abuse = $null } }
    if ($ir -and $ir.security) { $rows += @{ n = 'ipregistry'; score = '—'; lvl = 'na'; proxy = $ir.security.is_proxy; vpn = $ir.security.is_vpn; dc = $ir.security.is_cloud_provider; abuse = $ir.security.is_abuser } }
    if (@($rows).Count -eq 0) {
        $fx = Get-JsonC "http://ip-api.com/json/$ip`?fields=status,proxy,hosting,mobile" -Proxy $Proxy -Timeout 12
        if ($fx -and $fx.status -eq 'success') {
            $rows += @{ n = 'ip-api'; score = '—'; lvl = 'na'; proxy = $fx.proxy; vpn = $null; dc = $fx.hosting; abuse = $null }
        }
        $scHtml = Invoke-Curl "https://scamalytics.com/ip/$ip" -Proxy $Proxy -Timeout 15
        if ($scHtml) {
            $fs = [regex]::Match($scHtml, 'Fraud Score:\s*(\d+)').Groups[1].Value
            if ($fs) { $rows += @{ n = 'Scamalytics'; score = $fs; lvl = 'na'; proxy = $null; vpn = $null; dc = $null; abuse = $null } }
        }
    }
    $r.rows = $rows
    # 风险因子矩阵（8 库，字段缺失填 $null）
    $mx = [ordered]@{}
    $mx['IP2Location'] = @{ cc = $i2.country_code; proxy = $i2.is_proxy; tor = $i2.is_tor; vpn = $i2.is_vpn; dc = $i2.is_datacenter; abuse = $i2.is_abuser; bot = $i2.is_crawler }
    $mx['ipapi'] = @{ cc = $ap.location.country_code; proxy = $ap.is_proxy; tor = $ap.is_tor; vpn = $ap.is_vpn; dc = $ap.is_datacenter; abuse = $ap.is_abuser; bot = $ap.is_crawler }
    $mx['ipregistry'] = @{ cc = $ir.location.country.code; proxy = $ir.security.is_proxy; tor = $ir.security.is_tor; vpn = $ir.security.is_vpn; dc = $ir.security.is_cloud_provider; abuse = $ir.security.is_abuser; bot = $ir.security.is_crawler }
    $mx['VPNAPI'] = @{ cc = $vp.location.country_code; proxy = $vp.security.proxy; tor = $vp.security.tor; vpn = $vp.security.vpn; dc = $null; abuse = $null; bot = $null }
    $mx['Scamalytics'] = @{ cc = $sc.external_datasources.maxmind_geolite2.ip_country_code; proxy = $sc.external_datasources.firehol.is_proxy; tor = $sc.external_datasources.x4bnet.is_tor; vpn = $sc.scamalytics.scamalytics_proxy.is_vpn; dc = $sc.scamalytics.scamalytics_proxy.is_datacenter; abuse = $sc.scamalytics.is_blacklisted_external; bot = $sc.external_datasources.x4bnet.is_blacklisted_spambot }
    $mx['ipdata'] = @{ cc = $ipd.country_code; proxy = $ipd.threat.is_proxy; tor = $ipd.threat.is_tor; vpn = $ipd.threat.is_vpn; dc = $ipd.threat.is_datacenter; abuse = $ipd.threat.is_known_abuser; bot = $null }
    $mx['IPinfo'] = @{ cc = $id.useCC; proxy = $wid.data.privacy.proxy; tor = $wid.data.privacy.tor; vpn = $wid.data.privacy.vpn; dc = $wid.data.privacy.hosting; abuse = $null; bot = $null }
    $mx['IPWHOIS'] = @{ cc = $id.useCC; proxy = $null; tor = $null; vpn = $null; dc = $null; abuse = $null; bot = $null }
    $r.matrix = $mx
    $r.sources = @($srcState | ForEach-Object { [pscustomobject]@{ name = $_.name; ok = [bool]$_.ok } })
    $r.usage = @(
        $(if ($wid.data.asn.type) { Map-Type $wid.data.asn.type } else { '—' }),
        $(if ($ir.connection.type) { Map-Type $ir.connection.type } else { '—' }),
        $(if ($ap.asn.type) { Map-Type $ap.asn.type } else { '—' }),
        $(if ($i2.usage_type) { Map-Type $i2.usage_type } else { '—' }),
        $(if ($ab.data.usageType) { Map-Type $ab.data.usageType } else { '—' })
    )
    $r.company = @(
        $(if ($wid.data.company.type) { Map-Type $wid.data.company.type } else { '—' }),
        $(if ($ir.company.type) { Map-Type $ir.company.type } else { '—' }),
        $(if ($ap.company.type) { Map-Type $ap.company.type } else { '—' }),
        $(if ($i2.as_info.as_usage_type) { Map-Type $i2.as_info.as_usage_type } else { '—' }),
        '—'
    )
    return $r
}
function Map-Type {
    param($v)
    $t = @{ 'isp' = '家宽'; 'business' = '商业'; 'hosting' = '机房'; 'dch' = '机房'; 'data_center' = '机房'
        'fixed line isp' = '家宽'; 'fixed_line_isp' = '家宽'; 'residential' = '家宽'; 'organization' = '组织'
        'commercial' = '商业'; 'education' = '教育'; 'cloud_provider' = '云服务商'; 'content_delivery_network' = 'CDN' }
    $k = ([string]$v).ToLower()
    if ($t.ContainsKey($k)) { return $t[$k] }
    return [string]$v
}

function Get-Streaming {
    param($Proxy, [string]$useCC, [string]$Family)
    $svc = @()
    $t = Invoke-Curl 'https://www.tiktok.com/' -Proxy $Proxy -Family $Family
    $rg = if ($t) { ([regex]::Match($t, '"region":"([A-Z]{2})"')).Groups[1].Value } else { '' }
    $svc += @{ n = 'TikTok'; st = $(if ($t) { '解锁' } else { '失败' }); rg = $(if ($rg) { $rg } else { '—' }); md = $(if ($rg -and $rg -eq $useCC) { '原生' } elseif ($rg) { '代理' } else { '—' }) }

    $t = Invoke-Curl 'https://www.youtube.com/premium' -Proxy $Proxy -Family $Family
    $gl = if ($t) { ([regex]::Match($t, '"GL":"([A-Z]{2})"')).Groups[1].Value } else { '' }
    $svc += @{ n = 'YouTube'; st = $(if ($t) { '解锁' } else { '失败' }); rg = $(if ($gl) { $gl } else { '—' }); md = $(if ($gl -and $gl -eq $useCC) { '原生' } elseif ($gl) { '代理' } else { '—' }) }

    $t = Invoke-Curl 'https://chatgpt.com/cdn-cgi/trace' -Proxy $Proxy -Family $Family
    $loc = if ($t) { ([regex]::Match($t, '(?m)^loc=(.+)$')).Groups[1].Value } else { '' }
    $svc += @{ n = 'ChatGPT'; st = $(if ($loc) { '解锁' } else { '失败' }); rg = $(if ($loc) { $loc } else { '—' }); md = $(if ($loc -and $loc -eq $useCC) { '原生' } elseif ($loc) { '代理' } else { '—' }) }

    $t = Invoke-Curl 'https://www.disneyplus.com/' -Proxy $Proxy -Family $Family
    $dreg = ''
    if ($t) { $m2 = [regex]::Match($t, '/([a-z]{2})-[a-z]{2}/'); if ($m2.Success) { $dreg = $m2.Groups[1].Value.ToUpper() } }
    $svc += @{ n = 'Disney+'; st = $(if ($t) { '解锁' } else { '失败' }); rg = $(if ($dreg) { $dreg } else { '—' }); md = $(if ($dreg -and $dreg -eq $useCC) { '原生' } elseif ($dreg) { '代理' } else { '—' }) }

    $t = Invoke-Curl 'https://www.primevideo.com/' -Proxy $Proxy -Family $Family
    $pv = if ($t) { ([regex]::Match($t, '"currentTerritory":"([A-Z]{2})"')).Groups[1].Value } else { '' }
    $svc += @{ n = 'Amazon PV'; st = $(if ($t) { '解锁' } else { '失败' }); rg = $(if ($pv) { $pv } else { '—' }); md = $(if ($pv -and $pv -eq $useCC) { '原生' } elseif ($pv) { '代理' } else { '—' }) }

    $t = Invoke-Curl 'https://www.reddit.com/' -Proxy $Proxy -Family $Family
    $blocked = ($t -and $t -match 'blocked|whoa there|Access Denied')
    $svc += @{ n = 'Reddit'; st = $(if ($blocked) { '受限' } elseif ($t) { '解锁' } else { '失败' }); rg = $(if ($t -and -not $blocked) { $useCC } else { '—' }); md = $(if ($t -and -not $blocked) { '原生' } else { '—' }) }

    $t = Invoke-Curl 'https://www.netflix.com/title/81215567' -Proxy $Proxy -Family $Family
    $nfBlocked = ($t -and $t -match 'not available in your country|Not Available|Oh no!')
    $svc += @{ n = 'Netflix'; st = $(if ($nfBlocked) { '受限' } elseif ($t) { '解锁' } else { '失败' }); rg = $(if ($t -and -not $nfBlocked) { $useCC } else { '—' }); md = $(if ($t -and -not $nfBlocked) { '原生' } else { '—' }) }
    return $svc
}

function Get-DnsLeak {
    param($Proxy, [string]$exitAsnNum, [string]$Family)
    $id = Get-Random -Minimum 10000000 -Maximum 99999999
    $null = Invoke-Curl "https://bash.ws/dnsleak/test/$id" -Timeout 20
    $rnd = New-Object Random
    for ($i = 0; $i -lt 15; $i++) {
        $n = $rnd.Next(1000000000, 2147483647)
        $null = Invoke-Curl "https://$n.$id.bash.ws/css/z.css" -Proxy $Proxy -Timeout 4 -Family $Family
    }
    $j = $null
    foreach ($wait in @(3, 4, 5)) {
        Start-Sleep -Seconds $wait
        $j = Get-JsonC "https://bash.ws/dnsleak/test/$id`?json" -Timeout 20
        if ($j -and @($j | Where-Object { $_.type -eq 'dns' }).Count -gt 0) { break }
    }
    $dns = @()
    if ($j) { $dns = @($j | Where-Object { $_.type -eq 'dns' }) }
    $list = @()
    foreach ($d in $dns) {
        $asnStr = [string]$d.asn
        $short = ($asnStr -replace '\s+.*$', '')
        $isPub = ($asnStr -match 'CloudFlare|Google|Quad9|Cisco|OpenDNS|Oracle|Amazon')
        $same = ($exitAsnNum -and $asnStr -match "(^|\s)AS$exitAsnNum\b")
        $list += [pscustomobject]@{ ip = $d.ip; country_name = $d.country_name; asn = $asnStr; shortAsn = $short
            isPublic = $isPub; sameExit = [bool]$same; foreign = (-not $same -and -not $isPub) }
    }
    $foreign = @($list | Where-Object { $_.foreign }).Count
    $pubCount = @($list | Where-Object { $_.isPublic }).Count
    $sameCount = @($list | Where-Object { $_.sameExit }).Count
    $verdict = 'unknown'
    if ($list.Count -gt 0) {
        if ($foreign -gt 0) { $verdict = 'leak' }
        elseif ($sameCount -gt 0) { $verdict = 'safe' }
        elseif ($pubCount -eq $list.Count) { $verdict = 'public' }
        else { $verdict = 'safe' }
    }
    return [pscustomobject]@{ resolvers = $list; verdict = $verdict; foreign = $foreign; pubCount = $pubCount; sameCount = $sameCount }
}

function Format-IPText {
    param([string]$Text)
    if (-not $Text) { return '' }
    $parsed = $null
    if ([Net.IPAddress]::TryParse(($Text -split '%')[0].Trim(), [ref]$parsed)) {
        if ($parsed.IsIPv4MappedToIPv6) { $parsed = $parsed.MapToIPv4() }
        return $parsed.ToString()
    }
    return ([string]$Text).Trim()
}

function Invoke-WebRtcProbe {
    # 单次浏览器采样：返回页面看到的 HTTP 出口与 WebRTC 公共地址。
    param($Browser, [string]$ProxyArg, [switch]$ForceNoUdp, [string]$WorkRoot)
    $opts = @('--headless=new', '--disable-gpu', '--no-first-run', '--disable-extensions')
    if ($ProxyArg) { $opts += "--proxy-server=$ProxyArg" }
    if ($ForceNoUdp) { $opts += '--force-webrtc-ip-handling-policy=disable_non_proxied_udp' }
    $opts += "--user-data-dir=$(Join-Path $WorkRoot ([guid]::NewGuid().ToString('N')))"
    $opts += @('--virtual-time-budget=20000', '--dump-dom', 'https://browserleaks.com/webrtc')
    try { $dom = & $Browser @opts 2>$null | Out-String } catch { return $null }
    if (-not $dom) { return $null }
    $txt = ($dom -replace '<script[\s\S]*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ')
    $remote = ([regex]::Match($txt, 'Your Remote IP[\s\S]{0,80}?IPv[46] Address\s+(\S+)')).Groups[1].Value
    $public = ([regex]::Match($txt, 'Public IP Address\s+(\S+)')).Groups[1].Value
    $local = ([regex]::Match($txt, 'Local IP Address\s+(\S+)')).Groups[1].Value
    $k = $txt.IndexOf('Your WebRTC IP')
    $seg = if ($k -ge 0) { $txt.Substring($k, [Math]::Min(160, $txt.Length - $k)) } else { '' }
    $page = if ($seg -match 'No Leak') { 'No Leak' } elseif ($seg -match 'Leak') { 'Leak' } else { 'unknown' }
    return [pscustomobject]@{ remote = (Format-IPText $remote); public = (Format-IPText $public); local = $local; page = $page }
}

function Compare-WebRtcRoute {
    # SOCKS5 不转发 UDP：W 等于本机出口就是泄露，等于代理出口才算走通。
    param([string]$WebRtcIP, [string]$ProxyIP, [string]$LocalIP, [switch]$HasProxy)
    if (-not $WebRtcIP) { return 'nodata' }
    $w = Format-IPText $WebRtcIP; $p = Format-IPText $ProxyIP; $l = Format-IPText $LocalIP
    if (-not $HasProxy) {
        if ($l -and $w -ceq $l) { return 'safe' }
        return 'unknown'
    }
    if ($p -and $l -and $p -ceq $l) { return 'indeterminate' }
    if ($p -and $w -ceq $p) { return 'safe' }
    if ($l -and $w -ceq $l) { return 'leak' }
    return 'unknown'
}

function Get-WebRTC {
    # 有节点且无需认证时让浏览器走 SOCKS5；SOCKS5 不带 UDP，所以同时取本机出口做比对。
    param($Proxy, [string]$ExitIP = '', [string]$Family = 'IPv4')
    $browser = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $browser) { return $null }
    # 浏览器命令行不支持 SOCKS5 用户名密码，带认证的节点只能跳过。
    if ($Proxy -and $Proxy.User) { return $null }
    $mode = if ($Proxy) { 'proxy' } else { 'local' }
    $proxyArg = if ($Proxy) { ('socks5://{0}:{1}' -f $Proxy.Host, $Proxy.Port) } else { $null }
    $work = Join-Path $RunDir ('webrtc-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        $probe = Invoke-WebRtcProbe -Browser $browser -ProxyArg $proxyArg -WorkRoot $work
        if (-not $probe) { return $null }
        $localEgress = $ExitIP
        $localKnown = $true
        if ($Proxy) {
            $url = if ($Family -eq 'IPv6') { 'https://api6.ipify.org' } else { 'https://api.ipify.org' }
            $raw = Invoke-Curl -Url $url -Timeout 15
            if ($raw) { $localEgress = Format-IPText $raw } else { $localKnown = $false }
        }
        # 本机没有同协议出口时无法比对，不能当成“同机代理”。
        $verdict = if ($Proxy -and -not $localKnown) { 'nocompare' } else {
            Compare-WebRtcRoute -WebRtcIP $probe.public -ProxyIP $ExitIP -LocalIP $localEgress -HasProxy:([bool]$Proxy)
        }
        $forced = $null
        if ($Proxy) { $forced = Invoke-WebRtcProbe -Browser $browser -ProxyArg $proxyArg -ForceNoUdp -WorkRoot $work }
        return [pscustomobject]@{
            mode = $mode; verdict = $verdict; page = $probe.page
            remote = $probe.remote; public = $probe.public; local = $probe.local
            exitIP = (Format-IPText $ExitIP); localEgress = (Format-IPText $localEgress)
            localKnown = $localKnown
            forcedPublic = $(if ($forced) { Format-IPText $forced.public } else { '' })
        }
    } catch { return $null }
}

function Get-WebRTCNote {
    param($Proxy, $Result)
    if ($Proxy -and $Proxy.User) { return '代理需要用户名密码，浏览器命令无法携带该凭据，WebRTC 未测。' }
    if (-not $Result) { return 'WebRTC 未测到：本机没有 Chrome 或 Edge，或页面加载失败。' }
    if ($Result.mode -eq 'local') { return 'WebRTC 反映本机浏览器环境，用于判断本机是否存在 STUN 直连。' }
    if ($Result.verdict -eq 'indeterminate') { return '浏览器与代理在同一出口，WebRTC 无法区分是否绕过代理，未给结论。' }
    if ($Result.verdict -eq 'leak') { return 'WebRTC 显示本机真实地址：SOCKS5 不转发 UDP，浏览器挂节点时仍会泄露本机出口。' }
    if ($Result.verdict -eq 'safe') { return 'WebRTC 公共地址与节点出口一致，本次未观察到 UDP 旁路。' }
    if ($Result.verdict -eq 'nodata') { return 'WebRTC 没有可用的 STUN 结果，可能是浏览器禁用了非代理 UDP。' }
    if ($Result.verdict -eq 'nocompare') { return '本机没有同协议出口，WebRTC 无法与本机地址比对，只记录观测值。' }
    return 'WebRTC 结果与本机出口、节点出口都不一致，无法归类。'
}

function Measure-DirectTcp {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 3000, [string]$Family = '')
    # .NET 的 TcpClient() 默认只有 IPv4 socket，纯 AAAA 目标会直接连不上。
    $familyName = 'InterNetwork'
    if ($Family -eq 'IPv6') { $familyName = 'InterNetworkV6' }
    elseif (-not $Family) {
        $lit = $null
        if ([Net.IPAddress]::TryParse($Target, [ref]$lit) -and $lit.AddressFamily -eq 'InterNetworkV6') { $familyName = 'InterNetworkV6' }
    }
    $c = New-Object Net.Sockets.TcpClient([Net.Sockets.AddressFamily]::$familyName)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $ar = $c.BeginConnect($Target, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $null }
        $c.EndConnect($ar); $sw.Stop()
        return [int]$sw.ElapsedMilliseconds
    } catch { return $null } finally { $c.Close() }
}

function Measure-TargetTcp {
    # IPv6 报告先把目标解析成 AAAA 再连，代理模式下用 IPv6 字面量走 ATYP=4。
    param([string]$Target, [int]$Port, $Proxy, [string]$Family = 'IPv4', [int]$TimeoutMs = 3000)
    $hostName = $Target
    if ($Family -eq 'IPv6') {
        $hostName = Resolve-Address -Name $Target -Family 'IPv6' -TimeoutSec 3
        if (-not $hostName) { return $null }
    }
    if ($Proxy) { return (Measure-Socks5Tcp -Sock $Proxy -Target $hostName -Port $Port -TimeoutMs $TimeoutMs) }
    return (Measure-DirectTcp -Target $hostName -Port $Port -TimeoutMs $TimeoutMs -Family $Family)
}
function Get-SharedUsers {
    param($Proxy, [string]$ip)
    $h = Invoke-Curl "https://ping0.cc/ip/$ip" -Proxy $Proxy -Timeout 20
    if (-not $h) { return $null }
    $txt = ($h -replace '<script[\s\S]*?</script>', ' ' -replace '<[^>]+>', ' ' -replace '\s+', ' ')
    $num = ''; $risk = ''
    $m = [regex]::Match($txt, '共享人数\s*\(说明\?\)\s*(\S+)\s*(?:\(([^)]*)\))?')
    if ($m.Success) { $num = $m.Groups[1].Value; $risk = $m.Groups[2].Value }
    if (-not $num) {
        $m2 = [regex]::Match($txt, '共享人数[^0-9]{0,20}([0-9]+\+?)')
        if ($m2.Success) { $num = $m2.Groups[1].Value }
    }
    $ipType = ''
    if ($txt -match '原生\s*IP') { $ipType = '原生IP' } elseif ($txt -match '广播\s*IP') { $ipType = '广播IP' }
    $domains = ''
    $md = [regex]::Match($txt, '绑定域名\s*\(共\s*(\d+)\s*个\)')
    if ($md.Success) { $domains = $md.Groups[1].Value }
    if (-not $num -and -not $ipType) { return $null }
    return [pscustomobject]@{ users = $num; risk = $risk; ipType = $ipType; domains = $domains }
}

function Get-Grid {
    param($Proxy, [string]$Family = 'IPv4')
    $grid = @()
    $i = 0
    # 同一组探测域名的 v4 / v6 变体，按报告协议选择。
    $suffix = if ($Family -eq 'IPv6') { 'v6' } else { 'v4' }
    foreach ($p in $PROVS) {
        $i++
        Write-Host ("   探测 {0}/{1} {2} {3}`r" -f $i, $PROVS.Count, $p.s, $suffix) -NoNewline
        $vals = @()
        foreach ($isp in @('ct', 'cu', 'cm')) {
            $h = ("{0}-{1}-{2}.ip.zstaticcdn.com" -f $p.c, $isp, $suffix)
            $vals += , (Measure-TargetTcp -Target $h -Port 80 -Proxy $Proxy -Family $Family -TimeoutMs 3000)
        }
        $grid += @{ s = $p.s; v = $vals }
    }
    Write-Host (' ' * 40 + "`r") -NoNewline
    return $grid
}

function Get-Speed {
    param($Proxy)
    $dl = 0.0
    $o = Invoke-Curl 'https://speed.cloudflare.com/__down?bytes=10000000' -Proxy $Proxy -Timeout 60
    # 用 curl 自带统计更准，这里简单按体积/耗时估算（受 timeout 影响，仅作参考）
    if ($o) { $dl = $o.Length }
    return $dl
}

# =====================================================================
#  HTML 渲染
# =====================================================================
$CSS = @'
<style>
*{box-sizing:border-box;margin:0;padding:0}
:root{--ink:#161514;--ink2:#46443F;--ink3:#77746C;--line:#DDD9CF;--bg:#EFEDE6;--paper:#fff;
--red:#C2361B;--red-bg:#FBDDD5;--green:#1E7A3C;--green-bg:#DDF0E0;--amber:#8A5300;--amber-bg:#FCE9C0}
body{width:900px;background:var(--bg);color:var(--ink);font:12px/1.35 "Segoe UI","Microsoft YaHei UI",system-ui,sans-serif;-webkit-font-smoothing:antialiased;-webkit-print-color-adjust:exact;print-color-adjust:exact}
.mono,.a,.n2{font-family:"Cascadia Mono",Consolas,monospace}
.top{display:flex;background:var(--ink);color:#fff}
.top .l{flex:1;padding:8px 14px}
.lbl{font-size:10px;color:#B9B5AB}
.ip{font:700 32px/1.1 "Cascadia Mono",Consolas,monospace}
.meta{font-size:11.5px;color:#E4E1D8}
.top .r{background:var(--red);padding:6px 18px;display:flex;align-items:center;gap:12px}
.g{font:700 54px/1 Georgia,serif}
.side .n,.side .m{font-size:10px}
.side .s{font:700 26px/1.1 Georgia,serif}
.strip{display:flex;background:var(--paper);border-bottom:1px solid var(--line)}
.strip div{flex:1;text-align:center;padding:4px 2px;font-size:11px;color:var(--ink2);border-right:1px solid var(--line)}
.strip div:last-child{border:0}
.strip b{display:block;font-size:15px;color:var(--ink)}
.strip .alert{background:var(--red-bg)}.strip .alert b{color:var(--red)}
.wrap{padding:8px}
.card{background:var(--paper);border:1px solid var(--line);border-radius:6px;padding:5px 8px 7px;min-width:0}
.h{display:flex;justify-content:space-between;align-items:baseline;border-bottom:2px solid var(--ink);padding-bottom:2px;margin-bottom:4px}
.h b{font-size:13.5px}.h span{font-size:10px;color:var(--ink3)}
/* 核心总览区 */
.core{display:grid;grid-template-columns:336px 1fr;gap:1px;background:var(--line);border:2px solid var(--ink);border-radius:8px;overflow:hidden}
.core>div{background:var(--paper);padding:6px 9px 8px;min-width:0}
table{width:100%;border-collapse:collapse;table-layout:fixed}
th{font-size:10px;color:var(--ink3);font-weight:600;padding:2px 1px;text-align:center;border-bottom:1px solid var(--line)}
td{padding:2px 1px;text-align:center;border-bottom:1px solid var(--line);border-left:2px solid #fff;font-weight:600}
th:first-child,td:first-child{text-align:left}
tr:last-child td{border-bottom:0}
.core td{height:24px;font-size:12.5px}
td.hit{background:var(--red);color:#fff;font-weight:700}
td.miss{color:var(--green);background:#F1F8F2}
td.none,.o{color:#A8A49A;font-weight:400}
.p{display:inline-block;padding:0 6px;border-radius:3px;font-weight:700;font-size:11.5px}
.p-y{background:var(--amber-bg);color:var(--amber)}
.p-r{background:var(--red);color:#fff}
.p-g{background:var(--green-bg);color:var(--green)}
.kv>div{display:flex;justify-content:space-between;gap:6px;border-bottom:1px solid var(--line);padding:2px 0}
.kv>div>span:first-child{color:var(--ink3)}
.kv>div>span:last-child{font-weight:700;text-align:right}
.ident>div>span:last-child{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:142px}
.ident{display:grid;grid-template-columns:1fr 1fr;column-gap:12px;font-size:11.5px}
.svc{display:grid;grid-template-columns:1fr 1fr;gap:3px}
.svc>div{display:flex;justify-content:space-between;align-items:center;padding:2px 5px;border-radius:4px;background:#F6F5F1;font-weight:700}
.svc .r{font-size:10px;color:var(--ink3);display:inline-block;min-width:15px}
.svc>div>span:last-child>.p+.r{margin-left:2px}
.svc>div:has(.p-r){background:var(--red-bg)}
/* 次级区 */
.row{display:grid;grid-template-columns:250px 1fr;gap:8px;margin:8px 0}
.mailgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:2px}
.mailgrid div{text-align:center;padding:2px;border-radius:3px;background:var(--green-bg);color:var(--green);font-weight:700;font-size:11px}
.mailgrid div.bad{background:var(--red);color:#fff}
.mail-kv{margin-top:3px;font-size:11px}
.leak{display:grid;grid-template-columns:210px 1fr;gap:8px;align-items:start}
.lp{display:flex;justify-content:space-between;align-items:center;padding:4px 0;border-bottom:1px solid var(--line);font-size:11px}
.tag{padding:0 6px;border-radius:3px;font-weight:700}
.t-bad{background:var(--red);color:#fff}.t-warn{background:var(--amber-bg);color:var(--amber)}
.dr{display:grid;grid-template-columns:1fr 32px 58px 32px;border-bottom:1px solid var(--line);font-size:11px}
.dr div{padding:2.5px 2px;white-space:nowrap}
.dr .k{text-align:right;font-weight:700}
.dr.hd{color:var(--ink3);font-size:10px}
.factor{margin-bottom:8px}.factor td{font-size:11px;height:19px;text-align:center}.factor td:first-child{text-align:left}
.lat{display:grid;grid-template-columns:repeat(11,1fr);gap:3px}
.n3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:2px;font-family:"Cascadia Mono",Consolas,monospace;font-size:10px;line-height:1.15;color:var(--ink2);font-variant-numeric:tabular-nums}
.n3 span{text-align:center;overflow:hidden;letter-spacing:-.2px}
.cell{padding:4px 2px;text-align:center;border-radius:3px}
.p2{display:flex;justify-content:center;gap:4px;align-items:baseline}
.p2 b{font-size:14px}.p2 em{font-style:normal;font-weight:700;font-size:11px}
.n2{font-size:8.5px;color:var(--ink2);white-space:nowrap;letter-spacing:-.3px}
.c1{background:var(--green-bg)}.c1 b{color:var(--green)}
.c2{background:var(--amber-bg)}.c2 b{color:var(--amber)}
.c3{background:var(--red-bg)}.c3 b{color:var(--red)}
.c0{background:var(--bg)}
td.score{position:relative;font-family:"Cascadia Mono",Consolas,monospace;font-weight:700;padding:0 5px}
 td.score i{position:absolute;left:0;top:0;bottom:0;opacity:.22;display:block}
 td.score span{position:relative}
 .row2{display:grid;grid-template-columns:1.25fr 1fr;gap:8px;margin:8px 0}
 .foot{margin-top:6px;display:flex;justify-content:space-between;font-size:10px;color:var(--ink3)}
</style>
'@

function Esc { param($s) return ([string]$s) -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' }

function Risk-Lvl {
    param([string]$sc)
    if ($sc -match '^\d+(\.\d+)?%?$') {
        $n = [double]($sc -replace '%', '')
        if ($n -lt 20) { return @{ t = '低'; c = 'p-g' } }
        elseif ($n -lt 60) { return @{ t = '中'; c = 'p-y' } }
        else { return @{ t = '高'; c = 'p-r' } }
    }
    return @{ t = '—'; c = 'o' }
}

function Build-Html {
    param($C)
    $showIP = $Sections -contains 'IPQuality'
    $showLeak = $Sections -contains 'Leak'
    $showNet = $Sections -contains 'NetQuality'
    $scopeLabel = ($allSections | Where-Object { $_ -in $Sections } | ForEach-Object { $sectionNames[$_] }) -join '、'
    $ratingLabel = $C.stats[0].k
    $id = $C.id; $shared = $C.shared; $risk = $C.risk; $svc = $C.svc; $postal = $C.postal
    $leak = $C.leak; $grid = $C.grid; $apb = $C.apb; $sp = $C.sp
    $sb = New-Object System.Text.StringBuilder

    # ---------- 摘要数值 ----------
    $unlockCnt = 0; $totalCnt = 0
    if ($svc) { foreach ($s in $svc) { $totalCnt++; if ($s.st -eq '解锁') { $unlockCnt++ } } }
    $dcCount = 0
    if ($risk -and $risk.usage) { foreach ($u in $risk.usage) { if ([string]$u -match '机房|数据中心|CDN|Data Center|Hosting|Transit') { $dcCount++ } } }
    $worstName = ''; $worstScore = -1; $worstLvl = @{ t = '—'; c = 'o' }
    if ($risk -and $risk.rows) {
        foreach ($row in $risk.rows) {
            $sc = [string]$row.score
            if ($sc -match '^\d+(\.\d+)?%?$') {
                $n = [double]($sc -replace '%', '')
                if ($n -gt $worstScore) { $worstScore = $n; $worstName = $row.n; $worstLvl = Risk-Lvl $sc }
            }
        }
    }
    $dnsCountries = @(); $dnsIps = 0
    if ($leak -and $leak.resolvers) {
        $dnsCountries = @($leak.resolvers | ForEach-Object { [string]$_.country_name } | Where-Object { $_ } | Sort-Object -Unique)
        $dnsIps = @($leak.resolvers).Count
    }
    $okMail = 0; $totMail = 0
    if ($postal -and $postal.services) { $totMail = @($postal.services).Count; $okMail = @($postal.services | Where-Object { $_.ok }).Count }
    $latAvg = $null
    if ($grid) {
        $all = @($grid | ForEach-Object { $_.v } | Where-Object { $_ -ne $null })
        if ($all.Count -gt 0) { $latAvg = [int](($all | Measure-Object -Average).Average) }
    }
    $ipKind = if ($id.useCC -and $id.reg -and $id.useCC -ne $id.reg) { '广播 IP' } else { '原生 IP' }
    $metaParts = @()
    if ($id.city) { $metaParts += $id.city }
    if ($id.asnOrg) { $metaParts += $id.asnOrg }
    if ($id.asnNum) { $metaParts += "AS$($id.asnNum)" }
    if ($id.tz) { $metaParts += $id.tz }
    $metaParts += $ipKind
    $meta = ($metaParts | ForEach-Object { Esc $_ }) -join ' · '

    [void]$sb.Append("<!doctype html><html lang='zh-CN'><head><meta charset='utf-8'><title>$($C.modeName) · $($C.family) · $(Esc $C.ip)</title>$CSS</head><body>")

    # ---------- 顶部 ----------
    [void]$sb.Append("<div class='top'><div class='l'><div class='lbl'>NodeCheck · $($C.modeName) · $($C.family)</div><div class='ip'>$(Esc $C.ip)</div><div class='meta'>$meta</div></div>")
    [void]$sb.Append("<div class='r'><div class='g'>$(Esc $C.grade)</div><div class='side'><div class='n'>$ratingLabel</div><div class='s'>$(Esc $C.score)</div><div class='m'>$scopeLabel</div></div></div></div>")

    # ---------- 摘要条 ----------
    [void]$sb.Append("<div class='strip'>")
    if ($showIP) {
        [void]$sb.Append("<div>共享 <b>$(if ($shared -and $shared.users) { (Esc $shared.users) + ' 人' } else { '—' })</b></div>")
        [void]$sb.Append("<div>机房 <b>$dcCount/5 库</b></div>")
        if ($worstName -ne '') {
            $al = if ($worstLvl.c -eq 'p-r') { " class='alert'" } else { '' }
            [void]$sb.Append("<div$al>$(Esc $worstName) <b>$([int]$worstScore) $($worstLvl.t)</b></div>")
        } else { [void]$sb.Append("<div>风险库 <b>—</b></div>") }
    }
    if ($showLeak) {
        $al = if ($leak -and $leak.foreign -gt 0) { " class='alert'" } else { '' }
        [void]$sb.Append("<div$al>DNS <b>$(if ($dnsIps -gt 0) { "$($dnsCountries.Count) 国" } else { '未测' })</b></div>")
    }
    if ($showIP) {
        [void]$sb.Append("<div>25 端口 <b>$(if ($totMail -gt 0) { "$okMail/$totMail" } else { '—' })</b></div>")
    }
    if ($showNet) {
        [void]$sb.Append("<div>三网 <b>$(if ($null -ne $latAvg) { "均 ${latAvg}ms" } else { '—' })</b></div>")
    }
    [void]$sb.Append("</div>")

    # ---------- 核心区 ----------
    [void]$sb.Append("<div class='wrap'>")
    foreach ($note in $C.notes) {
        [void]$sb.Append("<div style='font-size:12px;color:var(--ink2);margin:4px 0 8px'>$(Esc $note)</div>")
    }
    if ($showIP) {
        [void]$sb.Append("<div class='core'>")

        # 归属与身份
        [void]$sb.Append("<div><div class='h'><b>归属与身份</b><span>多库对照</span></div><div class='kv ident'>")
        $ident = @(
            @('使用地', $(if ($id.useCN) { "$($id.useCN) $($id.useCC)" } else { '—' })),
            @('注册地', $(if ($id.regCN) { "$($id.regCN) $($id.reg)" } elseif ($id.reg) { $id.reg } else { '—' })),
            @('城市', $(if ($id.city) { $id.city } else { '—' })),
            @('时区', $(if ($id.tz) { $id.tz } else { '—' })),
            @('共享人数', $(if ($shared -and $shared.users) { "$($shared.users)$(if ($shared.risk) { ' · ' + $shared.risk } else { '' })" } else { '—' })),
            @('绑定域名', $(if ($shared -and $shared.domains) { "$($shared.domains) 个" } else { '—' })),
            @('自治系统', $(if ($id.asnNum) { "AS$($id.asnNum)" } else { '—' })),
            @('前缀', (Format-PrivatePrefix $apb.asn.route)),
            @('组织', $(if ($id.asnOrg) { $id.asnOrg } else { '—' })),
            @('坐标', $(if ($null -ne $id.lat -and $null -ne $id.lon) { "$([Math]::Round([double]$id.lat,4)),$([Math]::Round([double]$id.lon,4))" } else { '—' }))
        )
        foreach ($r in $ident) { [void]$sb.Append("<div><span>$(Esc $r[0])</span><span>$(Esc $r[1])</span></div>") }
        [void]$sb.Append("</div></div>")

        # 风险评分
        [void]$sb.Append("<div><div class='h'><b>风险评分</b><span>越低越好 · 红＝命中</span></div><table>")
        [void]$sb.Append("<tr><th style='width:80px'>库</th><th>评分</th><th style='width:36px'>代理</th><th style='width:36px'>VPN</th><th style='width:36px'>机房</th><th style='width:36px'>滥用</th></tr>")
        if ($risk -and $risk.rows) {
            foreach ($row in $risk.rows) {
                $sc = [string]$row.score
                $pct = 0; $bar = ''
                if ($sc -match '^\d+(\.\d+)?%?$') {
                    $n = [double]($sc -replace '%', '')
                    $pct = [Math]::Max(3, [Math]::Min(100, $n))
                    $bar = if ($n -lt 20) { '#1E7A3C' } elseif ($n -lt 60) { '#8A5300' } else { '#C2361B' }
                    $scoreCell = "<td class='score'><i style='width:$pct%;background:$bar'></i><span>$(Esc $sc)</span></td>"
                } else { $scoreCell = "<td class='score'><span class='o'>$(Esc $sc)</span></td>" }
                $cells = ''
                foreach ($f in @('proxy', 'vpn', 'dc', 'abuse')) {
                    if ($row[$f] -eq $true) { $cells += "<td class='hit'>是</td>" }
                    elseif ($row[$f] -eq $false) { $cells += "<td class='miss'>否</td>" }
                    else { $cells += "<td class='none'>—</td>" }
                }
                [void]$sb.Append("<tr><td>$(Esc $row.n)</td>$scoreCell$cells</tr>")
            }
        }
        [void]$sb.Append("</table></div>")

        # 流媒体与 AI
        [void]$sb.Append("<div><div class='h'><b>流媒体与 AI</b><span>$unlockCnt/$totalCnt</span></div><div class='svc'>")
        if ($svc) {
            foreach ($s in $svc) {
                $cls = switch ($s.st) { '解锁' { 'p-g' } '受限' { 'p-r' } default { 'p-y' } }
                $rg = if ($s.rg -and $s.rg -ne '—') { [string]$s.rg } else { '' }
                            if ($s.st -eq '解锁') {
                    $lab = if ($s.md -and $s.md -notmatch '^[—\-]+$') { [string]$s.md } else { '解锁' }
                    $cls = 'p-g'
                } else { $lab = [string]$s.st; $cls = 'p-r' }
                [void]$sb.Append("<div><span class='n'>$(Esc $s.n)</span><span><span class='p $cls'>$(Esc $lab)</span> <span class='r'>$(Esc $rg)</span></span></div>")
            }
        }
        [void]$sb.Append("<div><span class='n' style='color:var(--ink3)'>合计</span><span class='r'>$unlockCnt / $totalCnt</span></div>")
        [void]$sb.Append("</div></div>")

        # 五库类型判定
        [void]$sb.Append("<div><div class='h'><b>五库类型判定</b><span></span></div><table>")
        [void]$sb.Append("<tr><th style='width:48px'>项目</th><th>IPinfo</th><th>ipreg</th><th>ipapi</th><th>IP2Loc</th><th>Abuse</th></tr>")
        foreach ($pair in @(@('使用', 'usage'), @('公司', 'company'))) {
            $vals = if ($risk) { $risk.($pair[1]) } else { @() }
            [void]$sb.Append("<tr><td>$($pair[0])</td>")
            for ($i = 0; $i -lt 5; $i++) {
                $v = if ($vals -and $i -lt @($vals).Count) { [string]$vals[$i] } else { '—' }
                if ($v -match 'Data Center|Web Hosting|Transit') { $v = 'DC' }
                if (-not $v -or $v -eq '—') { [void]$sb.Append('<td class="none">—</td>') }
                else {
                    $cl = if ($v -match '家宽') { 'p-g' } else { 'p-y' }
                    [void]$sb.Append("<td><span class='p $cl'>$(Esc $v)</span></td>")
                }
            }
            [void]$sb.Append("</tr>")
        }
        [void]$sb.Append("</table></div>")
        [void]$sb.Append("</div>")  # .core
    }

    # ---------- 邮局 + 泄露 ----------
    if ($showIP -and $showLeak) { [void]$sb.Append("<div class='row'>") }
    if ($showIP) {
        [void]$sb.Append("<div class='card'><div class='h'><b>邮局连通性</b><span>绿=通 红=不通</span></div><div class='mailgrid'>")
        if ($postal -and $postal.services) {
            foreach ($s in $postal.services) {
                $mcls = if ($s.ok) { '' } else { ' class="bad"' }
                [void]$sb.Append("<div$mcls>$(Esc $s.name)</div>")
            }
        }
        [void]$sb.Append("</div><div class='kv mail-kv'>")
        if ($postal) {
            $mailState = if (-not $postal.mxTested) { "未测（无 $($C.family) 邮件目标）" } elseif ($postal.localPort25) { '已占用' } elseif ($okMail -gt 0) { '未阻断' } else { '阻断' }
            $mailCount = if ($postal.mxTested) { " · $okMail/$totMail" } else { '' }
            [void]$sb.Append("<div><span>25 端口</span><span>$mailState$mailCount</span></div>")
            if ($postal.dnsbl) {
                [void]$sb.Append("<div><span>DNSBL $($postal.dnsbl.total) 库</span><span>$($postal.dnsbl.clean) 正常 · <span style='color:var(--red)'>$($postal.dnsbl.other) 标记</span> · <span style='color:var(--red)'>$($postal.dnsbl.listed) 黑名单</span></span></div>")
            }
        } else { [void]$sb.Append("<div><span>邮局</span><span class='o'>未测</span></div>") }
        [void]$sb.Append("</div></div>")

    }

    # 泄露检测
    if ($showLeak) {
        [void]$sb.Append("<div class='card'><div class='h'><b>泄露检测</b><span>DNS 按国家去重</span></div><div class='leak'><div class='leakbox'>")
        if ($leak) {
            $tag = switch ($leak.verdict) {
                'leak' { "<span class='tag t-bad'>异地 $($leak.foreign)</span>" }
                'public' { "<span class='tag t-warn'>公共 DNS</span>" }
                'safe' { "<span class='tag t-ok'>未泄露</span>" }
                default { "<span class='tag t-warn'>未测</span>" }
            }
            [void]$sb.Append("<div class='lp'><span class='n'>DNS（去重 $($dnsCountries.Count) 国 / $dnsIps IP）</span>$tag</div>")
        } else { [void]$sb.Append("<div class='lp'><span class='n'>DNS</span><span class='tag t-warn'>未测</span></div>") }
        if ($C.wr) {
            $wlabel = if ($C.wr.mode -eq 'proxy') { 'WebRTC（浏览器挂节点时）' } else { 'WebRTC（本机）' }
            $wtag = switch ($C.wr.verdict) {
                'leak' { "<span class='tag t-bad'>本机 IP 泄露</span>" }
                'safe' { "<span class='tag t-ok'>未泄露</span>" }
                'indeterminate' { "<span class='tag t-warn'>同机代理，无法区分</span>" }
                'nodata' { "<span class='tag t-warn'>无 STUN 结果</span>" }
                'nocompare' { "<span class='tag t-warn'>本机无同协议出口</span>" }
                default { "<span class='tag t-warn'>未知</span>" }
            }
            [void]$sb.Append("<div class='lp'><span class='n'>$wlabel</span>$wtag</div>")
            if ($C.wr.mode -eq 'proxy' -and $C.wr.forcedPublic) {
                $ftag = if ($C.wr.forcedPublic -eq $C.wr.exitIP) { "<span class='tag t-ok'>已禁用旁路</span>" } else { "<span class='tag t-warn'>仍取到 $(Esc (Format-PrivateAddress $C.wr.forcedPublic))</span>" }
                [void]$sb.Append("<div class='lp'><span class='n'>WebRTC（强制禁用非代理 UDP）</span>$ftag</div>")
            }
        } elseif ($C.mode -eq 'node' -and $C.proxyUsed) {
            [void]$sb.Append("<div class='lp'><span class='n'>WebRTC</span><span class='tag t-warn'>代理需认证，未测</span></div>")
        } else { [void]$sb.Append("<div class='lp'><span class='n'>WebRTC</span><span class='tag t-warn'>未测</span></div>") }
        [void]$sb.Append("<div class='lp'><span class='n'>本次出口</span><span class='tag t-ok'>$($C.family)</span></div>")
        [void]$sb.Append("</div>")

        if ($leak -and @($leak.resolvers).Count -gt 0) {
            [void]$sb.Append("<div class='dnslist'><div class='dr hd'><div>解析器 / 国家</div><div>数量</div><div>ASN</div><div>判定</div></div>")
            $groups = @($leak.resolvers | Group-Object { "$($_.country_name)|$($_.shortAsn)" })
            $shown = 0
            foreach ($g in $groups) {
                if ($shown -ge 12) { break }
                $first = $g.Group[0]
                $mask = Format-PrivateAddress $first.ip
                $judge = if ($first.isPublic) { "<div class='k' style='color:var(--green)'>公共</div>" }
                elseif ($first.foreign) { "<div class='k' style='color:var(--red)'>异地</div>" }
                else { "<div class='k' style='color:var(--green)'>同源</div>" }
                [void]$sb.Append("<div class='dr'><div class='c'>$mask · $(Esc $first.country_name)</div><div>$($g.Count)</div><div class='a'>$(Esc $first.shortAsn)</div>$judge</div>")
                $shown++
            }
            [void]$sb.Append("</div>")
        }
        [void]$sb.Append("</div></div>")  # .leak .card
    }
    if ($showIP -and $showLeak) { [void]$sb.Append("</div>") }

    # ---------- 风险因子 ----------
    if ($showIP) {
        [void]$sb.Append("<div class='card factor'><div class='h'><b>风险因子矩阵</b><span>红格＝命中 · 无＝该库无此项数据</span></div><table>")
        if ($risk -and $risk.matrix) {
            $keys = @($risk.matrix.Keys)
            [void]$sb.Append("<tr><th style='width:52px'>项目</th>")
            foreach ($k in $keys) { [void]$sb.Append("<th>$(Esc $k)</th>") }
            [void]$sb.Append("</tr>")
            $fdef = @(@('地区', 'cc', 'raw'), @('代理', 'proxy', 'bool'), @('Tor', 'tor', 'bool'), @('VPN', 'vpn', 'bool'), @('服务器', 'dc', 'bool'), @('滥用', 'abuse', 'bool'), @('机器人', 'bot', 'bool'))
            foreach ($f in $fdef) {
                [void]$sb.Append("<tr><td>$($f[0])</td>")
                foreach ($k in $keys) {
                    $v = $risk.matrix[$k][$f[1]]
                    if ($f[2] -eq 'raw') {
                        if ($v) { [void]$sb.Append("<td>[$([string]$v)]</td>") } else { [void]$sb.Append('<td class="none">无</td>') }
                    } else {
                        if ($v -eq $true) { [void]$sb.Append('<td class="hit">是</td>') }
                        elseif ($v -eq $false) { [void]$sb.Append('<td class="miss">否</td>') }
                        else { [void]$sb.Append('<td class="none">无</td>') }
                    }
                }
                [void]$sb.Append("</tr>")
            }
        }
        [void]$sb.Append("</table></div>")

    }
    # ---------- 三网延迟 ----------
    if ($grid) {
        [void]$sb.Append("<div class='card'><div class='h'><b>中国大陆访问速度</b><span>省 均值 / 电信 联通 移动 · ms</span></div><div class='lat'>")
        foreach ($g in $grid) {
            $vals = @($g.v)
            $ok = @($vals | Where-Object { $_ -ne $null })
            $avg = if ($ok.Count -gt 0) { [int](($ok | Measure-Object -Average).Average) } else { $null }
            $cls = if ($null -eq $avg) { 'c0' } elseif ($avg -le 400) { 'c1' } elseif ($avg -le 800) { 'c2' } else { 'c3' }
            $abbrMap = @{ '北京'='京'; '天津'='津'; '河北'='冀'; '山西'='晋'; '内蒙古'='蒙'; '辽宁'='辽'; '吉林'='吉'; '黑龙江'='黑'; '上海'='沪'; '江苏'='苏'; '浙江'='浙'; '安徽'='皖'; '福建'='闽'; '江西'='赣'; '山东'='鲁'; '河南'='豫'; '湖北'='鄂'; '湖南'='湘'; '广东'='粤'; '广西'='桂'; '海南'='琼'; '重庆'='渝'; '四川'='川'; '贵州'='贵'; '云南'='云'; '西藏'='藏'; '陕西'='陕'; '甘肃'='甘'; '青海'='青'; '宁夏'='宁'; '新疆'='新' }
            $ab = if ($abbrMap.ContainsKey([string]$g.s)) { $abbrMap[[string]$g.s] } else { [string]$g.s }
            [void]$sb.Append("<div class='cell $cls' title='$(Esc $g.s)'><div class='p2'><b>$(Esc $ab)</b><em>$(if ($null -ne $avg) { $avg } else { '—' })</em></div><div class='n3'>")
            for ($i = 0; $i -lt 3; $i++) {
                $vv = if ($i -lt $vals.Count -and $null -ne $vals[$i]) { $vals[$i] } else { '—' }
                [void]$sb.Append("<span>$vv</span>")
            }
            [void]$sb.Append("</div></div>")
        }
        [void]$sb.Append("<div class='cell c0'><div class='p2'><b>—</b><em>$($grid.Count)省</em></div><div class='n2'>93 点</div></div>")
        [void]$sb.Append("</div></div>")
    }

    # ---------- BGP / 测速（并排）
    if ($apb -or $sp) { [void]$sb.Append("<div class='row2'>") }
    if ($apb) {
        $pfxLen = ''
        if ($apb.asn.route -match '/([0-9]{1,3})$') { $pfxLen = $Matches[1] }
        [void]$sb.Append("<div class='card'><div class='h'><b>BGP 信息</b><span>RIR / ipapi.is</span></div><div class='kv'>")
        $rows = @(
            @('注册信息', ("{0}, AS{1} {2}, Prefix/{3}" -f $apb.rir, $apb.asn.asn, $apb.asn.org, $pfxLen)),
            @('注册 / 修改', ("{0} / {1}" -f $apb.asn.created, $apb.asn.updated)),
            @('地区', $(if ($apb.location.country_code) { "$($apb.location.country_code) / $($apb.location.country)" } else { '' })),
            @('地址', [string]$apb.abuse.address),
            @('地理数据', $(if ($apb.asn.domain) { "https://$($apb.asn.domain)/geofeed.txt" } else { '' }))
        )
        foreach ($rw in $rows) {
            if ($rw[1] -and ($rw[1] -notmatch '^[\s/,]*$')) { [void]$sb.Append("<div><span>$(Esc $rw[0])</span><span>$(Esc $rw[1])</span></div>") }
        }
        [void]$sb.Append("</div></div>")
    }

    # ---------- 测速 ----------
    if ($sp) {
        [void]$sb.Append("<div class='card'><div class='h'><b>测速</b><span>Cloudflare 下载</span></div><div class='kv'>")
        [void]$sb.Append("<div><span>下载</span><span>$(if ($sp.downMbps -gt 0) { "$($sp.downMbps) Mbps" } else { '—' })</span></div>")
        [void]$sb.Append("</div></div>")
    }
    if ($apb -or $sp) { [void]$sb.Append("</div>") }

    # ---------- 回程 ----------
    if (($Sections -contains 'BackrouteTrace')) {
        [void]$sb.Append("<div class='card'><div class='h'><b>三网回程路由</b><span>NextTrace</span></div><table>")
        [void]$sb.Append("<tr><th>方向</th><th>电信</th><th>联通</th><th>移动</th></tr>")
        foreach ($d in @('北京', '上海', '广州')) {
            [void]$sb.Append("<tr><td>$d · TCP</td><td class='none'>NoData</td><td class='none'>NoData</td><td class='none'>NoData</td></tr>")
        }
        [void]$sb.Append("</table><div style='font-size:11px;color:var(--ink3);margin-top:4px'>$(if ($C.mode -eq 'node') { '经 SOCKS5 代理无法逐跳探测；真实回程请在节点本机运行 bash <(curl -sL https://run.NodeQuality.com)' } else { '直连模式回程需 nexttrace，本版未内置。' })</div></div>")
    }

    # ---------- 页脚 ----------
    [void]$sb.Append("<div class='foot'><span>$(Esc $C.ip) · $($C.time) · $($C.modeName)模式</span><span>评级权重：IP纯净度 40 &gt; 泄露 25 &gt; 解锁 20 &gt; 三网 10 &gt; 邮局 5</span></div>")
    [void]$sb.Append("</div></body></html>")
    return $sb.ToString()
}

function Save-Image {
    param([string]$Html, [string]$OutPng)
    $browser = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $browser) { throw '未找到 Chrome/Edge，无法渲染图片' }
    $work = Join-Path $RunDir ('image-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $b = $null
    $c = $null
    $p = $null
    try {
        $hp = Join-Path $work 'r.html'
        [IO.File]::WriteAllText($hp, $Html, (New-Object Text.UTF8Encoding $false))
        $shot = Join-Path $work 's.png'
        $args = @('--headless=new', '--disable-gpu', '--hide-scrollbars', '--no-first-run', '--no-default-browser-check',
            '--disable-extensions', '--disable-sync', '--disable-background-networking', '--disable-component-update',
            ('"--user-data-dir=' + (Join-Path $work 'p') + '"'), '--force-device-scale-factor=2',
            "--window-size=$Width,9000", ('"--screenshot=' + $shot + '"'), ([uri]$hp).AbsoluteUri)
        $p = Start-Process -FilePath $browser -ArgumentList $args -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $work 'o.txt') -RedirectStandardError (Join-Path $work 'e.txt')
        $null = $p.WaitForExit(120000)
        if (-not (Test-Path $shot)) { throw '截图失败' }
        Add-Type -AssemblyName System.Drawing
        $b = [System.Drawing.Bitmap]::FromFile($shot)
        $last = 0
        $r0 = New-Object System.Drawing.Rectangle 0, 0, $b.Width, $b.Height
        $bd = $b.LockBits($r0, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $stride = $bd.Stride
            $bytes = New-Object byte[] ($stride * $b.Height)
            [System.Runtime.InteropServices.Marshal]::Copy($bd.Scan0, $bytes, 0, $bytes.Length)
            $bgR = 239; $bgG = 237; $bgB = 230
            for ($y = $b.Height - 1; $y -ge 0; $y--) {
                $row = $y * $stride; $hit = $false
                for ($x = 0; $x -lt ($b.Width * 4); $x += 24) {
                    if ([Math]::Abs([int]$bytes[$row + $x + 2] - $bgR) -gt 4 -or [Math]::Abs([int]$bytes[$row + $x + 1] - $bgG) -gt 4 -or [Math]::Abs([int]$bytes[$row + $x] - $bgB) -gt 4) { $hit = $true; break }
                }
                if ($hit) { $last = $y; break }
            }
        } finally { $b.UnlockBits($bd) }
        $h = [Math]::Min($b.Height, $last + 40)
        $rect = New-Object System.Drawing.Rectangle 0, 0, $b.Width, $h
        $c = $b.Clone($rect, $b.PixelFormat)
        $c.Save($OutPng, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
        if ($c) { $c.Dispose() }
        if ($b) { $b.Dispose() }
        if ($p) { $p.Dispose() }
    }
}

# =====================================================================
#  报告组装
# =====================================================================
function Measure-Throughput {
    param($Proxy, [int]$Seconds = 15, [string]$Family)
    if (-not $CurlPath) { return $null }
    $base = @('-s', '-o', $NUL, '--max-time', "$Seconds")
    $a1 = $base + @('-w', '%{speed_download}', 'https://speed.cloudflare.com/__down?bytes=25000000')
    $o1 = Invoke-NodeCurl -Arguments $a1 -Proxy $Proxy -Family $Family
    $dl = 0.0
    if ($o1) { [double]::TryParse(($o1 -join ''), [ref]$dl) | Out-Null }
    return [pscustomobject]@{ downMbps = [math]::Round($dl * 8 / 1e6, 2) }
}
# ---------------- 进度条 ----------------
$script:PROG_DONE = 0; $script:PROG_TOTAL = 1
function Show-Progress {
    param([int]$Done, [int]$Total, [string]$Label = '')
    $w = 24
    $pct = if ($Total -gt 0) { [Math]::Min(100, [int]($Done * 100 / $Total)) } else { 0 }
    $fill = [int]($pct * $w / 100)
    $bar = ('#' * $fill) + ('.' * ($w - $fill))
    $line = '[' + $bar + '] ' + $pct.ToString().PadLeft(3) + '%  ' + $Label
    Write-Host ("`r" + $line.PadRight(78)) -NoNewline -ForegroundColor DarkCyan
}
function Step {
    param([string]$Label)
    $script:PROG_DONE++
    Show-Progress -Done $script:PROG_DONE -Total $script:PROG_TOTAL -Label $Label
}
function Step-Newline { Write-Host '' }

function Pad-Display {
    param([string]$s, [int]$w)
    $d = 0
    foreach ($ch in ([string]$s).ToCharArray()) {
        $code = [int]$ch
        if (($code -ge 0x4E00 -and $code -le 0x9FFF) -or ($code -ge 0x3000 -and $code -le 0x303F) -or ($code -ge 0xFF00 -and $code -le 0xFFEF)) { $d += 2 } else { $d += 1 }
    }
    if ($d -ge $w) { return $s }
    return $s + (' ' * ($w - $d))
}

function To-Dms {
    param([double]$v, [string]$pos, [string]$neg)
    $h = if ($v -ge 0) { $pos } else { $neg }
    $a = [Math]::Abs($v); $d = [Math]::Floor($a); $m = ($a - $d) * 60; $mi = [Math]::Floor($m); $s = [Math]::Round(($m - $mi) * 60)
    return ('{0}°{1}′{2}″{3}' -f $d, $mi, $s, $h)
}

function C {
    param([string]$t, [string]$c, [switch]$NoNewline)
    Write-Host $t -ForegroundColor $c -NoNewline:$NoNewline
}
function KV {
    param([string]$label, [string]$value, [int]$w = 24, [switch]$NoNewline)
    Write-Host (Pad-Display $label $w) -NoNewline -ForegroundColor Cyan
    Write-Host $value -NoNewline -ForegroundColor Green
    if (-not $NoNewline) { Write-Host '' }
}
function Write-IPReport {
    param($Id, $Risk, $Svc, $Postal, $Shared)
    $short = Format-PrivateAddress $Id.ip
    Write-Host ''
    Write-Host ('#' * 72) -ForegroundColor DarkCyan
    Write-Host ('        ' + 'IP质量体检报告：' + $short) -ForegroundColor Cyan
    Write-Host '                    https://github.com/xykt/IPQuality' -ForegroundColor DarkGray
    Write-Host '                bash <(curl -sL https://Check.Place) -I' -ForegroundColor DarkGray
    Write-Host ('        报告时间：{0} CST  脚本版本：v2026-12-12' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor DarkGray
    Write-Host ('#' * 72) -ForegroundColor DarkCyan
    Write-Host '一、基础信息（Maxmind 数据库）'
    KV '自治系统号：' $(if ($Id.asnNum) { 'AS' + $Id.asnNum } else { '—' })
    KV '组织：' $(if ($Id.asnOrg) { $Id.asnOrg } else { '—' })
    if ($null -ne $Id.lat) {
        KV '坐标：' ((To-Dms $Id.lat 'N' 'S') + ', ' + (To-Dms $Id.lon 'E' 'W'))
        KV '地图：' ('https://check.place/{0},{1},15,en' -f $Id.lat, $Id.lon)
    }
    KV '城市：' $(if ($Id.city) { $Id.city } else { '—' })
    KV '使用地：' ('[{0}]{1}' -f $Id.useCC, $Id.useCN)
    KV '注册地：' $(if ($Id.reg) { '[' + $Id.reg + ']' + $Id.regCN } else { '—' })
    KV '时区：' $(if ($Id.tz) { $Id.tz } else { '—' })
    KV 'IP类型：' $(if ($Id.useCC -and $Id.reg -and $Id.useCC -ne $Id.reg) { '广播IP' } else { '原生IP' })
    if ($Shared -and $Shared.users) { KV '共享人数：' ($Shared.users + $(if ($Shared.risk) { ' (' + $Shared.risk + ')' } else { '' }) + $(if ($Shared.domains) { '  绑定域名 ' + $Shared.domains + ' 个' } else { '' })) }
    Write-Host '二、IP类型属性'
    $colW = 14
    Write-Host (Pad-Display '数据库：' 12) -NoNewline -ForegroundColor Cyan
    foreach ($n in @('IPinfo', 'ipregistry', 'ipapi', 'IP2Location', 'AbuseIPDB')) { Write-Host (Pad-Display $n $colW) -NoNewline -ForegroundColor DarkGray }
    Write-Host ''
    Write-Host (Pad-Display '使用类型：' 12) -NoNewline -ForegroundColor Cyan
    foreach ($v in $Risk.usage) { Write-Host (Pad-Display $v $colW) -NoNewline -ForegroundColor Green }
    Write-Host ''
    Write-Host (Pad-Display '公司类型：' 12) -NoNewline -ForegroundColor Cyan
    foreach ($v in $Risk.company) { Write-Host (Pad-Display $v $colW) -NoNewline -ForegroundColor Green }
    Write-Host ''
    Write-Host '三、风险评分'
    Write-Host (Pad-Display '风险等级：' 14) -NoNewline -ForegroundColor Cyan
    foreach ($v in @('极低', '低', '中等', '高', '极高')) { Write-Host (Pad-Display $v 12) -NoNewline -ForegroundColor DarkGray }
    Write-Host ''
    foreach ($row in $Risk.rows) {
        $sc = [string]$row.score
        $lvl = '—'; $lvlColor = 'Gray'
        if ($sc -match '^\d+(\.\d+)?%?$') {
            $n = [double]($sc -replace '%', '')
            if ($n -lt 20) { $lvl = '低风险'; $lvlColor = 'Green' }
            elseif ($n -lt 60) { $lvl = '中等'; $lvlColor = 'Yellow' }
            else { $lvl = '高风险'; $lvlColor = 'Red' }
        }
        Write-Host (Pad-Display ($row.n + '：') 14) -NoNewline -ForegroundColor Cyan
        Write-Host (Pad-Display ($sc + '|' + $lvl) 16) -NoNewline -ForegroundColor $lvlColor
        Write-Host ''
    }
    Write-Host '四、风险因子'
    Write-Host (Pad-Display '库：' 12) -NoNewline -ForegroundColor Cyan
    foreach ($row in $Risk.rows) { Write-Host (Pad-Display $row.n $colW) -NoNewline -ForegroundColor DarkGray }
    Write-Host ''
    foreach ($f in @(@('代理', 'proxy'), @('VPN', 'vpn'), @('服务器', 'dc'), @('滥用', 'abuse'))) {
        Write-Host (Pad-Display ($f[0] + '：') 12) -NoNewline -ForegroundColor Cyan
        foreach ($row in $Risk.rows) {
            $v = $row[$f[1]]
            $txt = if ($v -eq $true) { '是' } elseif ($v -eq $false) { '否' } else { '—' }
            $clr = if ($v -eq $true) { 'Yellow' } elseif ($v -eq $false) { 'Green' } else { 'DarkGray' }
            Write-Host (Pad-Display $txt $colW) -NoNewline -ForegroundColor $clr
        }
        Write-Host ''
    }
    Write-Host '五、流媒体及AI服务解锁检测'
    $order = @('TikTok', 'Disney+', 'Netflix', 'YouTube', 'Amazon PV', 'Reddit', 'ChatGPT')
    $map = @{}
    foreach ($s in $Svc) { $map[$s.n] = $s }
    Write-Host (Pad-Display '服务商：' 10) -NoNewline -ForegroundColor Cyan
    foreach ($n in $order) { Write-Host (Pad-Display $n 12) -NoNewline -ForegroundColor DarkGray }
    Write-Host ''
    foreach ($line in @(@('状态：', 'st'), @('地区：', 'rg'), @('方式：', 'md'))) {
        Write-Host (Pad-Display $line[0] 10) -NoNewline -ForegroundColor Cyan
        foreach ($n in $order) {
            $v = if ($map[$n]) { [string]$map[$n][$line[1]] } else { '—' }
            $clr = 'Green'
            if ($line[1] -eq 'st') { $clr = if ($v -eq '解锁') { 'Green' } elseif ($v -eq '受限') { 'Yellow' } else { 'Red' } }
            Write-Host (Pad-Display $v 12) -NoNewline -ForegroundColor $clr
        }
        Write-Host ''
    }
    Write-Host '六、邮局连通性及黑名单检测'
    if ($Postal) {
        $okCnt = @($Postal.services | Where-Object { $_.ok }).Count
        if ($Postal.mxTested) {
            KV '本地25端口出站：' $(if ($Postal.localPort25) { '已占用' } elseif ($okCnt -gt 0) { '未阻断' } else { '阻断' })
            KV '通信：' $(if ($okCnt -gt 0) { "远端25端口可达（$okCnt/$($Postal.services.Count) 家邮件服务可连）" } else { '远端25端口不可达' })
        } else {
            KV '本地25端口出站：' '未测'
            KV '通信：' ("未测（$($Postal.family) 没有可用的邮件目标）")
        }
        if ($Postal.dnsbl) {
            KV 'IP地址黑名单数据库：' ('有效 {0}   正常 {1}   已标记 {2}   黑名单 {3}' -f $Postal.dnsbl.total, $Postal.dnsbl.clean, $Postal.dnsbl.other, $Postal.dnsbl.listed)
        }
    } else { KV '本地25端口出站：' '未测' }
    Write-Host ('=' * 72) -ForegroundColor DarkCyan
    Write-Host '今日IP检测量：-；总检测量：-。感谢使用xy系列脚本！' -ForegroundColor DarkGray
    Write-Host ''
}
function Write-NetReport {
    param($Id, $Grid, $Bgp, $Speed)
    $short = Format-PrivateAddress $Id.ip
    Write-Host ''
    Write-Host ('*' * 72) -ForegroundColor Cyan
    Write-Host ('                       网络质量体检报告：{0}' -f $short) -ForegroundColor Cyan
    Write-Host '                    https://github.com/xykt/NetQuality' -ForegroundColor Cyan
    Write-Host '                bash <(curl -sL https://Check.Place) -N' -ForegroundColor Cyan
    Write-Host ('        报告时间：{0} CST  脚本版本：v2026-12-12' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
    Write-Host ('*' * 72) -ForegroundColor Cyan
    Write-Host '一、BGP信息（BGP.TOOLS & HE.NET）'
    if ($Bgp) {
        $pfx = ''
        if ($Bgp.asn.route -match '/([0-9]{1,3})$') { $pfx = $Matches[1] }
        Write-Host ('注册信息：          {0}, AS{1} {2}, Prefix/{3}' -f $Bgp.rir, $Bgp.asn.asn, $Bgp.asn.org, $pfx)
        Write-Host ('注册/修改日期：     ' + $(if ($Bgp.asn.created -or $Bgp.asn.updated) { '{0} / {1}' -f $Bgp.asn.created, $Bgp.asn.updated } else { '—' }))
        Write-Host ('地区：              ' + $(if ($Bgp.location.country_code) { '[{0}]{1}' -f $Bgp.location.country_code, $Bgp.location.country } else { '—' }))
        Write-Host ('地址：              ' + $(if ($Bgp.abuse.address) { $Bgp.abuse.address } else { '—' }))
        if ($Bgp.asn.domain) { Write-Host ('地理数据供给：      https://{0}/geofeed.txt' -f $Bgp.asn.domain) }
    } else { Write-Host '注册信息：          —' }
    Write-Host '二、本地策略'
    Write-Host 'NAT类型：         无法检测（SOCKS5 不转发 UDP/STUN）'
    Write-Host '映射行为：-       过滤行为：-       端口行为：-       环回：-'
    Write-Host 'TCP拥塞控制算法：-         TCP接收缓冲区（rmem）：不可读'
    Write-Host '队列调度算法：-            TCP发送缓冲区（wmem）：不可读'
    Write-Host '三、接入信息（*=Tier1 *=非Tier1 *=上游）'
    Write-Host '互联网交换点接入数：-         上游数量：-         对等互联数量：-'
    Write-Host '四、三网TCP大包延迟（依次为电信|联通|移动 Step=80ms）'
    if ($Grid) {
        for ($i = 0; $i -lt $Grid.Count; $i += 2) {
            $line = ''
            foreach ($g in $Grid[$i..([Math]::Min($i + 1, $Grid.Count - 1))]) {
                $line += $g.s
                foreach ($v in $g.v) {
                    if ($null -eq $v) { $line += '⣀⣀⣀⣀⣀--' }
                    else { $line += ('⣀⣀⣀⣀⣀{0}' -f [int][math]::Round($v / 80)) }
                }
                $line += ' '
            }
            Write-Host $line
        }
    }
    Write-Host '五、下载测速（Cloudflare）'
    if ($Speed -and $Speed.downMbps -gt 0) { Write-Host ('下载速度  {0} Mbps' -f $Speed.downMbps) }
    else { Write-Host '没有可用的测速结果。' }
    Write-Host ('=' * 80)
    Write-Host '今日网络检测量：-；总检测量：-。感谢使用xy系列脚本！'
    Write-Host ''
}

function Write-LeakReport {
    param($Leak, $Family, $WebRTC, $IsLocal)
    Write-Host ''
    Write-Host ('#' * 72) -ForegroundColor Cyan
    Write-Host "                       泄露检测报告 · $Family" -ForegroundColor Cyan
    Write-Host ('#' * 72) -ForegroundColor Cyan
    if ($Leak) {
        $v = switch ($Leak.verdict) { 'safe' { '未泄露' } 'leak' { '疑似泄露' } 'public' { '公共 DNS' } default { '未测到' } }
        Write-Host ('DNS 泄露：{0}（解析器 {1} 个）' -f $v, @($Leak.resolvers).Count)
        $rk = 0; foreach ($r in $Leak.resolvers) { if ($rk -ge 6) { break }; Write-Host ('   {0}  {1}  {2}' -f (Format-PrivateAddress $r.ip), $r.country_name, $r.asn); $rk++ }; if (@($Leak.resolvers).Count -gt 6) { Write-Host ('   … 共 {0} 个' -f @($Leak.resolvers).Count) }
    } else { Write-Host 'DNS 泄露：未测到' }
    if ($WebRTC) {
        $map = @{
            leak = '本机 IP 泄露'; safe = '未泄露'; indeterminate = '同机代理，无法区分'
            nodata = '无 STUN 结果'; unknown = '无法归类'; nocompare = '本机无同协议出口'
        }
        $vtxt = if ($map.ContainsKey([string]$WebRTC.verdict)) { $map[[string]$WebRTC.verdict] } else { [string]$WebRTC.verdict }
        $wtxt = if ($WebRTC.mode -eq 'proxy') { '浏览器挂节点时' } else { '本机' }
        Write-Host ('WebRTC ：{0}（{1}）' -f $vtxt, $wtxt)
        $leTxt = if ($WebRTC.localKnown) { Format-PrivateAddress $WebRTC.localEgress } else { '未取到' }
        Write-Host ('           WebRTC 公网 {0} · 节点出口 {1} · 本机出口 {2}' -f
            (Format-PrivateAddress $WebRTC.public), (Format-PrivateAddress $WebRTC.exitIP), $leTxt)
        if ($WebRTC.mode -eq 'proxy' -and $WebRTC.forcedPublic) {
            Write-Host ('           强制禁用非代理 UDP：{0}' -f (Format-PrivateAddress $WebRTC.forcedPublic))
        }
    }
    elseif ($IsLocal) { Write-Host 'WebRTC ：未测到（无浏览器或页面失败）' }
    else { Write-Host 'WebRTC ：未测（代理需认证，或本机没有浏览器）' }
    Write-Host ('=' * 72)
    Write-Host ''
}

function Write-BackrouteReport {
    Write-Host ''
    Write-Host ('=' * 80) -ForegroundColor Cyan
    Write-Host '                              未检测回程路由' -ForegroundColor Cyan
    Write-Host '                     当前 Windows 版未内置逐跳回程检测。'
    Write-Host ('=' * 80) -ForegroundColor Cyan
    Write-Host ''
}
function Resolve-Doh {
    param([string]$Name, [string]$Type = 'A', [int]$TimeoutSec = 4)
    $urls = @(
        "https://cloudflare-dns.com/dns-query?name=$([uri]::EscapeDataString($Name))&type=$Type",
        "https://dns.google/resolve?name=$([uri]::EscapeDataString($Name))&type=$Type"
    )
    foreach ($u in $urls) {
        try {
            $raw = Invoke-Curl -Url $u -Timeout $TimeoutSec -Headers @{Accept='application/dns-json'}
            if (-not $raw) { continue }
            $j = ($raw -join '') | ConvertFrom-Json
            if ($null -eq $j) { continue }
            if ($j.Status -eq 2) { continue }
            $ans = @()
            if ($j.Answer) { foreach ($a in @($j.Answer)) { $ans += [string]$a.data } }
            return [pscustomobject]@{ Status = [int]$j.Status; Answers = $ans }
        } catch { }
    }
    return $null
}

function Resolve-Address {
    # 按协议取第一条地址，用于 IPv6 报告里的 MX / 测速目标。
    param([string]$Name, [string]$Family = 'IPv4', [int]$TimeoutSec = 4)
    $type = if ($Family -eq 'IPv6') { 'AAAA' } else { 'A' }
    $want = if ($Family -eq 'IPv6') { 'InterNetworkV6' } else { 'InterNetwork' }
    try {
        $doh = Resolve-Doh -Name $Name -Type $type -TimeoutSec $TimeoutSec
        if (-not $doh -or @($doh.Answers).Count -eq 0) { return $null }
        foreach ($raw in @($doh.Answers)) {
            $parsed = $null
            if (-not [Net.IPAddress]::TryParse(([string]$raw).Trim(), [ref]$parsed)) { continue }
            if ($parsed.IsIPv4MappedToIPv6) { $parsed = $parsed.MapToIPv4() }
            if ($parsed.AddressFamily.ToString() -eq $want) { return $parsed.ToString() }
        }
    } catch { }
    return $null
}

function Test-Postal {
    param([string]$ip, $Proxy, [string]$Family = 'IPv4')
    # mxTested=$false 表示该协议下没有可解析的邮件目标，报告按未测展示，不记作阻断。
    $out = [ordered]@{ family = $Family; localPort25 = $false; services = @(); dnsbl = $null; mxTested = $false }
    try { $out.localPort25 = [bool](Get-NetTCPConnection -LocalPort 25 -ErrorAction SilentlyContinue) } catch { }
    $svc = [ordered]@{ Gmail = 'gmail.com'; Outlook = 'outlook.com'; Yahoo = 'yahoo.com'; Apple = 'me.com'
        MailRU = 'mail.ru'; AOL = 'aol.com'; GMX = 'gmx.com'; MailCOM = 'mail.com'
        '163' = '163.com'; Sohu = 'sohu.com'; Sina = 'sina.com'; QQ = 'qq.com' }
    $tested = @()
    $anyTarget = $false
    foreach ($n in $svc.Keys) {
        $dom = $svc[$n]
        $mxs = @()
        try {
            $doh = Resolve-Doh -Name $dom -Type 'MX' -TimeoutSec 4
            if ($doh -and $doh.Answers.Count -gt 0) {
                $mxs = @($doh.Answers | ForEach-Object {
                    $p = ([string]$_ -split '\s+')
                    if ($p.Count -ge 2) { [pscustomobject]@{ pref = [int]$p[0]; host = $p[1].TrimEnd('.') } }
                } | Sort-Object pref | ForEach-Object { $_.host } | Select-Object -First 2)
            }
        } catch { }
        if ($mxs.Count -eq 0) { $mxs = @($dom) }
        $ok = $false; $banner = ''
        foreach ($mx in $mxs) {
            # IPv6 报告按 AAAA 取目标，避免把 IPv4 的连接结果算成 IPv6 结论。
            $target = $mx
            if ($Family -eq 'IPv6') {
                $target = Resolve-Address -Name $mx -Family 'IPv6' -TimeoutSec 4
                if (-not $target) { continue }
            }
            $anyTarget = $true
            if ($Proxy) {
                $rtt = Measure-Socks5Tcp -Sock $Proxy -Target $target -Port 25 -TimeoutMs 3000
                if ($null -ne $rtt) { $ok = $true; $banner = 'CONNECT ok' }
                if ($ok) { break }
                continue
            }
            try {
                $familyName = if ($Family -eq 'IPv6') { 'InterNetworkV6' } else { 'InterNetwork' }
                $c = New-Object Net.Sockets.TcpClient([Net.Sockets.AddressFamily]::$familyName)
                $ar = $c.BeginConnect($target, 25, $null, $null)
                if ($ar.AsyncWaitHandle.WaitOne(3000)) {
                    $c.EndConnect($ar)
                    $s = $c.GetStream(); $s.ReadTimeout = 3000
                    $buf = New-Object byte[] 256
                    $n2 = $s.Read($buf, 0, 256)
                    if ($n2 -gt 0) {
                        $banner = ([Text.Encoding]::ASCII.GetString($buf, 0, $n2)).Trim()
                        if ($banner -match '^220') { $ok = $true }
                    }
                }
                $c.Close()
            } catch { }
            if ($ok) { break }
        }
        $tested += [pscustomobject]@{ name = $n; domain = $dom; ok = $ok; banner = $banner }
    }
    if ($anyTarget) { $out.mxTested = $true; $out.services = $tested }
    # DNSBL：DoH 并发查询（绕开本机 DNS 对 NXDOMAIN 的长超时）
    if (-not $CurlPath) { return $out }
    $listTxt = Invoke-Curl 'https://raw.githubusercontent.com/xykt/IPQuality/main/ref/dnsbl.list' -Timeout 20
    if ($listTxt) {
        $zones = @($listTxt -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' })
        if ($Family -eq 'IPv6') {
            # IPv6 黑名单查询用 ip6.arpa：16 字节展开成 32 个十六进制 nibble 后反序。
            $rev = $null
            $parsed = $null
            if ([Net.IPAddress]::TryParse($ip, [ref]$parsed)) {
                if ($parsed.IsIPv4MappedToIPv6) { $parsed = $parsed.MapToIPv4() }
                if ($parsed.AddressFamily -eq 'InterNetworkV6') {
                    $hex = -join ($parsed.GetAddressBytes() | ForEach-Object { $_.ToString('x2') })
                    $nibbles = New-Object 'System.Collections.Generic.List[string]'
                    for ($k = $hex.Length - 1; $k -ge 0; $k--) { $nibbles.Add([string]$hex[$k]) }
                    $rev = ($nibbles -join '.')
                } else {
                    $rev = (($parsed.ToString() -split '\.')[3..0]) -join '.'
                }
            }
            if (-not $rev) { return $out }
        } else {
            $rev = (($ip -split '\.')[3..0]) -join '.'
        }
        $queries = $zones | ForEach-Object { @{ Name = "$rev.$_"; Client = $CurlPath } }
        # RunspacePool 在两版 PowerShell 都可用，并发数取执行机器的逻辑处理器数量。
        $lookup = {
            param($Name, $Client)
            $u = "https://cloudflare-dns.com/dns-query?name=$([uri]::EscapeDataString($Name))&type=A"
            try {
                $raw = & $Client -q -s --max-time 3 -H 'accept: application/dns-json' $u 2>$null
                if (-not $raw) { return 'clean' }
                $j = ($raw -join '') | ConvertFrom-Json
                if ($null -eq $j -or $j.Status -ne 0) { return 'clean' }
                $a = @($j.Answer | ForEach-Object { [string]$_.data })
                if ($a.Count -eq 0) { return 'clean' }
                if ($a[0] -match '^127\.255\.255\.') { return 'other' }
                if ($a[0] -match '^127\.0\.0\.' -or $a[0] -match '^\d+\.\d+\.\d+\.\d+$') { return 'blacklisted' }
                return 'clean'
            } catch { return 'clean' }
        }
        $throttle = [Math]::Max(1, [Math]::Min($queries.Count, [Environment]::ProcessorCount))
        Write-Host "  正在并发查询 $($zones.Count) 个 DNS 黑名单库（并发 $throttle），请稍候。"
        $res = @()
        $pool = [runspacefactory]::CreateRunspacePool(1, $throttle)
        $pool.Open()
        $pendingJobs = New-Object System.Collections.Generic.List[object]
        try {
            foreach ($q in $queries) {
                $ps = [powershell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($lookup).AddArgument($q.Name).AddArgument($q.Client)
                $pendingJobs.Add([pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() })
            }
            $res = @(foreach ($job in $pendingJobs) {
                try { $job.PS.EndInvoke($job.Handle) } catch { 'clean' } finally { $job.PS.Dispose() }
            })
        } finally {
            $pool.Close()
            $pool.Dispose()
        }
        $out.dnsbl = [pscustomobject]@{
            total = $zones.Count
            clean = @($res | Where-Object { $_ -eq 'clean' }).Count
            listed = @($res | Where-Object { $_ -eq 'blacklisted' }).Count
            other = @($res | Where-Object { $_ -eq 'other' }).Count
        }
    }
    return $out
}

function Build-Context {
    param($Proxy, [string]$kind, [string]$Family, [string]$ExitIP)
    $isV4 = $Family -eq 'IPv4'
    $wr = $null
    $script:PROG_DONE = 0
    $script:PROG_TOTAL = 1
    if ($Sections -contains 'IPQuality') { $script:PROG_TOTAL += 3 }
    if ($Sections -contains 'Leak') { $script:PROG_TOTAL += 1; if (-not $Proxy) { $script:PROG_TOTAL += 1 } }
    if ($Sections -contains 'NetQuality') { $script:PROG_TOTAL += 3 }
    if ($Sections -contains 'BackrouteTrace') { $script:PROG_TOTAL += 1 }
    $id = Get-Identity -Proxy $Proxy -ip $ExitIP
    Step '基础信息'
    $ip = $id.ip
    $ctx = [ordered]@{
        mode = $kind; family = $Family; notes = @(); ip = (Format-PrivateAddress $id.ip); asn = $id.asn; org = $id.org
        city = "$(if ($id.city) { $id.city } else { '—' })$(if ($id.country) { ' · ' + $id.country } else { '' })"
        asnShort = $(if ($id.asnNum) { "AS$($id.asnNum)" } else { '—' })
        orgShort = $(if ($id.asnOrg) { $id.asnOrg } else { '—' })
        time = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        modeName = $(switch ($kind) { 'local' { '本机' } 'node' { '节点' } default { $kind } })
        proxyUsed = [bool]$Proxy
        id = $id; shared = $null; risk = $null; svc = $null; postal = $null
        leak = $null; wr = $null; grid = $null; apb = $null; sp = $null
        badges = @(); stats = @(); cards = @(); score = $null; grade = '—'; subs = $null
    }

    if ($Proxy -or -not $CurlPath) {
        $ctx.notes += '出口地址和归属按所选协议区分。流媒体、DNS 和测速的连接协议由代理或系统决定。'
    }
    foreach ($note in $ctx.notes) { Write-Host "  $note" -ForegroundColor DarkGray }
    $risk = $null; $svc = $null; $leak = $null; $shared = $null; $postal = $null
    $grid = $null; $apb = $null; $sp = $null
    if ($Sections -contains 'IPQuality') {
        $risk = Get-Risk -Proxy $Proxy -ip $id.ip -id $id
        Step '风险评分'
        $failedSrc = @($risk.sources | Where-Object { -not $_.ok } | ForEach-Object { $_.name })
        if ($failedSrc.Count -gt 0) {
            $srcNote = '风险源未返回：' + ($failedSrc -join '、') + '。'
            $ctx.notes += $srcNote
            Write-Host "  $srcNote" -ForegroundColor DarkGray
        }
        $postal = Test-Postal -ip $id.ip -Proxy $Proxy -Family $Family
        Step '邮局检测'
        if (-not $postal.mxTested) {
            $note = "本份 $Family 报告没有可用的 MX 记录，25 端口按未测计，DNS 黑名单不受影响。"
            $ctx.notes += $note
            Write-Host "  $note" -ForegroundColor DarkGray
        }
        $svc = Get-Streaming -Proxy $Proxy -Family $Family -useCC $(if ($id.useCC) { $id.useCC } else { $id.country })
        $shared = Get-SharedUsers -Proxy $Proxy -ip $id.ip
        Step '流媒体解锁'
        Write-IPReport -Id $id -Risk $risk -Svc $svc -Postal $postal -Shared $shared
    }
    if ($Sections -contains 'Leak') {
        $leak = Get-DnsLeak -Proxy $Proxy -exitAsnNum $id.asnNum -Family $Family
        Step 'DNS 泄露'
        $wr = Get-WebRTC -Proxy $Proxy -ExitIP $id.ip -Family $Family
        $wrNote = Get-WebRTCNote -Proxy $Proxy -Result $wr
        if ($wrNote) { $ctx.notes += $wrNote; Write-Host "  $wrNote" -ForegroundColor DarkGray }
        Step 'WebRTC'
        if ($NoImage) { Write-LeakReport -Leak $leak -Family $Family -WebRTC $wr -IsLocal (-not $Proxy) }
    }
    if ($Sections -contains 'NetQuality') {
        $grid = Get-Grid -Proxy $Proxy -Family $Family
        Step '三网延迟'
        $latValues = @($grid | ForEach-Object { $_.v } | Where-Object { $null -ne $_ })
        if ($latValues.Count -eq 0) {
            $note = "本份 $Family 报告未能连通三网测速目标，延迟按未测计。"
            $ctx.notes += $note
            Write-Host "  $note" -ForegroundColor DarkGray
        }
        $apb = Get-JsonC "$API/${ip}?db=ipapi" -Proxy $Proxy -NoFollow
        if (-not $apb) {
            $rp = Get-JsonC "https://stat.ripe.net/data/prefix-overview/data.json?resource=$ip" -Proxy $Proxy -Timeout 15
            if ($rp -and $rp.data.asns) {
                $a0 = @($rp.data.asns)[0]
                $apb = [pscustomobject]@{ rir = 'RIPE'
                    asn = [pscustomobject]@{ asn = $a0.asn; org = $a0.holder; route = $rp.data.resource; created = ''; updated = ''; domain = '' }
                    location = [pscustomobject]@{ country_code = ''; country = '' }
                    abuse = [pscustomobject]@{ address = '' } }
            }
        }
        Step '网络归属'
        $sp = Measure-Throughput -Proxy $Proxy -Seconds 15 -Family $Family
        Write-NetReport -Id $id -Grid $grid -Bgp $apb -Speed $sp
        if ($CurlPath) { Step '测速' } else { Step '跳过下载测速' }
    }
    if ($Sections -contains 'BackrouteTrace') { Step '回程'; Write-BackrouteReport }
    Step-Newline

    $ctx.id = $id; $ctx.shared = $shared; $ctx.risk = $risk; $ctx.svc = $svc; $ctx.postal = $postal
    $ctx.leak = $leak; $ctx.wr = $wr; $ctx.grid = $grid; $ctx.apb = $apb; $ctx.sp = $sp

    # ---------- 综合评级：纯净 40 > 泄露 25 > 解锁 20 > 三网 10 > 邮局 5 ----------
    $unlockCnt = 0; $totalCnt = 0
    if ($svc) { foreach ($s in $svc) { $totalCnt++; if ($s.st -eq '解锁') { $unlockCnt++ } } }
    $okMail = 0; $totMail = 0
    if ($postal -and $postal.services) { $totMail = @($postal.services).Count; $okMail = @($postal.services | Where-Object { $_.ok }).Count }

    # 1) IP 纯净度 40：同一因子只看是否命中，多个源同时命中不重复扣分
    $purity = 40
    if ($risk -and $risk.rows) {
        $flagHit = @{ proxy = $false; vpn = $false; dc = $false; abuse = $false }
        foreach ($row in $risk.rows) {
            foreach ($f in @('proxy', 'vpn', 'dc', 'abuse')) { if ($row[$f] -eq $true) { $flagHit[$f] = $true } }
        }
        $penalty = 0
        if ($flagHit['proxy']) { $penalty += 3 }
        if ($flagHit['vpn']) { $penalty += 3 }
        if ($flagHit['dc']) { $penalty += 2 }
        if ($flagHit['abuse']) { $penalty += 4 }
        $purity -= [Math]::Min(12, $penalty)
        $maxScore = -1
        foreach ($row in $risk.rows) {
            $sc = [string]$row.score
            if ($sc -match '^\d+(\.\d+)?%?$') { $n = [double]($sc -replace '%', ''); if ($n -gt $maxScore) { $maxScore = $n } }
        }
        if ($maxScore -ge 60) { $purity -= 8 } elseif ($maxScore -ge 20) { $purity -= 4 }
        $dc = 0
        if ($risk.usage) { foreach ($u in $risk.usage) { if ([string]$u -match '机房|数据中心|CDN|Data Center|Hosting|Transit') { $dc++ } } }
        if ($dc -ge 3) { $purity -= 4 }
    } else { $purity = 24 }
    if ($id.useCC -and $id.reg -and $id.useCC -ne $id.reg) { $purity -= 2 }
    if ($purity -lt 0) { $purity = 0 }

    # 2) 泄露 25
    $leakScore = 25
    if ($leak) {
        switch ($leak.verdict) {
            'leak' { $leakScore = 2 }
            'public' { $leakScore = 20 }
            'safe' { $leakScore = 25 }
            default { $leakScore = 13 }
        }
    } else { $leakScore = 18 }
    if ($wr -and $wr.verdict -eq 'leak') { $leakScore -= 10 }
    if ($leakScore -lt 0) { $leakScore = 0 }

    # 3) 解锁 20
    $unlockScore = if ($totalCnt -gt 0) { [int][Math]::Round(20 * $unlockCnt / $totalCnt) } else { 12 }

    # 4) 三网 10
    $latScore = 5
    if ($grid) {
        $all = @($grid | ForEach-Object { $_.v } | Where-Object { $_ -ne $null })
        if ($all.Count -gt 0) {
            $avg = ($all | Measure-Object -Average).Average
            if ($avg -le 100) { $latScore = 10 } elseif ($avg -le 200) { $latScore = 8 } elseif ($avg -le 400) { $latScore = 5 } elseif ($avg -le 800) { $latScore = 2 } else { $latScore = 0 }
        }
    }

    # 5) 邮局 5（未测协议按 2.5 基准，不按阻断计）
    $mailScore = 2.5
    if ($postal -and $postal.mxTested) {
        $mailScore = 0
        if ($totMail -gt 0) { $mailScore += [Math]::Round(3 * $okMail / $totMail) }
    }
    if ($postal -and $postal.dnsbl) {
        if ($postal.dnsbl.listed -gt 0) { $mailScore += 0 }
        elseif ($postal.dnsbl.other -gt 0) { $mailScore += 1 }
        else { $mailScore += 2 }
    }
    $mailScore = [int][Math]::Round($mailScore)

    $total = [int]($purity + $leakScore + $unlockScore + $latScore + $mailScore)
    $grade = if ($total -ge 85) { 'A' } elseif ($total -ge 70) { 'B' } elseif ($total -ge 55) { 'C' } elseif ($total -ge 40) { 'D' } else { 'E' }
    $ctx.subs = [ordered]@{ purity = [int]$purity; leak = [int]$leakScore; unlock = [int]$unlockScore; latency = [int]$latScore; mail = [int]$mailScore }
    $ctx.score = $total
    $ctx.grade = $grade
    $fullScope = ($Sections -contains 'IPQuality') -and ($Sections -contains 'NetQuality') -and ($Sections -contains 'Leak')
    $mailKnown = [bool]($postal -and $postal.mxTested)
    $latKnown = [bool]($grid -and @($grid | ForEach-Object { $_.v } | Where-Object { $null -ne $_ }).Count -gt 0)
    $rating = if ($fullScope -and ($isV4 -or ($mailKnown -and $latKnown))) { '综合评级' } else { '部分检测 · 估分' }
    $ctx.stats = @(@{ k = $rating; v = $grade; d = "$total/100" })
    return $ctx
}

# =====================================================================
#  主流程
# =====================================================================
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $sources = @()
    if ($MODE -ne 'node') { $sources += @{ Kind='local'; Label='本机'; Proxy=$null } }
    if ($MODE -ne 'local') { $sources += @{ Kind='node'; Label='节点'; Proxy=$PX } }
    $targets = @()
    $families = @('IPv4','IPv6')
    if ($AddressFamily -and $AddressFamily -ne 'Both') {
        $families = @($families | Where-Object { $_ -eq $AddressFamily })
    }
    Write-Host '  正在确认可用的公网出口…' -ForegroundColor Cyan
    foreach ($source in $sources) {
        foreach ($family in $families) {
            $address = Get-ExitAddress -Proxy $source.Proxy -Family $family
            if (-not $address) {
                Write-Host "  $($source.Label) · $family    未检测到可用出口" -ForegroundColor DarkGray
                continue
            }
            Write-Host "  $($source.Label) · $family    $(Format-PrivateAddress $address)" -ForegroundColor Green
            $targets += @{ Source=$source; Family=$family; Address=$address }
        }
    }
    if (-not $targets.Count) { throw '未能确认可用出口，请检查网络、所选协议或节点凭据。' }
    $detectedFamilies = @($targets | ForEach-Object { $_.Family } | Sort-Object -Unique)
    if ($detectedFamilies.Count -gt 1 -and -not $AddressFamily -and ($Wizard -or -not $PSBoundParameters.ContainsKey('Sections'))) {
        $selected = @(Read-AddressFamilies)
        if (-not $selected.Count) { return }
        $targets = @($targets | Where-Object { $_.Family -in $selected })
    }
    Write-Host "  将分别检测 $($targets.Count) 个出口。" -ForegroundColor Cyan
    $completed = 0
    foreach ($target in $targets) {
        $source = $target.Source
        $family = $target.Family
        $k = $source.Kind + '-' + $family.ToLowerInvariant()
        Write-Host "[*] $($source.Label) · $family  $(Format-PrivateAddress $target.Address)" -ForegroundColor Cyan
        try {
            $C = Build-Context -Proxy $source.Proxy -kind $source.Kind -Family $family -ExitIP $target.Address
            if ($Wizard) { Write-Host "  正在生成$($C.modeName) $family 报告…" -ForegroundColor Cyan }
            if ($Json) {
                $jp = Join-Path $OutDir ("nodeck-{0}-{1}.json" -f $k, $stamp)
                [pscustomobject]@{ family = $family; ip = $C.ip; asn = $C.asn; city = $C.city; stats = $C.stats; score = $C.score; notes = $C.notes } |
                    ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $jp -Encoding UTF8
                Write-Host (" JSON: $jp")
            }
            if (-not $NoImage) {
                $html = Build-Html -C $C
                $png = Join-Path $OutDir ("nodeck-{0}-{1}.png" -f $k, $stamp)
                try {
                    Save-Image -Html $html -OutPng $png
                    Write-Host ""; Write-Host (" 长图: $png") -ForegroundColor Green
                } catch {
                    $hp = Join-Path $OutDir ("nodeck-{0}-{1}.html" -f $k, $stamp)
                    [IO.File]::WriteAllText($hp, $html, (New-Object Text.UTF8Encoding $false))
                    Write-Host (" 渲染失败（{0}），已输出 HTML: {1}" -f $_.Exception.Message, $hp) -ForegroundColor Yellow
                }
            }
            $completed++
        } catch {
            if ($targets.Count -eq 1) { throw }
            Write-Host ("  {0} {1} 检测失败。{2}" -f $source.Label, $family, $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    if (-not $completed) { throw '所有所选出口均检测失败。' }
} catch {
    if (-not $Wizard) { throw }
    Write-Host ("  检测中断。{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    Write-Host '  请检查网络和保存目录，再重新打开 NodeCheck。'
    if ($PSCommandPath) { exit 1 }
    return
} finally {
    if ($sessionDir) {
        try { Remove-NodeCheckRun $RunDir } catch { Write-Verbose $_.Exception.Message }
        if (Test-Path -LiteralPath $RunDir) {
            Write-Host "  有临时文件仍被占用，稍后可重试清理。目录 $RunDir" -ForegroundColor Yellow
        } else { Write-Host '[*] 临时文件已清理' -ForegroundColor DarkGray }
    }
}

if ($Wizard -and -not $NoImage) {
    Write-Host ''
    Write-Host "  已生成 $completed 份报告，保存在 $OutDir" -ForegroundColor Green
    if ((Read-MenuChoice '  回车打开报告文件夹，输入 0 退出' @('1','0') '1') -eq '1') {
        try { Invoke-Item -LiteralPath $OutDir }
        catch { Write-Host "  无法自动打开，请手动打开 $OutDir" -ForegroundColor Yellow }
    }
}
