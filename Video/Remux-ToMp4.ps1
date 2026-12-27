#Requires -Version 7.2
<#
.SYNOPSIS
    Remux to MP4: a new MP4 next to the file, without re-encoding the picture.

.DESCRIPTION
    Two ways, both shown in one screen with every track of the file:
      Verified  Avidemux's own remux (the Smart Cut box's plan, copy and packet-by-packet check). Only H.264/HEVC
                in AVI, MOV, M4V, TS, MP4 or FLV; refused files say why.
      Playback  An FFmpeg copy for watching: every picture and sound track MP4 can carry, text subtitles as MP4
                text; sound MP4 cannot carry is converted to AAC (or dropped, your choice). Checked: tracks,
                duration and a full read, not packet by packet.
    The interactive menu accepts Q while ffprobe reads the file. Avidemux checks the plan separately.
    The source is never changed. Output: <name>.remux.mp4 (then -2, -3...).

    UI: pinned ClaudeTui template (lib\ClaudeTui.psm1). Canonical source: D:\Users\joty79\scripts\ClaudeTui.
    Exit code: 0 done / declined, 1 refused or failed, 2 cancelled, 3 error.

.PARAMETER InputFile
    The video (the Explorer menu passes "%1").

.PARAMETER Yes
    Automation: run without asking (verified; with -Playback the playback remux). Plain text output.

.PARAMETER PlanOnly
    Automation: print the verified plan and write nothing. Plain text output.

.PARAMETER Playback
    Automation: use the playback remux (FFmpeg). Sound MP4 cannot carry is converted to AAC unless -DropAudio.

.PARAMETER SerialProbe
    Finish the initial probe before opening the menu and run the two playback checks in sequence.

.PARAMETER PreviewScreen
    Test hook: render one screen to stdout and exit. -PreviewEngine sets Avidemux's answer for it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InputFile,
    [switch]$PauseAtEnd,
    [switch]$Yes,
    [switch]$PlanOnly,
    [switch]$Playback,
    [switch]$DropAudio,
    [switch]$SerialProbe,
    [ValidateSet('Auto', 'Nerd', 'Unicode', 'Ascii')][string]$Glyphs = 'Auto',
    [ValidateSet('plan', 'run', 'result')][string]$PreviewScreen,
    [ValidateSet('checking', 'ok', 'refused', 'unavailable')][string]$PreviewEngine = 'checking',
    [int]$PreviewWidth = 120,
    [int]$PreviewHeight = 34,
    # Test hook for the real interactive loop: keys (e.g. 'p' or 'Enter') pressed once the plan is settled.
    [string]$TestKeys = '',
    # Overrides for tests; the defaults are John's installed Avidemux and its GUI settings.
    [string]$InstalledDir = 'C:\Program Files\avidemux_64',
    [string]$RuntimeRoot = (Join-Path $env:LOCALAPPDATA 'MediaTools\RemuxRuntime'),
    [string]$RecordStore = (Join-Path $env:APPDATA 'avidemux\QtSettings.ini'),
    [string]$BuildsJson = 'Z:\ChatGPT\Avidemux\versions\builds.json'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\RemuxEngine.ps1"
. "$PSScriptRoot\lib\RemuxPlayback.ps1"

$script:ExitCode = 0
$Ffmpeg = $ExecutionContext.InvokeCommand.GetCommand('ffmpeg', [Management.Automation.CommandTypes]::Application)
$Ffprobe = $ExecutionContext.InvokeCommand.GetCommand('ffprobe', [Management.Automation.CommandTypes]::Application)
$Ffmpeg = if ($Ffmpeg) { $Ffmpeg.Source } else { $null }
$Ffprobe = if ($Ffprobe) { $Ffprobe.Source } else { $null }
$PhaseNames = @{ open = 'Opening'; probe = 'Reading'; picture = 'Copying the picture (Avidemux)'; copy = 'Copying'; check = 'Checking every packet'; cancelling = 'Stopping'; plan = 'Planning' }

# Reads a property of an engine report object; $null when absent (reports omit what does not apply).
function P($Object, [string]$Name) { if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.$Name } else { $null } }

function Format-Size([double]$Bytes) { Format-MediaSize $Bytes }

