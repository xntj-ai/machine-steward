# 成对探针（Windows）：该认的认得出、不该认的不认、守卫拦得住。每条都打印「期望 / 实际」。
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File tests\probes.ps1 [-Engine powershell.exe|pwsh.exe]
#   -Engine 决定用哪个 PowerShell 跑 steward.ps1；探针本身两个版本都能跑。
# 安全：只关本轮自己起的测试进程（命令行带 steward-test-<本轮随机串>）；对真实进程只发必被拒绝的 kill。
# 测试专用环境变量：STEWARD_MIN_AGE_MINUTES=0 让刚起的假残留立刻进清单，不用等 10 分钟；
#                   STEWARD_STATE_DIR 指到临时目录，不碰真实的 %LOCALAPPDATA%\machine-steward。
param([string]$Engine = 'powershell.exe')

$ErrorActionPreference = 'Continue'
$UTF8_NO_BOM = New-Object System.Text.UTF8Encoding $false
try { [Console]::OutputEncoding = $UTF8_NO_BOM } catch { }
$OutputEncoding = $UTF8_NO_BOM

$ROOT = Split-Path -Parent $PSScriptRoot
$STEWARD = Join-Path $ROOT 'scripts\steward.ps1'
$RUN_TAG = 'steward-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$STATE_DIR = Join-Path $env:TEMP "steward-probe-$RUN_TAG"
$PWSH_EXE = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source   # 假残留要用不在 C:\Windows\ 下的程序
$GIT_BASH = Join-Path $env:ProgramFiles 'Git\usr\bin\bash.exe'
$ENGINE_PATH = (Get-Command $Engine).Source
$script:Failures = 0
$env:STEWARD_STATE_DIR = $STATE_DIR

function Write-Section([string]$title) { Write-Output ''; Write-Output "########## $title" }

function Assert-Probe([string]$name, $expected, $actual) {
    $isPass = "$expected" -eq "$actual"
    if (-not $isPass) { $script:Failures++ }
    $verdict = if ($isPass) { 'PASS' } else { 'FAIL' }
    Write-Output "[$verdict] ${name}：期望 $expected / 实际 $actual"
}

function Invoke-Steward([hashtable]$environment, [string[]]$arguments) {
    $saved = @{}
    foreach ($name in $environment.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $environment[$name]) }
    try { $output = & $ENGINE_PATH -NoProfile -ExecutionPolicy Bypass -File $STEWARD @arguments }
    finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    return @($output)
}

$AGE0 = @{ STEWARD_MIN_AGE_MINUTES = '0' }

function Find-ProcessByMarker([string]$marker) {
    for ($try = 0; $try -lt 40; $try++) {
        $found = @(Get-CimInstance Win32_Process -Property ProcessId, CommandLine, CreationDate | Where-Object { $_.CommandLine -like "*$marker*" })
        if ($found.Count -gt 0) { return $found[0] }
        Start-Sleep -Milliseconds 250
    }
    return $null
}

# 真孤儿：中间进程拉起目标后立刻退出，目标的父进程就不在了
function Start-NativeOrphan([string]$marker, [string]$exe = $PWSH_EXE, [string]$inner = '') {
    if (-not $inner) { $inner = "-NoProfile -Command `"Start-Sleep 300 # $marker`"" }
    $launcher = "Start-Process -FilePath '$exe' -ArgumentList '$inner' -WindowStyle Hidden"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($launcher))
    # 不用 -Wait：它会连目标一起等（等整个作业的进程树）。只等中间进程自己退出
    $launcherProcess = Start-Process -FilePath $PWSH_EXE -ArgumentList "-NoProfile -EncodedCommand $encoded" -WindowStyle Hidden -PassThru
    [void]$launcherProcess.WaitForExit(30000)
    return Find-ProcessByMarker $marker
}

# Git Bash 的真孤儿：后台子 shell 退出后，tail 在 MSYS 里的父进程变成 1，Windows 里的父进程也不在了
function Start-MsysOrphan([string]$marker) {
    & $GIT_BASH -c "( tail -F /dev/null /tmp/$marker >/dev/null 2>&1 </dev/null & )"
    return Find-ProcessByMarker $marker
}

