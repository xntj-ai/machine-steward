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
$STEWARD = Join-Path $ROOT 'skills\machine-steward\scripts\steward.ps1'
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

function Measure-Runs([string[]]$arguments, [int]$runs, [hashtable]$environment = @{}) {
    $times = foreach ($run in 1..$runs) {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-Steward $environment $arguments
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
Assert-Probe '关假 MCP 残留（整棵树一起关）' $true ("$result" -match "^已(强制)?关闭 $($fakeSuspect.ProcessId)(（连同 \d+ 个子进程）)?$")
Write-Output "    输出：$result"
Assert-Probe '假 MCP 残留进程已不在 / suspects 里也没了' 'False/0' "$(Test-Alive $fakeSuspect.ProcessId)/$(Get-MatchCount (Invoke-Steward $AGE0 @('suspects')) "$RUN_TAG-a")"
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakePlain), (Get-Token $fakeMsys))
Write-Output "    关 detached 里的两个测试进程：$($result -join '；')"
Assert-Probe '两个 detached 测试进程都已不在' 'False/False' "$(Test-Alive $fakePlain.ProcessId)/$(Test-Alive $fakeMsys.ProcessId)"
$result = Invoke-Steward $AGE0 @('kill', (Get-Token $fakeWinPs))
Assert-Probe 'C:\Windows 下的 powershell.exe 残留按凭证关掉' "True/False" "$("$result" -match "^已(强制)?关闭 $($fakeWinPs.ProcessId)(（连同 \d+ 个子进程）)?$")/$(Test-Alive $fakeWinPs.ProcessId)"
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