# ================================================================================================================
# Plain mode (automation, tests, redirected output): the verified flow as before, or -Playback.
# ================================================================================================================
function Write-Line([string]$Label, [string]$Text, [ConsoleColor]$Color = 'Gray') {
    Write-Host ('{0,-8}' -f $Label) -NoNewline -ForegroundColor DarkGray
    Write-Host $Text -ForegroundColor $Color
}
function Format-EngineStream($st) {
    $bits = @("#$((P $st 'index')) $((P $st 'type')) $((P $st 'codec'))")
    foreach ($n in 'profile') { if (P $st $n) { $bits += P $st $n } }
    if (P $st 'width') { $bits += "$($st.width)x$($st.height)" }
    if (P $st 'sample_rate') { $bits += "$($st.sample_rate) Hz" }
    if (P $st 'channels') { $bits += "$($st.channels) ch" }
    if (P $st 'language') { $bits += "[$($st.language)]" }
    if (P $st 'title') { $bits += "`"$($st.title)`"" }
    $text = $bits -join ', '
    if (P $st 'why') { $text += " - $($st.why)" }
    $text
}
function Stop-WithError([string]$Message, [int]$Code = 3) { Write-Host ''; Write-Host "ERROR: $Message" -ForegroundColor Red; $script:ExitCode = $Code }

$script:Lock = $null
$script:Work = $null
function Invoke-PlainPlayback([string]$Source) {
    Write-Host 'Remux to MP4 (playback copy by FFmpeg)' -ForegroundColor Cyan
    Write-Line 'File' $Source White
    if (-not $Ffmpeg -or -not $Ffprobe) { Stop-WithError 'FFmpeg and FFprobe must be on PATH.' 3; return }
    $plan = Get-PlaybackPlan $Ffprobe $Source
    foreach ($st in $plan.Streams) { Write-Line $st.Action ("#{0} {1} {2} {3}{4}" -f $st.Index, $st.Type, $st.Label, $st.Detail, $(if ($st.Why) { " - $($st.Why)" } else { '' })) $(if ($st.Action -in 'copy', 'text') { 'Green' } elseif ($st.Action -eq 'aac') { 'Cyan' } else { 'Yellow' }) }
    if (-not $plan.Ok) { Write-Host "Not remuxed: $($plan.Why)" -ForegroundColor Yellow; $script:ExitCode = 1; return }
    Write-Line 'Output' $plan.Target White
    if ($PlanOnly -or -not $Yes) { Write-Host 'Plan only. No output written.'; return }
    $job = Invoke-PlaybackRemux $plan (-not $DropAudio) $Ffmpeg $Ffprobe -SerialProbe:$SerialProbe
    if ($job.Problem) { Write-Host "FAILED: $($job.Problem)" -ForegroundColor Red; $script:ExitCode = 1; return }
    Write-Host "DONE: $($job.Target)" -ForegroundColor Green
    Write-Line 'Check' ($job.Checks -join '; ') Green
}

function Invoke-PlainVerified([string]$Source) {
    Write-Host 'Remux to MP4 (verified copy by Avidemux)' -ForegroundColor Cyan
    Write-Line 'File' $Source White
    $script:Lock = Enter-RemuxRuntimeLock 0
    if (-not $script:Lock) { Write-Host 'Waiting for another remux to finish...' -ForegroundColor Yellow; $script:Lock = Enter-RemuxRuntimeLock -1 }
    $rt = Initialize-RemuxRuntime -InstalledDir $InstalledDir -RuntimeRoot $RuntimeRoot -BuildsJson $BuildsJson -OnStatus { param($m) Write-Host $m -ForegroundColor Yellow }
    if ($rt.Problem) { Stop-WithError $rt.Problem 3; return }
    Write-Line 'Engine' "Avidemux $($rt.Build) (checked against its published files)"
    $store = if (Test-Path -LiteralPath (Split-Path -Parent $RecordStore)) { $RecordStore } else { $null }
    $script:Work = $work = Join-Path ([IO.Path]::GetTempPath()) ('MediaTools-Remux-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    Write-Host 'Reading the file...' -ForegroundColor DarkGray
    $plan = Invoke-RemuxEngine -Runtime $rt -Mode plan -File $Source -WorkDir $work -RecordStore $store
    $r = $plan.Report
    if (-not $r) { Stop-WithError $plan.Problem 3; Write-Host "Diagnostics kept in $work" -ForegroundColor DarkGray; $script:Work = $null; return }
    if ($r.outcome -eq 'error') { Stop-WithError (P $r 'why') 3; return }
    if (P $r 'container') { Write-Line 'Format' ("$($r.container)" + $(if (P $r 'misnamed') { " (named .$($r.misnamed))" } else { '' })) }
    $rp = P $r 'plan'
    if ($rp) {
        foreach ($st in @(P $rp 'keep')) { if ($st) { Write-Line 'Keep' (Format-EngineStream $st) Green } }
        foreach ($st in @(P $rp 'drop')) { if ($st) { Write-Line 'Drop' (Format-EngineStream $st) Yellow } }
        Write-Line 'Method' $(if (P $rp 'hybrid') { "B-frame AVI: picture through Avidemux's own Copy (rebuilt picture times), sound copied unchanged" } else { 'Stream copy: picture and sound unchanged' })
    }
    if ($r.outcome -eq 'refused') { Write-Host ''; Write-Host "Not remuxed: $(P $r 'why')" -ForegroundColor Yellow; Write-Host 'Nothing was written.' -ForegroundColor Gray; $script:ExitCode = 1; return }
    foreach ($o in @(P $rp 'orphans')) { if ($o) { Write-Line 'Remove' ("{0} ({1}, left by an interrupted remux)" -f $o.path, (Format-Size $o.size)) Yellow } }
    if (P $rp 'previous') { Write-Line 'Exists' "A checked MP4 of this file already exists: $($rp.previous)" DarkCyan }
    Write-Line 'Output' ("{0}   (needs about {1} free)" -f $rp.target, (Format-Size $rp.needBytes)) White
    if ($PlanOnly -or -not $Yes) { Write-Host ''; Write-Host 'Plan only: nothing was written (add -Yes to run).' -ForegroundColor Gray; return }
    $run = Invoke-RemuxEngine -Runtime $rt -Mode run -File $Source -WorkDir $work -RecordStore $store -Expect $r.bind
    $o = $run.Report
    if (-not $o) { Stop-WithError $run.Problem 3; foreach ($f in $run.Leftovers) { Write-Host "Left behind: $f" -ForegroundColor Yellow }; $script:Work = $null; return }
    switch ($o.outcome) {
        'published' { Write-Host "DONE: $($o.output)" -ForegroundColor Green; Write-Line 'Check' 'Every packet matches the original: content, times and settings.' Green }
        'cancelled' { Write-Host "Cancelled: $(P $o 'why')" -ForegroundColor Yellow; $script:ExitCode = 2 }
        default { Write-Host "FAILED: $(P $o 'why')" -ForegroundColor Red; $script:ExitCode = 1 }
    }
}

$source = $null
try {
    $source = if ([IO.Path]::IsPathFullyQualified($InputFile)) { [IO.Path]::GetFullPath($InputFile) }
              else { (Resolve-Path -LiteralPath $InputFile -ErrorAction Stop).Path }
} catch { }
$interactive = -not ($Yes -or $PlanOnly -or $Playback) -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
if (-not $interactive -and -not $PreviewScreen) {
    try {
        if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Not a file: $InputFile" }
        if ($Playback) { Invoke-PlainPlayback $source } else { Invoke-PlainVerified $source }
    } catch { Stop-WithError $_.Exception.Message 3 }
    finally {
        Exit-RemuxRuntimeLock $script:Lock
        if ($script:Work -and (Test-Path -LiteralPath $script:Work)) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
        if ($PauseAtEnd) { Write-Host ''; Write-Host 'Press any key to close...' -ForegroundColor Gray; try { [void][Console]::ReadKey($true) } catch {} }
    }
    exit $script:ExitCode
}

# ================================================================================================================
# Interactive (ClaudeTui)
# ================================================================================================================
# Dot-source in the dispatcher scope so the renderer and key handlers share the module.
function Initialize-RemuxScreen {
    Import-Module "$PSScriptRoot\lib\ClaudeTui.psm1" -Force
    Initialize-TuiGlyphs -Mode $Glyphs
    $G = $TuiGlyph
    $Dash = if ((Get-TuiGlyphMode) -eq 'Ascii') { '-' } else { '—' }
    $S.Scroll = New-TuiScroll
}

$S = @{
    Screen = 'plan'; Source = $source; Fatal = $null
    Plan = $null                                                  # playback plan (FFmpeg), includes the MediaInfo model
    Engine = 'start'; EngineWhy = ''; EngineBuild = ''; EngineSince = [datetime]::Now; EngineReport = $null
    Runtime = $null; InitJob = $null; EngineJob = $null; Work = $null; Lock = $null; LastPoll = [datetime]::MinValue; EngineTook = $null
    ConvertAudio = $true
    Mode = ''; RunJob = $null; RunStarted = $null; RunPhase = ''; RunPercent = 0; Cancelling = $false
    Result = $null                                                # @{ Outcome; Title; Rows; Accent }
    Scroll = $null; Probe = $null; PlanShown = $false; Toast = $null; ToastUntil = [datetime]::MinValue
}
function Show-Toast([string]$Text) { $S.Toast = $Text; $S.ToastUntil = [datetime]::Now.AddSeconds(4) }
function Safe([string]$Text) { ConvertTo-TuiSafeText $Text -SingleLine }

# The result screen can stay open indefinitely. Keep the shared settings
# exclusive while a verified plan is usable or its process is still active.
function Close-IdleRemuxRuntime {
    if (-not $S.Lock) { return }
    if ($S.Screen -eq 'plan' -and $S.Engine -notin 'unavailable', 'refused') { return }
    if ($S.Screen -eq 'run' -and $S.Mode -eq 'verified') { return }
    # Playback can be selected before the background engine has answered.
    # Poll until its last user exits instead of releasing the lock early.
    if ($S.InitJob) {
        if ($S.InitJob.State -notin 'Completed', 'Failed', 'Stopped') { return }
        Remove-Job $S.InitJob -Force
        $S.InitJob = $null
    }
    if ($S.EngineJob) {
        if (-not $S.EngineJob.Process.HasExited) { return }
        $S.EngineJob.Process.Dispose()
        $S.EngineJob = $null
    }
    Exit-RemuxRuntimeLock $S.Lock
    $S.Lock = $null
}

# ---- engine state machine (runs from OnPoll; nothing here blocks for long) -----------------------------------
function Update-Engine {
    switch ($S.Engine) {
        'start' {
            if (-not (Test-Path -LiteralPath (Join-Path $InstalledDir 'avidemux.exe'))) { $S.Engine = 'unavailable'; $S.EngineWhy = "Avidemux is not installed in $InstalledDir."; return $true }
            $S.Engine = 'lock'; return $true
        }
        'lock' {
            $S.Lock = Enter-RemuxRuntimeLock 0
            if (-not $S.Lock) { return $false }
            $lib = Join-Path $PSScriptRoot 'lib\RemuxEngine.ps1'
            $S.InitJob = Start-ThreadJob -ScriptBlock {
                param($Lib, $Installed, $Root, $Builds)
                . $Lib
                Initialize-RemuxRuntime -InstalledDir $Installed -RuntimeRoot $Root -BuildsJson $Builds
            } -ArgumentList $lib, $InstalledDir, $RuntimeRoot, $BuildsJson
            $S.Engine = 'prepare'; $S.EngineSince = [datetime]::Now; return $true
        }
        'prepare' {
            if ($S.InitJob.State -notin 'Completed', 'Failed', 'Stopped') { return $false }
            $rt = $null
            try { $rt = Receive-Job $S.InitJob -ErrorAction Stop | Select-Object -Last 1 } catch { $S.EngineWhy = $_.Exception.Message }
            Remove-Job $S.InitJob -Force; $S.InitJob = $null
            if (-not $rt -or $rt.Problem) { $S.Engine = 'unavailable'; if ($rt) { $S.EngineWhy = $rt.Problem }; return $true }
            $S.Runtime = $rt; $S.EngineBuild = $rt.Build
            $S.Work = Join-Path ([IO.Path]::GetTempPath()) ('MediaTools-Remux-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Force -Path $S.Work | Out-Null
            $store = if (Test-Path -LiteralPath (Split-Path -Parent $RecordStore)) { $RecordStore } else { $null }
            $S.EngineJob = Start-RemuxEngine -Runtime $rt -Mode plan -File $S.Source -WorkDir $S.Work -RecordStore $store
            $S.Engine = 'plan'; $S.EngineSince = [datetime]::Now; return $true
        }
        'plan' {
            # Poll Avidemux's progress file at most every 250 ms: reading it on every 15 ms tick competes with its writes.
            if (([datetime]::Now - $S.LastPoll).TotalMilliseconds -lt 250) { return $false }
            $S.LastPoll = [datetime]::Now
            if (Update-RemuxEngine $S.EngineJob) { return $false }
            $done = Complete-RemuxEngine $S.EngineJob; $S.EngineJob = $null
            $S.EngineTook = [datetime]::Now - $S.EngineSince
            $r = $done.Report
            if (-not $r) { $S.Engine = 'unavailable'; $S.EngineWhy = $done.Problem; return $true }
            $S.EngineReport = $r
            switch ($r.outcome) {
                'plan' { $S.Engine = 'ok' }
                'refused' { $S.Engine = 'refused'; $S.EngineWhy = [string](P $r 'why') }
                default { $S.Engine = 'unavailable'; $S.EngineWhy = [string](P $r 'why') }
            }
            return $true
        }
    }
    $false
}

# ---- runs ------------------------------------------------------------------------------------------------------
function Start-Run([string]$Mode) {
    $S.Mode = $Mode; $S.Screen = 'run'; $S.RunStarted = [datetime]::Now; $S.RunPhase = ''; $S.RunPercent = 0; $S.Cancelling = $false
    try {
        if ($Mode -eq 'verified') {
            $store = if (Test-Path -LiteralPath (Split-Path -Parent $RecordStore)) { $RecordStore } else { $null }
            $S.RunJob = Start-RemuxEngine -Runtime $S.Runtime -Mode run -File $S.Source -WorkDir $S.Work -RecordStore $store -Expect $S.EngineReport.bind
        } else {
            if ($S.EngineJob) {
                # Playback does not need the plan. A late cancellation must
                # not prevent FFmpeg from starting or unlock a running plan.
                try { Request-RemuxEngineCancel $S.EngineJob } catch { Write-Verbose $_.Exception.Message }
            }
            Close-IdleRemuxRuntime
            $S.RunJob = Start-PlaybackRemux $S.Plan $S.ConvertAudio $Ffmpeg $Ffprobe -SerialProbe:$SerialProbe
        }
    } catch { Set-Result 'error' $_.Exception.Message }
}

function Set-Result([string]$Outcome, [string]$Why, [string[]]$Rows = @()) {
    $S.Screen = 'result'; $S.RunJob = $null
    Close-IdleRemuxRuntime
    $S.Result = @{ Outcome = $Outcome; Why = $Why; Rows = $Rows }
    $script:ExitCode = switch ($Outcome) { 'published' { 0 } 'cancelled' { 2 } 'error' { 3 } default { 1 } }
}

function Update-Run {
    $job = $S.RunJob
    if ($null -eq $job) { return $false }
    if ($S.Mode -eq 'playback') {
        $running = Update-PlaybackRemux $job
        $S.RunPhase = $job.Stage; $S.RunPercent = $job.Percent
        if ($running) { return $true }
        if ($job.Cancelled) { Set-Result 'cancelled' 'Stopped. No output published.'; return $true }
        if ($job.Problem) { Set-Result 'failed' $job.Problem @('No output published.'); return $true }
        $rows = @("Output   $($job.Target)", "Size     $(Format-Size (Get-Item -LiteralPath $job.Target).Length)", "Check    $($job.Checks -join ' · ')",
            'Method   FFmpeg copy for playback (not checked packet by packet)', 'Source   unchanged')
        Set-Result 'published' $job.Target $rows
        return $true
    }
    if (([datetime]::Now - $S.LastPoll).TotalMilliseconds -lt 250) { return $true }
    $S.LastPoll = [datetime]::Now
    if (Update-RemuxEngine $job) {
        if ($job.Phase) { $S.RunPhase = $job.Phase; $S.RunPercent = $job.Percent }
        return $true
    }
    $done = Complete-RemuxEngine $job
    $o = $done.Report
    if (-not $o) {
        $rows = @($done.Leftovers | ForEach-Object { "Left     $_ (remove it if you do not need it)" })
        Set-Result 'error' $done.Problem $rows; return $true
    }
    $notes = @()
    if (P $o 'problem') { $notes += "Problem  $($o.problem)" }
    if (P $o 'orphansKept') { $notes += 'Kept     ' + ((@($o.orphansKept)) -join '; ') }
    if (P $o 'leftover') { $notes += "Left     $($o.leftover)" }
    switch ($o.outcome) {
        'published' {
            $rows = @("Output   $($o.output)", "Size     $(Format-Size (Get-Item -LiteralPath $o.output).Length)", 'Check    every packet matches the original: content, times and settings')
            if ((P $o 'gapsKept') -gt 0) { $rows += "Note     $($o.gapsKept) gap(s) of the original are kept (lost packets in the source)" }
            if (P $o 'warning') { $rows += "Warning  $($o.warning)" }
            if ($null -ne (P $o 'recordSaved') -and -not $o.recordSaved) { $rows += 'Warning  Avidemux could not record it (no "MP4 copy exists" in Avidemux)' }
            Set-Result 'published' $o.output ($rows + $notes + @('Source   unchanged'))
        }
        'cancelled' { Set-Result 'cancelled' "Stopped: $(P $o 'why')" ($notes + @('Source   unchanged')) }
        default { Set-Result 'failed' ([string](P $o 'why')) ($notes + @('Source   unchanged')) }
    }
    $true
}

function Stop-Run {
    if ($null -eq $S.RunJob -or $S.Cancelling) { return }
    $S.Cancelling = $true
    if ($S.Mode -eq 'playback') { Stop-PlaybackRemux $S.RunJob } else { Request-RemuxEngineCancel $S.RunJob }
}

# ---- plan screen ------------------------------------------------------------------------------------------------
function Get-EngineDecision([int]$Index) {
    $r = $S.EngineReport
    if ($S.Engine -ne 'ok' -or -not $r) { return $null }
    $plan = P $r 'plan'
    foreach ($st in @(P $plan 'keep')) { if ($st -and [int](P $st 'index') -eq $Index) { return @{ Keep = $true; Why = '' } } }
    foreach ($st in @(P $plan 'drop')) { if ($st -and [int](P $st 'index') -eq $Index) { return @{ Keep = $false; Why = [string](P $st 'why') } } }
    $null
}

function Get-EngineBanner([int]$Width) {
    $elapsed = TuiElapsed ([datetime]::Now - $S.EngineSince)
    switch ($S.Engine) {
        { $_ -in 'start', 'lock', 'prepare', 'plan' } {
            $what = switch ($S.Engine) { 'lock' { 'waiting for another remux to finish' } 'prepare' { 'checking the Avidemux engine' } default { 'Avidemux is reading the file' } }
            $hint = if (([datetime]::Now - $S.EngineSince).TotalSeconds -gt 6) { "  $($G.Sep)  the first run after a new Avidemux build loads it once (about 30 s)" } else { '' }
            return TuiBanner Violet "  $(TuiSpinner)  CHECKING  $($G.Sep)  $what  $elapsed$hint" $Width
        }
        'ok' {
            $method = if (P (P $S.EngineReport 'plan') 'hybrid') { 'B-frame AVI: picture through Avidemux, sound copied' } else { 'every packet checked against the original' }
            $took = if ($S.EngineTook) { "  $($G.Sep)  Avidemux answered in $(TuiElapsed $S.EngineTook)" } else { '' }
            return TuiBanner Green "  $($G.Ok)  VERIFIED COPY READY  $($G.Sep)  $method$took" $Width
        }
        'refused' { return TuiBanner Amber "  $($G.Warn)  AVIDEMUX CANNOT VERIFY THIS FILE  $($G.Sep)  playback remux below" $Width }
        default { return TuiBanner Amber "  $($G.Warn)  VERIFIED REMUX UNAVAILABLE  $($G.Sep)  playback remux below" $Width }
    }
}

function Get-ActionText($st) {
    switch ($st.Action) {
        'copy' { TuiPaint Green 'copy' }
        'text' { TuiPaint Green 'MP4 text' }
        'aac' { if ($S.ConvertAudio) { TuiPaint Teal "$($G.RightArrow) AAC" } else { TuiPaint Amber 'drop' } }
        'refuse' { TuiPaint Red 'cannot' }
        default { TuiPaint Amber 'drop' }
    }
}

function Get-TrackTable([int]$Inner) {
    $icon = @{ video = $G.Video; audio = $G.Audio; subtitle = $G.Notes }
    $accent = @{ video = 'Blue'; audio = 'Pink'; subtitle = 'Teal' }
    $rows = [Collections.Generic.List[object]]::new()  # one array per row; a foreach would flatten them
    foreach ($st in $S.Plan.Streams) {
        $v = Get-EngineDecision $st.Index
        $verified = if ($S.Engine -in 'refused', 'unavailable') { TuiPaint Dim $Dash }
        elseif ($null -eq $v) { TuiPaint Dim $(if ($S.Engine -eq 'ok') { $Dash } else { $G.Ellipsis }) }
        elseif ($v.Keep) { TuiPaint Green 'keep' } else { TuiPaint Amber 'drop' }
        $ic = if ($icon.ContainsKey($st.Type)) { TuiPaint $accent[$st.Type] $icon[$st.Type] } else { TuiPaint Dim $G.Dot }
        $rows.Add(@("$ic $(TuiPaint Dim "#$($st.Index)")", (TuiBold Text (Safe $st.Label)), (TuiPaint Muted (Safe $st.Detail)), $verified, (Get-ActionText $st)))
    }
    $cols = @(@{ Title = ''; Width = 5 }, @{ Title = 'Track'; Width = 14 }, @{ Title = 'Details'; Width = 0 }, @{ Title = 'Verified'; Width = 8 }, @{ Title = 'Playback'; Width = 9 })
    $table = TuiTable $cols $rows.ToArray() $Inner
    # Reasons for everything not simply copied, once per track.
    $notes = [Collections.Generic.List[string]]::new()
    foreach ($st in $S.Plan.Streams) {
        $v = Get-EngineDecision $st.Index
        $why = [Collections.Generic.List[string]]::new()
        if ($v -and -not $v.Keep -and $st.Action -eq 'drop') { $why.Add("dropped by both: $($st.Why)") }
        else {
            if ($v -and -not $v.Keep -and $v.Why) { $why.Add("verified: $($v.Why)") }
            if ($st.Why -and -not ($st.Action -eq 'aac' -and -not $S.ConvertAudio)) { $why.Add("playback: $($st.Why)") }
        }
        if ($st.Action -eq 'aac' -and -not $S.ConvertAudio) { $why.Add('playback: dropped (A converts it to AAC instead)') }
        if ($why.Count) { foreach ($l in (TuiWrap (Safe "#$($st.Index)  $($why -join '; ')") $Inner)) { $notes.Add((TuiPaint Dim $l)) } }
    }
    if ($notes.Count) { , @($table + @('') + $notes.ToArray()) } else { , $table }
}

function Get-PlanBody([int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    $i = $S.Plan.Info
    if (-not $i.Ok) {
        $out.Add((TuiBanner Red "  $($G.Bad)  CANNOT READ THIS FILE" $Width)); $out.Add('')
        foreach ($l in (TuiWrap (ConvertTo-TuiSafeText $i.Error) $Width)) { $out.Add((TuiPaint Text $l)) }
        return , $out.ToArray()
    }
    $out.Add((Get-EngineBanner $Width))
    if ($S.Engine -in 'refused', 'unavailable' -and $S.EngineWhy) { foreach ($l in (TuiWrap (Safe "Avidemux: $($S.EngineWhy)") $Width)) { $out.Add((TuiPaint Amber $l)) } }
    $out.Add('')
    $out.Add((TuiBold Text (Safe (Format-MediaSummary $i))))
    $out.Add('')
    foreach ($l in (TuiCard "Tracks $($G.Sep) $($S.Plan.Streams.Count)" $G.List 'Violet' (Get-TrackTable ($Width - 4)) $Width)) { $out.Add($l) }
    $out.Add('')
    # What each button makes.
    $rows = [Collections.Generic.List[string]]::new()
    $rp = P $S.EngineReport 'plan'
    $same = $S.Engine -eq 'ok' -and $S.Plan.Ok -and $rp.target -ieq $S.Plan.Target
    if ($same) { $rows.Add((TuiKV 'File' (TuiPaint Text (Safe $rp.target)))) }
    elseif ($S.Engine -eq 'ok') {
        $rows.Add((TuiKV 'Verified' (TuiPaint Text (Safe $rp.target))))
    }
    if ($S.Engine -eq 'ok') {
        if (P $rp 'previous') { $rows.Add((TuiKV '' (TuiPaint Teal (Safe "a checked MP4 already exists: $($rp.previous)")))) }
        foreach ($o in @(P $rp 'orphans')) { if ($o) { $rows.Add((TuiKV '' (TuiPaint Amber (Safe "removes $($o.path) ($(Format-Size $o.size), left by an interrupted remux)")))) } }
    }
    if ($S.Plan.Ok) {
        if (-not $same) { $rows.Add((TuiKV 'Playback' (TuiPaint Text (Safe $S.Plan.Target)))) }
    } else {
        $rows.Add((TuiKV 'Playback' (TuiPaint Red (Safe "not possible: $($S.Plan.Why)"))))
    }
    $rows.Add((TuiKV 'Needs' (TuiPaint Muted "about $(Format-Size $S.Plan.NeedBytes) free  $($G.Sep)  the source is never changed")))
    foreach ($l in (TuiCard 'Output' $G.Save 'Teal' $rows.ToArray() $Width)) { $out.Add($l) }
    , $out.ToArray()
}

# ---- run and result screens -------------------------------------------------------------------------------------
function Get-Bar([int]$Percent, [int]$Width) {
    $w = [Math]::Max(10, $Width); $n = [int][Math]::Round($w * [Math]::Min(100, [Math]::Max(0, $Percent)) / 100)
    (TuiPaint Teal ($G.Bar * $n)) + (TuiPaint Slate ($G.Bar * ($w - $n)))
}

function Get-RunBody([int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    $title = if ($S.Mode -eq 'verified') { 'VERIFIED REMUX (AVIDEMUX)' } else { 'PLAYBACK REMUX (FFMPEG)' }
    $out.Add((TuiBanner Violet "  $(TuiSpinner)  $title  $($G.Sep)  $(TuiElapsed ([datetime]::Now - $S.RunStarted))" $Width))
    $out.Add('')
    $name = if ($S.Cancelling) { 'Stopping' }
    elseif ($S.Mode -eq 'playback') { @{ copy = 'Copying'; check = 'Reading the new MP4 to check it'; done = 'Done' }[$S.RunPhase] }
    elseif ($PhaseNames.ContainsKey($S.RunPhase)) { $PhaseNames[$S.RunPhase] } else { 'Starting' }
    if (-not $name) { $name = 'Working' }
    $rows = @((TuiKV 'Step' (TuiBold Text $name)), (TuiKV 'Progress' "$(Get-Bar $S.RunPercent ($Width - 26)) $(TuiPaint Text ("{0,3}%" -f $S.RunPercent))"))
    foreach ($l in (TuiCard 'Working' $G.Wand 'Violet' $rows $Width)) { $out.Add($l) }
    $out.Add('')
    $out.Add((TuiPaint Dim 'Esc stops it and removes the partial file. The source is never changed.'))
    , $out.ToArray()
}

function Get-ResultBody([int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    $r = $S.Result
    $look = switch ($r.Outcome) { 'published' { @('Green', $G.Ok, 'DONE') } 'cancelled' { @('Amber', $G.Warn, 'CANCELLED') } default { @('Red', $G.Bad, $(if ($r.Outcome -eq 'error') { 'ERROR' } else { 'FAILED' })) } }
    $out.Add((TuiBanner $look[0] "  $($look[1])  $($look[2])" $Width))
    $out.Add('')
    if ($r.Outcome -ne 'published' -and $r.Why) { foreach ($l in (TuiWrap (Safe $r.Why) $Width)) { $out.Add((TuiPaint Text $l)) }; $out.Add('') }
    $inner = $Width - 4 - 11
    $rows = foreach ($line in $r.Rows) {
        $label = $line.Substring(0, [Math]::Min(9, $line.Length)).Trim(); $value = if ($line.Length -gt 9) { $line.Substring(9) } else { '' }
        $tone = if ($label -in 'Warning', 'Left', 'Kept', 'Problem') { 'Amber' } elseif ($label -eq 'Check') { 'Green' } else { 'Text' }
        if ($label -eq 'Output' -and $value -match '[\\/]') {
            # A path: the file name, then its folder broken at the separators.
            TuiKV 'Output' (TuiBold $tone (Safe (Split-Path -Leaf $value)))
            $folder = Split-Path -Parent $value; $label = 'Folder'; $piece = ''
            foreach ($part in ($folder -split '(?<=\\)')) {
                if ($piece -and (TuiWidth ($piece + $part)) -gt $inner) { TuiKV $label (TuiPaint Muted (Safe $piece)); $label = ''; $piece = '' }
                $piece += $part
            }
            if ($piece) { TuiKV $label (TuiPaint Muted (Safe $piece)) }
            continue
        }
        foreach ($w in @(TuiWrap (Safe $value) $inner)) { TuiKV $label (TuiPaint $tone $w); $label = '' }
    }
    if (@($rows).Count) { foreach ($l in (TuiCard 'Result' $G.Check 'Teal' @($rows) $Width)) { $out.Add($l) } }
    , $out.ToArray()
}

# ---- frame ------------------------------------------------------------------------------------------------------
function Get-Chips {
    switch ($S.Screen) {
        'run' { return , @((TuiChip 'Esc' 'Stop' 'Red')) }
        'result' {
            $c = @()
            if ($S.Result.Outcome -eq 'published') { $c += TuiChip 'O' 'Open folder' 'Blue' }
            return , @($c + (TuiChip 'Q' 'Close' 'Red'))
        }
    }
    if ($S.Fatal -or -not $S.Plan -or -not $S.Plan.Info.Ok) { return , @((TuiChip 'Q' 'Quit' 'Red')) }
    $c = @((TuiChip 'Enter' 'Verified remux' 'Green' -Disabled:($S.Engine -ne 'ok')), (TuiChip 'P' 'Playback remux' 'Blue' -Disabled:(-not $S.Plan.Ok)))
    if ($S.Plan.ConvertCount) { $c += TuiChip 'A' $(if ($S.ConvertAudio) { 'Drop unsupported audio' } else { 'Convert audio to AAC' }) 'Teal' }
    , @($c + (TuiChip 'Q' 'Quit' 'Red'))
}

function Get-Screen([int]$Width, [int]$Height) {
    $name = if ($S.Source) { [IO.Path]::GetFileName($S.Source) } else { $InputFile }
    $header = @((TuiGradient "  $($G.Video)  REMUX TO MP4" $Width), (TuiFit " $(TuiBold Text (Safe $name))$(if ($S.EngineBuild) { TuiPaint Dim "  $($G.Sep)  Avidemux $($S.EngineBuild)" })" $Width), '')
    $chips = Get-Chips
    $status = if ($S.Toast -and [datetime]::Now -lt $S.ToastUntil) { TuiPaint Teal $S.Toast } else { '' }
    $w = $Width - 4
    $body = if ($S.Fatal) { , @((TuiBanner Red "  $($G.Bad)  $(Safe $S.Fatal)" $w)) }
    elseif ($S.Screen -eq 'run') { Get-RunBody $w }
    elseif ($S.Screen -eq 'result') { Get-ResultBody $w }
    elseif (-not $S.Plan) { , @('', "  $(TuiPaint Violet (TuiSpinner)) $(TuiPaint Muted 'Reading the file')") }
    else { Get-PlanBody $w }
    New-TuiFrame -Width $Width -Height $Height -Header $header -Body $body -Chips $chips -Status $status -Scroll $S.Scroll
}

# ---- keys -------------------------------------------------------------------------------------------------------
function Test-Letter([ConsoleKeyInfo]$Key, [ConsoleKey]$Letter) { $Key.Key -eq $Letter -and -not ($Key.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) }
function Test-Quit([ConsoleKeyInfo]$Key) { (Test-TuiQuitKey $Key) -or (Test-Letter $Key Q) }

function Invoke-Key([ConsoleKeyInfo]$Key) {
    $ctrlC = $Key.Key -eq 'C' -and ($Key.Modifiers -band [ConsoleModifiers]::Control)
    if ($S.Screen -eq 'run') {
        # Esc, Q and Ctrl+C all stop the remux (and clean up); the result screen follows.
        if ($Key.Key -eq 'Escape' -or (Test-Quit $Key)) { Stop-Run; Show-Toast 'Stopping...' }
        return $true
    }
    if ($S.Screen -eq 'result') {
        if ((Test-Quit $Key) -or $Key.Key -eq 'Enter') { return $false }
        if ($Key.Key -eq 'Escape') { Show-Toast 'Q closes.'; return $true }
        if ((Test-Letter $Key O) -and $S.Result.Outcome -eq 'published') { Start-Process explorer.exe "/select,`"$($S.Result.Why)`"" }
        if (Invoke-TuiScrollKey $Key $S.Scroll) { return $true }
        return $true
    }
    if ($Key.Key -eq 'Escape') { Show-Toast 'Q quits.'; return $true }
    if ((Test-Quit $Key) -or $ctrlC) { return $false }
    if (Invoke-TuiScrollKey $Key $S.Scroll) { return $true }
    if (-not $S.Plan -or -not $S.Plan.Info.Ok) { return $true }
    if ($Key.Key -eq 'Enter') { if ($S.Engine -eq 'ok') { Start-Run 'verified' } else { Show-Toast 'The verified remux is not available for this file.' }; return $true }
    if (Test-Letter $Key P) { if ($S.Plan.Ok) { Start-Run 'playback' } else { Show-Toast "Playback remux not possible: $($S.Plan.Why)" }; return $true }
    if ((Test-Letter $Key A) -and $S.Plan.ConvertCount) { $S.ConvertAudio = -not $S.ConvertAudio }
    $true
}