function Get-Token($cim) { return "$($cim.ProcessId):$($cim.CreationDate.ToString('yyyyMMddHHmmssfff', [Globalization.CultureInfo]::InvariantCulture))" }

function Get-Prefix($lines) { $text = "$lines"; return $text.Substring(0, [Math]::Min(2, $text.Length)) }

function Test-Alive([int]$id) { return [bool](Get-CimInstance Win32_Process -Filter "ProcessId=$id" -Property ProcessId) }

function Get-MatchCount($lines, [string]$needle) { return @($lines | Where-Object { $_ -like "*$needle*" }).Count }

function Find-AncestorByName([string]$name) {
    $current = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
    for ($depth = 0; $depth -lt 30 -and $current; $depth++) {
        if ($current.Name -ieq $name) { return $current }
        $current = Get-CimInstance Win32_Process -Filter "ProcessId=$($current.ParentProcessId)"
    }
    # 经 Git Bash 的 timeout 之类拉起时 Windows 父链会断，退一步取本会话里任一交互式会话
    $mySession = (Get-Process -Id $PID).SessionId
    return @(Get-CimInstance Win32_Process -Filter "Name='$name'" | Where-Object { $_.SessionId -eq $mySession -and $_.CommandLine -match '--session-id' -and $_.CommandLine -notmatch '\s(-p|--print)(\s|$)' })[0]
}

function Measure-Runs([string[]]$arguments, [int]$runs) {
    $times = foreach ($run in 1..$runs) {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-Steward @{} $arguments
        $watch.ElapsedMilliseconds
    }
    return ($times -join ' / ') + ' ms'
}

Write-Output "引擎：$ENGINE_PATH（$((& $ENGINE_PATH -NoProfile -Command '$PSVersionTable.PSVersion.ToString()')))；本轮标记：$RUN_TAG"
if (-not $PWSH_EXE) { Write-Output '没找到 pwsh.exe：探针 1、2 需要一个不在 C:\Windows\ 下的程序来做假残留，无法进行'; exit 1 }

Write-Section '1、2. 真孤儿分到哪份清单'
$fakeSuspect = Start-NativeOrphan "mcp-server-$RUN_TAG-a"
$fakePlain = Start-NativeOrphan "plainloop-$RUN_TAG-p"
$fakeMsys = Start-MsysOrphan "mcp-server-$RUN_TAG-msys"
$WINPS_EXE = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$fakeWinPs = Start-NativeOrphan "mcp-server-$RUN_TAG-wps" $WINPS_EXE
$PING_COUNT = Get-Random -Minimum 3000 -Maximum 3999   # 用一个不常见的次数当标记
$fakePing = Start-NativeOrphan "-n $PING_COUNT -w 1000 127.0.0.1" (Join-Path $env:SystemRoot 'System32\PING.EXE') "-n $PING_COUNT -w 1000 127.0.0.1"
Write-Output "假 MCP 残留 PID $($fakeSuspect.ProcessId)；普通孤儿 PID $($fakePlain.ProcessId)；Git Bash 孤儿（命令行含 mcp-server）PID $($fakeMsys.ProcessId)"
$suspects = Invoke-Steward $AGE0 @('suspects')
$detached = Invoke-Steward $AGE0 @('detached')
Assert-Probe '假 MCP 残留 suspects/detached' '1/0' "$(Get-MatchCount $suspects "$RUN_TAG-a")/$(Get-MatchCount $detached "$RUN_TAG-a")"
Assert-Probe '普通孤儿 suspects/detached' '0/1' "$(Get-MatchCount $suspects "$RUN_TAG-p")/$(Get-MatchCount $detached "$RUN_TAG-p")"
Assert-Probe 'Git Bash 孤儿 suspects/detached（\Git\usr\bin\ 只进 detached）' '0/1' "$(Get-MatchCount $suspects "$RUN_TAG-msys")/$(Get-MatchCount $detached "$RUN_TAG-msys")"
Assert-Probe "C:\Windows 下的 powershell.exe（脚本宿主）suspects/detached" '1/0' "$(Get-MatchCount $suspects "$RUN_TAG-wps")/$(Get-MatchCount $detached "$RUN_TAG-wps")"
Assert-Probe "C:\Windows 下的 ping.exe（系统程序）两份清单都不进，PID $($fakePing.ProcessId)" '0/0' "$(Get-MatchCount $suspects "-n $PING_COUNT ")/$(Get-MatchCount $detached "-n $PING_COUNT ")"
$youngSuspects = Invoke-Steward @{} @('suspects')
Assert-Probe '默认 10 分钟门槛下，刚起的假残留不进 suspects' 0 (Get-MatchCount $youngSuspects "$RUN_TAG-a")
$suspectLine = @($suspects | Where-Object { $_ -like "*$RUN_TAG-a*" })[0]
$fields = "$suspectLine".Split("`t")
Assert-Probe 'TSV 四列' 4 $fields.Count
Assert-Probe 'TSV 凭证等于 PID:CreationDate(yyyyMMddHHmmssfff)' (Get-Token $fakeSuspect) $fields[0]
Assert-Probe 'TSV 内存列形如 12MB' $true ($fields[1] -match '^\d+MB$')

