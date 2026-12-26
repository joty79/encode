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

# The one-at-a-time lock of the runtime (its settings folder is shared): $null when not taken within $TimeoutMs.
function Enter-RemuxRuntimeLock([int]$TimeoutMs) {
    $m = [System.Threading.Mutex]::new($false, $script:RemuxRuntimeMutexName)
    try { if ($m.WaitOne($TimeoutMs)) { return $m } }
    catch [System.Threading.AbandonedMutexException] { return $m }   # its holder died: ours now
    $m.Dispose(); return $null
}
function Exit-RemuxRuntimeLock($Mutex) { if ($Mutex) { try { $Mutex.ReleaseMutex() } catch {}; $Mutex.Dispose() } }

function Get-RemuxHashLimit([string]$InstalledDir, [string]$RuntimeRoot) {
    $storage = [IO.Path]::Combine($PSScriptRoot, '..\..\lib\MediaStorage.ps1')
    if (-not [IO.File]::Exists($storage) -or [Environment]::ProcessorCount -lt 4) { return 1 }
    . $storage
    $roots = @(foreach ($dir in $InstalledDir, $RuntimeRoot) { [IO.Path]::GetPathRoot($dir) })
    $map = Get-MediaStorageMap -Roots $roots
    foreach ($rootPath in $roots) {
        if (-not $rootPath -or -not $map[$rootPath]['Nvme']) { return 1 }
    }
    return 4
}

# Relative path (lower case, '/') -> SHA-256 of every payload file; and its digest as versions\Payload.ps1 computes it
# (the "payload_digest" of a published build in builds.json).
function Get-RemuxInventory([string]$Dir, [ValidateRange(1,4)][int]$Workers = 1) {
    $inv = @{}
    $files = @(Get-RemuxPackageFiles $Dir)
    if ($Workers -gt 1 -and $files.Count -gt 1) {
        # Start large binaries first. Each worker returns independent hashes,
        # leaving path normalization and the ordered digest on the calling thread.
        $queue = [Collections.Concurrent.ConcurrentQueue[object]]::new()
        foreach ($f in ($files | Sort-Object { $_.Item.Length } -Descending)) { $queue.Enqueue($f) }
        $rows = @(1..$Workers | ForEach-Object -ThrottleLimit $Workers -Parallel {
            $work = $using:queue
            $file = $null
            while ($work.TryDequeue([ref]$file)) {
                $hash = Get-FileHash -LiteralPath $file.Item.FullName -Algorithm SHA256 -ErrorAction Stop
                @{ Rel = $file.Rel; Hash = $hash.Hash }
            }
        })
        if ($rows.Count -ne $files.Count) { throw 'Incomplete remux payload inventory.' }
    } else {
        $rows = @(foreach ($f in $files) {
            $hash = Get-FileHash -LiteralPath $f.Item.FullName -Algorithm SHA256 -ErrorAction Stop
            @{ Rel = $f.Rel; Hash = $hash.Hash }
        })
    }
    foreach ($row in $rows) {
        $key = ($row.Rel -replace '\\', '/').ToLowerInvariant()
        $inv.Add($key, $row.Hash.ToLowerInvariant())
    }
    return $inv
}
function Get-RemuxInventoryDigest([hashtable]$Inv) {
    [string[]]$keys = @($Inv.Keys); [Array]::Sort($keys, [StringComparer]::Ordinal)
    $text = -join ($keys | ForEach-Object { "$_`t$($Inv[$_])`n" })
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
}
function Test-RemuxInventoryEqual([hashtable]$A, [hashtable]$B) {
    if ($A.Count -ne $B.Count) { return $false }
    foreach ($k in $A.Keys) { if (-not $B.ContainsKey($k) -or $B[$k] -ne $A[$k]) { return $false } }
    return $true
}