Write-Section '7. 自动清理（clean / hook / schedule），全部用临时状态目录和临时保留名单'
$CLEAN_STATE = Join-Path $env:TEMP "steward-clean-$RUN_TAG"
$KEEP_PATH = Join-Path $env:TEMP "steward-keep-$RUN_TAG.txt"
$S7 = "$RUN_TAG-s7"   # 这一节的进程都带它，clean 的测试过滤只认这一节自己起的
$TREE_SCRIPT = Join-Path $env:TEMP "$RUN_TAG-tree.ps1"
# 带子进程的假残留：根进程拉起一个子进程后自己也睡着
[IO.File]::WriteAllText($TREE_SCRIPT, @'
param([string]$Marker)
$childMarker = $Marker.Replace('-root', '-child')
Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList "-NoProfile -Command `"Start-Sleep 300 # $childMarker`"" -WindowStyle Hidden
Start-Sleep 300
'@, $UTF8_NO_BOM)

# 每次 clean/hook 都带上：只认本轮测试进程（STEWARD_TEST_CANDIDATE_FILTER），绕过会话 0（本机 CC 跑在会话 0）
function Get-CleanEnv([hashtable]$extra = @{}) {
    $environment = @{
        STEWARD_STATE_DIR = $CLEAN_STATE; STEWARD_KEEP_FILE = $KEEP_PATH; STEWARD_AUTO_MIN_AGE_MINUTES = '0'
        STEWARD_TEST_IGNORE_SESSION0 = '1'; STEWARD_TEST_CANDIDATE_FILTER = $S7; STEWARD_TEST_LEVEL = 'green'
        CLAUDE_CODE_SESSION_ATTENDED = '1'; CLAUDE_CODE_ENTRYPOINT = 'cli'; STEWARD_AUTO_CLEAN = $null; STEWARD_CLEAN_UNATTENDED = $null
    }
    foreach ($name in $extra.Keys) { $environment[$name] = $extra[$name] }
    return $environment
}

function Invoke-StewardClean([hashtable]$extra = @{}, [string[]]$arguments = @('clean')) { return ((Invoke-Steward (Get-CleanEnv $extra) $arguments) -join "`n") }

function Start-TreeOrphan([string]$marker) {
    $root = Start-NativeOrphan "$marker-root" $PWSH_EXE "-NoProfile -File `"$TREE_SCRIPT`" $marker-root"
    $child = Find-ProcessByMarker "$marker-child"
    return @($root, $child)
}

function Get-AliveText($processes) { return (@($processes | ForEach-Object { Test-Alive $_.ProcessId }) -join '/') }

function Reset-CleanState { Remove-Item -LiteralPath $CLEAN_STATE -Recurse -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $KEEP_PATH -Force -ErrorAction SilentlyContinue }

function Stop-TestProcesses($processes) { foreach ($process in $processes) { if ($process) { Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue } } }

Write-Output '--- 7a. 第一次只列不关，第二次自动关；保留名单、网络端口、长期浏览器配置都跳过'
Reset-CleanState
[IO.File]::WriteAllText($KEEP_PATH, "# 测试用保留名单（UTF-8 带 BOM、CRLF）`r`n$($S7.ToUpperInvariant())-KEEP`r`n", (New-Object System.Text.UTF8Encoding $true))
$tree = Start-TreeOrphan "mcp-server-$S7-tree"
$fakeKeep = Start-NativeOrphan "mcp-server-$S7-keep"
$netInner = '-NoProfile -Command "$l=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0); $l.Start(); Start-Sleep 300 # ' + "mcp-server-$S7-net" + '"'
$fakeNet = Start-NativeOrphan "mcp-server-$S7-net" $PWSH_EXE $netInner
$fakePersist = Start-NativeOrphan "mcp-server-$S7-persist" $PWSH_EXE "-NoProfile -Command `"Start-Sleep 300 # mcp-server-$S7-persist --user-data-dir=C:\Users\steward-nontemp-profile`""
$tempProfile = Join-Path $env:TEMP 'steward-temp-profile'
$fakeTempProfile = Start-NativeOrphan "mcp-server-$S7-tmpprof" $PWSH_EXE "-NoProfile -Command `"Start-Sleep 300 # mcp-server-$S7-tmpprof --user-data-dir=$tempProfile`""
Start-Sleep -Seconds 1
Write-Output "    带子进程的假残留 根 $($tree[0].ProcessId) 子 $($tree[1].ProcessId)；保留名单 $($fakeKeep.ProcessId)；监听端口 $($fakeNet.ProcessId)；长期配置 $($fakePersist.ProcessId)；临时配置 $($fakeTempProfile.ProcessId)"
$first = Invoke-StewardClean
Write-Output "    第一次输出：$first"
Assert-Probe '第一次：只列出（第一次运行）' $true ($first -match '只列出，没有关：第一次运行')
Assert-Probe '第一次：六个进程都还活着（根/子/保留/端口/长期配置/临时配置）' 'True/True/True/True/True/True' (Get-AliveText @($tree[0], $tree[1], $fakeKeep, $fakeNet, $fakePersist, $fakeTempProfile))
Assert-Probe '第一次：跳过原因里有 保留名单×1、在用网络端口×1、浏览器用的是长期配置×1' 'True/True/True' "$($first -match '保留名单×1')/$($first -match '在用网络端口×1')/$($first -match '浏览器用的是长期配置×1')"
Assert-Probe '第一次：建了 clean-armed' $true (Test-Path (Join-Path $CLEAN_STATE 'clean-armed'))
$second = Invoke-StewardClean
Write-Output "    第二次输出：$second"
Assert-Probe '第二次：自动关了 2 个残留' $true ($second -match '已自动关闭 2 个 AI 留下的残留')
Assert-Probe '第二次：带子进程的那棵树根和子都没了、临时配置的也没了' 'False/False/False' (Get-AliveText @($tree[0], $tree[1], $fakeTempProfile))
Assert-Probe '第二次：保留名单、监听端口、长期配置三个照旧活着' 'True/True/True' (Get-AliveText @($fakeKeep, $fakeNet, $fakePersist))
Assert-Probe '第二次：同一批跳过不重复念' $false ($second -match '没动的')
$cleanLogText = [IO.File]::ReadAllText((Join-Path $CLEAN_STATE 'cleaned.log'))
Assert-Probe 'cleaned.log：先写「准备关」再写结果；树根在里面' 'True/True' "$($cleanLogText -match "准备关\t$($tree[0].ProcessId):")/$($cleanLogText -match "(已关闭|已强制关闭)\t$($tree[1].ProcessId):")"
Stop-TestProcesses @($fakeKeep, $fakeNet, $fakePersist)

Write-Output '--- 7b. UTF-16 的保留名单、暂停、试运行、会话 0：都只说不关；关掉后马上又被拉起来的跳过'
$fakeR = Start-NativeOrphan "mcp-server-$S7-r"
[IO.File]::WriteAllText($KEEP_PATH, "nothing-matches`r`n", [Text.Encoding]::Unicode)
$result = Invoke-StewardClean
Assert-Probe 'UTF-16 保留名单：整轮不清、说明读不了' 'True/True' "$($result -match '读不了（像是 UTF-16')/$(Test-Alive $fakeR.ProcessId)"
Write-Output "    输出：$result"
Remove-Item -LiteralPath $KEEP_PATH -Force
[IO.File]::WriteAllText((Join-Path $CLEAN_STATE 'paused'), '', $UTF8_NO_BOM)
$result = Invoke-StewardClean
Assert-Probe '暂停文件：不清' 'True/True' "$($result -match '^自动清理已暂停')/$(Test-Alive $fakeR.ProcessId)"
Remove-Item -LiteralPath (Join-Path $CLEAN_STATE 'paused') -Force
$result = Invoke-StewardClean @{ STEWARD_AUTO_CLEAN = '0' }
Assert-Probe 'STEWARD_AUTO_CLEAN=0：不清' 'True/True' "$($result -match '^自动清理已暂停')/$(Test-Alive $fakeR.ProcessId)"
$result = Invoke-StewardClean @{} @('clean', '--dry-run')
Assert-Probe '--dry-run：只列出（试运行）' 'True/True' "$($result -match '只列出，没有关：试运行')/$(Test-Alive $fakeR.ProcessId)"
$result = Invoke-StewardClean @{ STEWARD_TEST_IGNORE_SESSION0 = $null }
Assert-Probe '不绕过会话 0：只列出（warnings 不空）' 'True/True' "$($result -match '只列出，没有关：本脚本跑在会话 0')/$(Test-Alive $fakeR.ProcessId)"
$result = Invoke-StewardClean
Assert-Probe '同一个进程、条件都满足时：关掉（上面几条的对照）' 'True/False' "$($result -match '已自动关闭 1 个')/$(Test-Alive $fakeR.ProcessId)"
$fakeR2 = Start-NativeOrphan "mcp-server-$S7-r"
$result = Invoke-StewardClean
Assert-Probe '同签名 120 秒内又起来了：跳过「关掉后又被拉起来」' 'True/True' "$($result -match '关掉后又被拉起来×1')/$(Test-Alive $fakeR2.ProcessId)"
Write-Output "    输出：$result"
Stop-TestProcesses @($fakeR2)

Write-Output '--- 7c. 一次超过 8 个：只报告'
$many = @(foreach ($index in 1..9) { Start-NativeOrphan "mcp-server-$S7-many-$index" })
$result = Invoke-StewardClean @{ STEWARD_TEST_CANDIDATE_FILTER = "$S7-many" }
Assert-Probe '9 个：只列出（超过 8 个）、9 个都活着' 'True/9' "$($result -match '只列出，没有关：一次要关 9 个，超过 8 个')/$(@($many | Where-Object { Test-Alive $_.ProcessId }).Count)"
Stop-TestProcesses $many

Write-Output '--- 7d. 锁：新锁在就不动，残锁（超过 2 分钟）删掉照常；两个 clean 同时跑只有一个干活'
$fakeL = Start-NativeOrphan "mcp-server-$S7-lock"
$lockDir = Join-Path $CLEAN_STATE 'clean.lock'
[void][IO.Directory]::CreateDirectory($lockDir)
$result = Invoke-StewardClean
Assert-Probe '新锁：无输出、进程还在' '[]/True' "[$result]/$(Test-Alive $fakeL.ProcessId)"
(Get-Item -LiteralPath $lockDir).LastWriteTime = (Get-Date).AddMinutes(-3)
$result = Invoke-StewardClean
Assert-Probe '残锁：照常关掉、锁随后删掉' 'True/False/False' "$($result -match '已自动关闭 1 个')/$(Test-Alive $fakeL.ProcessId)/$(Test-Path $lockDir)"
$racers = @(Start-NativeOrphan "mcp-server-$S7-race-1"; Start-NativeOrphan "mcp-server-$S7-race-2")
$raceEnv = Get-CleanEnv
$savedEnv = @{}
foreach ($name in $raceEnv.Keys) { $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $raceEnv[$name]) }
$raceOutputs = @(1, 2 | ForEach-Object { Join-Path $env:TEMP "$RUN_TAG-race-out-$_.txt" })
$raceProcesses = @($raceOutputs | ForEach-Object {
        Start-Process -FilePath $ENGINE_PATH -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$STEWARD`" clean" -RedirectStandardOutput $_ -WindowStyle Hidden -PassThru
    })
foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
foreach ($process in $raceProcesses) { [void]$process.WaitForExit(60000) }
$raceTexts = @($raceOutputs | ForEach-Object { [IO.File]::ReadAllText($_, [Text.Encoding]::UTF8).Trim() })
$prepareCount = ([regex]::Matches([IO.File]::ReadAllText((Join-Path $CLEAN_STATE 'cleaned.log')), "准备关\t($($racers[0].ProcessId)|$($racers[1].ProcessId)):")).Count
Assert-Probe '两个同时跑：有输出的只有 1 个、两个残留都关了、每个只「准备关」一次' '1/False/False/2' "$(@($raceTexts | Where-Object { $_ }).Count)/$(Get-AliveText $racers)/$prepareCount"
Write-Output "    两个 clean 的输出：[$($raceTexts[0])] [$($raceTexts[1])]"
Remove-Item -LiteralPath $raceOutputs -Force -ErrorAction SilentlyContinue

Write-Output '--- 7e. 开工钩子'
$fakeH = Start-NativeOrphan "mcp-server-$S7-hook"
$hookOut = (Invoke-Steward (Get-CleanEnv @{ CLAUDE_CODE_SESSION_ATTENDED = '0'; CLAUDE_CODE_ENTRYPOINT = 'sdk-cli' }) @('hook')) -join "`n"
Assert-Probe '无人值守（ATTENDED=0、sdk-cli）、绿：不清理、无输出' '[]/True' "[$hookOut]/$(Test-Alive $fakeH.ProcessId)"
$hookOut = (Invoke-Steward (Get-CleanEnv @{ CLAUDE_CODE_SESSION_ATTENDED = $null; CLAUDE_CODE_ENTRYPOINT = 'sdk-ts' }) @('hook')) -join "`n"
Assert-Probe '无人值守（只有 ENTRYPOINT=sdk-ts）：不清理、无输出' '[]/True' "[$hookOut]/$(Test-Alive $fakeH.ProcessId)"
$hookOut = (Invoke-Steward (Get-CleanEnv @{ CLAUDE_CODE_SESSION_ATTENDED = '0'; STEWARD_TEST_LEVEL = 'yellow' }) @('hook')) -join "`n"
Assert-Probe '无人值守、黄：只给档位，不让 AI 告诉/转告用户、不清理' 'True/False/True' "$($hookOut -match '内存黄')/$($hookOut -match '告诉用户|转告用户')/$(Test-Alive $fakeH.ProcessId)"
$hookOut = (Invoke-Steward (Get-CleanEnv) @('hook')) -join "`n"
$hookJson = $null
try { $hookJson = $hookOut | ConvertFrom-Json } catch { }
Assert-Probe '有人在场：输出合法 JSON、systemMessage 里是自动关闭、进程没了' 'True/True/False' "$($null -ne $hookJson)/$("$($hookJson.systemMessage)" -match '已自动关闭 1 个')/$(Test-Alive $fakeH.ProcessId)"
Write-Output "    原文：$hookOut"
Remove-Item -LiteralPath $CLEAN_STATE -Recurse -Force
$fakeFirst = Start-NativeOrphan "mcp-server-$S7-first"
$hookOut = (Invoke-Steward (Get-CleanEnv) @('hook')) -join "`n"
$hookJson = $null
try { $hookJson = $hookOut | ConvertFrom-Json } catch { }
$context = "$($hookJson.hookSpecificOutput.additionalContext)"
Assert-Probe '有人在场、第一次运行：additionalContext 请 AI 告诉用户、给出保留名单路径；进程还在' 'True/True/True' "$($context -match '告诉用户')/$($context.Contains($KEEP_PATH))/$(Test-Alive $fakeFirst.ProcessId)"
$hookOut = (Invoke-Steward (Get-CleanEnv @{ STEWARD_TEST_LEVEL = 'yellow' }) @('hook', '--agent', 'codex')) -join "`n"
$hookJson = $null
try { $hookJson = $hookOut | ConvertFrom-Json } catch { }
Assert-Probe '--agent codex：只有 hookSpecificOutput、没有 systemMessage、给用户的话并进去请 AI 转告' 'True/False/True' "$($null -ne $hookJson.hookSpecificOutput)/$($hookJson.PSObject.Properties.Name -contains 'systemMessage')/$("$($hookJson.hookSpecificOutput.additionalContext)" -match '转告用户')"
$hookCapture = Join-Path $env:TEMP "$RUN_TAG-hook.txt"
$hookEnvPrefix = "STEWARD_STATE_DIR='$CLEAN_STATE' STEWARD_KEEP_FILE='$KEEP_PATH' STEWARD_TEST_LEVEL=red CLAUDE_CODE_SESSION_ATTENDED=1 CLAUDE_CODE_ENTRYPOINT=cli STEWARD_TEST_CANDIDATE_FILTER=$RUN_TAG-none"
& $GIT_BASH -c "$hookEnvPrefix '$enginePosix' -NoProfile -ExecutionPolicy Bypass -File '$stewardPosix' hook | cat > '$($hookCapture -replace '\\', '/')'"
$hookBytes = [IO.File]::ReadAllBytes($hookCapture)
$hookHasBom = $hookBytes.Length -ge 3 -and $hookBytes[0] -eq 0xEF -and $hookBytes[1] -eq 0xBB -and $hookBytes[2] -eq 0xBF
$hookPiped = $null
try { $hookPiped = [Text.Encoding]::UTF8.GetString($hookBytes) | ConvertFrom-Json } catch { }
Assert-Probe '经 Git Bash 管道读 hook：合法 JSON、中文不乱码、无 BOM、无 CR' 'True/True/False/False' "$($null -ne $hookPiped)/$("$($hookPiped.systemMessage)".Contains('内存红'))/$hookHasBom/$($hookBytes -contains 13)"
Remove-Item -LiteralPath $hookCapture -Force -ErrorAction SilentlyContinue
Stop-TestProcesses @($fakeFirst)

Write-Output '--- 7f. 定时任务 on → on → status → off → status'
$SCHED_STATE = Join-Path $env:TEMP "steward-sched-$RUN_TAG"
& schtasks.exe /Query /TN machine-steward *> $null
if ($LASTEXITCODE -eq 0) {
    Write-Output '    （这台机器上已经登记了真的 machine-steward 计划任务，不碰它，跳过这一节）'
} else {
    $schedEnv = @{ STEWARD_STATE_DIR = $SCHED_STATE }
    try {
        $onText = (Invoke-Steward $schedEnv @('schedule', 'on')) -join ''
        $null = Invoke-Steward $schedEnv @('schedule', 'on')
        $taskRows = @(& schtasks.exe /Query /FO CSV /NH | Where-Object { $_ -like '"\machine-steward"*' }).Count
        Assert-Probe 'on 两次：已登记、计划任务里只有 1 个 machine-steward' 'True/1' "$($onText -match '^已登记')/$taskRows"
        $taskXml = (& schtasks.exe /Query /TN machine-steward /XML) -join "`n"
        Assert-Probe '登记内容：conhost.exe --headless 起 powershell、每 30 分钟、只在用户登录时（InteractiveToken）、跑 bin 里的副本' 'True/True/True/True' "$($taskXml -match 'conhost\.exe</Command>' -and $taskXml -match '--headless')/$($taskXml -match 'PT30M')/$($taskXml -match 'InteractiveToken')/$((Test-Path (Join-Path $SCHED_STATE 'bin\steward.ps1')) -and $taskXml.Contains((Join-Path $SCHED_STATE 'bin\steward.ps1')))"
        $statusText = (Invoke-Steward $schedEnv @('schedule', 'status')) -join ' '
        Assert-Probe 'status：已登记' $true ($statusText -match '已登记')
    } finally {
        $offText = (Invoke-Steward $schedEnv @('schedule', 'off')) -join ''
    }
    $statusText = (Invoke-Steward $schedEnv @('schedule', 'status')) -join ' '
    & schtasks.exe /Query /TN machine-steward *> $null
    $stillThere = $LASTEXITCODE -eq 0
    Assert-Probe 'off：已取消、status 说没有登记、计划任务里确实没有 machine-steward' 'True/True/False' "$($offText -match '已取消')/$($statusText -match '没有登记')/$stillThere"
    Remove-Item -LiteralPath $SCHED_STATE -Recurse -Force -ErrorAction SilentlyContinue
}
Remove-Item -LiteralPath $CLEAN_STATE -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $KEEP_PATH, $TREE_SCRIPT -Force -ErrorAction SilentlyContinue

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
$timingEnv = @{ STEWARD_STATE_DIR = (Join-Path $env:TEMP "steward-timing-$RUN_TAG"); STEWARD_KEEP_FILE = (Join-Path $env:TEMP "steward-timing-$RUN_TAG\keep.txt"); CLAUDE_CODE_SESSION_ATTENDED = '1'; CLAUDE_CODE_ENTRYPOINT = 'cli' }
Write-Output "clean（真机、没有可关的）：$(Measure-Runs @('clean') 3 $timingEnv)"
Write-Output "hook（真机、有人在场）：$(Measure-Runs @('hook') 3 $timingEnv)"
Remove-Item -LiteralPath $timingEnv.STEWARD_STATE_DIR -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $STATE_DIR -Recurse -Force -ErrorAction SilentlyContinue

Write-Output ''
Write-Output "失败 $($script:Failures) 条"
exit $(if ($script:Failures -eq 0) { 0 } else { 1 })
