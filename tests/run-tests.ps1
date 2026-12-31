<#
.SYNOPSIS
    End-to-end tests for kimi-code-statusline-bash.

.DESCRIPTION
    Installs into throwaway Kimi homes under %TEMP%, renders the status line the way Kimi
    Code runs it (cmd.exe /d /s /c with a JSON snapshot on stdin), and uninstalls again.
    Your real Kimi home is never touched. Needs Git for Windows and jq; the quota and
    web-install tests also need Python, for a local mock server.

.PARAMETER Keep
    Keep the temporary folder for a look afterwards.
#>
[CmdletBinding()]
param([switch]$Keep)

$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$Root = Join-Path ([IO.Path]::GetTempPath()) ('ksl-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Root | Out-Null
$Utf8 = New-Object System.Text.UTF8Encoding $false
$Esc = [char]27
$G = @{   # the Nerd Font icons statusline.sh prints (this file stays ASCII)
    model = [char]::ConvertFromUtf32(0xF06A9); dir = [char]::ConvertFromUtf32(0xF024B)
    git = [char]::ConvertFromUtf32(0xF02A2); quota = [char]::ConvertFromUtf32(0xF0A9E)
    session = [char]::ConvertFromUtf32(0xF19BB); cache = [string][char]0xF1C0
    dot = [string][char]0xB7; ellipsis = [string][char]0x2026
}
$Days = 'Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'
$Months = '-', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
$script:Passed = 0
$script:Failed = 0
$script:Times = New-Object System.Collections.Generic.List[double]

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:Passed++; Write-Host "  ok    $Name" -ForegroundColor Green }
    else {
        $script:Failed++; Write-Host "  FAIL  $Name" -ForegroundColor Red
        if ($Detail) { Write-Host "        $Detail" }
    }
}
function Skip([string]$Name, [string]$Why) { Write-Host "  skip  $Name ($Why)" -ForegroundColor Yellow }
function Write-Text([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, $Utf8)
}
function Add-Text([string]$Path, [string]$Text) { [IO.File]::AppendAllText($Path, $Text, $Utf8) }
function Wait-Until([scriptblock]$Condition, [int]$Seconds = 20) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) { if (& $Condition) { return $true }; Start-Sleep -Milliseconds 200 }
    [bool](& $Condition)
}
function Read-Text([string]$Path) { if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '' } }
function Test-Bytes([string]$Path, [string]$Text) {   # the file holds exactly $Text (compared byte for byte)
    (Test-Path -LiteralPath $Path) -and ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Path)) -ceq [Convert]::ToBase64String($Utf8.GetBytes($Text)))
}
function ConvertTo-MsysPath([string]$Path) { '/' + $Path.Substring(0, 1).ToLower() + ($Path.Substring(2) -replace '\\', '/') }
function Get-EpochMs([double]$MinutesAgo = 0) { [DateTimeOffset]::UtcNow.AddMinutes(-$MinutesAgo).ToUnixTimeMilliseconds() }

$Pwsh = (Get-Process -Id $PID).Path   # run the installers with the same PowerShell as the tests
# (Continue: under Windows PowerShell 5.1 a child's stderr would otherwise stop the tests)
function Invoke-Script([string]$File, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $out = & $Pwsh -NoProfile -ExecutionPolicy Bypass -File $File @Arguments 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}
# A -Command run, for the web installs. Not -EncodedCommand: security software may block a
# PowerShell that starts another one that way (seen with Huorong). Use no double quotes in
# $Command: Windows PowerShell 5.1 would lose them on the way.
function Invoke-InlineCommand([string]$Command) {
    $ErrorActionPreference = 'Continue'
    if ($Command.Contains('"')) { throw "Invoke-InlineCommand: a double quote in $Command" }
    $out = & $Pwsh -NoProfile -ExecutionPolicy Bypass -Command $Command 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}

# Renders about once a second, as Kimi Code does, until $Ok accepts one (or 20 s pass):
# right after a log grows, a render may still wait for the background scan.
function Wait-Render([string]$KimiHome, [string]$Sid, [scriptblock]$Ok) {
    $deadline = (Get-Date).AddSeconds(20)
    do {
        $o = Invoke-Render $KimiHome -Sid $Sid
        if (& $Ok $o) { break }
        Start-Sleep -Milliseconds 700
    } while ((Get-Date) -lt $deadline)
    $o
}

function Get-Command-From-Tui([string]$KimiHome) {
    $tui = Read-Text (Join-Path $KimiHome 'tui.toml')
    if ($tui -match '(?ms)^\[status_line\]\s*$(.*?)(?=^\[|\z)' -and $Matches[1] -match '(?m)^\s*command\s*=\s*"([^"]*)"') { $Matches[1] }
}

# One status line run as Kimi Code does it: Node hands `cmd.exe /d /s /c <command>` the
# command in double quotes when it has a space (Kimi Code 2.10 and later: always, verbatim;
# -Quoted), and the snapshot comes on stdin.
function Invoke-Render([string]$KimiHome, [string]$Mode = 'yolo', [string]$Cwd = $HOME, [string]$Sid = $null, [bool]$Plan = $false, [string]$Branch = 'main', [string]$Effort = '', [switch]$Quoted) {
    $command = Get-Command-From-Tui $KimiHome
    if (-not $command) { throw "no status line command in $KimiHome\tui.toml" }
    $snap = [ordered]@{
        model = 'K3'; cwd = $Cwd; gitBranch = $Branch; permissionMode = $Mode; planMode = $Plan
        contextUsage = 0.1; contextTokens = 1000; maxContextTokens = 10000; sessionId = $Sid; version = '2.2.0'
    }
    if ($Effort) { $snap.thinkingEffort = $Effort }   # (Kimi Code 2.10 doesn't pass it)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c ' + $(if ($Quoted -or $command -match '\s') { '"' + $command + '"' } else { $command })
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = $Utf8
    $psi.EnvironmentVariables['KIMI_CODE_HOME'] = $KimiHome
    $psi.EnvironmentVariables['KIMI_CODE_STATUS_LINE'] = '1'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write(($snap | ConvertTo-Json -Compress)); $p.StandardInput.Close()
    $task = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit(5000)) { $p.Kill(); throw 'status line run hung' }
    $sw.Stop()
    $script:Times.Add($sw.Elapsed.TotalMilliseconds)
    $raw = (($task.Result -split "`n")[0]).TrimEnd()
    [pscustomobject]@{ Raw = $raw; Text = ($raw -replace "$Esc\[[0-9;]*m", ''); Code = $p.ExitCode; Ms = $sw.ElapsedMilliseconds }
}

