[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InputFile,

    [switch]$PauseAtEnd,

    # Answer the plan's question with yes (automation, tests). Without it the plan waits for Y/N.
    [switch]$Yes,

    # Show the plan only; write nothing.
    [switch]$PlanOnly,

    # Overrides for tests; the defaults are John's installed Avidemux and its GUI settings.
    [string]$InstalledDir = 'C:\Program Files\avidemux_64',
    [string]$RuntimeRoot = (Join-Path $env:LOCALAPPDATA 'MediaTools\RemuxRuntime'),
    [string]$RecordStore = (Join-Path $env:APPDATA 'avidemux\QtSettings.ini'),
    [string]$BuildsJson = 'Z:\ChatGPT\Avidemux\versions\builds.json'
)
# Remux to MP4 (Media Tools): a verified copy into <name>.remux.mp4 next to the file, made by Avidemux's own remux
# (the Smart Cut box's plan, copy and packet-by-packet check). Shows the plan first; never converts, never changes or
# deletes the source. Exit code: 0 done / plan shown / declined, 1 refused or failed, 2 cancelled, 3 error.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\RemuxEngine.ps1')

$script:ExitCode = 0
function Wait-ForUserIfRequested {
    if ($PauseAtEnd) {
        Write-Host ''
        Write-Host 'Press any key to close...' -ForegroundColor Gray
        try { [void][System.Console]::ReadKey($true) } catch {}
    }
}
function Write-Line([string]$Label, [string]$Text, [ConsoleColor]$Color = 'Gray') {
    Write-Host ('{0,-8}' -f $Label) -NoNewline -ForegroundColor DarkGray
    Write-Host $Text -ForegroundColor $Color
}
function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    return '{0:N1} MB' -f ($Bytes / 1MB)
}
function Format-Stream($s) {
    $bits = @("#$($s.index) $($s.type) $($s.codec)")
    $p = $s.PSObject.Properties
    if ($p['profile'] -and $s.profile) { $bits += $s.profile }
    if ($p['width'] -and $s.width) { $bits += "$($s.width)x$($s.height)" }
    if ($p['sample_rate'] -and $s.sample_rate) { $bits += "$($s.sample_rate) Hz" }
    if ($p['channels'] -and $s.channels) { $bits += "$($s.channels) ch" }
    if ($p['language'] -and $s.language) { $bits += "[$($s.language)]" }
    if ($p['title'] -and $s.title) { $bits += "`"$($s.title)`"" }
    $text = $bits -join ', '
    if ($p['why'] -and $s.why) { $text += " - $($s.why)" }
    return $text
}
function Stop-WithError([string]$Message, [int]$Code = 3) {
    Write-Host ''
    Write-Host "ERROR: $Message" -ForegroundColor Red
    $script:ExitCode = $Code
}

$script:Lock = $null
$script:Work = $null
function Invoke-RemuxMain {
    $source = (Resolve-Path -LiteralPath $InputFile -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Not a file: $source" }
    Write-Host 'Remux to MP4 (verified copy by Avidemux)' -ForegroundColor Cyan
    Write-Line 'File' $source White

    # One remux at a time through the private engine copy (its settings folder is shared).
    $script:Lock = Enter-RemuxRuntimeLock 0
    if (-not $script:Lock) {
        Write-Host 'Waiting for another remux to finish...' -ForegroundColor Yellow
        $script:Lock = Enter-RemuxRuntimeLock -1
    }
    $rt = Initialize-RemuxRuntime -InstalledDir $InstalledDir -RuntimeRoot $RuntimeRoot -BuildsJson $BuildsJson -OnStatus { param($m) Write-Host $m -ForegroundColor Yellow }
    if ($rt.Problem) { Stop-WithError $rt.Problem 3; return }
    Write-Line 'Engine' "Avidemux $($rt.Build) (checked against its published files)"
    $store = if ((Test-Path -LiteralPath (Split-Path -Parent $RecordStore))) { $RecordStore } else { $null }
    $script:Work = $work = Join-Path ([IO.Path]::GetTempPath()) ('MediaTools-Remux-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $work | Out-Null

    Write-Host 'Reading the file...' -ForegroundColor DarkGray
    $plan = Invoke-RemuxEngine -Runtime $rt -Mode plan -File $source -WorkDir $work -RecordStore $store
    $r = $plan.Report
    if (-not $r) { Stop-WithError $plan.Problem 3; Write-Host "Diagnostics kept in $work" -ForegroundColor DarkGray; $script:Work = $null; return }
    if ($r.outcome -eq 'error') { Stop-WithError $r.why 3; return }
    $props = $r.PSObject.Properties
    if ($props['container'] -and $r.container) {
        $what = "$($r.container)"
        if ($props['misnamed'] -and $r.misnamed) { $what += " (named .$($r.misnamed))" }
        Write-Line 'Format' $what
    }
    if ($props['plan'] -and $r.plan) {
        foreach ($s in @($r.plan.keep)) { Write-Line 'Keep' (Format-Stream $s) Green }
        foreach ($s in @($r.plan.drop)) { Write-Line 'Drop' (Format-Stream $s) Yellow }
        Write-Line 'Method' $(if ($r.plan.hybrid) { "B-frame AVI: picture through Avidemux's own Copy (rebuilt picture times), sound copied unchanged" } else { 'Stream copy: picture and sound unchanged' })
    }
    if ($r.outcome -eq 'refused') {
        Write-Host ''
        Write-Host "Not remuxed: $($r.why)" -ForegroundColor Yellow
        Write-Host 'Nothing was written.' -ForegroundColor Gray
        $script:ExitCode = 1
        return
    }
    if ($props['onRequest'] -and $r.onRequest) { Write-Line 'Note' 'Optional: Avidemux reads this file as it is. The remux makes a clean MP4 copy, checked packet by packet.' DarkCyan }
    foreach ($o in @($r.plan.orphans)) { if ($o) { Write-Line 'Remove' ("{0} ({1}, left by an interrupted remux)" -f $o.path, (Format-Size $o.size)) Yellow } }
    if ($r.plan.previous) { Write-Line 'Exists' "A checked MP4 of this file already exists: $($r.plan.previous)" DarkCyan }
    Write-Line 'Output' ("{0}   (needs about {1} free)" -f $r.plan.target, (Format-Size $r.plan.needBytes)) White
    if ($PlanOnly) { Write-Host ''; Write-Host 'Plan only: nothing was written.' -ForegroundColor Gray; return }

    if (-not $Yes) {
        Write-Host ''
        Write-Host 'Remux now? [Y/N] ' -NoNewline -ForegroundColor Cyan
        $answer = $null
        while ($answer -notin 'Y', 'N') { $answer = ([string][Console]::ReadKey($true).KeyChar).ToUpperInvariant() }
        Write-Host $answer
        if ($answer -ne 'Y') { Write-Host 'Nothing was written.' -ForegroundColor Gray; return }
    }

    Write-Host ''
    Write-Host 'Ctrl+C stops the remux and removes the partial file.' -ForegroundColor DarkGray
    $names = @{ open = 'Opening'; probe = 'Reading'; picture = 'Copying the picture (Avidemux)'; copy = 'Copying'; check = 'Checking every packet'; cancelling = 'Stopping' }
    $script:Cancel = $false
    $treat = $null
    try { $treat = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch {}
    $onProgress = {
        param($phase, $percent)
        if ($names.ContainsKey($phase)) { Write-Host ("`r{0,-40} {1,3}%" -f $names[$phase], $percent) -NoNewline -ForegroundColor Cyan }
    }
    $shouldCancel = {
        try {
            while ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'C' -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { $script:Cancel = $true }
            }
        } catch {}
        return $script:Cancel
    }
    try {
        $run = Invoke-RemuxEngine -Runtime $rt -Mode run -File $source -WorkDir $work -RecordStore $store -Expect $r.bind -OnProgress $onProgress -ShouldCancel $shouldCancel
    } finally {
        if ($null -ne $treat) { try { [Console]::TreatControlCAsInput = $treat } catch {} }
    }
    Write-Host ''
    $o = $run.Report
    if (-not $o) {
        Stop-WithError $run.Problem 3
        if (Test-Path -LiteralPath $r.plan.target) { Write-Host "An MP4 may have been made, but its check result is unknown: $($r.plan.target)" -ForegroundColor Yellow }
        foreach ($f in $run.Leftovers) { Write-Host "Left behind (remove it if you do not need it): $f" -ForegroundColor Yellow }
        Write-Host "Diagnostics kept in $work" -ForegroundColor DarkGray; $script:Work = $null
        return
    }
    # Everything the engine could not clean or keep as asked, shown whatever the outcome.
    $notes = @()
    if ($o.PSObject.Properties['problem'] -and $o.problem) { $notes += "Problem: $($o.problem)" }
    if ($o.PSObject.Properties['orphansKept'] -and $o.orphansKept) { $notes += 'Could not remove: ' + ((@($o.orphansKept)) -join '; ') }
    if ($o.PSObject.Properties['leftover'] -and $o.leftover) { $notes += "Could not remove: $($o.leftover)" }
    $op = $o.PSObject.Properties
    switch ($o.outcome) {
        'published' {
            $size = (Get-Item -LiteralPath $o.output).Length
            Write-Host ''
            Write-Host "DONE: $($o.output)" -ForegroundColor Green
            Write-Line 'Size' (Format-Size $size)
            Write-Line 'Check' 'Every packet matches the original: content, times and settings.' Green
            if ($op['gapsKept'] -and $o.gapsKept -gt 0) { Write-Line 'Note' "$($o.gapsKept) gap(s) of the original are kept (lost packets in the source, not a new problem)." DarkCyan }
            if ($op['warning'] -and $o.warning) { Write-Line 'Warning' $o.warning Yellow }
            if ($op['orphansRemoved'] -and $o.orphansRemoved) { Write-Line 'Removed' ((@($o.orphansRemoved)) -join '; ') }
            if ($op['recordSaved'] -and -not $o.recordSaved) { Write-Line 'Warning' 'The MP4 is checked, but Avidemux could not record it (it will not show "MP4 copy exists").' Yellow }
            foreach ($n in $notes) { Write-Line 'Warning' $n Yellow }
            Write-Line 'Source' 'Unchanged.'
        }
        'cancelled' {
            Write-Host "Cancelled: $($o.why)" -ForegroundColor Yellow
            foreach ($n in $notes) { Write-Host $n -ForegroundColor Yellow }
            Write-Host $(if ($notes) { 'The original is untouched.' } else { 'Nothing was left behind; the original is untouched.' }) -ForegroundColor Gray
            $script:ExitCode = 2
        }
        default {
            Write-Host "FAILED: $($o.why)" -ForegroundColor Red
            foreach ($n in $notes) { Write-Host $n -ForegroundColor Yellow }
            Write-Host $(if ($notes) { 'The original is untouched.' } else { 'The partial MP4 was removed; the original is untouched.' }) -ForegroundColor Gray
            if ($op['report'] -and $o.report) { $o.report | Set-Content -LiteralPath (Join-Path $work 'remux-report.txt'); Write-Host "Details: $(Join-Path $work 'remux-report.txt')" -ForegroundColor DarkGray; $script:Work = $null }
            $script:ExitCode = 1
        }
    }
}

try { Invoke-RemuxMain }
catch { Stop-WithError $_.Exception.Message 3 }
finally {
    Exit-RemuxRuntimeLock $script:Lock
    if ($script:Work -and (Test-Path -LiteralPath $script:Work)) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    Wait-ForUserIfRequested
}
exit $script:ExitCode