Write-Section '3. kill 守卫：这些都必须被拒绝，进程照旧活着'
$tokenSuspect = Get-Token $fakeSuspect
$result = Invoke-Steward $AGE0 @('kill', "$($fakeSuspect.ProcessId)")
Assert-Probe "裸 PID $($fakeSuspect.ProcessId) 被拒、进程还在" '跳过/True' "$(Get-Prefix $result)/$(Test-Alive $fakeSuspect.ProcessId)"
Write-Output "    输出：$result"
$result = Invoke-Steward $AGE0 @('kill', "$($fakeSuspect.ProcessId):20000101000000000")
Assert-Probe '启动时间对不上的凭证被拒、进程还在' '跳过/True' "$(Get-Prefix $result)/$(Test-Alive $fakeSuspect.ProcessId)"
Write-Output "    输出：$result"
$systemProcess = Get-CimInstance Win32_Process -Filter 'ProcessId=4'
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $systemProcess))
Assert-Probe 'PID 4（System）凭证被拒' '跳过' (Get-Prefix $result)
Write-Output "    输出：$result"
$claudeSession = Find-AncestorByName 'claude.exe'
if ($claudeSession) {
    $result = Invoke-Steward $AGE0 @('kill', (Get-Token $claudeSession))
    Assert-Probe "当前交互会话 claude.exe（PID $($claudeSession.ProcessId)）凭证被拒、还活着" '跳过/True' "$(Get-Prefix $result)/$(Test-Alive $claudeSession.ProcessId)"
    Write-Output "    输出：$result"
} else { Write-Output '（探针不是从 claude.exe 会话里跑的，跳过这一条）' }
$mySession = (Get-Process -Id $PID).SessionId
$tmuxServer = @(Get-CimInstance Win32_Process -Filter "Name='tmux.exe'" | Where-Object { $_.CommandLine -match '\sserver(\s|$)' -and $_.SessionId -eq $mySession })[0]
if ($tmuxServer) {
    $result = Invoke-Steward $AGE0 @('kill', (Get-Token $tmuxServer))
    Assert-Probe "tmux 服务端（PID $($tmuxServer.ProcessId)）凭证被拒、还活着" '跳过/True' "$(Get-Prefix $result)/$(Test-Alive $tmuxServer.ProcessId)"
    Write-Output "    输出：$result"
} else { Write-Output '（本会话里没有 tmux 服务端，跳过这一条）' }

Write-Section '1（续）. 按凭证关掉假残留，清单里随之消失'
$result = Invoke-Steward $AGE0 @('kill', $tokenSuspect)
Assert-Probe '关假 MCP 残留' $true ("$result" -match "^已(强制)?关闭 $($fakeSuspect.ProcessId)$")
Write-Output "    输出：$result"
Assert-Probe '假 MCP 残留进程已不在 / suspects 里也没了' 'False/0' "$(Test-Alive $fakeSuspect.ProcessId)/$(Get-MatchCount (Invoke-Steward $AGE0 @('suspects')) "$RUN_TAG-a")"
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakePlain), (Get-Token $fakeMsys))
Write-Output "    关 detached 里的两个测试进程：$($result -join '；')"
Assert-Probe '两个 detached 测试进程都已不在' 'False/False' "$(Test-Alive $fakePlain.ProcessId)/$(Test-Alive $fakeMsys.ProcessId)"
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakeWinPs))
Assert-Probe 'C:\Windows 下的 powershell.exe 残留按凭证关掉' "True/False" "$("$result" -match "^已(强制)?关闭 $($fakeWinPs.ProcessId)$")/$(Test-Alive $fakeWinPs.ProcessId)"
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakePing))
Assert-Probe 'ping.exe 的凭证被拒、进程还在' '跳过/True' "$(Get-Prefix $result)/$(Test-Alive $fakePing.ProcessId)"
Stop-Process -Id $fakePing.ProcessId -Force -ErrorAction SilentlyContinue