# ---- preview hook -----------------------------------------------------------------------------------------------
if ($PreviewScreen) {
    . Initialize-RemuxScreen
    $S.Plan = Get-PlaybackPlan $Ffprobe $S.Source
    switch ($PreviewEngine) {
        'ok' {
            $S.Engine = 'ok'; $S.EngineBuild = 'preview'
            $keep = @($S.Plan.Streams | Where-Object { $_.Type -in 'video', 'audio' } | ForEach-Object { [pscustomobject]@{ index = $_.Index } })
            $drop = @($S.Plan.Streams | Where-Object { $_.Type -notin 'video', 'audio' } | ForEach-Object { [pscustomobject]@{ index = $_.Index; why = 'not a picture or sound stream' } })
            $S.EngineReport = [pscustomobject]@{ outcome = 'plan'; plan = [pscustomobject]@{ keep = $keep; drop = $drop; hybrid = $false; target = $S.Plan.Target; needBytes = $S.Plan.NeedBytes; previous = ''; orphans = @() } }
        }
        'refused' { $S.Engine = 'refused'; $S.EngineWhy = 'Not supported yet: the Avidemux remux takes one H.264/HEVC video in AVI, MOV, M4V, TS (M2TS/MTS) or MP4.' }
        'unavailable' { $S.Engine = 'unavailable'; $S.EngineWhy = 'Avidemux is not installed.' }
        default { $S.Engine = 'plan' }
    }
    if ($PreviewScreen -eq 'run') { $S.Screen = 'run'; $S.Mode = 'playback'; $S.RunStarted = [datetime]::Now.AddSeconds(-12); $S.RunPhase = 'copy'; $S.RunPercent = 42 }
    if ($PreviewScreen -eq 'result') {
        Set-Result 'published' $S.Plan.Target @("Output   $($S.Plan.Target)", 'Size     12.3 MB', 'Check    4 tracks as planned · duration 0:03.000 · full read without errors', 'Source   unchanged')
    }
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    [Console]::Out.Write(((Get-Screen $PreviewWidth $PreviewHeight) -join "`n") + "`n")
    exit 0
}

