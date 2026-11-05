# Remux to MP4: the engine side of the dispatcher (no console UI here). Dot-sourced by Video\Remux-ToMp4.ps1.
#
# The engine is Avidemux's own headless remux (Q_smartCutRemuxCli.h, request/report version 1): the same plan, copy and
# packet-by-packet check as the Smart Cut box. It runs from a private copy of the installed Avidemux ("runtime") with
# portable settings, so Avidemux's own settings writes stay there; only the "MP4 copy exists" record goes to the GUI's
# QtSettings.ini. Plan: docs\Remux-To-MP4-Plan.md.
Set-StrictMode -Version Latest

$script:RemuxRuntimeMutexName = 'Local\MediaTools-RemuxRuntime'

function Test-RemuxPayloadExcluded([string]$Rel) {
    # As Avidemux's package payload (versions\Payload.ps1): no settings, no uninstaller, no analyzer, no runtime manifest.
    $parts = $Rel -split '[\\/]'
    $name = $parts[-1]
    return ($parts[0] -ieq 'settings') -or ($parts.Count -eq 1 -and $name -match '^(?i)unins.*\.(exe|dat)$') -or
        ($name -ieq 'avidemux_smartcut_analyze.exe') -or ($name -ieq 'runtime-manifest.json')
}

function Get-RemuxFileSha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

function Get-RemuxPackageFiles([string]$Dir) {
    $root = (Resolve-Path -LiteralPath $Dir).Path.TrimEnd('\')
    Get-ChildItem -LiteralPath $root -Recurse -File -Attributes !ReparsePoint | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length + 1)
        if (-not (Test-RemuxPayloadExcluded $rel)) { [pscustomobject]@{ Rel = $rel; Item = $_ } }
    }
}

# True when this avidemux.exe has the headless remux (an older build would open an invisible window and never answer).
function Test-RemuxEngineCapable([string]$Exe) {
    $bytes = [IO.File]::ReadAllBytes($Exe)
    return [Text.Encoding]::Latin1.GetString($bytes).Contains('ADM_REMUX_CLI')
}

function Get-RemuxBuildName([string]$ExeSha, [string]$BuildsJson) {
    try {
        if (-not $BuildsJson -or -not (Test-Path -LiteralPath $BuildsJson)) { return $null }
        $b = (Get-Content -Raw -LiteralPath $BuildsJson | ConvertFrom-Json).builds | Where-Object { $_.sha256 -and $_.sha256.ToLowerInvariant() -eq $ExeSha } | Select-Object -Last 1
        if ($b) { return $b.id }
    } catch {}
    return $null
}

# The one-at-a-time lock of the runtime (its settings folder is shared): $null when not taken within $TimeoutMs.
function Enter-RemuxRuntimeLock([int]$TimeoutMs) {
    $m = [System.Threading.Mutex]::new($false, $script:RemuxRuntimeMutexName)
    try { if ($m.WaitOne($TimeoutMs)) { return $m } }
    catch [System.Threading.AbandonedMutexException] { return $m }   # its holder died: ours now
    $m.Dispose(); return $null
}
function Exit-RemuxRuntimeLock($Mutex) { if ($Mutex) { try { $Mutex.ReleaseMutex() } catch {}; $Mutex.Dispose() } }