Write-Section '4. 开工提醒什么时候出声、什么时候闭嘴（状态目录用临时目录）'
$brief = Invoke-Steward @{ STEWARD_TEST_LEVEL = 'green' } @('brief')
Assert-Probe '绿、无残留：无输出' '[]' "[$($brief -join '')]"
$brief = Invoke-Steward @{ STEWARD_TEST_LEVEL = 'yellow' } @('brief')
Assert-Probe '黄：一行、含「黄」' '1/True' "$($brief.Count)/$("$brief" -match '黄')"
Write-Output "    原文：$brief"
$brief = Invoke-Steward @{ STEWARD_TEST_LEVEL = 'yellow' } @('brief')
Assert-Probe '黄、连着第二次（压力不冷却）：仍出声' '1/True' "$($brief.Count)/$("$brief" -match '黄')"
$brief = Invoke-Steward @{ STEWARD_TEST_LEVEL = 'red' } @('brief')
Assert-Probe '红：一行、含「红」' '1/True' "$($brief.Count)/$("$brief" -match '红')"
$statusLine = "$(Invoke-Steward @{ STEWARD_TEST_LEVEL = 'green' } @('status')) | $(Invoke-Steward @{ STEWARD_TEST_LEVEL = 'yellow' } @('status')) | $(Invoke-Steward @{ STEWARD_TEST_LEVEL = 'red' } @('status'))"
Assert-Probe '状态栏 绿/黄/红 三个点不同' $true ($statusLine -match [char]::ConvertFromUtf32(0x1F7E2) -and $statusLine -match [char]::ConvertFromUtf32(0x1F7E1) -and $statusLine -match [char]::ConvertFromUtf32(0x1F534))
Write-Output "    状态栏：$statusLine"
$fakeB = Start-NativeOrphan "mcp-server-$RUN_TAG-b"
$greenAge0 = @{ STEWARD_TEST_LEVEL = 'green'; STEWARD_MIN_AGE_MINUTES = '0' }
$brief = Invoke-Steward $greenAge0 @('brief')
Assert-Probe '绿、有 1 个残留，第一次：出声且数到 1 个' $true ("$brief" -match '疑似残留进程 1 个')
$brief = Invoke-Steward $greenAge0 @('brief')
Assert-Probe '绿、同一批残留，第二次：闭嘴' '[]' "[$($brief -join '')]"
$brief = Invoke-Steward @{ STEWARD_TEST_LEVEL = 'red'; STEWARD_MIN_AGE_MINUTES = '0' } @('brief')
Assert-Probe '红、同一批残留：照样出声' $true ("$brief" -match '红.*疑似残留进程 1 个')
$fakeC = Start-NativeOrphan "mcp-server-$RUN_TAG-c"
$brief = Invoke-Steward $greenAge0 @('brief')
Assert-Probe '绿、多了一个新残留：再出声且数到 2 个' $true ("$brief" -match '疑似残留进程 2 个')
$brief = Invoke-Steward $greenAge0 @('brief')
Assert-Probe '绿、这一批再来一次：闭嘴' '[]' "[$($brief -join '')]"
Assert-Probe '状态写在临时目录' $true (Test-Path (Join-Path $STATE_DIR 'last-suspects'))

