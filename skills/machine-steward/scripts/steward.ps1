# machine-steward 的 Windows 实现：体检、按凭证精确清理、自动清理 AI 留下的残留。接口以同目录 CONTRACT.md 为准。
#   steward.ps1 check | brief | status | suspects | detached | json | kill TOKEN... | clean [--dry-run]
#               hook [--agent claude|codex] | schedule on|off|status
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。只用 CIM 类（和系统语言无关），不用 Get-Counter。
# 确定是 AI 留下的残留由 clean 自动关；拿不准的只报告，由 AI 读命令判断。
#
# 使用者可设的环境变量：
#   STEWARD_STATE_DIR            状态目录（默认 %LOCALAPPDATA%\machine-steward）
#   STEWARD_KEEP_FILE            保留名单（默认 %APPDATA%\machine-steward\keep.txt）
#   STEWARD_AUTO_CLEAN=0         暂停自动清理
#   STEWARD_CLEAN_UNATTENDED=1   无人值守的会话（claude -p）开工时也跑 clean
# 测试用环境变量（只给 tests/probes.ps1 用）：
#   STEWARD_TEST_LEVEL=green|yellow|red   强制内存档位
#   STEWARD_MIN_AGE_MINUTES                改「启动超过多少分钟才进清单」的门槛（默认 10），免得测试干等 10 分钟
#   STEWARD_AUTO_MIN_AGE_MINUTES           改 clean 的同一门槛（默认 30）
#   STEWARD_TEST_IGNORE_SESSION0=1         不因「跑在会话 0」而只报告：本机 CC 经 sshd 跑在会话 0，不绕过就测不到真关
#   STEWARD_TEST_CANDIDATE_FILTER=<子串>   clean 只考虑完整命令行含这个子串的候选，保证测试只会关自己起的进程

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
$CLOSE_GRACE_SECONDS = 3
$STATE_DIR = if ($env:STEWARD_STATE_DIR) { $env:STEWARD_STATE_DIR } else { Join-Path $env:LOCALAPPDATA 'machine-steward' }
$AUTO_MIN_AGE_MINUTES = 30   # 自动清理比列清单更保守
if ($env:STEWARD_AUTO_MIN_AGE_MINUTES -match '^\d+$') { $AUTO_MIN_AGE_MINUTES = [int]$env:STEWARD_AUTO_MIN_AGE_MINUTES }
$AUTO_MAX_PER_ROUND = 8
$NEVER_AUTO_PATTERN = 'agent-browser'   # 设计上就跨多次调用常驻
$LOCK_STALE_MINUTES = 2
$RELAUNCH_WINDOW_SECONDS = 120
$LOG_ROTATE_BYTES = 524288
$KEEP_FILE = if ($env:STEWARD_KEEP_FILE) { $env:STEWARD_KEEP_FILE } else { Join-Path $env:APPDATA 'machine-steward\keep.txt' }
$CLEAN_LOG = Join-Path $STATE_DIR 'cleaned.log'
$SCHEDULE_TASK_NAME = 'machine-steward'
$SCHEDULE_BIN = Join-Path $STATE_DIR 'bin'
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
        'red' { return '红（严重）' }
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
    $children = @{}
    foreach ($record in $records.Values) {
        if ($null -eq $record.Parent) { continue }
        if (-not $children.ContainsKey($record.Parent)) { $children[$record.Parent] = New-Object System.Collections.Generic.List[int] }
        $children[$record.Parent].Add($record.Pid)
    }
    $snapshot = [pscustomobject]@{
        Records = $records; Children = $children; HasMsys = $hasMsys
        TreeBytesMemo = @{}; LiveMemo = @{}; MySession = (Get-Process -Id $PID).SessionId; Now = Get-Date
    }
    if ($WithMemory) { Add-ProcessMemory $snapshot }
    return $snapshot
}