# A private, checked copy of the installed Avidemux. Returns @{ Dir; Exe; ExeSha; Created; Problem }.
# Valid when every payload file of the installed folder has the size and time recorded in its manifest, the runtime has
# exactly those files with those sizes, and both avidemux.exe hash as recorded. Otherwise it is rebuilt: copied, then
# every file hashed on both sides.
function Initialize-RemuxRuntime {
    param([Parameter(Mandatory)][string]$InstalledDir, [Parameter(Mandatory)][string]$RuntimeRoot, [scriptblock]$OnStatus)
    $result = @{ Dir = $null; Exe = $null; ExeSha = $null; Created = $false; Problem = $null }
    $installedExe = Join-Path $InstalledDir 'avidemux.exe'
    if (-not (Test-Path -LiteralPath $installedExe -PathType Leaf)) { $result.Problem = "Avidemux is not installed in $InstalledDir."; return $result }
    if (-not (Test-RemuxEngineCapable $installedExe)) {
        $result.Problem = "The installed Avidemux ($InstalledDir) has no headless remux yet. Install a build that has it (Time Machine)."
        return $result
    }
    $exeSha = Get-RemuxFileSha $installedExe
    $dir = Join-Path $RuntimeRoot $exeSha.Substring(0, 16)
    $manifestPath = Join-Path $dir 'runtime-manifest.json'
    $installed = @(Get-RemuxPackageFiles $InstalledDir)
    foreach ($f in 'ffmpeg.exe', 'ffprobe.exe') {
        if (-not ($installed | Where-Object Rel -ieq $f)) { $result.Problem = "$f is missing in $InstalledDir."; return $result }
    }
    $valid = $false
    if (Test-Path -LiteralPath $manifestPath) {
        try {
            $m = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json -AsHashtable
            $valid = $m.version -eq 1 -and $m.exeSha256 -eq $exeSha -and $m.files.Count -eq $installed.Count
            if ($valid) {
                foreach ($f in $installed) {
                    $e = $m.files[$f.Rel.ToLowerInvariant()]
                    $r = Join-Path $dir $f.Rel
                    if (-not $e -or $e.size -ne $f.Item.Length -or $e.mtime -ne $f.Item.LastWriteTimeUtc.Ticks -or
                        -not (Test-Path -LiteralPath $r -PathType Leaf) -or (Get-Item -LiteralPath $r).Length -ne $f.Item.Length) { $valid = $false; break }
                }
            }
            if ($valid) {
                $runtimeFiles = @(Get-RemuxPackageFiles $dir)
                $valid = $runtimeFiles.Count -eq $installed.Count -and (Get-RemuxFileSha (Join-Path $dir 'avidemux.exe')) -eq $exeSha
            }
        } catch { $valid = $false }
    }
    if (-not $valid) {
        if ($OnStatus) { & $OnStatus 'Preparing the remux engine (a private copy of the installed Avidemux, once per build)...' }
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $files = [ordered]@{}
        foreach ($f in $installed) {
            $target = Join-Path $dir $f.Rel
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -LiteralPath $f.Item.FullName -Destination $target
            $a = Get-RemuxFileSha $f.Item.FullName; $b = Get-RemuxFileSha $target
            if ($a -ne $b) { $result.Problem = "The copy of $($f.Rel) differs from the installed file."; return $result }
            $files[$f.Rel.ToLowerInvariant()] = @{ size = $f.Item.Length; mtime = $f.Item.LastWriteTimeUtc.Ticks; sha256 = $a }
        }
        if ($files['avidemux.exe'].sha256 -ne $exeSha) { $result.Problem = 'The installed avidemux.exe changed while it was copied.'; return $result }
        @{ version = 1; installedDir = $InstalledDir; exeSha256 = $exeSha; created = (Get-Date).ToString('o'); files = $files } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding utf8
        $result.Created = $true
    }
    # Fresh portable settings for every run: nothing of an earlier run (prefs, recent files, projects) carries over.
    $settings = Join-Path $dir 'settings'
    if (Test-Path -LiteralPath $settings) { Remove-Item -LiteralPath $settings -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $settings | Out-Null
    $result.Dir = $dir; $result.Exe = Join-Path $dir 'avidemux.exe'; $result.ExeSha = $exeSha
    return $result
}

# One engine request. Returns @{ ExitCode; Report; Problem; Leftovers }. $OnProgress gets (phase, percent);
# $ShouldCancel is polled and, once true, the engine is asked to stop (it reports "cancelled").
function Invoke-RemuxEngine {
    param(
        [Parameter(Mandatory)][hashtable]$Runtime,
        [Parameter(Mandatory)][ValidateSet('plan', 'run')][string]$Mode,
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string]$WorkDir,
        $Expect,
        [string]$RecordStore,
        [scriptblock]$OnProgress,
        [scriptblock]$ShouldCancel,
        [int]$StartTimeoutSeconds = 120
    )
    $id = [guid]::NewGuid().ToString()
    $dir = Join-Path $WorkDir "$Mode-$id"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $req = [ordered]@{ version = 1; id = $id; mode = $Mode; file = $File; out = (Join-Path $dir 'report.json')
        progress = (Join-Path $dir 'progress.txt'); cancel = (Join-Path $dir 'cancel.flag'); parentPid = $PID }
    if ($RecordStore) { $req.recordStore = $RecordStore }
    if ($Mode -eq 'run') { $req.expect = $Expect }
    $reqPath = Join-Path $dir 'request.json'
    $req | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reqPath -Encoding utf8
    $psi = [System.Diagnostics.ProcessStartInfo]::new($Runtime.Exe, '--portable')
    $psi.WorkingDirectory = $Runtime.Dir; $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
    $psi.Environment['QT_QPA_PLATFORM'] = 'offscreen'
    $psi.Environment['QT_QPA_FONTDIR'] = Join-Path $env:WINDIR 'Fonts'
    $psi.Environment['ADM_REMUX_CLI'] = $reqPath
    $started = Get-Date
    $p = [System.Diagnostics.Process]::Start($psi)
    $null = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
    $last = ''; $cancelSent = $false; $problem = $null
    while (-not $p.HasExited) {
        Start-Sleep -Milliseconds 100
        $line = $null
        try { $line = [IO.File]::ReadAllText($req.progress).Trim() } catch {}
        if ($line -and $line -ne $last) {
            $last = $line
            $parts = $line -split ' '
            if ($OnProgress) { & $OnProgress $parts[0] ([int]($parts[1] ?? 0)) }
        }
        if (-not $cancelSent -and $ShouldCancel -and (& $ShouldCancel)) { New-Item -ItemType File -Path $req.cancel -Force | Out-Null; $cancelSent = $true }
        if (-not $last -and ((Get-Date) - $started).TotalSeconds -gt $StartTimeoutSeconds) {
            $problem = 'Avidemux did not start the remux (no answer). It was stopped.'
            try { $p.Kill($true) } catch {}
            break
        }
    }
    $p.WaitForExit()
    $report = $null
    if (Test-Path -LiteralPath $req.out) {
        try { $report = Get-Content -Raw -LiteralPath $req.out | ConvertFrom-Json } catch { $problem = "The engine's report could not be read: $($_.Exception.Message)" }
        if ($report -and $report.id -ne $id) { $report = $null; $problem = 'The report belongs to another request.' }
    }
    if (-not $report -and -not $problem) {
        $why = ($errTask.Result -split "`n" | Where-Object { $_ -match 'remuxCli' } | Select-Object -First 1)
        $problem = "Avidemux ended without a report (exit code $($p.ExitCode))." + $(if ($why) { " $($why.Trim())" } else { '' })
    }
    # Without a report nothing says what was left: temporary files of this source made since the start.
    $leftovers = @()
    if (-not $report) {
        $src = Get-Item -LiteralPath $File
        $leftovers = @(Get-ChildItem -LiteralPath $src.DirectoryName -Filter "$($src.BaseName).smartcut-tmp-*" -File -ErrorAction SilentlyContinue |
            Where-Object { $_.CreationTime -ge $started.AddSeconds(-2) } | ForEach-Object FullName)
    }
    return @{ ExitCode = $p.ExitCode; Report = $report; Problem = $problem; Leftovers = $leftovers; WorkDir = $dir }
}