Write-Section '5. json 能解析、字段齐全'
$jsonText = (Invoke-Steward $AGE0 @('json')) -join "`n"
$report = $null
try { $report = $jsonText | ConvertFrom-Json } catch { Write-Output "    解析失败：$($_.Exception.Message)" }
Assert-Probe 'ConvertFrom-Json 成功' $true ($null -ne $report)
$topFields = 'os', 'level', 'level_note', 'total_mb', 'swap_used_mb', 'top_apps', 'sessions', 'suspects', 'detached', 'warnings'
$missingTop = @($topFields | Where-Object { $report.PSObject.Properties.Name -notcontains $_ })
Assert-Probe '顶层缺的字段' '' ($missingTop -join ',')
Assert-Probe 'os / level 取值' 'windows/True' "$($report.os)/$($report.level -in @('green', 'yellow', 'red', 'unknown'))"
$jsonSuspect = @($report.suspects | Where-Object { $_.command -like "*$RUN_TAG-b*" })[0]
$missingEntry = @('token', 'pid', 'mb', 'age', 'command' | Where-Object { $jsonSuspect.PSObject.Properties.Name -notcontains $_ })
Assert-Probe 'suspects 条目缺的字段（取假残留 B）' '' ($missingEntry -join ',')
Assert-Probe 'json 里 B 的凭证与 CIM 一致' (Get-Token $fakeB) $jsonSuspect.token
$firstApp = @($report.top_apps)[0]
Assert-Probe 'top_apps 条目有 name、mb' 'True/True' "$($null -ne $firstApp.name)/$($null -ne $firstApp.mb)"
$firstSession = @($report.sessions)[0]
if ($firstSession) {
    $missingSession = @('pid', 'name', 'mb', 'age', 'note' | Where-Object { $firstSession.PSObject.Properties.Name -notcontains $_ })
    Assert-Probe 'sessions 条目缺的字段' '' ($missingSession -join ',')
}
Assert-Probe 'suspects、detached、warnings 是数组' 'True/True/True' "$($jsonText -match '"suspects":\s*\[')/$($jsonText -match '"detached":\s*\[')/$($jsonText -match '"warnings":\s*\[')"

Write-Section '经 Git Bash 管道读 stdout：中文不乱码、无 BOM、无 CR'
$captureFile = Join-Path $env:TEMP "$RUN_TAG-pipe.txt"
$enginePosix = $ENGINE_PATH -replace '\\', '/'
$stewardPosix = $STEWARD -replace '\\', '/'
$capturePosix = $captureFile -replace '\\', '/'
& $GIT_BASH -c "STEWARD_TEST_LEVEL=yellow '$enginePosix' -NoProfile -ExecutionPolicy Bypass -File '$stewardPosix' brief | cat > '$capturePosix'"
$bytes = [IO.File]::ReadAllBytes($captureFile)
$pipedText = [Text.Encoding]::UTF8.GetString($bytes)
$hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
Assert-Probe '含「【machine-steward】内存黄（吃紧）」/ 有 BOM / 有 CR' 'True/False/False' "$($pipedText.Contains('【machine-steward】内存黄（吃紧）'))/$hasBom/$($bytes -contains 13)"
Write-Output "    管道读到：$($pipedText.Substring(0, [Math]::Min(60, $pipedText.Length)))…"
Remove-Item -LiteralPath $captureFile -Force -ErrorAction SilentlyContinue

Write-Section '6. 收尾'
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakeB), (Get-Token $fakeC))
Write-Output "    关 B、C：$($result -join '；')"
foreach ($leftover in @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*$RUN_TAG*" })) {
    Write-Output "    兜底结束本轮测试进程 PID $($leftover.ProcessId)"
    Stop-Process -Id $leftover.ProcessId -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $STATE_DIR -Recurse -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500
$remaining = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*$RUN_TAG*" }).Count
Assert-Probe '剩余测试进程（应 0）' 0 $remaining
Assert-Probe '临时状态目录已删' $false (Test-Path $STATE_DIR)
if ($claudeSession) { Assert-Probe '当前 claude 会话还活着' $true (Test-Alive $claudeSession.ProcessId) }
if ($tmuxServer) { Assert-Probe 'tmux 服务端还活着' $true (Test-Alive $tmuxServer.ProcessId) }

Write-Section '用时（各跑数次，毫秒）'
Write-Output "brief：$(Measure-Runs @('brief') 3)"
Write-Output "status：$(Measure-Runs @('status') 2)"
Write-Output "check：$(Measure-Runs @('check') 3)"
Write-Output "json：$(Measure-Runs @('json') 2)"

Write-Output ''
Write-Output "失败 $($script:Failures) 条"
exit $(if ($script:Failures -eq 0) { 0 } else { 1 })