# A private, checked copy of the installed Avidemux. Returns @{ Dir; Exe; ExeSha; Build; Created; Problem }.
# Every use: the installed folder is hashed file by file and must be exactly the published build its avidemux.exe names in
# builds.json (payload_digest); the runtime is hashed too and must equal it, otherwise it is copied again.
function Initialize-RemuxRuntime {
    param([Parameter(Mandatory)][string]$InstalledDir, [Parameter(Mandatory)][string]$RuntimeRoot, [Parameter(Mandatory)][string]$BuildsJson,
          [scriptblock]$OnStatus)
    $result = @{ Dir = $null; Exe = $null; ExeSha = $null; Build = $null; Created = $false; Problem = $null }
    $installedExe = Join-Path $InstalledDir 'avidemux.exe'
    if (-not (Test-Path -LiteralPath $installedExe -PathType Leaf)) { $result.Problem = "Avidemux is not installed in $InstalledDir."; return $result }
    if (-not (Test-RemuxEngineCapable $installedExe)) {
        $result.Problem = "The installed Avidemux ($InstalledDir) has no headless remux yet. Install a build that has it (Time Machine)."
        return $result
    }
    $workers = Get-RemuxHashLimit $InstalledDir $RuntimeRoot
    $installed = Get-RemuxInventory $InstalledDir $workers
    $exeSha = $installed['avidemux.exe']
    foreach ($f in 'ffmpeg.exe', 'ffprobe.exe') { if (-not $installed.ContainsKey($f)) { $result.Problem = "$f is missing in $InstalledDir."; return $result } }
    # The installed folder must be a published build, byte for byte.
    if (-not (Test-Path -LiteralPath $BuildsJson)) { $result.Problem = "The build list is not reachable ($BuildsJson), so the installed Avidemux cannot be checked."; return $result }
    # Matched by exe hash AND payload digest: helper-only builds share an avidemux.exe but not their payload.
    $digest = Get-RemuxInventoryDigest $installed
    $sameExe = @((Get-Content -Raw -LiteralPath $BuildsJson | ConvertFrom-Json).builds | Where-Object { $_.PSObject.Properties['sha256'] -and $_.sha256 -and $_.sha256.ToLowerInvariant() -eq $exeSha })
    if (-not $sameExe) { $result.Problem = "The installed avidemux.exe ($($exeSha.Substring(0, 12))) is not a published build in $BuildsJson."; return $result }
    $entry = $sameExe | Where-Object { $_.PSObject.Properties['payload_digest'] -and $_.payload_digest -eq $digest } | Select-Object -Last 1
    if (-not $entry) {
        $result.Problem = "The installed Avidemux folder differs from every published build with this avidemux.exe ($((@($sameExe | ForEach-Object id)) -join ', ')), so it is not used."
        return $result
    }
    $result.Build = $entry.id
    $dir = Join-Path $RuntimeRoot $exeSha.Substring(0, 16)
    $manifestPath = Join-Path $dir 'runtime-manifest.json'
    $valid = $false
    if (Test-Path -LiteralPath $manifestPath) {
        try {
            $m = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json -AsHashtable
            $valid = $m.version -eq 2 -and $m.digest -eq $digest -and (Test-RemuxInventoryEqual $installed $m.files) -and
                (Test-RemuxInventoryEqual $installed (Get-RemuxInventory $dir $workers))
        } catch { $valid = $false }
    }
    if (-not $valid) {
        if ($OnStatus) { & $OnStatus 'Preparing the remux engine (a private copy of the installed Avidemux, once per build)...' }
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        foreach ($f in Get-RemuxPackageFiles $InstalledDir) {
            $target = Join-Path $dir $f.Rel
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -LiteralPath $f.Item.FullName -Destination $target
        }
        if (-not (Test-RemuxInventoryEqual $installed (Get-RemuxInventory $dir $workers))) {
            $result.Problem = 'The private copy of Avidemux does not match the installed folder (it changed while it was copied?).'
            return $result
        }
        @{ version = 2; build = $entry.id; installedDir = $InstalledDir; digest = $digest; created = (Get-Date).ToString('o'); files = $installed } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding utf8
        $result.Created = $true
    }
    # Copies made for earlier builds, or left half-made by an interrupted copy, are never used again (about 700 MB
    # each): remove them. Only our own folders are touched (16 hex characters, with our manifest or an avidemux.exe),
    # and the caller holds the runtime lock, so no other remux is using one.
    foreach ($old in @(Get-ChildItem -LiteralPath $RuntimeRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($old.FullName -ieq $dir -or $old.Name -notmatch '^[0-9a-f]{16}$') { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $old.FullName 'runtime-manifest.json')) -and -not (Test-Path -LiteralPath (Join-Path $old.FullName 'avidemux.exe'))) { continue }
        try { Remove-Item -LiteralPath $old.FullName -Recurse -Force } catch { }
    }
    # Fresh portable settings for every run: nothing of an earlier run (prefs, recent files, projects) carries over.
    $settings = Join-Path $dir 'settings'
    if (Test-Path -LiteralPath $settings) { Remove-Item -LiteralPath $settings -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $settings | Out-Null
    $result.Dir = $dir; $result.Exe = Join-Path $dir 'avidemux.exe'; $result.ExeSha = $exeSha
    return $result
}