# 私有工作集要单独查一次（约 0.5 秒），只在需要内存数字时才查
function Add-ProcessMemory($snapshot) {
    foreach ($counter in (Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property IDProcess, WorkingSetPrivate)) {
        $record = $snapshot.Records[[int]$counter.IDProcess]
        if ($record -and $counter.IDProcess -ne 0) { $record.PrivateBytes = [double]$counter.WorkingSetPrivate }
    }
    $snapshot.TreeBytesMemo.Clear()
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

function Test-ListableOrphan($snapshot, $record, $ancestors, [int]$minAgeMinutes) {
    if ($null -ne $record.Parent) { return $false }
    # 读不到路径的是别的账户或受保护的进程（System、csrss 这类）
    if (-not $record.Path) { return $false }
    $isUnderSystemRoot = $record.Path.StartsWith($SYSTEM_ROOT, [StringComparison]::OrdinalIgnoreCase)
    if ($isUnderSystemRoot -and ([IO.Path]::GetFileName($record.Path).ToLowerInvariant() -notin $SCRIPT_HOSTS)) { return $false }
    if ($record.SessionId -ne $snapshot.MySession) { return $false }
    if (-not $record.Created -or ($snapshot.Now - $record.Created).TotalMinutes -lt $minAgeMinutes) { return $false }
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
function Get-Candidates($snapshot, [string]$mode, [int]$minAgeMinutes = $MIN_AGE_MINUTES) {
    $ancestors = Get-AncestorSet $snapshot
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($record in $snapshot.Records.Values) {
        if (-not (Test-ListableOrphan $snapshot $record $ancestors $minAgeMinutes)) { continue }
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
    if ($snapshot.MySession -eq 0 -and $env:STEWARD_TEST_IGNORE_SESSION0 -ne '1') {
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
        'AI 留下的残留由 clean 自动关；用户自己开的软件不替用户关。')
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

function Get-LiveStartKeyMap {
    $keys = @{}
    foreach ($process in (Get-CimInstance Win32_Process -Property ProcessId, CreationDate)) { $keys[[int]$process.ProcessId] = Format-StartKey $process.CreationDate }
    return $keys
}

# ---------- 关进程（kill 与 clean 共用：整棵树一起关） ----------

function Format-Flat([string]$text) { return ($text -replace '[\t\r\n]+', ' ').Trim() }

function Write-CleanLog([string]$entry) {
    try {
        [void][IO.Directory]::CreateDirectory($STATE_DIR)
        if ((Test-Path -LiteralPath $CLEAN_LOG) -and (Get-Item -LiteralPath $CLEAN_LOG).Length -gt $LOG_ROTATE_BYTES) {
            Move-Item -LiteralPath $CLEAN_LOG -Destination "$CLEAN_LOG.1" -Force
        }
        [IO.File]::AppendAllText($CLEAN_LOG, (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $INVARIANT) + "`t" + $entry + "`n", $UTF8_NO_BOM)
    } catch { }
}

function Add-TreePids($snapshot, [int]$id, $ordered, $seen) {
    if ($seen.ContainsKey($id)) { return }
    $seen[$id] = $true
    foreach ($child in (Get-ChildPids $snapshot $id)) { Add-TreePids $snapshot $child $ordered $seen }
    $ordered.Add($id)
}

# 根和所有后代（先子后父），按真实父子关系（含 Git Bash 记着的那层）
function Get-TreeMembers($snapshot, [int]$rootPid) {
    $ordered = New-Object System.Collections.Generic.List[int]
    if ($snapshot.Records.ContainsKey($rootPid)) { Add-TreePids $snapshot $rootPid $ordered @{} }
    return @($ordered | ForEach-Object { $snapshot.Records[$_] })
}

function Stop-IfStillSame($member, $liveKeys) {
    $liveKey = $liveKeys[$member.Pid]
    if (-not $liveKey) { return '已关闭' }
    if ($liveKey -ne $member.Key) { return '已关闭（编号已被别的进程占用，没有强制）' }
    try { Stop-Process -Id $member.Pid -Force -ErrorAction Stop } catch { }
    Start-Sleep -Milliseconds 200
    if ((Get-LiveStartKey $member.Pid) -eq $member.Key) { return '没关掉' }
    return '已强制关闭'
}

# 一次 taskkill（不带 /F）发给所有进程，统一最多等 3 秒；还在的逐个再核启动时间，对得上才 Stop-Process -Force
function Close-Processes($members) {
    $result = [pscustomobject]@{ GoneBytes = [double]0; Forced = 0; Failed = 0 }
    $liveKeys = Get-LiveStartKeyMap
    $verified = @($members | Where-Object { $_.Key -and $liveKeys[$_.Pid] -eq $_.Key })
    if ($verified.Count -eq 0) { return $result }
    $taskkillArgs = foreach ($member in $verified) { '/PID'; "$($member.Pid)" }
    $null = & taskkill.exe @taskkillArgs 2>&1
    $deadline = (Get-Date).AddSeconds($CLOSE_GRACE_SECONDS)
    while ((Get-Date) -lt $deadline) {
        if (@(Get-Process -Id @($verified | ForEach-Object { $_.Pid }) -ErrorAction SilentlyContinue).Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    $liveKeys = Get-LiveStartKeyMap
    foreach ($member in $verified) {
        $outcome = Stop-IfStillSame $member $liveKeys
        Write-CleanLog "$outcome`t$($member.Pid):$($member.Key)"
        if ($outcome -eq '没关掉') { $result.Failed++; continue }
        if ($outcome -eq '已强制关闭') { $result.Forced++ }
        $result.GoneBytes += $member.PrivateBytes
    }
    return $result
}

function Stop-ListedTree([string]$token, $listedTokens, $snapshot) {
    if ($token -notmatch '^(\d+):(\d{17})$') { return "跳过 ${token}：不是凭证（要写成 PID:启动时间键，先跑 suspects 或 detached 拿凭证；不接受裸 PID）" }
    $targetPid = [int]$Matches[1]
    $expectedKey = $Matches[2]
    $liveKey = Get-LiveStartKey $targetPid
    if (-not $liveKey) { return "跳过 ${token}：进程已经不在了" }
    if ($liveKey -ne $expectedKey) { return "跳过 ${token}：启动时间对不上，这个编号已经被别的进程复用了" }
    if (-not $listedTokens.ContainsKey($token)) {
        return "跳过 ${token}：它现在不在疑似残留或其他后台进程清单里（可能托管着终端会话、是系统进程、别的会话的进程，或刚启动不久）"
    }
    $members = @(Get-TreeMembers $snapshot $targetPid)
    Write-CleanLog "手动关`t$token`t$(Format-Flat $snapshot.Records[$targetPid].CommandLine)"
    $result = Close-Processes $members
    $children = if ($members.Count -gt 1) { "（连同 $($members.Count - 1) 个子进程）" } else { '' }
    if ($result.Failed -gt 0) { return "没关掉 ${targetPid}${children}：有 $($result.Failed) 个进程还在" }
    if ($result.Forced -gt 0) { return "已强制关闭 ${targetPid}${children}" }
    return "已关闭 ${targetPid}${children}"
}

function Invoke-Kill([string[]]$tokens) {
    if (-not $tokens -or $tokens.Count -eq 0) {
        [Console]::Error.WriteLine("用法：$SCRIPT_NAME kill TOKEN...（凭证从 suspects 或 detached 的第一列拿）")
        exit 2
    }
    $snapshot = Get-ProcessSnapshot
    $listedTokens = @{}
    foreach ($entry in @(Get-Candidates $snapshot 'both')) { $listedTokens[$entry.Token] = $true }
    foreach ($token in $tokens) { Write-Line (Stop-ListedTree $token $listedTokens $snapshot) }
}

# ---------- 自动清理 ----------

function Test-CleanPaused { return $env:STEWARD_AUTO_CLEAN -eq '0' -or (Test-Path -LiteralPath (Join-Path $STATE_DIR 'paused')) }

# 锁就是 clean.lock 目录。建目录在 .NET 里不排他（已存在也算成功），所以再排他地建一个 owner 文件来决定谁拿到锁
function Enter-CleanLock {
    $lock = Join-Path $STATE_DIR 'clean.lock'
    if (Test-Path -LiteralPath $lock) {
        $ageMinutes = ((Get-Date) - (Get-Item -LiteralPath $lock).LastWriteTime).TotalMinutes
        if ($ageMinutes -lt $LOCK_STALE_MINUTES) { return $false }
        Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue
    }
    try {
        [void][IO.Directory]::CreateDirectory($lock)
        [IO.File]::Open((Join-Path $lock 'owner'), [IO.FileMode]::CreateNew).Close()
        return $true
    } catch { return $false }
}

function Exit-CleanLock { Remove-Item -LiteralPath (Join-Path $STATE_DIR 'clean.lock') -Recurse -Force -ErrorAction SilentlyContinue }

# 名单读不了时宁可不清：IsReadable=$false
function Read-KeepList {
    $keep = [pscustomobject]@{ IsReadable = $true; Reason = ''; Patterns = @() }
    if (-not (Test-Path -LiteralPath $KEEP_FILE)) { return $keep }
    try { $bytes = [IO.File]::ReadAllBytes($KEEP_FILE) }
    catch {
        $failure = if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }
        $keep.IsReadable = $false; $keep.Reason = "打不开：$($failure.Message)"; return $keep
    }
    if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { $keep.IsReadable = $false; $keep.Reason = '像是 UTF-16 编码，请另存为 UTF-8'; return $keep }
    $content = $UTF8_NO_BOM.GetString($bytes).TrimStart([char]0xFEFF)
    $keep.Patterns = @($content -split "`n" | ForEach-Object { $_.TrimEnd("`r").Trim() } |
        Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { $_.ToLowerInvariant() })
    return $keep
}

# 树里有 TCP 监听或已连接的进程编号集合；查不了返回 $null
function Get-NetworkPidSet {
    $pids = @{}
    try { $connections = @(Get-NetTCPConnection -State Listen, Established -ErrorAction Stop) }
    catch {
        if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { return $pids }   # 一条连接都没有
        return $null
    }
    foreach ($connection in $connections) { $pids[[int]$connection.OwningProcess] = $true }
    return $pids
}

function Get-UserDataDirs([string]$commandLine) {
    # 三种写法：--user-data-dir=X、--user-data-dir "X Y"、"--user-data-dir=X Y"（整个参数被引号包住）
    $pattern = '(?<q>")?--user-data-dir(?:=|\s+)(?:"(?<v>[^"]*)"|(?(q)(?<v>[^"]*)|(?<v>[^\s"]+)))'
    return @([regex]::Matches($commandLine, $pattern) | ForEach-Object { $_.Groups['v'].Value } | Where-Object { $_ })
}

function Test-UnderTempDir([string]$path) {
    $normalized = $path.Replace('/', '\')
    try { $normalized = [IO.Path]::GetFullPath($normalized) } catch { return $false }
    $tempRoots = @($env:TEMP, $env:TMP, [IO.Path]::GetTempPath(), (Join-Path $env:LOCALAPPDATA 'Temp'))
    foreach ($tempRoot in $tempRoots) {
        if (-not $tempRoot) { continue }
        $root = $tempRoot.TrimEnd('\') + '\'
        if ($normalized.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-CommandSignature([string]$commandLine) {
    $signature = (Format-Flat $commandLine) -replace '\d+', '#'
    if ($signature.Length -gt 160) { $signature = $signature.Substring(0, 160) }
    return $signature
}

function Get-ShortName([string]$commandLine) {
    $words = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($commandLine, '"[^"]*"|\S+')) {
        $word = $match.Value.Trim('"')
        if ($word.StartsWith('-') -or $words.Count -ge 3) { continue }
        $word = ($word -split '[\\/]')[-1] -replace '(?i)\.exe$', ''
        if ($word) { $words.Add($word) }
    }
    $name = $words -join ' '
    if ($name.Length -gt 50) { $name = $name.Substring(0, 50) }
    return $name
}

function ConvertTo-UnixSeconds([datetime]$time) { return [DateTimeOffset]::new($time).ToUnixTimeSeconds() }

function Read-ClosedHistory {
    $file = Join-Path $STATE_DIR 'closed.tsv'
    $history = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $file) {
        foreach ($line in [IO.File]::ReadAllLines($file)) {
            $fields = $line.Split("`t", 2)
            if ($fields.Count -eq 2) { $history.Add($fields) }
        }
    }
    return , $history.ToArray()   # 逗号防止 PowerShell 把只有一条的数组拆开
}

function Test-RelaunchedAfterClose([string]$signature, [long]$startedAt, $history) {
    foreach ($entry in $history) {
        $closedAt = [long]0
        if (-not [long]::TryParse($entry[0], [ref]$closedAt) -or $entry[1] -ne $signature) { continue }
        $gap = $startedAt - $closedAt
        if ($gap -ge 0 -and $gap -le $RELAUNCH_WINDOW_SECONDS) { return $true }
    }
    return $false
}

function Get-SkipReason($members, $keepPatterns, $networkPids, $history) {
    $commands = @($members | ForEach-Object { $_.CommandLine.ToLowerInvariant() })
    foreach ($pattern in $keepPatterns) {
        if (@($commands | Where-Object { $_.Contains($pattern) }).Count -gt 0) { return '保留名单' }
    }
    $root = $members[-1]
    if ($root.CommandLine.IndexOf($NEVER_AUTO_PATTERN, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return '不自动关的类型' }
    if ($null -eq $networkPids) { return '查不了网络端口' }
    if (@($members | Where-Object { $networkPids.ContainsKey($_.Pid) }).Count -gt 0) { return '在用网络端口' }
    foreach ($member in $members) {
        if (@(Get-UserDataDirs $member.CommandLine | Where-Object { -not (Test-UnderTempDir $_) }).Count -gt 0) { return '浏览器用的是长期配置' }
    }
    if (Test-RelaunchedAfterClose (Get-CommandSignature $root.CommandLine) (ConvertTo-UnixSeconds $root.Created) $history) { return '关掉后又被拉起来' }
    return ''
}

# Windows PowerShell 5.1 里把泛型 List 放进 pscustomobject 再 @() 会报「Argument types do not match」，所以交出去的是普通数组
function Get-CleanPlan($snapshot, $candidates, $keepPatterns) {
    $eligible = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[object]
    $networkPids = Get-NetworkPidSet
    $history = Read-ClosedHistory
    foreach ($candidate in $candidates) {
        $members = @(Get-TreeMembers $snapshot $candidate.Pid)
        if ($members.Count -eq 0) { continue }
        $reason = Get-SkipReason $members $keepPatterns $networkPids $history
        if ($reason) { $skipped.Add([pscustomobject]@{ Token = $candidate.Token; Reason = $reason }); continue }
        $root = $members[-1]
        $eligible.Add([pscustomobject]@{
                Token = $candidate.Token; Members = $members; Command = Format-Flat $root.CommandLine
                MB = [int]((Get-TreeBytes $snapshot $candidate.Pid) / 1MB); Name = Get-ShortName $root.CommandLine
            })
    }
    return [pscustomobject]@{ Eligible = $eligible.ToArray(); Skipped = $skipped.ToArray() }
}

# 跳过的那一批和上次一样、不到 24 小时，就不再重复这一句
function Get-SkippedLine($skipped) {
    if ($skipped.Count -eq 0) { return '' }
    $stamp = Join-Path $STATE_DIR 'last-skipped'
    $tokens = (@($skipped | ForEach-Object { $_.Token }) | Sort-Object) -join ' '
    if (Test-Path -LiteralPath $stamp) {
        $isFresh = ((Get-Date) - (Get-Item -LiteralPath $stamp).LastWriteTime).TotalHours -lt $NOTICE_COOLDOWN_HOURS
        if ($isFresh -and ([IO.File]::ReadAllText($stamp)).Trim() -eq $tokens) { return '' }
    }
    [IO.File]::WriteAllText($stamp, $tokens, $UTF8_NO_BOM)
    $counts = @($skipped | Group-Object Reason | Sort-Object Name | ForEach-Object { "$($_.Name)×$($_.Count)" }) -join '，'
    return "没动的 $($skipped.Count) 个：$counts。"
}

function Set-CleanArmed { [IO.File]::WriteAllText((Join-Path $STATE_DIR 'clean-armed'), '', $UTF8_NO_BOM) }

function Invoke-CleanClose($eligible, [string]$skippedLine) {
    $now = ConvertTo-UnixSeconds (Get-Date)
    $allMembers = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($item in $eligible) {
        Write-CleanLog "准备关`t$($item.Token)`t$($item.MB)MB`t`t$($item.Command)"
        [IO.File]::AppendAllText((Join-Path $STATE_DIR 'closed.tsv'), "$now`t$(Get-CommandSignature $item.Command)`n", $UTF8_NO_BOM)
        foreach ($member in $item.Members) {
            if ($seen.ContainsKey($member.Pid)) { continue }
            $seen[$member.Pid] = $true
            $allMembers.Add($member)
        }
    }
    $result = Close-Processes $allMembers
    $names = @($eligible | ForEach-Object { $_.Name }) -join '、'
    $extra = if ($result.Failed -gt 0) { "其中 $($result.Failed) 个进程没关掉。" } else { '' }
    return "【machine-steward】已自动关闭 $($eligible.Count) 个 AI 留下的残留（共 $($allMembers.Count) 个进程），腾出约 $([int]($result.GoneBytes / 1MB)) MB：$names。$extra${skippedLine}明细：$CLEAN_LOG"
}

function Invoke-CleanLocked([bool]$isDryRun) {
    [IO.File]::WriteAllText((Join-Path $STATE_DIR 'last-clean'), (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $INVARIANT), $UTF8_NO_BOM)
    $keep = Read-KeepList
    if (-not $keep.IsReadable) { return "保留名单 $KEEP_FILE 读不了（$($keep.Reason)），这轮不自动清理" }
    $snapshot = Get-ProcessSnapshot
    $reportReason = if ($isDryRun) { '试运行' } else { '' }
    $warnings = @(Get-Warnings $snapshot)
    if (-not $reportReason -and $warnings.Count -gt 0) { $reportReason = $warnings[0] }
    $isFirstRun = -not (Test-Path -LiteralPath (Join-Path $STATE_DIR 'clean-armed'))
    if ($isFirstRun -and -not $reportReason) { $reportReason = '第一次运行，先列给你看' }
    $shouldArm = $isFirstRun -and -not $isDryRun
    $candidates = @(Get-Candidates $snapshot 'suspects' $AUTO_MIN_AGE_MINUTES)
    if ($env:STEWARD_TEST_CANDIDATE_FILTER) {
        $candidates = @($candidates | Where-Object { $snapshot.Records[$_.Pid].CommandLine.IndexOf($env:STEWARD_TEST_CANDIDATE_FILTER, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    if ($candidates.Count -eq 0) {
        if ($shouldArm) { Set-CleanArmed }
        return $null
    }
    Add-ProcessMemory $snapshot
    $plan = Get-CleanPlan $snapshot $candidates $keep.Patterns
    $eligible = @($plan.Eligible)
    if ($eligible.Count -gt $AUTO_MAX_PER_ROUND -and -not $reportReason) {
        $reportReason = "一次要关 $($eligible.Count) 个，超过 $AUTO_MAX_PER_ROUND 个，可能判据出错，这轮不动"
    }
    $skippedLine = Get-SkippedLine @($plan.Skipped)
    if ($eligible.Count -eq 0 -or $reportReason) { if ($shouldArm) { Set-CleanArmed } }
    if ($eligible.Count -eq 0) {
        if ($skippedLine) { return "【machine-steward】$skippedLine 要关就把凭证交给 kill；要一直留着，写进 $KEEP_FILE。" }
        return $null
    }
    if ($reportReason) {
        $names = @($eligible | ForEach-Object { $_.Name }) -join '、'
        return "【machine-steward】（只列出，没有关：${reportReason}）以后会自动关：${names}。${skippedLine}要留哪个，把它命令行里的一段写进 $KEEP_FILE。"
    }
    return Invoke-CleanClose $eligible $skippedLine
}

# 返回给人读的一段话；没什么可说时返回 $null
function Invoke-Clean([string[]]$cleanArgs) {
    $isDryRun = @($cleanArgs) -contains '--dry-run'
    if (Test-CleanPaused) { return "自动清理已暂停（去掉 STEWARD_AUTO_CLEAN=0、删掉 $(Join-Path $STATE_DIR 'paused') 即恢复）" }
    try { [void][IO.Directory]::CreateDirectory($STATE_DIR) } catch { return $null }
    if (-not (Enter-CleanLock)) { return $null }
    try { return Invoke-CleanLocked $isDryRun }
    finally { Exit-CleanLock }
}

# ---------- 开工钩子 ----------

# 无人值守：claude -p / SDK（12-16 实测：交互会话 SESSION_ATTENDED=1、ENTRYPOINT=cli；claude -p 是 0 和 sdk-cli）。读不到就当有人在场
function Test-Unattended {
    return $env:CLAUDE_CODE_SESSION_ATTENDED -eq '0' -or "$env:CLAUDE_CODE_ENTRYPOINT".StartsWith('sdk')
}

function ConvertTo-CompactJson($value) { return ConvertTo-Json -InputObject $value -Compress -Depth 5 }

function Invoke-Hook([string[]]$hookArgs) {
    $agent = 'claude'
    if ($hookArgs.Count -ge 2 -and $hookArgs[0] -eq '--agent') { $agent = $hookArgs[1] }
    $isUnattended = Test-Unattended
    $userMessage = ''
    $aiMessage = ''
    if (-not $isUnattended -or $env:STEWARD_CLEAN_UNATTENDED -eq '1') {
        Update-ScheduledCopy
        $userMessage = "$(Invoke-Clean @())"
        if ($userMessage.Contains('只列出，没有关：第一次运行') -and -not $isUnattended) {
            $aiMessage = "machine-steward 第一次运行，列出了以后会自动关的 AI 残留进程（见下）。在回复开头用一句话告诉用户：这些以后会自动关，要留的写进保留名单 $KEEP_FILE。$userMessage"
        }
    }
    $memory = Get-MemoryState
    if ($memory.Level -in @('yellow', 'red')) {
        $levelText = "内存$(Get-LevelLabel $memory.Level)，页面文件已用 $($memory.PageFileUsedMB)MB。"
        $guide = '重活（批量渲染、本地模型、浏览器自动化、同时开很多子代理）分批做，一次最多开 3 个，不用停下来等用户。'
        if ($memory.Level -eq 'red') { $guide = '内存严重不足：重活先别开，先停下来等用户回话；读文件、改代码这类轻活照常。' }
        $aiMessage = "【machine-steward】$levelText$guide" + $(if ($aiMessage) { " $aiMessage" } else { '' })
        $userMessage = $(if ($userMessage) { "$userMessage " } else { '' }) + "【machine-steward】$levelText"
    }
    if (-not $userMessage -and -not $aiMessage) { return }
    if ($agent -eq 'codex') {
        # Codex 不显示 systemMessage，给用户的话并进上下文，请 AI 转告
        if ($userMessage -and -not $isUnattended) { $aiMessage = $(if ($aiMessage) { "$aiMessage " } else { '' }) + "开工检查的结果，在回复开头用一句话转告用户：$userMessage" }
        if (-not $aiMessage) { return }
        Write-Line (ConvertTo-CompactJson ([ordered]@{ hookSpecificOutput = [ordered]@{ hookEventName = 'SessionStart'; additionalContext = $aiMessage } }))
        return
    }
    $output = [ordered]@{}
    if ($userMessage) { $output.systemMessage = $userMessage }
    if ($aiMessage) { $output.hookSpecificOutput = [ordered]@{ hookEventName = 'SessionStart'; additionalContext = $aiMessage } }
    Write-Line (ConvertTo-CompactJson $output)
}

# ---------- 定时任务（不依赖任何一家 AI） ----------

function Test-Scheduled {
    & schtasks.exe /Query /TN $SCHEDULE_TASK_NAME *> $null
    return $LASTEXITCODE -eq 0
}

function Copy-ScriptsToBin {
    [void][IO.Directory]::CreateDirectory($SCHEDULE_BIN)
    foreach ($name in @('steward.ps1', 'hook.sh')) {
        $source = Join-Path $PSScriptRoot $name
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination $SCHEDULE_BIN -Force }
    }
}

# 插件升级会换目录，定时任务跑的是状态目录里的副本；开工时顺手把副本换成最新的
function Update-ScheduledCopy {
    if ($PSScriptRoot.TrimEnd('\') -ieq $SCHEDULE_BIN.TrimEnd('\')) { return }
    if (-not (Test-Scheduled)) { return }
    $copy = Join-Path $SCHEDULE_BIN 'steward.ps1'
    if ((Test-Path -LiteralPath $copy) -and (Get-FileHash -LiteralPath $copy).Hash -eq (Get-FileHash -LiteralPath $PSCommandPath).Hash) { return }
    try { Copy-ScriptsToBin } catch { }
}

# conhost.exe --headless 起 PowerShell：本身没有窗口，也不给子进程开控制台窗口（12-16 在本机实测 GetConsoleWindow 为 0）
function Get-ScheduleTaskXml {
    $escape = { param($value) [Security.SecurityElement]::Escape($value) }
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = "--headless `"$powershell`" -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $SCHEDULE_BIN 'steward.ps1')`" clean"
    $start = (Get-Date).AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ss', $INVARIANT)
    $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>machine-steward：每 30 分钟自动清理一次 AI 留下的残留进程</Description></RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <Repetition><Interval>PT30M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
      <StartBoundary>$start</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author"><UserId>$userSid</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>$(& $escape $conhost)</Command><Arguments>$(& $escape $arguments)</Arguments></Exec>
  </Actions>
</Task>
"@
}

function Invoke-Schedule([string[]]$scheduleArgs) {
    $action = if ($scheduleArgs.Count -gt 0) { $scheduleArgs[0] } else { 'status' }
    switch ($action) {
        'on' {
            try { Copy-ScriptsToBin } catch { Write-Line "复制脚本到 $SCHEDULE_BIN 失败"; exit 1 }
            $xmlFile = Join-Path ([IO.Path]::GetTempPath()) "machine-steward-task-$PID.xml"
            [IO.File]::WriteAllText($xmlFile, (Get-ScheduleTaskXml), [Text.Encoding]::Unicode)
            # /F：同名任务直接覆盖，重复执行不会登记出第二份
            & schtasks.exe /Create /TN $SCHEDULE_TASK_NAME /XML $xmlFile /F *> $null
            $exitCode = $LASTEXITCODE
            Remove-Item -LiteralPath $xmlFile -Force -ErrorAction SilentlyContinue
            if ($exitCode -ne 0) { Write-Line "登记计划任务失败（schtasks 退出码 $exitCode）"; exit 1 }
            Write-Line "已登记：每 30 分钟自动清理一次 AI 留下的残留（跑的是 $SCHEDULE_BIN 里的副本）。关掉：$SCRIPT_NAME schedule off"
        }
        'off' {
            if (Test-Scheduled) { & schtasks.exe /Delete /TN $SCHEDULE_TASK_NAME /F *> $null }
            Write-Line '已取消定时清理'
        }
        'status' {
            if (Test-Scheduled) { Write-Line '定时清理：已登记，每 30 分钟一次' } else { Write-Line "定时清理：没有登记（打开：$SCRIPT_NAME schedule on）" }
            $lastClean = Join-Path $STATE_DIR 'last-clean'
            if (Test-Path -LiteralPath $lastClean) { Write-Line "上次运行 clean：$([IO.File]::ReadAllText($lastClean))" }
            if (Test-Path -LiteralPath $CLEAN_LOG) {
                Write-Line '最近的清理记录：'
                foreach ($line in (Get-Content -LiteralPath $CLEAN_LOG -Tail 5 -Encoding UTF8)) { Write-Line $line }
            }
        }
        default {
            [Console]::Error.WriteLine("用法：$SCRIPT_NAME schedule on|off|status")
            exit 2
        }
    }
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
    'clean' {
        $cleanOutput = Invoke-Clean $restArgs
        if ($cleanOutput) { Write-Line $cleanOutput }
    }
    'hook' { Invoke-Hook $restArgs }
    'schedule' { Invoke-Schedule $restArgs }
    default {
        [Console]::Error.WriteLine("用法：$SCRIPT_NAME check|brief|status|suspects|detached|json|kill TOKEN...|clean [--dry-run]|hook [--agent claude|codex]|schedule on|off|status")
        exit 2
    }
}
[Console]::Out.Flush()
exit 0
