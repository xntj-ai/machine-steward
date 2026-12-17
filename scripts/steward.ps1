# machine-steward 的 Windows 实现：只读体检 + 按凭证精确清理残留。接口以 CONTRACT.md 为准。
#   steward.ps1 check | brief | status | suspects | detached | json | kill TOKEN...
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。只用 CIM 类（和系统语言无关），不用 Get-Counter。
# 脚本只负责量准、列全；是不是残留，由 AI 看命令判断、用户点头。
#
# 测试用环境变量（只给 tests/probes.ps1 用）：
#   STEWARD_TEST_LEVEL=green|yellow|red   强制内存档位
#   STEWARD_STATE_DIR                      改 brief 的状态目录
#   STEWARD_MIN_AGE_MINUTES                改「启动超过多少分钟才进清单」的门槛（默认 10），免得测试干等 10 分钟

$ErrorActionPreference = 'Continue'
$UTF8_NO_BOM = New-Object System.Text.UTF8Encoding $false
try { [Console]::OutputEncoding = $UTF8_NO_BOM } catch { }
$OutputEncoding = $UTF8_NO_BOM

# 命令行像是 AI 干活时开出来、会话结束后容易留下的东西。不含 claude、codex：无人值守的 claude -p 本来就不挂终端
$SUSPECT_PATTERNS = @('--headless', 'ms-playwright', 'playwright', 'puppeteer', 'chrome-devtools-mcp', 'mcp-server',
    'modelcontextprotocol', '/mcp-', '/mcp_', '\mcp-', '\mcp_', 'agent-browser')