# One engine request, in three steps so an interactive caller stays responsive:
#   Start-RemuxEngine -> job; Update-RemuxEngine $job (poll: returns $true while running, sets Phase/Percent);
#   Request-RemuxEngineCancel $job; Complete-RemuxEngine $job -> @{ ExitCode; Report; Problem; Leftovers; WorkDir }.
# Invoke-RemuxEngine runs the three in a loop (callbacks: $OnProgress (phase, percent); $ShouldCancel polled).
function Start-RemuxEngine {
    param(
        [Parameter(Mandatory)][hashtable]$Runtime,
        [Parameter(Mandatory)][ValidateSet('plan', 'run')][string]$Mode,
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string]$WorkDir,
        $Expect,
        [string]$RecordStore,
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
    $null = $p.StandardOutput.ReadToEndAsync()
    @{ Id = $id; Dir = $dir; Request = $req; File = $File; Process = $p; ErrTask = $p.StandardError.ReadToEndAsync(); Started = $started
        StartTimeoutSeconds = $StartTimeoutSeconds; Last = ''; Phase = ''; Percent = 0; CancelSent = $false; Problem = $null }
}

function Update-RemuxEngine([hashtable]$Job) {
    if ($Job.Process.HasExited) { return $false }
    $line = $null
    try { $line = [IO.File]::ReadAllText($Job.Request.progress).Trim() } catch {}
    if ($line -and $line -ne $Job.Last) {
        $Job.Last = $line
        $parts = $line -split ' '
        $Job.Phase = $parts[0]; $Job.Percent = [int]($parts[1] ?? 0)
    }
    if (-not $Job.Last -and ((Get-Date) - $Job.Started).TotalSeconds -gt $Job.StartTimeoutSeconds) {
        $Job.Problem = 'Avidemux did not start the remux (no answer). It was stopped.'
        try { $Job.Process.Kill($true) } catch {}
        return $false
    }
    $true
}

function Request-RemuxEngineCancel([hashtable]$Job) {
    if (-not $Job.CancelSent) { New-Item -ItemType File -Path $Job.Request.cancel -Force | Out-Null; $Job.CancelSent = $true }
}

function Complete-RemuxEngine([hashtable]$Job) {
    $p = $Job.Process; $req = $Job.Request; $id = $Job.Id; $problem = $Job.Problem
    $p.WaitForExit()
    $report = $null
    if (Test-Path -LiteralPath $req.out) {
        try { $report = Get-Content -Raw -LiteralPath $req.out | ConvertFrom-Json } catch { $problem = "The engine's report could not be read: $($_.Exception.Message)" }
        if ($report -and $report.id -ne $id) { $report = $null; $problem = 'The report belongs to another request.' }
        if ($report) {
            $expected = @{ plan = 0; published = 0; refused = 1; failed = 1; cancelled = 2; error = 3 }
            $o = if ($report.PSObject.Properties['outcome']) { [string]$report.outcome } else { '' }
            if ($report.version -ne 1 -or -not $expected.ContainsKey($o)) { $problem = "The engine's report is not one this script reads (version $($report.version), outcome '$o')."; $report = $null }
            elseif ($expected[$o] -ne $p.ExitCode) { $problem = "The engine said '$o' but exited with code $($p.ExitCode); its result is not trusted."; $report = $null }
        }
    }
    if (-not $report -and -not $problem) {
        $why = ($Job.ErrTask.Result -split "`n" | Where-Object { $_ -match 'remuxCli' } | Select-Object -First 1)
        $problem = "Avidemux ended without a report (exit code $($p.ExitCode))." + $(if ($why) { " $($why.Trim())" } else { '' })
    }
    # Without a report nothing says what was left: temporary files of this source made since the start.
    $leftovers = @()
    if (-not $report) {
        $src = Get-Item -LiteralPath $Job.File
        $leftovers = @(Get-ChildItem -LiteralPath $src.DirectoryName -Filter "$($src.Name).smartcut-tmp-*" -File -ErrorAction SilentlyContinue |
            Where-Object { $_.CreationTime -ge $Job.Started.AddSeconds(-2) } | ForEach-Object FullName)
    }
    return @{ ExitCode = $p.ExitCode; Report = $report; Problem = $problem; Leftovers = $leftovers; WorkDir = $Job.Dir }
}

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
    $job = Start-RemuxEngine -Runtime $Runtime -Mode $Mode -File $File -WorkDir $WorkDir -Expect $Expect -RecordStore $RecordStore -StartTimeoutSeconds $StartTimeoutSeconds
    $shown = ''
    while (Update-RemuxEngine $job) {
        [void]$job.Process.WaitForExit(100)
        if ($OnProgress -and $job.Last -and $job.Last -ne $shown) { $shown = $job.Last; & $OnProgress $job.Phase $job.Percent }
        if ($ShouldCancel -and (& $ShouldCancel)) { Request-RemuxEngineCancel $job }
    }
    return Complete-RemuxEngine $job
}