# ---- interactive session ----------------------------------------------------------------------------------------
$failure = $null
$TestQueue = [Collections.Generic.Queue[string]]::new()
foreach ($k in $TestKeys.Split(',', [StringSplitOptions]::RemoveEmptyEntries)) { $TestQueue.Enqueue($k) }
try {
    if (-not $S.Source -or -not [IO.File]::Exists($S.Source)) { $S.Fatal = "Not a file: $InputFile"; $script:ExitCode = 3 }
    elseif (-not $Ffmpeg -or -not $Ffprobe) { $S.Fatal = 'FFmpeg and FFprobe must be on PATH.'; $script:ExitCode = 3 }
    elseif ($SerialProbe) {
        $S.Plan = Get-PlaybackPlan $Ffprobe $S.Source
        if (-not $S.Plan.Info.Ok) { $script:ExitCode = 3 }
    } else {
        # Overlap the one native probe with UI startup. Only a completed plan enables actions.
        $S.SourceFile = [IO.FileInfo]::new($S.Source)
        $S.SourceFile.Refresh()
        $S.Probe = Start-PlaybackProcess $Ffprobe (Get-MediaInfoProbeArguments $S.Source)
    }
    . Initialize-RemuxScreen
    Start-TuiSession -Title 'Remux to MP4'
    Invoke-TuiLoop -Render {
        param($w, $h)
        Get-Screen $w $h
        # Do not let the Avidemux runtime check delay the first usable playback screen.
        $S.PlanShown = $null -ne $S.Plan
    } -OnPoll {
        $changed = $false
        if (-not $S.Fatal) {
            if ($S.Probe) {
                $result = Receive-PlaybackProbe $S.Probe
                if ($result) {
                    Stop-PlaybackProcess $S.Probe
                    $S.Probe = $null
                    $S.Plan = Get-PlaybackPlan $Ffprobe $S.SourceFile -Probe $result
                    if (-not $S.Plan.Info.Ok) { $script:ExitCode = 3 }
                    $changed = $true
                }
            } elseif ($S.PlanShown -and $S.Plan.Info.Ok -and $S.Screen -eq 'plan') { if (Update-Engine) { $changed = $true } }
            if ($S.Screen -eq 'run') {
                # Animation refreshes progress. Forcing a frame every poll starves the Esc key.
                $null = Update-Run
                if ($S.Screen -ne 'run') { $changed = $true }
            }
            if ($S.Lock) { Close-IdleRemuxRuntime }
        }
        if ($S.Toast -and [datetime]::Now -ge $S.ToastUntil) { $S.Toast = $null; $changed = $true }
        if ($TestQueue.Count -and $S.Screen -eq 'plan' -and $S.Plan -and $S.Engine -in 'ok', 'refused', 'unavailable') {
            $name = $TestQueue.Dequeue()
            $k = if ($name.Length -eq 1) { [ConsoleKeyInfo]::new($name[0], [ConsoleKey][int][char]::ToUpperInvariant($name[0]), $false, $false, $false) } else { [ConsoleKeyInfo]::new([char]13, [ConsoleKey]$name, $false, $false, $false) }
            $null = Invoke-Key $k; $changed = $true
        }
        $changed
    } -Animate { $S.Screen -eq 'run' -or ($S.Screen -eq 'plan' -and $S.Engine -in 'start', 'lock', 'prepare', 'plan') } -OnKey { param($key) Invoke-Key $key }
} catch {
    $failure = $_
} finally {
    if ($S.Probe) { Stop-PlaybackProcess $S.Probe }
    if ($S.RunJob) { Stop-Run; if ($S.Mode -eq 'verified') { try { $null = Complete-RemuxEngine $S.RunJob } catch { } } }
    if ($S.EngineJob) {
        $planProcess = $S.EngineJob.Process
        try {
            if (-not $planProcess.HasExited) { $planProcess.Kill($true) }
            $planProcess.WaitForExit()
        } catch { Write-Verbose $_.Exception.Message }
        finally { $planProcess.Dispose() }
    }
    if ($S.InitJob) { Remove-Job $S.InitJob -Force -ErrorAction SilentlyContinue }
    Exit-RemuxRuntimeLock $S.Lock
    if ($S.Work -and (Test-Path -LiteralPath $S.Work)) { Remove-Item -LiteralPath $S.Work -Recurse -Force -ErrorAction SilentlyContinue }
    if ($S.Scroll) { Stop-TuiSession }
}
if ($failure) {
    Write-Host "Remux stopped: $($failure.Exception.Message)" -ForegroundColor Red
    Write-Host $failure.ScriptStackTrace -ForegroundColor DarkGray
    Write-Host 'Press any key to close...' -ForegroundColor Gray
    try { [void][Console]::ReadKey($true) } catch {}
    exit 3
}
exit $script:ExitCode