$MIN_AGE_MINUTES = 10
if ($env:STEWARD_MIN_AGE_MINUTES -match '^\d+$') { $MIN_AGE_MINUTES = [int]$env:STEWARD_MIN_AGE_MINUTES }
$NOTICE_COOLDOWN_HOURS = 24
$STALE_SESSION_HOURS = 24
$COMMAND_MAX_CHARS = 150
$KILL_GRACE_SECONDS = 5
$STATE_DIR = if ($env:STEWARD_STATE_DIR) { $env:STEWARD_STATE_DIR } else { Join-Path $env:LOCALAPPDATA 'machine-steward' }
$SYSTEM_ROOT = $env:SystemRoot.TrimEnd('\') + '\'
$GIT_USR_BIN = '\Git\usr\bin\'
# C:\Windows 下的程序当系统进程排除，但脚本宿主除外：AI 留下的卡死循环常常就是 powershell.exe 或 cmd.exe
$SCRIPT_HOSTS = @('powershell.exe', 'cmd.exe', 'cscript.exe', 'wscript.exe')
$INVARIANT = [Globalization.CultureInfo]::InvariantCulture
$SCRIPT_NAME = 'steward.ps1'

# ---------- 内存档位 ----------

function Get-MemoryState {
    $state = [ordered]@{
        Level = 'unknown'; Note = '读不到内存计数（Win32_PerfFormattedData_PerfOS_Memory / Win32_OperatingSystem）'
        TotalMB = 0; AvailableMB = 0; AvailablePercent = 0; CommittedPercent = 0; CommitLimitMB = 0; PageFileUsedMB = 0
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -Property TotalVisibleMemorySize, SizeStoredInPagingFiles, FreeSpaceInPagingFiles -ErrorAction Stop
        $perf = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -Property AvailableMBytes, PercentCommittedBytesInUse, CommitLimit -ErrorAction Stop
        $state.TotalMB = [int]([double]$os.TotalVisibleMemorySize / 1024)
        $state.PageFileUsedMB = [int](([double]$os.SizeStoredInPagingFiles - [double]$os.FreeSpaceInPagingFiles) / 1024)
        $state.AvailableMB = [int]$perf.AvailableMBytes
        $state.CommittedPercent = [int]$perf.PercentCommittedBytesInUse
        $state.CommitLimitMB = [int]([double]$perf.CommitLimit / 1MB)
    } catch {
        return Set-TestLevel $state
    }
    if ($state.TotalMB -gt 0) { $state.AvailablePercent = [math]::Round(100.0 * $state.AvailableMB / $state.TotalMB, 1) }
    $state.Level = 'green'
    if ($state.AvailablePercent -lt 10 -or $state.CommittedPercent -ge 90) { $state.Level = 'yellow' }
    if ($state.AvailablePercent -lt 5 -or $state.CommittedPercent -ge 97) { $state.Level = 'red' }
    $state.Note = ('可用 {0:N1} GB，占物理内存 {1}%；已提交占上限 {2}%（上限 {3:N1} GB）。可用 <5% 或已提交 ≥97% 为红，可用 <10% 或已提交 ≥90% 为黄（门槛是本项目定的）' -f
        ($state.AvailableMB / 1024), $state.AvailablePercent, $state.CommittedPercent, ($state.CommitLimitMB / 1024))
    return Set-TestLevel $state
}

function Set-TestLevel($state) {
    if ($env:STEWARD_TEST_LEVEL -in @('green', 'yellow', 'red')) {
        $state.Level = $env:STEWARD_TEST_LEVEL
        $state.Note = "测试用环境变量 STEWARD_TEST_LEVEL 强制为 $($env:STEWARD_TEST_LEVEL)"
    }
    return $state
}

function Get-LevelLabel([string]$level) {
    switch ($level) {
        'green' { return '绿（正常）' }
        'yellow' { return '黄（吃紧）' }
        'red' { return '红（很紧，先清一遍再看）' }
        default { return '未知（读不到内存计数）' }
    }
}

function Get-LevelDot([string]$level) {
    switch ($level) {
        'green' { return [char]::ConvertFromUtf32(0x1F7E2) }
        'yellow' { return [char]::ConvertFromUtf32(0x1F7E1) }
        'red' { return [char]::ConvertFromUtf32(0x1F534) }
        default { return [char]::ConvertFromUtf32(0x26AA) }
    }
}

# ---------- 进程快照 ----------

function Format-StartKey($created) {
    if ($null -eq $created) { return '' }
    return $created.ToString('yyyyMMddHHmmssfff', $INVARIANT)
}

function Format-Elapsed([TimeSpan]$span) {
    if ($span.TotalSeconds -lt 0) { $span = [TimeSpan]::Zero }
    if ($span.Days -gt 0) { return '{0}-{1:00}:{2:00}:{3:00}' -f $span.Days, $span.Hours, $span.Minutes, $span.Seconds }
    if ($span.Hours -gt 0) { return '{0:00}:{1:00}:{2:00}' -f $span.Hours, $span.Minutes, $span.Seconds }
    return '{0:00}:{1:00}' -f $span.Minutes, $span.Seconds
}

function Format-Command([string]$text) {
    $flat = ($text -replace '[\t\r\n]+', ' ').Trim()
    if ($flat.Length -gt $COMMAND_MAX_CHARS) { $flat = $flat.Substring(0, $COMMAND_MAX_CHARS) }
    return $flat
}

function Find-MsysPs($records) {
    $candidates = New-Object System.Collections.Generic.List[string]
    $candidates.Add((Join-Path $env:ProgramFiles 'Git\usr\bin\ps.exe'))
    foreach ($record in $records.Values) {
        $at = $record.Path.IndexOf($GIT_USR_BIN, [StringComparison]::OrdinalIgnoreCase)
        if ($at -ge 0) { $candidates.Add($record.Path.Substring(0, $at + $GIT_USR_BIN.Length) + 'ps.exe'); break }
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

# Git Bash（MSYS）进程 fork、exec 时会换掉 Windows 层的父进程，只看 Windows 的父子关系，大量在用的进程会被误判成「父进程不在了」。
# MSYS 自己记着真正的父进程和所挂的终端（ps 的 PPID、TTY 列），用它补上。没装 Git Bash 时返回 $false，只按 Windows 关系判。
function Add-MsysLinks($records) {
    $psExe = Find-MsysPs $records
    if (-not $psExe) { return $false }
    $rows = @()
    $winPidByMsysPid = @{}
    foreach ($line in (& $psExe -e -l 2>$null)) {
        if ($line -notmatch '^\s*[A-Za-z]?\s*(\d+)\s+(\d+)\s+\d+\s+(\d+)\s+(\S+)') { continue }
        $rows += , @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], $Matches[4])
        $winPidByMsysPid[[int]$Matches[1]] = [int]$Matches[3]
    }
    foreach ($row in $rows) {
        $record = $records[$row[2]]
        if (-not $record) { continue }
        $record.MsysTty = $row[3]
        # MSYS 的 PPID 为 1 表示它的上游不是 MSYS 进程（被 sshd、claude.exe 之类直接拉起，或真成了孤儿），这时只能看 Windows 关系
        if ($row[1] -ne 1 -and $winPidByMsysPid.ContainsKey($row[1])) { $record.MsysParentWinPid = $winPidByMsysPid[$row[1]] }
    }
    return $true
}

function Resolve-EffectiveParents($records) {
    foreach ($record in $records.Values) {
        $msysParent = $record.MsysParentWinPid
        if ($msysParent -and $msysParent -ne $record.Pid -and $records.ContainsKey($msysParent)) { $record.Parent = $msysParent; continue }
        $winParent = $records[$record.WinParent]
        if (-not $winParent -or $winParent.Pid -eq $record.Pid) { continue }
        # 父进程比它晚启动，说明编号被复用了，原来的父进程早就不在
        if ($winParent.Created -and $record.Created -and $winParent.Created -le $record.Created) { $record.Parent = $winParent.Pid }
    }
}

function Get-ProcessSnapshot([switch]$WithMemory) {
    $records = @{}
    $raw = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate, ExecutablePath, CommandLine, SessionId, Name
    foreach ($process in $raw) {
        $id = [int]$process.ProcessId
        $records[$id] = [pscustomobject]@{
            Pid = $id; WinParent = [int]$process.ParentProcessId; Parent = $null; MsysParentWinPid = $null; MsysTty = $null
            Name = [string]$process.Name; Path = [string]$process.ExecutablePath; CommandLine = [string]$process.CommandLine
            SessionId = [int]$process.SessionId; Created = $process.CreationDate; Key = (Format-StartKey $process.CreationDate)
            HasWindow = $false; PrivateBytes = [double]0; Cim = $process
        }
    }
    $hasMsys = Add-MsysLinks $records
    Resolve-EffectiveParents $records
    foreach ($process in (Get-Process)) {
        if ($process.MainWindowHandle -ne [IntPtr]::Zero -and $records.ContainsKey($process.Id)) { $records[$process.Id].HasWindow = $true }
    }
    if ($WithMemory) {
        foreach ($counter in (Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property IDProcess, WorkingSetPrivate)) {
            $record = $records[[int]$counter.IDProcess]
            if ($record -and $counter.IDProcess -ne 0) { $record.PrivateBytes = [double]$counter.WorkingSetPrivate }
        }
    }
    $children = @{}
    foreach ($record in $records.Values) {
        if ($null -eq $record.Parent) { continue }
        if (-not $children.ContainsKey($record.Parent)) { $children[$record.Parent] = New-Object System.Collections.Generic.List[int] }
        $children[$record.Parent].Add($record.Pid)
    }
    return [pscustomobject]@{
        Records = $records; Children = $children; HasMsys = $hasMsys
        TreeBytesMemo = @{}; LiveMemo = @{}; MySession = (Get-Process -Id $PID).SessionId; Now = Get-Date
    }
}

function Get-ChildPids($snapshot, [int]$id) {
    if ($snapshot.Children.ContainsKey($id)) { return $snapshot.Children[$id] }
    return @()
}

function Get-TreeBytes($snapshot, [int]$id) {
    if ($snapshot.TreeBytesMemo.ContainsKey($id)) { return $snapshot.TreeBytesMemo[$id] }
    $snapshot.TreeBytesMemo[$id] = [double]0   # 先占位，防父子环
    $total = $snapshot.Records[$id].PrivateBytes
    foreach ($child in (Get-ChildPids $snapshot $id)) { $total += Get-TreeBytes $snapshot $child }
    $snapshot.TreeBytesMemo[$id] = $total
    return $total
}

# ---------- 判据 ----------

function Test-ClaudeDaemon([string]$commandLine) {
    return $commandLine -match '(?i)claude(\.exe)?"?(\s+\S+)*\s+daemon(\s|$)'
}

function Test-AiProcess($record) {
    $isClaude = $record.Name -match '^(?i)(claude|codex)(\.exe)?$' -or $record.CommandLine -match '(?i)@anthropic-ai[\\/]claude-code'
    if (-not $isClaude) { return $false }
    if (Test-ClaudeDaemon $record.CommandLine) { return $false }
    # claude.exe 也被当 rg 用来搜索（claude.exe rg --ant-search-server），那是会话的子进程，不是会话
    return $record.CommandLine -notmatch '(?i)(claude|codex)(\.exe)?"?\s+rg(\s|$)'
}

function Test-InteractiveAiSession($record) {
    if (-not (Test-AiProcess $record)) { return $false }
    return $record.CommandLine -notmatch '(?i)\s(-p|--print|exec)(\s|$)'
}

# Windows 没有 Mac/Linux 那种「挂终端」的标记。以下任一条成立，就当它托管着有人在用的会话：
# tmux/screen 进程（服务端与客户端都算）、ConPTY 伪终端（conhost --headless，tmux 窗格和 Windows Terminal 用它）、
# MSYS 记着它挂在某个终端上（TTY 列不是 ?）、有可见窗口、或者是交互式的 claude/codex 会话。
function Test-LiveSessionMarker($record) {
    $baseName = [IO.Path]::GetFileNameWithoutExtension($record.Name).ToLowerInvariant()
    if ($baseName -in @('tmux', 'screen', 'psmux', 'zellij')) { return $true }
    if ($baseName -in @('conhost', 'openconsole') -and $record.CommandLine -match '--headless') { return $true }
    if ($record.MsysTty -and $record.MsysTty -ne '?') { return $true }
    if ($record.HasWindow) { return $true }
    return Test-InteractiveAiSession $record
}

function Test-HostsLiveSession($snapshot, [int]$id) {
    if ($snapshot.LiveMemo.ContainsKey($id)) { return $snapshot.LiveMemo[$id] }
    $snapshot.LiveMemo[$id] = $false   # 先占位，防父子环
    $hosts = Test-LiveSessionMarker $snapshot.Records[$id]
    foreach ($child in (Get-ChildPids $snapshot $id)) {
        if ($hosts) { break }
        $hosts = Test-HostsLiveSession $snapshot $child
    }
    $snapshot.LiveMemo[$id] = $hosts
    return $hosts
}

function Get-AncestorSet($snapshot) {
    $ancestors = @{}
    $current = $PID
    while ($null -ne $current -and -not $ancestors.ContainsKey($current) -and $snapshot.Records.ContainsKey($current)) {
        $ancestors[$current] = $true
        $current = $snapshot.Records[$current].Parent
    }
    return $ancestors
}

function Test-ListableOrphan($snapshot, $record, $ancestors) {
    if ($null -ne $record.Parent) { return $false }
    # 读不到路径的是别的账户或受保护的进程（System、csrss 这类）
    if (-not $record.Path) { return $false }
    $isUnderSystemRoot = $record.Path.StartsWith($SYSTEM_ROOT, [StringComparison]::OrdinalIgnoreCase)
    if ($isUnderSystemRoot -and ([IO.Path]::GetFileName($record.Path).ToLowerInvariant() -notin $SCRIPT_HOSTS)) { return $false }
    if ($record.SessionId -ne $snapshot.MySession) { return $false }
    if (-not $record.Created -or ($snapshot.Now - $record.Created).TotalMinutes -lt $MIN_AGE_MINUTES) { return $false }
    if ($ancestors.ContainsKey($record.Pid)) { return $false }
    if (Test-ClaudeDaemon $record.CommandLine) { return $false }
    return -not (Test-HostsLiveSession $snapshot $record.Pid)
}

function Test-SuspectCommand($record) {
    if ($record.Path.IndexOf($GIT_USR_BIN, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $false }
    $text = if ($record.CommandLine) { $record.CommandLine } else { $record.Path }
    foreach ($pattern in $SUSPECT_PATTERNS) {
        if ($text.IndexOf($pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

$script:CurrentUser = $null
# 只对已经过了其他所有判据的少数候选调用 GetOwner；每个进程都调一次太慢
function Test-OwnedByCurrentUser($record) {
    if (-not $script:CurrentUser) { $script:CurrentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
    try {
        $owner = Invoke-CimMethod -InputObject $record.Cim -MethodName GetOwner -ErrorAction Stop
    } catch { return $false }
    if ($owner.ReturnValue -ne 0) { return $false }
    return "$($owner.Domain)\$($owner.User)" -eq $script:CurrentUser
}

# mode：suspects | detached | both
function Get-Candidates($snapshot, [string]$mode) {
    $ancestors = Get-AncestorSet $snapshot
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($record in $snapshot.Records.Values) {
        if (-not (Test-ListableOrphan $snapshot $record $ancestors)) { continue }
        $isSuspect = Test-SuspectCommand $record
        if (($mode -eq 'suspects' -and -not $isSuspect) -or ($mode -eq 'detached' -and $isSuspect)) { continue }
        if (-not (Test-OwnedByCurrentUser $record)) { continue }
        $entries.Add([pscustomobject]@{
                Token = "$($record.Pid):$($record.Key)"; Pid = $record.Pid; IsSuspect = $isSuspect
                MB = [int]((Get-TreeBytes $snapshot $record.Pid) / 1MB)
                Age = Format-Elapsed ($snapshot.Now - $record.Created)
                Command = Format-Command $(if ($record.CommandLine) { $record.CommandLine } else { $record.Path })
            })
    }
    return $entries | Sort-Object Pid
}

function Get-AiSessions($snapshot) {
    $sessions = New-Object System.Collections.Generic.List[object]
    foreach ($record in $snapshot.Records.Values) {
        if (-not (Test-AiProcess $record)) { continue }
        $parent = if ($null -ne $record.Parent) { $snapshot.Records[$record.Parent] } else { $null }
        if ($parent -and (Test-AiProcess $parent)) { continue }
        $age = $snapshot.Now - $record.Created
        $note = ''
        if (-not (Test-InteractiveAiSession $record)) { $note = '无人值守运行（-p / exec）' }
        elseif ($age.TotalHours -ge $STALE_SESSION_HOURS) { $note = "开了 $([int][math]::Floor($age.TotalHours)) 小时，长会话会越占越多" }
        $sessions.Add([pscustomobject]@{
                Pid = $record.Pid; Name = [IO.Path]::GetFileNameWithoutExtension($record.Name).ToLowerInvariant()
                MB = [int]((Get-TreeBytes $snapshot $record.Pid) / 1MB); Age = Format-Elapsed $age; Note = $note
            })
    }
    return $sessions | Sort-Object Pid
}

function Get-TopApps($snapshot, [int]$count) {
    $sums = @{}
    foreach ($record in $snapshot.Records.Values) {
        if ($record.Pid -eq 0 -or -not $record.Name) { continue }
        $name = $record.Name -replace '(?i)\.exe$', ''
        $sums[$name] = $sums[$name] + $record.PrivateBytes
    }
    return $sums.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $count |
        ForEach-Object { [pscustomobject]@{ Name = $_.Key; MB = [int]($_.Value / 1MB) } }
}

function Get-Warnings($snapshot) {
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($snapshot.MySession -eq 0) {
        $warnings.Add('本脚本跑在会话 0（服务或远程 ssh 会话）里；桌面会话里的进程不在两份清单里，内存数字仍是整台机器的')
    }
    if (-not $snapshot.HasMsys) {
        $warnings.Add('没找到 Git Bash 的 ps.exe，Git Bash 进程的父子关系只能按 Windows 看，「其他后台进程」可能多报')
    }
    return $warnings
}

# ---------- 子命令 ----------

# 统一用 LF 换行直接写 stdout：Git Bash 那头按行切、按 TAB 切时，CRLF 会把 \r 粘在最后一列上
function Write-Line([string]$text) {
    [Console]::Out.Write(($text -replace "`r`n", "`n") + "`n")
}

function Write-CandidateLines($entries) {
    foreach ($entry in $entries) { Write-Line ("{0}`t{1}MB`t{2}`t{3}" -f $entry.Token, $entry.MB, $entry.Age, $entry.Command) }
}

function Write-IndentedList($entries) {
    if (-not $entries) { Write-Line '  （没有）'; return }
    Write-Line "  凭证`t内存（含子进程）`t已运行`t命令"
    foreach ($entry in $entries) { Write-Line ("  {0}`t{1}MB`t{2}`t{3}" -f $entry.Token, $entry.MB, $entry.Age, $entry.Command) }
}

function Invoke-Check {
    $memory = Get-MemoryState
    $snapshot = Get-ProcessSnapshot -WithMemory
    foreach ($warning in (Get-Warnings $snapshot)) { Write-Line "提示：$warning" }
    Write-Line ('== 内存：共 {0:N1} GB' -f ($memory.TotalMB / 1024))
    Write-Line "  档位：$(Get-LevelLabel $memory.Level)"
    Write-Line "  依据：$($memory.Note)"
    Write-Line "  页面文件已用：$($memory.PageFileUsedMB) MB"
    Write-Line '  判读：内存「用满」不等于不够用；看可用内存和已提交占比。可用多、已提交低＝够用；常年黄红、页面文件涨到几个 G＝真吃紧。'
    Write-Line ''
    Write-Line '== 最占内存的 10 个应用（同名进程合并；私有工作集，和任务管理器同一口径）'
    foreach ($app in (Get-TopApps $snapshot 10)) { Write-Line ('  {0,6} MB  {1}' -f $app.MB, $app.Name) }
    Write-Line ''
    Write-Line '== 正在跑的 AI 会话'
    $sessions = @(Get-AiSessions $snapshot)
    if ($sessions.Count -eq 0) { Write-Line '  （没有）' }
    foreach ($session in $sessions) {
        $suffix = if ($session.Note) { "  ← $($session.Note)" } else { '' }
        Write-Line ("  {0}`tPID {1}`t{2}MB（含子进程）`t已运行 {3}{4}" -f $session.Name, $session.Pid, $session.MB, $session.Age, $suffix)
    }
    $candidates = @(Get-Candidates $snapshot 'both')
    Write-Line ''
    Write-Line '== 疑似残留（原会话已结束、没托管着终端会话、命令行像是 AI 开出来的）'
    Write-IndentedList @($candidates | Where-Object { $_.IsSuspect })
    Write-Line ''
    Write-Line '== 其他脱离了终端的后台进程（不一定是残留，常驻服务也长这样；逐个读命令、查来历再判断）'
    Write-IndentedList @($candidates | Where-Object { -not $_.IsSuspect })
    Write-Line ''
    Write-Line "核对并经用户同意后：$SCRIPT_NAME kill <凭证>（只会关仍在以上两份清单里、启动时间对得上的进程）"
}

function Invoke-Json {
    $memory = Get-MemoryState
    $snapshot = Get-ProcessSnapshot -WithMemory
    $candidates = @(Get-Candidates $snapshot 'both')
    $toEntry = { param($entry) [ordered]@{ token = $entry.Token; pid = $entry.Pid; mb = $entry.MB; age = $entry.Age; command = $entry.Command } }
    $report = [ordered]@{
        os = 'windows'; level = $memory.Level; level_note = $memory.Note
        total_mb = $memory.TotalMB; swap_used_mb = $memory.PageFileUsedMB
        top_apps = @(Get-TopApps $snapshot 10 | ForEach-Object { [ordered]@{ name = $_.Name; mb = $_.MB } })
        sessions = @(Get-AiSessions $snapshot | ForEach-Object { [ordered]@{ pid = $_.Pid; name = $_.Name; mb = $_.MB; age = $_.Age; note = $_.Note } })
        suspects = @($candidates | Where-Object { $_.IsSuspect } | ForEach-Object { & $toEntry $_ })
        detached = @($candidates | Where-Object { -not $_.IsSuspect } | ForEach-Object { & $toEntry $_ })
        warnings = @(Get-Warnings $snapshot)
    }
    Write-Line (ConvertTo-Json -InputObject $report -Depth 6)
}

function Test-RecentlyNotified([string]$signature) {
    $stamp = Join-Path $STATE_DIR 'last-suspects'
    if (-not (Test-Path -LiteralPath $stamp)) { return $false }
    $isFresh = ((Get-Date) - (Get-Item -LiteralPath $stamp).LastWriteTime).TotalHours -lt $NOTICE_COOLDOWN_HOURS
    $saved = ([IO.File]::ReadAllText($stamp)).Trim()
    return $isFresh -and $saved -eq $signature
}

function Save-NotifiedSignature([string]$signature) {
    try {
        [void](New-Item -ItemType Directory -Force -Path $STATE_DIR -ErrorAction Stop)
        [IO.File]::WriteAllText((Join-Path $STATE_DIR 'last-suspects'), $signature, $UTF8_NO_BOM)
    } catch { }
}

function Invoke-Brief {
    $memory = Get-MemoryState
    $suspects = @(Get-Candidates (Get-ProcessSnapshot) 'suspects')
    # 读不到档位时按绿处理：只为残留出声，免得计数器坏了每次开工都念一遍
    $isCalm = $memory.Level -in @('green', 'unknown')
    if ($isCalm -and $suspects.Count -eq 0) { return }
    if ($isCalm) {
        $signature = (@($suspects | ForEach-Object { $_.Token }) | Sort-Object) -join ' '
        if (Test-RecentlyNotified $signature) { return }
        Save-NotifiedSignature $signature
    }
    Write-Line ("【machine-steward】内存$(Get-LevelLabel $memory.Level)，页面文件已用 $($memory.PageFileUsedMB)MB，疑似残留进程 $($suspects.Count) 个。" +
        '在回复开头用一句话把这个情况告诉用户，然后照常干活，不用停下来等用户；压力不是绿的时候，重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个。' +
        '用户要处理再跑体检，清理要经用户同意。')
}

function Invoke-Status {
    $memory = Get-MemoryState
    Write-Line ('内存{0} 页面文件{1:N1}G' -f (Get-LevelDot $memory.Level), ($memory.PageFileUsedMB / 1024))
}

function Get-LiveStartKey([int]$id) {
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -Property ProcessId, CreationDate -ErrorAction SilentlyContinue
    if (-not $process) { return '' }
    return Format-StartKey $process.CreationDate
}

function Wait-ProcessGone([int]$id, [string]$key) {
    $deadline = (Get-Date).AddSeconds($KILL_GRACE_SECONDS)
    while ((Get-Date) -lt $deadline) {
        if ((Get-LiveStartKey $id) -ne $key) { return }
        Start-Sleep -Milliseconds 250
    }
}

function Stop-ListedProcess([string]$token, $listedTokens) {
    if ($token -notmatch '^(\d+):(\d{17})$') { return "跳过 ${token}：不是凭证（要写成 PID:启动时间键，先跑 suspects 或 detached 拿凭证；不接受裸 PID）" }
    $targetPid = [int]$Matches[1]
    $expectedKey = $Matches[2]
    $liveKey = Get-LiveStartKey $targetPid
    if (-not $liveKey) { return "跳过 ${token}：进程已经不在了" }
    if ($liveKey -ne $expectedKey) { return "跳过 ${token}：启动时间对不上，这个编号已经被别的进程复用了" }
    if (-not $listedTokens.ContainsKey($token)) {
        return "跳过 ${token}：它现在不在疑似残留或其他后台进程清单里（可能托管着终端会话、是系统进程、别的会话的进程，或刚启动不久）"
    }
    # 不带 /F：给窗口程序发关闭消息。没有窗口的控制台程序 taskkill 会直接报错，这时没东西可等，直接进入强制前的复核
    $null = & taskkill.exe /PID $targetPid 2>&1
    if ($LASTEXITCODE -eq 0) { Wait-ProcessGone $targetPid $expectedKey }
    if ((Get-LiveStartKey $targetPid) -ne $expectedKey) { return "已关闭 $targetPid" }
    try { Stop-Process -Id $targetPid -Force -ErrorAction Stop } catch { return "跳过 ${token}：强制结束失败（$($_.Exception.Message)）" }
    return "已强制关闭 $targetPid"
}

function Invoke-Kill([string[]]$tokens) {
    if (-not $tokens -or $tokens.Count -eq 0) {
        [Console]::Error.WriteLine("用法：$SCRIPT_NAME kill TOKEN...（凭证从 suspects 或 detached 的第一列拿）")
        exit 2
    }
    $listedTokens = @{}
    foreach ($entry in @(Get-Candidates (Get-ProcessSnapshot) 'both')) { $listedTokens[$entry.Token] = $true }
    foreach ($token in $tokens) { Write-Line (Stop-ListedProcess $token $listedTokens) }
}

$subcommand = if ($args.Count -gt 0) { [string]$args[0] } else { 'check' }
$restArgs = @(if ($args.Count -gt 1) { $args[1..($args.Count - 1)] | ForEach-Object { [string]$_ } })
switch ($subcommand) {
    'check' { Invoke-Check }
    'brief' { Invoke-Brief }
    'status' { Invoke-Status }
    'suspects' { Write-CandidateLines @(Get-Candidates (Get-ProcessSnapshot -WithMemory) 'suspects') }
    'detached' { Write-CandidateLines @(Get-Candidates (Get-ProcessSnapshot -WithMemory) 'detached') }
    'json' { Invoke-Json }
    'kill' { Invoke-Kill $restArgs }
    default {
        [Console]::Error.WriteLine("用法：$SCRIPT_NAME check|brief|status|suspects|detached|json|kill TOKEN...")
        exit 2
    }
}
[Console]::Out.Flush()
exit 0