# A Kimi home with config.toml and an OAuth token. -NoPlan: only another provider's API key.
function New-KimiHome([string]$Name, [string]$BaseUrl = 'http://127.0.0.1:9/coding/v1', [switch]$NoPlan, [string]$Tui) {
    $h = Join-Path $Root $Name
    New-Item -ItemType Directory -Force -Path $h | Out-Null
    if ($NoPlan) {
        $cfg = "default_model = `"moonshot/kimi-k2`"`n`n[providers.moonshot]`ntype = `"kimi`"`nbase_url = `"http://127.0.0.1:9/v1`"`napi_key = `"sk-test`"`n`n[models.`"moonshot/kimi-k2`"]`nprovider = `"moonshot`"`nmodel = `"kimi-k2`"`n"
    } else {
        $cfg = "default_model = `"kimi-code/k3`"`n`n[thinking]`nenabled = true`n`n[secondary_model]`ndefault_model = `"kimi-code/k3-mini`"`ndefault_effort = `"low`"`n`n[providers.`"managed:kimi-code`"]`ntype = `"kimi`"`nbase_url = `"$BaseUrl`"`n`n[providers.`"managed:kimi-code`".oauth]`nstorage = `"file`"`nkey = `"oauth/kimi-code`"`n`n[models.`"kimi-code/k3`"]`nprovider = `"managed:kimi-code`"`nmodel = `"k3`"`ndisplay_name = `"K3`"`ndefault_effort = `"high`"`n"
        $exp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3600
        # (with a fraction, as Kimi Code writes it)
        Write-Text (Join-Path $h 'credentials\kimi-code.json') ('{"access_token":"test-token","refresh_token":"x","expires_at":' + $exp + '.8}')
    }
    Write-Text (Join-Path $h 'config.toml') $cfg
    if ($null -ne $Tui) { Write-Text (Join-Path $h 'tui.toml') $Tui }
    $h
}

function Get-Record($Object) { ($Object | ConvertTo-Json -Compress -Depth 10) + "`n" }
function Edit-Call([string]$Id, [string]$Old, [string]$New) {
    Get-Record ([ordered]@{ type = 'context.append_loop_event'; event = [ordered]@{ type = 'tool.call'; name = 'Edit'; toolCallId = $Id; args = [ordered]@{ path = 'a.txt'; old_string = $Old; new_string = $New } } })
}
function Write-Call([string]$Id, [string]$Content) {
    Get-Record ([ordered]@{ type = 'context.append_loop_event'; event = [ordered]@{ type = 'tool.call'; name = 'Write'; toolCallId = $Id; args = [ordered]@{ path = 'b.txt'; content = $Content } } })
}
function Tool-Result([string]$Id, [string]$Output, [bool]$IsError = $false) {
    $r = [ordered]@{ output = $Output; note = $null }
    if ($IsError) { $r.isError = $true }
    Get-Record ([ordered]@{ type = 'context.append_loop_event'; event = [ordered]@{ type = 'tool.result'; toolCallId = $Id; result = $r } })
}
function Effort-Record([string]$Effort) { Get-Record ([ordered]@{ type = 'config.update'; modelAlias = 'kimi-code/k3'; thinkingEffort = $Effort; time = 1 }) }
# a turn's boundaries and one completed model call, as Kimi Code 2.9 logs them
function Turn-Start([int]$Id) {
    Get-Record ([ordered]@{ type = 'turn.prompt'; agentId = 'main'; promptId = "msg_$Id"; turnId = $Id; trigger = 'normal'; time = (Get-EpochMs) })
}
function Turn-End([int]$Id) {
    Get-Record ([ordered]@{ type = 'turn.ended'; agentId = 'main'; turnId = $Id; reason = 'completed'; time = (Get-EpochMs) })
}
function Model-Call([double]$MinutesAgo, [string]$Model = 'k3', [string]$Alias = "kimi-code/$Model") {
    Get-Record ([ordered]@{ type = 'usage.record'; agentId = 'main'; model = $Alias; usage = [ordered]@{ inputOther = 1; output = 2; inputCacheRead = 3; inputCacheCreation = 0 }; usageScope = 'turn'; time = (Get-EpochMs $MinutesAgo) })
}
# Kimi Code 2.3 also logged each request, with the upstream model id, and agent.turn.* events
function Model-Request([string]$Model, [double]$MinutesAgo = 0, [string]$Alias = "kimi-code/$Model") {
    Get-Record ([ordered]@{ type = 'llm.request'; agentId = 'main'; kind = 'loop'; provider = 'openai'; model = $Model; modelAlias = $Alias; time = (Get-EpochMs $MinutesAgo) })
}
function Model-Switch([string]$Model) {   # /model while idle
    Get-Record ([ordered]@{ type = 'config.update'; modelAlias = "kimi-code/$Model"; thinkingEffort = 'high'; time = (Get-EpochMs) })
}
function Effort-Switch([string]$Effort) {   # /effort, as Kimi Code 2.10 logs it
    Get-Record ([ordered]@{ type = 'config.update'; agentId = 'main'; thinkingEffort = $Effort; time = (Get-EpochMs) })
}
# Kimi Code's own cached copy of the prompt-cache rules (cache\client-configs)
function Write-KimiCacheRules([string]$KimiHome, [int]$Seconds) {
    Write-Text (Join-Path $KimiHome 'cache\client-configs\global%3A%2Fclient_configs%3Aestimated_cache_duration.json') (
        '{"version":1,"fetchedAt":1,"config":{"version":1,"config":{"k3":{"min_tokens_to_hint":200000,"cache_duration":' + $Seconds + '}}}}')
}

$KimiDefaultTui = @"
# ~/.kimi-code/tui.toml
# Client preferences for kimi-code.
# Agent/runtime settings stay in ~/.kimi-code/config.toml.

theme = "auto" # "auto" | "dark" | "light" | custom theme name

[editor]
command = "" # Empty uses `$VISUAL / `$EDITOR

# [status_line]
# Pick and order the built-in footer slots: mode, goal, model, tasks, cwd, git, tips
# command = "~/.kimi-code/statusline.sh"

"@ -replace "`r`n", "`n"

$Server = $null
try {
    # --------------------------------------------------------------- mock server ---
    $Python = $null
    foreach ($c in 'python', 'python3', 'py') {
        $cmd = Get-Command $c -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd -and (& $cmd.Source -c 'print(1)' 2>$null) -eq '1') { $Python = $cmd.Source; break }
    }
    $BaseUrl = 'http://127.0.0.1:9/coding/v1'
    if ($Python) {
        $files = Join-Path $Root 'files'
        New-Item -ItemType Directory -Path $files | Out-Null
        Copy-Item (Join-Path $Repo 'statusline.sh') $files
        $portFile = Join-Path $Root 'port'
        $Server = Start-Process -FilePath $Python -ArgumentList '-I', ('"' + (Join-Path $PSScriptRoot 'mock_server.py') + '"'), ('"' + $portFile + '"'), ('"' + $files + '"') -PassThru -WindowStyle Hidden
        if (-not (Wait-Until { Test-Path -LiteralPath $portFile } 15)) { throw 'mock server did not start' }
        $Port = (Get-Content -LiteralPath $portFile -Raw).Trim()
        $BaseUrl = "http://127.0.0.1:$Port/coding/v1"
    }

    # ---------------------------------------------------------------- install ---
    Write-Host 'install'
    # a space, & and ( ) in the path: install.ps1 must ^-escape them for cmd
    $A = New-KimiHome 'kimi home (A) & co' -BaseUrl $BaseUrl -Tui $KimiDefaultTui
    Write-KimiCacheRules $A 1800   # used only without the mock server
    $r = Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $A)
    Check 'install.ps1 succeeds' ($r.Code -eq 0) $r.Output
    $app = Join-Path $A 'statusline-bash'
    Check 'statusline.sh installed with LF line endings' ((Test-Path -LiteralPath "$app\statusline.sh") -and -not (Read-Text "$app\statusline.sh").Contains("`r"))
    $shimBytes = [IO.File]::ReadAllBytes("$app\statusline.cmd")
    Check 'statusline.cmd is ASCII' (-not ($shimBytes | Where-Object { $_ -gt 127 }))
    $jqRecorded = (Read-Text "$app\jq-path.txt").Trim()
    Check 'jq-path.txt records jq' ($jqRecorded -and (Test-Path -LiteralPath $jqRecorded)) $jqRecorded
    $cmd = Get-Command-From-Tui $A
    Check 'tui.toml command is the ^-escaped launcher path' ($cmd -and $cmd.EndsWith('/statusline-bash/statusline.cmd') -and $cmd.Contains('kimi^ home^ ^(A^)^ ^&^ co')) "command = $cmd"
    $tui = Read-Text "$A\tui.toml"
    Check 'tui.toml keeps everything else' ($tui.StartsWith($KimiDefaultTui.TrimEnd("`n"))) $tui
    Check 'tui.toml backed up' ((Get-ChildItem -LiteralPath $A -Filter 'tui.toml.bak-*').Count -eq 1)
    $infoText = Read-Text "$app\install.json"
    Check 'install.json records no previous line (as null)' ($infoText -match '"previousLine":\s*null' -and $infoText -match '"createdTable":\s*true') $infoText

    $r = Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $A)
    Check 'running install.ps1 again succeeds' ($r.Code -eq 0) $r.Output
    Check '... and changes nothing' (((Read-Text "$A\tui.toml") -eq $tui) -and (Get-ChildItem -LiteralPath $A -Filter 'tui.toml.bak-*').Count -eq 1 -and -not (Get-ChildItem -LiteralPath $app -Filter '*.bak-*'))

    # ------------------------------------------------------------------ render ---
    Write-Host 'render'
    foreach ($case in @(
            @{ mode = 'manual'; label = 'Always Ask'; color = 92 },
            @{ mode = 'yolo'; label = 'Ask When Needed'; color = 93 },
            @{ mode = 'auto'; label = 'Never Ask'; color = 91 },
            @{ mode = 'weird'; label = 'weird'; color = 97 })) {
        $o = Invoke-Render $A -Mode $case.mode
        Check "permission mode $($case.mode) -> $($case.label)" ($o.Code -eq 0 -and $o.Raw.StartsWith("$Esc[1;$($case.color)m$($case.label)$Esc[0m")) $o.Text
    }
    $o = Invoke-Render $A -Mode 'yolo' -Plan $true
    Check 'plan mode badge' ($o.Text.StartsWith('Ask When Needed plan | ')) $o.Text
    $o = Invoke-Render $A -Cwd (Join-Path $HOME 'Desktop\proj')
    Check 'model and config effort' ($o.Text.Contains("$($G.model) K3 $($G.dot) high | ")) $o.Text
    Check 'home folder shown as ~' ($o.Text.Contains("$($G.dir) ~/Desktop/proj")) $o.Text
    Check 'git branch' ($o.Text.Contains("$($G.git) main")) $o.Text
    $o = Invoke-Render $A -Cwd 'D:\a\b\c\d\e' -Branch $null
    Check 'long path keeps the last 3 folders' ($o.Text.Contains("$($G.dir) $($G.ellipsis)/c/d/e")) $o.Text
    Check 'no branch, no git part' (-not $o.Text.Contains($G.git)) $o.Text
    $o = Invoke-Render $A -Effort 'max'
    Check 'the effort from the snapshot, should Kimi Code pass it' ($o.Text.Contains("$($G.model) K3 $($G.dot) max | ")) $o.Text
    # Before the first message, the default saved in config.toml: with a "?" where Kimi Code
    # saves a higher pick as that value too, or for another model than the default one
    $config = Read-Text "$A\config.toml"
    $three = 'support_efforts = [ "low", "high", "max" ]' + "`n"
    $overMax = "`n[models.`"kimi-code/k3`".overrides]`ndefault_effort = `"max`"`n"
    foreach ($case in @(
            @{ name = 'the default effort, with higher ones'; effort = 'high'; more = $three; want = 'high?' },
            @{ name = 'above it'; effort = 'max'; more = $three; want = 'max' },
            @{ name = 'below it'; effort = 'low'; more = $three; want = 'low' },
            @{ name = 'the highest one'; effort = 'high'; more = 'support_efforts = ["low", "high"]' + "`n"; want = 'high' },
            @{ name = 'the default raised in overrides'; effort = 'high'; more = $three + $overMax; want = 'high' },
            @{ name = '... and saved'; effort = 'max'; more = $three + $overMax; want = 'max' },
            @{ name = 'another provider'; effort = 'high'; more = $three; from = 'provider = "managed:kimi-code"'; to = 'provider = "other"'; want = 'high' },
            @{ name = 'another model selected'; effort = 'max'; more = $three; from = 'display_name = "K3"'; to = 'display_name = "K4"'; want = 'max?' })) {
        $text = $config.Replace("enabled = true`n", "enabled = true`neffort = `"$($case.effort)`"`n") + $case.more
        if ($case.from) { $text = $text.Replace($case.from, $case.to) }
        Write-Text "$A\config.toml" $text
        $o = Invoke-Render $A
        Check "saved effort, $($case.name): $($case.want)" ($o.Text.Contains(" K3 $($G.dot) $($case.want) | ")) $o.Text
    }
    Write-Text "$A\config.toml" $config
    # Kimi Code 2.10 quotes every command, also one without spaces
    $Q = New-KimiHome 'quoted' -Tui ''
    Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Q) | Out-Null
    $o = Invoke-Render $Q -Quoted
    Check 'the command in quotes, as Kimi Code 2.10 runs it' ($o.Code -eq 0 -and $o.Text.StartsWith('Ask When Needed | ')) "$($o.Code) $($o.Text)"

    # ----------------------------------------------------------------- session ---
    Write-Host 'session'
    $sid = 'session_0123456789abcdef'
    $sdir = Join-Path $A "sessions\wd_test_000000000000\$sid"
    $created = [DateTimeOffset]::UtcNow.AddMinutes(-83).AddSeconds(-20).ToUnixTimeMilliseconds()
    Write-Text "$sdir\state.json" ('{"agents":{},"createdAt":' + $created + ',"title":"t","workDir":"C:\\x"}')
    $main = "$sdir\agents\main\wire.jsonl"
    Write-Text $main ((Get-Record ([ordered]@{ type = 'metadata'; protocol_version = '1.5'; created_at = $created })) +
        (Effort-Record 'max') +
        (Edit-Call 'c1' "a`nb`nc" "a`nB`nc`nd") + (Tool-Result 'c1' 'Replaced 1 occurrence') +        # +2 -1
        (Write-Call 'c2' "x`ny`nz`n") + (Tool-Result 'c2' 'Wrote b.txt') +                            # +3
        (Edit-Call 'c3' 'p' 'q') + (Tool-Result 'c3' 'old_string not found' $true) +                 # failed: 0
        (Edit-Call 'c4' 'foo' 'bar') + (Tool-Result 'c4' 'Replaced 3 occurrences'))                  # +3 -3
    Write-Text "$sdir\agents\sub1\wire.jsonl" ((Effort-Record 'low') + (Edit-Call 's1' 'q' "r`ns") + (Tool-Result 's1' 'Replaced 1 occurrence'))   # +2 -1
    $state = Join-Path $A "cache\statusline\$sid.state"
    $o = Invoke-Render $A -Sid $sid
    Check 'elapsed time' ($o.Text -match "$($G.session) 1h2[34]m") $o.Text
    $ok = Wait-Until { (Read-Text $state).StartsWith("10`t5`tmax`n") }
    Check 'background scan counts main and sub-agent edits' $ok (Read-Text $state)
    $o = Invoke-Render $A -Sid $sid
    Check 'changed lines +10/-5' ($o.Text -match "1h2[34]m \+10/-5$") $o.Text
    Check 'thinking effort from the session (main agent only)' ($o.Text.Contains("K3 $($G.dot) max | ")) $o.Text

    Add-Text $main ((Edit-Call 'c5' '1' '2') + (Tool-Result 'c5' 'Replaced 1 occurrence'))
    Add-Text $main (Edit-Call 'c6' 'm' 'n').TrimEnd("`n")   # a record still being written
    $o = Invoke-Render $A -Sid $sid
    $ok = Wait-Until { (Read-Text $state).StartsWith("11`t6`tmax`n") }
    Check 'appended records are added; a half-written one waits' $ok (Read-Text $state)
    Add-Text $main ("`n" + (Tool-Result 'c6' 'Replaced 1 occurrence'))
    $o = Invoke-Render $A -Sid $sid
    $ok = Wait-Until { (Read-Text $state).StartsWith("12`t7`tmax`n") }
    Check '... and is counted once complete' $ok (Read-Text $state)
    $o = Invoke-Render $A -Sid $sid
    Check 'changed lines +12/-7' ($o.Text -match '\+12/-7$') $o.Text

    # A long run of emoji (jq miscounts its bytes) must not push the read position into the
    # next record. Written by hand: Windows PowerShell's ConvertTo-Json would escape them.
    $emoji = [char]::ConvertFromUtf32(0x1F600) * 3000
    Add-Text $main ('{"type":"context.append_loop_event","event":{"type":"tool.call","name":"Write","toolCallId":"c7","args":{"path":"e.txt","content":"' + $emoji + '\n"}}}' + "`n" +
        (Tool-Result 'c7' 'Wrote e.txt'))                                                           # +1
    Invoke-Render $A -Sid $sid | Out-Null
    Wait-Until { (Read-Text $state).StartsWith("13`t7`tmax`n") } | Out-Null
    Add-Text $main ((Edit-Call 'c8' 'g' 'h') + (Tool-Result 'c8' 'Replaced 1 occurrence'))          # +1 -1
    Invoke-Render $A -Sid $sid | Out-Null
    Check 'a record after a long run of emoji is still read' (Wait-Until { (Read-Text $state).StartsWith("14`t8`tmax`n") }) (Read-Text $state)

    # ------------------------------------------------------------------- quota ---
    Write-Host 'quota'
    $quota = Join-Path $A 'cache\statusline\quota'
    if ($Python) {
        Invoke-Render $A | Out-Null
        $ok = Wait-Until { (Read-Text $quota) -match "`t92`tq`t5`t\d+`t52`t\d+`t-`t-`n" }
        Check 'quota fetched in the background' $ok (Read-Text $quota)
        $o = Invoke-Render $A
        $f = (Read-Text $quota).Split("`t")
        $left = [math]::Ceiling(([long]$f[5] - [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / 60)
        $leftText = @($left, ($left + 1) | ForEach-Object { '{0}h{1:00}m' -f [math]::Floor($_ / 60), ($_ % 60) })   # rendered a moment earlier
        $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$f[7]).ToLocalTime()
        $want = "$($G.quota) 5h 5% $($G.dot) <left> $($G.dot) 7d 52% $($G.dot) $($Days[[int]$reset.DayOfWeek]) $($reset.ToString('HH:mm'))"
        Check 'quota part: time left in 5 hours, the week''s reset in local time' (
            $o.Text.Contains($want.Replace('<left>', $leftText[0])) -or $o.Text.Contains($want.Replace('<left>', $leftText[1]))) "$($o.Text) / want $want, <left> = $($leftText -join ' or ')"
        Check 'quota colored green under 60%' ($o.Raw.Contains("$Esc[92m$($G.quota) 5h")) $o.Raw

        # a quota cache written by v0.1.0 (text): refetched at once, "..." until then
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Write-Text $quota ("$($now + 300)`t$now`t92`t5h 5% (rst 00:34) $($G.dot) 7d 52% (rst 10/25 23:34)`n")
        $o = Invoke-Render $A
        Check 'quota cache in the old format: not shown as numbers' ($o.Text.Contains("$($G.quota) $($G.ellipsis)")) $o.Text
        Check '... and refetched right away' (Wait-Until { (Read-Text $quota) -match "`tq`t5`t" }) (Read-Text $quota)

        # the week only: no 5-hour numbers, and the week's not shifted into their place
        $Wk = New-KimiHome 'weekly only' -BaseUrl "http://127.0.0.1:$Port/weekly/coding/v1" -Tui ''
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Wk) | Out-Null
        Check 'a report with the week only' (Wait-Until { (Read-Text "$Wk\cache\statusline\quota") -match "`tq`t-`t-`t52`t\d+`t-`t-`n" }) (Read-Text "$Wk\cache\statusline\quota")
        $o = Invoke-Render $Wk
        Check '... shows the week only' ($o.Text -match ([regex]::Escape("$($G.quota) 7d 52% $($G.dot) ") + '[A-Z][a-z]{2} \d\d:\d\d') -and -not $o.Text.Contains('5h')) $o.Text
        # a 5-hour window that resets this very second: fetched again 5 s later
        $Sn = New-KimiHome 'reset now' -BaseUrl "http://127.0.0.1:$Port/now/coding/v1" -Tui ''
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Sn) | Out-Null
        Wait-Until { (Read-Text "$Sn\cache\statusline\quota") -match "`tq`t5`t" } | Out-Null
        $f = (Read-Text "$Sn\cache\statusline\quota").Split("`t")
        Check 'a window that resets before the next fetch: fetched again 5 s after the reset' ($f.Count -ge 6 -and [long]$f[0] -eq [long]$f[5] + 5) (Read-Text "$Sn\cache\statusline\quota")
        # the report's older fields only (limits, usage), as the server sent it before
        $Lg = New-KimiHome 'older report' -BaseUrl "http://127.0.0.1:$Port/legacy/coding/v1" -Tui ''
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Lg) | Out-Null
        Check 'a report with only the older fields' (Wait-Until { (Read-Text "$Lg\cache\statusline\quota") -match "`tq`t5`t\d+`t52`t\d+`t-`t-`n" }) (Read-Text "$Lg\cache\statusline\quota")
        # "usages" only, as Kimi Code's /usage reads it, with a monthly limit
        $Us = New-KimiHome 'usages only' -BaseUrl "http://127.0.0.1:$Port/usages/coding/v1" -Tui ''
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Us) | Out-Null
        Check 'a report with only "usages", a monthly limit too' (Wait-Until { (Read-Text "$Us\cache\statusline\quota") -match "`tq`t5`t\d+`t52`t\d+`t12`t\d+`n" }) (Read-Text "$Us\cache\statusline\quota")
        $o = Invoke-Render $Us
        Check '... shows the month after the week' ($o.Text -match ([regex]::Escape("$($G.quota) 5h 5% $($G.dot) ") + '\S+' + [regex]::Escape(" $($G.dot) 7d 52% $($G.dot) ") + '[A-Z][a-z]{2} \d\d:\d\d' + [regex]::Escape(" $($G.dot) mo 12% $($G.dot) ") + '[A-Z][a-z]{2} [1-9]\d? \d\d:\d\d')) $o.Text
        # no weekly limit (December 2026): the older field for the week, still sent, isn't shown
        $Mo = New-KimiHome 'no week' -BaseUrl "http://127.0.0.1:$Port/monthly/coding/v1" -Tui ''
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Mo) | Out-Null
        $mquota = "$Mo\cache\statusline\quota"
        Check 'a report without a weekly limit: no week, whatever the older fields say' (Wait-Until { (Read-Text $mquota) -match "`t92`tq`t5`t\d+`t-`t-`t12`t\d+`n" }) (Read-Text $mquota)
        $o = Invoke-Render $Mo
        $reset = [DateTimeOffset]::FromUnixTimeSeconds([long](Read-Text $mquota).Trim().Split("`t")[9]).ToLocalTime()
        $want = "$($G.dot) mo 12% $($G.dot) $($Months[$reset.Month]) $($reset.Day) $($reset.ToString('HH:mm'))"
        Check '... shows the month''s reset in local time' ($o.Text -match ([regex]::Escape("$($G.quota) 5h 5% $($G.dot) ") + '\S+' + [regex]::Escape(" $($G.dot) mo")) -and $o.Text.Contains($want) -and -not $o.Text.Contains('7d')) "$($o.Text) / want $want"
        # a date with one-digit parts (noon UTC on March 5), and the cache as 0.3.2 wrote it
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Write-Text $mquota "$($now + 300)`t$now`t92`tq`t5`t-`t-`t-`t12`t1804248000`n"
        $o = Invoke-Render $Mo
        Check '... and no zero before a one-digit day' ($o.Text.Contains("$($G.quota) 5h 5% $($G.dot) mo 12% $($G.dot) Mar $([DateTimeOffset]::FromUnixTimeSeconds(1804248000).ToLocalTime().Day) ")) $o.Text
        Write-Text $mquota "$($now + 300)`t$now`t92`tq`t5`t-`t52`t-`t12`n"
        $o = Invoke-Render $Mo
        Check 'quota cache written by 0.3.2: read as it is' ($o.Text -match ([regex]::Escape("$($G.quota) 5h 5% $($G.dot) 7d 52% $($G.dot) mo 12%") + '( \||$)')) $o.Text
        # an expired token (its expiry with a fraction, as Kimi Code writes it): not sent
        $Ex = New-KimiHome 'expired token' -BaseUrl $BaseUrl -Tui ''
        Write-Text (Join-Path $Ex 'credentials\kimi-code.json') ('{"access_token":"test-token","refresh_token":"x","expires_at":' + ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 60) + '.8}')
        Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $Ex) | Out-Null
        Check 'an expired token is not used: no fetch until Kimi Code renews it' (Wait-Until { (Read-Text "$Ex\cache\statusline\quota") -match "`t\?`n$" }) (Read-Text "$Ex\cache\statusline\quota")
    } else { Skip 'quota fetch' 'no Python for the mock server' }
    # also: a jq in a folder with a non-ASCII name (its path goes into jq-path.txt, as UTF-8)
    $jqCopy = $null
    foreach ($j in @(Get-Command jq.exe -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $dest = Join-Path $Root ("jq " + [char]0x4E2D + [char]0x6587 + "$($script:Passed)\jq.exe")
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        Copy-Item -LiteralPath $j.Source -Destination $dest
        if ((& $dest -n '1' 2>$null) -eq '1') { $jqCopy = $dest; break }   # runs without its own folder's DLLs
    }
    $N = New-KimiHome 'no plan' -NoPlan -Tui ''
    $nArgs = @('-KimiHome', $N)
    if ($jqCopy) { $nArgs += @('-JqPath', $jqCopy) }
    $r = Invoke-Script (Join-Path $Repo 'install.ps1') $nArgs
    Check 'install into an empty tui.toml' ($r.Code -eq 0 -and (Get-Command-From-Tui $N)) $r.Output
    if ($jqCopy) {
        Check 'non-ASCII jq folder: launcher stays ASCII' (-not ([IO.File]::ReadAllBytes("$N\statusline-bash\statusline.cmd") | Where-Object { $_ -gt 127 }))
        Check '... and jq-path.txt holds the path' ((Read-Text "$N\statusline-bash\jq-path.txt").Trim() -eq $jqCopy) (Read-Text "$N\statusline-bash\jq-path.txt")
        $nsid = 'session_n'
        Write-Text "$N\sessions\wd_n\$nsid\state.json" ('{"createdAt":' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + '}')
        Write-Text "$N\sessions\wd_n\$nsid\agents\main\wire.jsonl" ((Edit-Call 'n1' 'a' 'b') + (Tool-Result 'n1' 'Replaced 1 occurrence'))
        Invoke-Render $N -Sid $nsid | Out-Null
        Check '... and that jq does the counting' (Wait-Until { (Read-Text "$N\cache\statusline\$nsid.state").StartsWith("1`t1`t") }) (Read-Text "$N\cache\statusline\$nsid.state")
    } else { Skip 'non-ASCII jq folder' 'no stand-alone jq.exe to copy' }
    Invoke-Render $N | Out-Null
    $ok = Wait-Until { (Read-Text (Join-Path $N 'cache\statusline\quota')) -match "`t-`n?$" }
    Check 'no Kimi Code plan: quota marked as none' $ok (Read-Text (Join-Path $N 'cache\statusline\quota'))
    $o = Invoke-Render $N
    Check '... and not shown' ($o.Code -eq 0 -and $o.Text -and -not $o.Text.Contains($G.quota)) $o.Text
    Check '... nor the prompt-cache rules fetched' (-not (Test-Path -LiteralPath "$N\cache\statusline\cache-rules"))

    # ------------------------------------------------------------ prompt cache ---
    Write-Host 'prompt cache'
    $rules = Join-Path $A 'cache\statusline\cache-rules'
    Check 'cache rules fetched with the quota' (Wait-Until { (Read-Text $rules) -match "(?m)^k3`t1800$" }) (Read-Text $rules)
    if ($Python) {
        Check '... from the server' ((Read-Text $rules) -match "^[1-9]\d*`n" -and (Read-Text $rules) -match "(?m)^kimi-for-coding`t3600$") (Read-Text $rules)
    } else { Skip 'cache rules from the server' 'no Python for the mock server' }
    $csid = 'session_cache'
    $csdir = Join-Path $A "sessions\wd_test_000000000000\$csid"
    Write-Text "$csdir\state.json" ('{"createdAt":' + (Get-EpochMs 30) + '}')
    $cmain = "$csdir\agents\main\wire.jsonl"
    $cstate = Join-Path $A "cache\statusline\$csid.state"
    Write-Text $cmain ((Get-Record ([ordered]@{ type = 'metadata'; protocol_version = '1.5'; created_at = (Get-EpochMs 30) })) +
        (Get-Record ([ordered]@{ type = 'profile.bind'; agentId = 'main'; modelAlias = 'kimi-code/k3'; profileName = 'agent'; thinkingEffort = 'high'; systemPrompt = 'x'; time = (Get-EpochMs 30) })) +
        (Turn-Start 0) + (Model-Call 10.2) + (Turn-End 0))
    # K line: last model call (epoch, model, alias), in a turn, the alias selected now, the
    # last request (alias, model) and the last turn's effort
    function Get-KPattern([string]$Busy, [string]$Model, [string]$Cur = "kimi-code/$Model") {
        "(?m)^K`t\d+`t$Busy`t" + [regex]::Escape("$Model`tkimi-code/$Model`t$Cur`t") + '\S+\t\S+\t\S+$'
    }
    $cacheEnd = { param([string]$Text, [int]$Color = 34) "$Esc[$($Color)m$($G.cache) $Text$Esc[0m" }
    Invoke-Render $A -Sid $csid | Out-Null
    Check 'the scan records the last model call, the turn state and the model' (Wait-Until { (Read-Text $cstate) -match (Get-KPattern 0 'k3') }) (Read-Text $cstate)
    $want = & $cacheEnd '20m'
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check 'between turns: minutes left on the cache, in blue, at the end' ($o.Raw.EndsWith($want)) $o.Text

    Add-Text $cmain (Model-Switch 'kimi-for-coding')
    $want = & $cacheEnd 'cold' 33
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check 'another model selected (/model): "cold"' ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $cstate)"
    Add-Text $cmain (Model-Switch 'k3')
    $want = & $cacheEnd '20m'
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check '... and back to the first model: the countdown again' ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $cstate)"

    # another effort (/effort) loses the cache as well
    Add-Text $cmain (Effort-Switch 'max')
    $want = & $cacheEnd 'cold' 33
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check 'another effort selected (/effort): "cold"' ($o.Raw.EndsWith($want) -and $o.Text.Contains("K3 $($G.dot) max | ")) "$($o.Text) / $(Read-Text $cstate)"
    Add-Text $cmain ((Turn-Start 10) + (Model-Call 10.2) + (Turn-End 10))
    $want = & $cacheEnd '20m'
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check '... until a turn has run with it' ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $cstate)"
    # a sub-agent's start is logged with its own effort
    Add-Text $cmain ((Turn-Start 11) + (Get-Record ([ordered]@{ type = 'subagent.spawned'; callerAgentId = 'main'; subagentId = 'agent-0'; model = 'kimi-code/k3.1-pro'; thinkingEffort = 'low'; time = (Get-EpochMs 0) })))
    Invoke-Render $A -Sid $csid | Out-Null
    Wait-Until { (Read-Text $cstate) -match (Get-KPattern 1 'k3') } | Out-Null
    $o = Invoke-Render $A -Sid $csid
    Check "a sub-agent with another effort: still the session's" ($o.Text.Contains("K3 $($G.dot) max | ") -and -not $o.Text.Contains($G.cache)) "$($o.Text) / $(Read-Text $cstate)"
    # a switch during a turn counts from the next turn on, also when they are scanned apart
    Add-Text $cmain (Effort-Switch 'high')
    $o = Wait-Render $A $csid { param($o) $o.Text.Contains("K3 $($G.dot) high | ") }
    Check 'an effort selected during a turn: shown, but no "cold" yet' ($o.Text.Contains("K3 $($G.dot) high | ") -and -not $o.Text.Contains($G.cache)) "$($o.Text) / $(Read-Text $cstate)"
    Add-Text $cmain ((Model-Call 10.2) + (Turn-End 11))
    $want = & $cacheEnd 'cold' 33
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check '... "cold" after it' ($o.Raw.EndsWith($want) -and $o.Text.Contains("K3 $($G.dot) high | ")) "$($o.Text) / $(Read-Text $cstate)"
    # a state from 0.3.1 has no effort in its K line: the countdown goes on as before
    Wait-Until { -not (Test-Path -LiteralPath (Join-Path $A "cache\statusline\$csid.scan.lock")) } | Out-Null
    Write-Text $cstate ((Read-Text $cstate) -replace '(?m)^(K(\t[^\t\n]+){7})\t[^\t\n]+$', '$1')
    $want = & $cacheEnd '20m'
    $o = Invoke-Render $A -Sid $csid
    Check 'a state without the effort of the last turn (0.3.1): no false "cold"' ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $cstate)"

    Add-Text $cmain (Turn-Start 1)
    $o = Invoke-Render $A -Sid $csid
    Check 'hidden as soon as the log grows (a turn is likely running)' (-not $o.Text.Contains($G.cache)) $o.Text
    Wait-Until { (Read-Text $cstate) -match (Get-KPattern 1 'k3') } | Out-Null
    $o = Invoke-Render $A -Sid $csid
    Check '... and while the turn runs' ((Read-Text $cstate) -match "(?m)^K`t\d+`t1`t" -and -not $o.Text.Contains($G.cache)) "$($o.Text) / $(Read-Text $cstate)"
    Add-Text $cmain (Turn-End 1)   # stopped (Esc) before the model answered: nothing new cached
    $blueEnd = [regex]::Escape("$Esc[34m$($G.cache) ") + '\d+m' + [regex]::Escape("$Esc[0m") + '$'
    $o = Wait-Render $A $csid { param($o) $o.Raw -match $blueEnd }
    Check '... and after it, the countdown from the last call again' ($o.Raw -match $blueEnd -and (Read-Text $cstate) -match (Get-KPattern 0 'k3')) "$($o.Text) / $(Read-Text $cstate)"

    Add-Text $cmain ((Turn-Start 2) + (Model-Call 28) + (Turn-End 2))   # (an older call, to get near the end)
    $want = & $cacheEnd '2m' 33
    $o = Wait-Render $A $csid { param($o) $o.Raw.EndsWith($want) }
    Check 'yellow in the last 5 minutes' ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $cstate)"
    # a duration with a leading zero (bash would read 03600 as octal 1920): not used
    $rulesText = Read-Text $rules
    Write-Text $rules ($rulesText -replace "(?m)^k3`t1800$", "k3`t03600")
    $o = Invoke-Render $A -Sid $csid
    Check 'a cache rule with a leading zero is ignored' ($o.Code -eq 0 -and -not $o.Text.Contains($G.cache)) $o.Text
    Write-Text $rules $rulesText

    Add-Text $cmain ((Turn-Start 3) + (Model-Call 31))
    Invoke-Render $A -Sid $csid | Out-Null
    Wait-Until { (Read-Text $cstate) -match (Get-KPattern 1 'k3') } | Out-Null
    $o = Invoke-Render $A -Sid $csid
    Check 'expired: "cold", even during a turn' ($o.Raw.EndsWith((& $cacheEnd 'cold' 33))) $o.Text

    Add-Text $cmain ((Turn-End 3) + (Model-Switch 'unknown-model') + (Turn-Start 4) + (Model-Call 1 'unknown-model') + (Turn-End 4))
    Invoke-Render $A -Sid $csid | Out-Null
    Wait-Until { (Read-Text $cstate) -match (Get-KPattern 0 'unknown-model') } | Out-Null
    $o = Invoke-Render $A -Sid $csid
    Check 'no rule for the model: no countdown' ($o.Code -eq 0 -and $o.Text -and -not $o.Text.Contains($G.cache)) $o.Text

    # Kimi Code 2.3's logs: each request names the upstream model (used even for an alias
    # that doesn't end in it), and agent.turn.* events come next to turn.*
    $osid = 'session_kimi23'
    $osdir = Join-Path $A "sessions\wd_test_000000000000\$osid"
    $omain = "$osdir\agents\main\wire.jsonl"
    $ostate = Join-Path $A "cache\statusline\$osid.state"
    $agentTurn = { param([string]$Type, [int]$Id) Get-Record ([ordered]@{ turnId = $Id; queueItemId = "msg_$Id"; type = $Type; time = (Get-EpochMs); kind = 'event' }) }
    Write-Text "$osdir\state.json" ('{"createdAt":' + (Get-EpochMs 30) + '}')
    Write-Text $omain ((& $agentTurn 'agent.turn.started' 0) + (Turn-Start 0) + (Model-Request 'k3' 10.2 'my/fast') +
        (Model-Call 10.2 'k3' 'my/fast') + (& $agentTurn 'agent.turn.ended' 0) + (Turn-End 0))
    $want = & $cacheEnd '20m'
    $o = Wait-Render $A $osid { param($o) $o.Raw.EndsWith($want) }
    Check "Kimi Code 2.3's logs: the model from the request, whatever its alias" ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $ostate)"
    Add-Text $omain ((& $agentTurn 'agent.turn.started' 1) + (Turn-Start 1) + (Model-Request 'kimi-for-coding') +
        (& $agentTurn 'agent.turn.ended' 1) + (Turn-End 1))   # stopped before it completed
    $want = & $cacheEnd 'cold' 33
    $o = Wait-Render $A $osid { param($o) $o.Raw.EndsWith($want) }
    Check "... and a request to another model that never completed: `"cold`", not that model's time" ($o.Raw.EndsWith($want)) "$($o.Text) / $(Read-Text $ostate)"

    # swarm and tower mode (/swarm, /tower): badges after the permission mode, from the log
    function Mode-Record([string]$Type, [hashtable]$More = @{}) {
        $r = [ordered]@{ type = $Type; agentId = 'main' }
        foreach ($k in $More.Keys) { $r[$k] = $More[$k] }
        $r.time = Get-EpochMs
        Get-Record $r
    }
    Add-Text $cmain (Mode-Record 'swarm_mode.enter' @{ trigger = 'command' })
    $o = Wait-Render $A $csid { param($o) $o.Text.StartsWith('Ask When Needed swarm | ') }
    Check 'swarm mode: "swarm" after the permission mode' ($o.Raw.StartsWith("$Esc[1;93mAsk When Needed$Esc[0m $Esc[1;36mswarm$Esc[0m")) "$($o.Text) / $(Read-Text $cstate)"
    Add-Text $cmain ((Mode-Record 'tower_mode.enter' @{ sessionId = $csid }) + (Mode-Record 'swarm_mode.exit') +
        (Mode-Record 'swarm_mode.enter' @{ trigger = 'tool' }) + (Mode-Record 'swarm_mode.enter' @{ agentId = 'agent-1'; trigger = 'command' }))
    $o = Wait-Render $A $csid { param($o) $o.Text.StartsWith('Ask When Needed tower | ') }
    Check '... "tower" in tower mode; swarm gone when it ends, not turned on by the model or a sub-agent' ($o.Text.StartsWith('Ask When Needed tower | ')) "$($o.Text) / $(Read-Text $cstate)"
    $o = Invoke-Render $A -Sid $csid -Plan $true
    Check '... and after "plan"' ($o.Text.StartsWith('Ask When Needed plan tower | ')) $o.Text
    # a state written by 0.3.0 (no M line): the logs are read again, so a mode turned on
    # before the update still shows, also in a session that is idle (the state newer than
    # its logs, as in these upgrade checks)
    $clock = "$A\cache\statusline\$csid.scan.lock"
    Wait-Until { -not (Test-Path -LiteralPath $clock) } | Out-Null
    Write-Text $cstate ((Read-Text $cstate) -replace "(?m)^M`t[^`n]*`n", '')
    (Get-Item -LiteralPath $cmain).LastWriteTime = (Get-Date).AddMinutes(-5)
    Invoke-Render $A -Sid $csid | Out-Null
    Check 'a state from 0.3.0 is rebuilt from the whole log' (Wait-Until { (Read-Text $cstate) -match "(?m)^M`t0`t1$" }) (Read-Text $cstate)
    Add-Text $cmain (Mode-Record 'tower_mode.exit')
    $o = Wait-Render $A $csid { param($o) $o.Text.StartsWith('Ask When Needed | ') }
    Check '... and no badge once tower mode is off' ($o.Text.StartsWith('Ask When Needed | ')) "$($o.Text) / $(Read-Text $cstate)"

    # a state written by v0.1.0 (no K line, everything already read): the logs are read again
    $size = (Get-Item -LiteralPath $cmain).Length
    Wait-Until { -not (Test-Path -LiteralPath $clock) } | Out-Null
    Write-Text $cstate ("3`t4`tmax`nF`t" + (ConvertTo-MsysPath $cmain) + "`t$size`n")
    (Get-Item -LiteralPath $cmain).LastWriteTime = (Get-Date).AddMinutes(-5)
    Invoke-Render $A -Sid $csid | Out-Null
    Check 'a state from v0.1.0 is rebuilt from the whole log' (Wait-Until { (Read-Text $cstate) -match "^0`t0`thigh`n" -and (Read-Text $cstate) -match (Get-KPattern 0 'unknown-model') }) (Read-Text $cstate)
    $size =(Get-Item -LiteralPath $cmain).Length
    Wait-Until { -not (Test-Path -LiteralPath $clock) } | Out-Null
    Write-Text $cstate ("0`t0`thigh`nK`t1`t0`tk3`nF`t" + (ConvertTo-MsysPath $cmain) + "`t$size`n")
    (Get-Item -LiteralPath $cmain).LastWriteTime = (Get-Date).AddMinutes(-5)
    Invoke-Render $A -Sid $csid | Out-Null
    Check '... and so is one with a K line it cannot read' (Wait-Until { (Read-Text $cstate) -match (Get-KPattern 0 'unknown-model') }) (Read-Text $cstate)

    # --------------------------------------------------------------- uninstall ---
    Write-Host 'uninstall'
    $r = Invoke-Script (Join-Path $Repo 'uninstall.ps1') @('-KimiHome', $A)
    Check 'uninstall.ps1 succeeds' ($r.Code -eq 0) $r.Output
    Check 'tui.toml is back to the original' ((Read-Text "$A\tui.toml") -eq $KimiDefaultTui) (Read-Text "$A\tui.toml")
    Check 'installed files and cache removed' (-not (Test-Path -LiteralPath $app) -and -not (Test-Path -LiteralPath (Join-Path $A 'cache\statusline')))

    # ----------------------------------------------------- someone else's command ---
    Write-Host 'another status line'
    $otherTui = "theme = `"dark`"`n`n[status_line]`nitems = [`"mode`", `"model`"]`ncommand = `"C:/tools/other.cmd`"`n`n[upgrade]`nauto_install = true`n"
    $B = New-KimiHome 'kimiB' -Tui $otherTui
    $r = Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $B)
    Check 'install.ps1 refuses to replace it' ($r.Code -ne 0 -and $r.Output -match 'another status line command') $r.Output
    Check '... and leaves tui.toml alone' ((Read-Text "$B\tui.toml") -eq $otherTui)
    $r = Invoke-Script (Join-Path $Repo 'install.ps1') @('-KimiHome', $B, '-Force')
    Check 'install.ps1 -Force replaces it' ($r.Code -eq 0 -and (Get-Command-From-Tui $B) -match 'statusline-bash/statusline\.cmd$') $r.Output
    Check '... in place' ((Read-Text "$B\tui.toml") -match '(?s)\[status_line\]\nitems = \["mode", "model"\]\ncommand = "[^"]+statusline\.cmd"\n\n\[upgrade\]') (Read-Text "$B\tui.toml")
    $r = Invoke-Script (Join-Path $Repo 'uninstall.ps1') @('-KimiHome', $B)
    Check 'uninstall.ps1 puts the old command back' ($r.Code -eq 0 -and (Read-Text "$B\tui.toml") -eq $otherTui) (Read-Text "$B\tui.toml")

    # ------------------------------------------------------- other tui.toml forms ---
    Write-Host 'tui.toml forms'
    $install = Join-Path $Repo 'install.ps1'
    $uninstall = Join-Path $Repo 'uninstall.ps1'
    foreach ($t in @(
            @{ name = 'quoted key'; tui = "[status_line]`n`"command`" = `"C:/tools/other.cmd`"`n" },
            @{ name = 'quoted table name'; tui = "[`"status_line`"]`ncommand = `"C:/tools/other.cmd`"`n" },
            @{ name = 'our path inside another command'; tui = "[status_line]`ncommand = `"echo C:/tools/statusline-bash/statusline.cmd`"`n" })) {
        $h = New-KimiHome ('form ' + $t.name) -Tui $t.tui
        Write-Text "$h\statusline-bash\statusline.sh" "custom`n"
        $r = Invoke-Script $install @('-KimiHome', $h)
        Check "$($t.name): seen as another tool's command" ($r.Code -ne 0 -and $r.Output -match 'another status line command') $r.Output
        Check '... and nothing is written' ((Read-Text "$h\tui.toml") -ceq $t.tui -and (Read-Text "$h\statusline-bash\statusline.sh") -ceq "custom`n" -and -not (Test-Path -LiteralPath "$h\statusline-bash\statusline.cmd"))
    }
    $zh = [string][char]0x4E2D
    foreach ($t in @(
            @{ name = 'non-ASCII command'; line = "command = `"C:/tools/$zh.cmd`""; value = "C:/tools/$zh.cmd" },
            @{ name = 'escaped command'; line = 'command = "C:/tools/' + '\' + 'u4e2d.cmd" # note'; value = "C:/tools/$zh.cmd" },
            @{ name = 'literal string'; line = "command = 'C:\tools\other.cmd'"; value = 'C:\tools\other.cmd' })) {
        $tui = "theme = `"dark`"`n`n[status_line]`n$($t.line)`n"
        $h = New-KimiHome ('round ' + $t.name) -Tui $tui
        $r = Invoke-Script $install @('-KimiHome', $h, '-Force')
        $info = [IO.File]::ReadAllText("$h\statusline-bash\install.json", $Utf8) | ConvertFrom-Json
        Check "$($t.name): -Force records it" ($r.Code -eq 0 -and $info.previousCommand -ceq $t.value -and $info.previousLine -ceq $t.line) "$($r.Output) / $($info | ConvertTo-Json -Compress)"
        $r = Invoke-Script $install @('-KimiHome', $h)
        Check '... a second install keeps the record' ($r.Code -eq 0 -and ([IO.File]::ReadAllText("$h\statusline-bash\install.json", $Utf8) | ConvertFrom-Json).previousLine -ceq $t.line) $r.Output
        $r = Invoke-Script $uninstall @('-KimiHome', $h)
        Check '... and uninstall restores it byte for byte' ($r.Code -eq 0 -and (Read-Text "$h\tui.toml") -ceq $tui) (Read-Text "$h\tui.toml")
    }
    $tui = "[status_line] # my choice`n# items = [`"mode`"]`n`n[upgrade]`nauto_install = true`n"
    $h = New-KimiHome 'table with comments' -Tui $tui
    $r = Invoke-Script $install @('-KimiHome', $h)
    Check 'a table with only comments gets the command under its header' ($r.Code -eq 0 -and (Read-Text "$h\tui.toml") -match '^\[status_line\] # my choice\ncommand = "[^"]+"\n# items') (Read-Text "$h\tui.toml")
    $r = Invoke-Script $uninstall @('-KimiHome', $h)
    Check '... and uninstall keeps the table and its comments' ((Read-Text "$h\tui.toml") -ceq $tui) (Read-Text "$h\tui.toml")
    $h = New-KimiHome 'single quoted ours' -Tui ''
    Invoke-Script $install @('-KimiHome', $h) | Out-Null
    Write-Text "$h\tui.toml" ((Read-Text "$h\tui.toml") -replace 'command = "([^"]+)"', 'command = ''$1''')
    $r = Invoke-Script $uninstall @('-KimiHome', $h)
    Check 'uninstall recognizes its command in a literal string' ($r.Code -eq 0 -and (Read-Text "$h\tui.toml") -notmatch 'command') (Read-Text "$h\tui.toml")
    $tui = "[status_line]`ncommand = `"C:/tools/other.cmd`" # was = `"C:/x/statusline-bash/statusline.cmd`"`n"
    $h = New-KimiHome 'comment mentions us' -Tui $tui
    $r = Invoke-Script $uninstall @('-KimiHome', $h)
    Check "uninstall leaves another tool's command alone, whatever its comment says" ($r.Code -eq 0 -and (Read-Text "$h\tui.toml") -ceq $tui) (Read-Text "$h\tui.toml")

    # ------------------------------------------------------------- line endings ---
    Write-Host 'line endings'
    # lines added end like the line before them, no final newline is added, and install +
    # uninstall give back every byte
    foreach ($t in @(
            @{ name = 'mixed line endings, a new table'; tui = "a = 1`r`nb = 2`n"; start = "a = 1`r`nb = 2`n`n[status_line]`ncommand = "; tail = "`"`n" },
            @{ name = 'a command added under a CRLF header'; tui = "[status_line]`r`nitems = []`n"; start = "[status_line]`r`ncommand = "; tail = "`"`r`nitems = []`n" },
            @{ name = 'no newline at the end'; tui = "theme = `"dark`""; start = "theme = `"dark`"`n`n[status_line]`ncommand = "; tail = '.cmd"' })) {
        $h = New-KimiHome ('endings ' + $t.name) -Tui $t.tui
        $r1 = Invoke-Script $install @('-KimiHome', $h)
        $mid = $Utf8.GetString([IO.File]::ReadAllBytes("$h\tui.toml"))
        $shape = $mid.StartsWith($t.start, [StringComparison]::Ordinal) -and $mid.EndsWith($t.tail, [StringComparison]::Ordinal)
        $r2 = Invoke-Script $uninstall @('-KimiHome', $h)
        Check "$($t.name): new lines follow their neighbors, and uninstall gives back every byte" ($r1.Code -eq 0 -and $r2.Code -eq 0 -and $shape -and (Test-Bytes "$h\tui.toml" $t.tui)) ($mid -replace "`r", '\r' -replace "`n", '\n')
    }
    # backups made in the same second (an uninstall right after the install) keep apart
    $h = New-KimiHome 'same second' -Tui $KimiDefaultTui
    $t0 = Get-Date
    for ($k = 0; $k -lt 30; $k++) { Write-Text ("$h\tui.toml.bak-" + $t0.AddSeconds($k).ToString('yyyyMMdd-HHmmss')) 'taken' }
    $r1 = Invoke-Script $install @('-KimiHome', $h)
    $r2 = Invoke-Script $uninstall @('-KimiHome', $h)
    $baks = @(Get-ChildItem -LiteralPath $h -Filter 'tui.toml.bak-*')
    $taken = @($baks | Where-Object { Test-Bytes $_.FullName 'taken' }).Count
    $orig = @($baks | Where-Object { Test-Bytes $_.FullName $KimiDefaultTui }).Count
    Check 'backups never overwrite each other' ($r1.Code -eq 0 -and $r2.Code -eq 0 -and $baks.Count -eq 32 -and $taken -eq 30 -and $orig -eq 1) "$($baks.Count) backups, $taken taken, $orig original"

    # -------------------------------------------------------- installer failures ---
    Write-Host 'installer failures'
    $tuiO = "theme = `"dark`"`n`n[status_line]`ncommand = `"C:/tools/other.cmd`"`n"
    # install.json first: if it can't be written, tui.toml stays, and the command it would
    # replace is not lost
    $h = New-KimiHome 'no record' -Tui $tuiO
    New-Item -ItemType Directory -Force -Path "$h\statusline-bash\install.json" | Out-Null   # (a folder: install.json can't be written)
    $r = Invoke-Script $install @('-KimiHome', $h, '-Force')
    Check "install.json can't be written: tui.toml is left as it was" ($r.Code -ne 0 -and $r.Output -match 'Cannot write' -and (Test-Bytes "$h\tui.toml" $tuiO)) $r.Output
    Remove-Item -LiteralPath "$h\statusline-bash\install.json"
    $r = Invoke-Script $install @('-KimiHome', $h, '-Force')
    $info = [IO.File]::ReadAllText("$h\statusline-bash\install.json", $Utf8) | ConvertFrom-Json
    Check '... and the next install still records the command it replaces' ($r.Code -eq 0 -and $info.previousLine -ceq 'command = "C:/tools/other.cmd"') $r.Output
    # a tui.toml that can't be written: refused before anything is written
    $h = New-KimiHome 'read-only tui' -Tui $tuiO
    (Get-Item -LiteralPath "$h\tui.toml").IsReadOnly = $true
    $r = Invoke-Script $install @('-KimiHome', $h, '-Force')
    (Get-Item -LiteralPath "$h\tui.toml").IsReadOnly = $false
    Check "a tui.toml that can't be written: an error, nothing written" ($r.Code -ne 0 -and $r.Output -match 'Cannot write' -and (Test-Bytes "$h\tui.toml" $tuiO) -and -not (Test-Path -LiteralPath "$h\statusline-bash")) $r.Output
    # names spelled with escapes would be missed, and a second command added: refused
    $k = 0
    foreach ($t in @(
            "[status_line]`n`"com\u006dand`" = `"C:/tools/other.cmd`"`n",
            "`"status\u005fline`".command = `"C:/tools/other.cmd`"`n",
            "`"status\u005fline`" = { command = `"C:/tools/other.cmd`" }`n",
            "[`"status\u005fline`"]`ncommand = `"C:/tools/other.cmd`"`n")) {
        $h = New-KimiHome ('escaped ' + $k) -Tui $t; $k++
        $r = Invoke-Script $install @('-KimiHome', $h, '-Force')
        Check "a name with escapes is refused, nothing written: $($t.Split([char]10)[0])" ($r.Code -ne 0 -and $r.Output -match 'escapes' -and (Test-Bytes "$h\tui.toml" $t)) $r.Output
    }

    # ---------------------------------------------------------------- hardening ---
    Write-Host 'hardening'
    $D = New-KimiHome 'kimiD' -Tui ''   # no usage API: every fetch fails
    Write-KimiCacheRules $D 1200
    Invoke-Script $install @('-KimiHome', $D) | Out-Null
    $dsid = 'session_d'
    $dsdir = "$D\sessions\wd_d\$dsid"
    Write-Text "$dsdir\state.json" ('{"createdAt":' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + '}')
    Write-Text "$dsdir\agents\main\wire.jsonl" ((Edit-Call 'd1' 'a' 'b') + (Tool-Result 'd1' 'Replaced 1 occurrence'))
    $proof = Join-Path $Root 'proof'
    $dstate = "$D\cache\statusline\$dsid.state"
    # an offset that bash arithmetic would evaluate: a[$(...)] runs the command substitution
    Write-Text $dstate ("0`t0`t`nK`t0`t0`t-`t-`t-`t-`t-`nF`t" + (ConvertTo-MsysPath "$dsdir\agents\main\wire.jsonl") + "`ta[`$(printf owned > " + (ConvertTo-MsysPath $proof) + ")]`n")
    (Get-Item -LiteralPath $dstate).LastWriteTime = (Get-Date).AddHours(-1)
    Invoke-Render $D -Sid $dsid | Out-Null
    $ok = Wait-Until { (Read-Text $dstate).StartsWith("1`t1`t") }
    Check 'a tampered session cache is not evaluated' ($ok -and -not (Test-Path -LiteralPath $proof)) (Read-Text $dstate)
    $drules = "$D\cache\statusline\cache-rules"
    Check "server unreachable: Kimi Code's own copy of the cache rules, fetched again next time" (Wait-Until { (Read-Text $drules) -ceq "0`nk3`t1200`n" }) (Read-Text $drules)
    Check '... and the quota marked as failed' (Wait-Until { (Read-Text "$D\cache\statusline\quota") -match "`t\?`n$" }) (Read-Text "$D\cache\statusline\quota")
    # a tampered quota cache: numbers only, nothing evaluated (r5 ends up in arithmetic)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Write-Text "$D\cache\statusline\quota" ("$($now + 300)`t$now`t92`tq`t1`ta[`$(printf owned > " + (ConvertTo-MsysPath $proof) + ")]`t2`t3`t4`n")
    $o = Invoke-Render $D
    Check 'a tampered quota cache is not evaluated' ($o.Code -eq 0 -and -not (Test-Path -LiteralPath $proof) -and $o.Text.Contains("$($G.quota) 5h 1% $($G.dot) 7d 2%")) $o.Text
    # Kimi Code reached the server since: its newer copy replaces ours
    (Get-Item -LiteralPath $drules).LastWriteTime = (Get-Date).AddMinutes(-1)
    Write-KimiCacheRules $D 2400
    Write-Text "$D\cache\statusline\quota" "0`t0`t90`t?`n"   # a fetch is due
    Invoke-Render $D | Out-Null
    Check "... and a newer copy of Kimi Code's replaces it" (Wait-Until { (Read-Text $drules) -ceq "0`nk3`t2400`n" }) (Read-Text $drules)
    if ($Python) {
        $E = New-KimiHome 'kimiE' -BaseUrl $BaseUrl -Tui ''
        $cfg = (Read-Text "$E\config.toml") -replace '\[providers\."managed:kimi-code"\]', "  [providers.'managed:kimi-code']" -replace '\[providers\."managed:kimi-code"\.oauth\]', "[ providers . 'managed:kimi-code' . oauth ]"
        Write-Text "$E\config.toml" $cfg
        Invoke-Script $install @('-KimiHome', $E) | Out-Null
        Invoke-Render $E | Out-Null
        Check 'provider header spelled another way: quota still fetched' (Wait-Until { (Read-Text "$E\cache\statusline\quota") -match "`tq`t5`t" }) (Read-Text "$E\cache\statusline\quota")
    } else { Skip 'provider header spelling' 'no Python for the mock server' }

    # ------------------------------------------------------------------ web mode ---
    Write-Host 'web install'
    # iex from a wrapper script must download, not take a statusline.sh next to the wrapper
    $wrap = Join-Path $Root 'wrapper'
    Write-Text "$wrap\statusline.sh" "#!/bin/sh`n# kimi-code-statusline-bash decoy`necho decoy`n"
    Write-Text "$wrap\setup.ps1" ("# runs kimi-code-statusline-bash's installer`n[IO.File]::ReadAllText('" + $install + "') | Invoke-Expression`n")
    $W = New-KimiHome 'kimiW' -Tui ''
    $r = Invoke-InlineCommand "`$env:KIMI_CODE_HOME = '$W'; try { & '$wrap\setup.ps1' } catch { 'caught: ' + `$_ }"
    Check "iex from a wrapper script ignores the wrapper's neighbor" ($r.Output -match 'Downloading https://github\.com/' -and (Read-Text "$W\statusline-bash\statusline.sh") -notmatch 'decoy') $r.Output
    if ($Python) {
        $C = New-KimiHome 'kimiC' -Tui $KimiDefaultTui
        $installer = Join-Path $Repo 'install.ps1'
        $r = Invoke-InlineCommand "`$ErrorActionPreference = 'Continue'; & ([scriptblock]::Create([IO.File]::ReadAllText('$installer'))) -KimiHome '$C' -Source 'http://127.0.0.1:$Port/download/statusline.sh'; 'EAP=' + `$ErrorActionPreference"
        $installed = Read-Text (Join-Path $C 'statusline-bash\statusline.sh')
        Check 'installs a downloaded statusline.sh' ($r.Code -eq 0 -and $installed -eq (Read-Text (Join-Path $Repo 'statusline.sh')) -and $r.Output -match 'Downloading') $r.Output
        Check "leaves the caller's settings alone" ($r.Output -match 'EAP=Continue') $r.Output
        $o = Invoke-Render $C
        Check '... and it renders' ($o.Code -eq 0 -and $o.Text.StartsWith('Ask When Needed | ')) $o.Text
    } else { Skip 'web install' 'no Python for the mock server' }
    $missing = Join-Path $Root 'does-not-exist'
    $r = Invoke-InlineCommand "`$env:KIMI_CODE_HOME = '$missing'; try { [IO.File]::ReadAllText('$(Join-Path $Repo 'install.ps1')') | Invoke-Expression } catch { 'caught: ' + `$_ }; 'EAP=' + `$ErrorActionPreference"
    Check 'via iex, a failure is an error, not a closed window' ($r.Output -match 'caught: .*does not exist' -and $r.Output -match 'EAP=Continue') $r.Output

    # ------------------------------------------------------------------ timing ---
    $sorted = $script:Times | Sort-Object
    $median = $sorted[[int][math]::Floor($sorted.Count / 2)]
    $msg = 'median {0:N0} ms, max {1:N0} ms over {2} runs' -f $median, $sorted[-1], $sorted.Count
    if ($env:CI) { Write-Host "  info  render time: $msg (not checked on CI)" }
    else { Check "median render under 300 ms ($msg)" ($median -lt 300) }
}
finally {
    if ($Server -and -not $Server.HasExited) { Stop-Process -Id $Server.Id -Force -ErrorAction SilentlyContinue }
    if ($Keep) { Write-Host "kept $Root" }
    else {
        # background workers may still hold a cache file for a moment
        for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $Root); $i++) {
            try { Remove-Item -LiteralPath $Root -Recurse -Force } catch { Start-Sleep -Milliseconds 500 }
        }
    }
}

Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
