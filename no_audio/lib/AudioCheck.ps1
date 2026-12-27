# Data layer for Check Audio (Move-NoAudio.ps1): find videos, read their streams with ffprobe,
# sort each file into Audio / NoAudio / Error, and move a no-audio file safely.
# No UI here, so the tests and the non-interactive mode use the same rules as the screen.

$script:AudioCheckExtensions = @('.mp4', '.m4v', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.ts', '.m2ts', '.mts', '.mpg', '.mpeg', '.vob')
$script:AudioCheckFolderName = 'no_audio'

function Resolve-AudioCheckDirectory([string]$TargetDirectory) {
    # Explorer's "%V" for a drive root can arrive as D:".
    $target = $TargetDirectory.Trim().TrimEnd('"')
    if ($target -match '^[A-Za-z]:$') { $target += '\' }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($target)
}

# Video files directly inside $Folder (not recursive, like the original tool), sorted by name.
function Get-AudioCheckFiles([string]$Folder) {
    $files = foreach ($file in [IO.DirectoryInfo]::new($Folder).EnumerateFiles()) {
        if ($file.Extension -in $script:AudioCheckExtensions) { $file }
    }
    , @($files | Sort-Object Name)
}

function Get-AudioCheckProbePath {
    $probe = Get-Command ffprobe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($probe) { $probe.Source }
}

<#
    How many ffprobe to run at once for files in $Folder. Measured 2026-11-16 (120 files, NVMe,
    16 threads): 3 at a time 3.2 s, 8 1.5 s, 12 1.1 s, 16 1.0 s. An HDD keeps 3 (parallel reads
    make its head seek); an unknown drive (network, failed lookup) gets 4.
#>
function Get-AudioCheckParallelCount([string]$Folder, [int]$FileCount = [int]::MaxValue, [int]$Jobs = 0) {
    if ($Jobs -gt 0) { return @{ Count = [Math]::Min($Jobs, $FileCount); Drive = 'set by -Jobs' } }
    $ssd = [Math]::Max(2, [Math]::Min(12, [Environment]::ProcessorCount))
    # Below every drive's ceiling, querying the storage provider cannot
    # change the decision and can cost more than checking the files.
    if ($FileCount -le [Math]::Min(3, $ssd)) { return @{ Count = $FileCount; Drive = 'file count' } }
    $ssd = [Math]::Min($ssd, $FileCount)
    $fallback = [Math]::Min(4, $FileCount)
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Folder))
        if ($root -notmatch '^([A-Za-z]):\\$') { return @{ Count = $fallback; Drive = 'network' } }
        $storage = [IO.Path]::Combine($PSScriptRoot, '..\..\lib\MediaStorage.ps1')
        if ([IO.File]::Exists($storage)) {
            . $storage
            $kind = (Get-MediaStorageMap -Roots @($root))[$root].Kind
        } else {
            # Standalone copies without the shared storage library.
            $part = Get-Partition -DriveLetter $Matches[1] -ErrorAction Stop
            $disk = Get-PhysicalDisk -ErrorAction Stop | Where-Object DeviceId -eq ([string]$part.DiskNumber) | Select-Object -First 1
            $kind = [string]$disk.MediaType
        }
        switch ($kind) {
            'SSD' { return @{ Count = $ssd; Drive = 'SSD' } }
            'HDD' { return @{ Count = 3; Drive = 'HDD' } }
        }
    } catch { }
    @{ Count = $fallback; Drive = 'unknown drive' }
}

# JSON output with the top-level "streams" list. The old text output also printed the program
# copies of each stream for .ts/.m2ts, so "audio" came twice and the file was reported as an error.
# -Deep reads much further (200 MB / 200 s) before ffprobe decides which streams exist.
function Get-AudioCheckProbeArguments([string]$Path, [switch]$Deep) {
    $deepArgs = if ($Deep) { @('-probesize', '200M', '-analyzeduration', '200M') } else { @() }
    @('-v', 'error') + $deepArgs + @('-show_entries', 'stream=index,codec_type,codec_name,channels:stream_disposition=attached_pic:format=duration', '-of', 'json', $Path)
}

function Get-AudioCheckFirstLines([string]$Text, [int]$Max = 6) {
    $lines = @(($Text -split '\r?\n') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($lines.Count -gt $Max) { $lines = @($lines[0..($Max - 1)]) + "(+$($lines.Count - $Max) more lines)" }
    $lines -join "`n"
}

# Shorter ffprobe messages: no repeated file path, no "@ 0000021f..." context addresses.
function Format-AudioCheckMessage([string]$Text, [string]$Path) {
    if ($Path) { $Text = $Text.Replace("${Path}: ", '') }
    [regex]::Replace($Text, '\[([^\]@]+?) @ (0x)?[0-9A-Fa-f]+\]', '[$1]')
}

function Get-AudioCheckField($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

<#
    Result of one probe:
      Status   'Audio' (at least one audio stream), 'NoAudio' (video streams, no audio stream),
               'Error' (ffprobe failed, timed out, gave unreadable output, or found no video and no audio).
               Only 'NoAudio' may be moved; any doubt is an error, never "no audio".
      Audio    audio streams: @{ Index; Codec; Channels }
      Video    count of video streams (cover pictures not counted)
      Duration seconds or $null
      Error    why the status is Error; Warning: what ffprobe printed on a successful read
#>
function ConvertTo-AudioCheckResult([int]$ExitCode, [AllowNull()][string]$Stdout, [AllowNull()][string]$Stderr, [string]$Path = '') {
    $result = @{ Status = 'Error'; Audio = @(); Video = 0; Duration = $null; Error = $null; Warning = $null }
    $errText = Get-AudioCheckFirstLines (Format-AudioCheckMessage ([string]$Stderr) $Path)
    if ($ExitCode -ne 0) {
        $result.Error = if ($errText) { $errText } else { "ffprobe failed with exit code $ExitCode." }
        return $result
    }
    try { $json = ([string]$Stdout) | ConvertFrom-Json -ErrorAction Stop } catch { $json = $null }
    $streams = Get-AudioCheckField $json 'streams'
    if ($null -eq $json -or $null -eq $streams) {
        $result.Error = 'ffprobe gave output that could not be read.' + $(if ($errText) { "`n$errText" } else { '' })
        return $result
    }
    $audio = [Collections.Generic.List[object]]::new()
    foreach ($s in @($streams)) {
        $type = [string](Get-AudioCheckField $s 'codec_type')
        if ($type -eq 'audio') {
            $audio.Add(@{ Index = Get-AudioCheckField $s 'index'; Codec = [string](Get-AudioCheckField $s 'codec_name'); Channels = Get-AudioCheckField $s 'channels' })
        } elseif ($type -eq 'video' -and -not [int](Get-AudioCheckField (Get-AudioCheckField $s 'disposition') 'attached_pic')) {
            $result.Video++
        }
    }
    $d = 0.0
    $duration = [string](Get-AudioCheckField (Get-AudioCheckField $json 'format') 'duration')
    if ([double]::TryParse($duration, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$d) -and $d -gt 0) { $result.Duration = $d }
    $result.Audio = $audio.ToArray()
    $result.Warning = if ($errText) { $errText } else { $null }
    if ($audio.Count) { $result.Status = 'Audio' }
    elseif ($result.Video) { $result.Status = 'NoAudio' }
    else { $result.Error = 'ffprobe found no video and no audio stream.' + $(if ($errText) { "`n$errText" } else { '' }) }
    $result
}

# One ffprobe run. Separate stdout/stderr: a warning on stderr does not hide a good stream list.
# $Track/$Token: a scanner registers the process so its stop can kill it; a process that started
# just after the stop is killed here.
function Invoke-AudioCheckProbeOnce([string]$Ffprobe, [string]$Path, [int]$TimeoutSeconds, [switch]$Deep, $Track = $null, $Token = $null) {
    $proc = $null
    try {
        $psi = [Diagnostics.ProcessStartInfo]::new($Ffprobe)
        foreach ($a in (Get-AudioCheckProbeArguments $Path -Deep:$Deep)) { $psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        $proc = [Diagnostics.Process]::Start($psi)
        if ($null -ne $Track) { [void]$Track.TryAdd($proc.Id, $proc) }
        if ($null -ne $Token -and $Token.IsCancellationRequested) { try { $proc.Kill($true) } catch { } }
        $out = $proc.StandardOutput.ReadToEndAsync(); $err = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill($true) } catch { }
            return ConvertTo-AudioCheckResult -1 '' "ffprobe did not finish within $TimeoutSeconds seconds."
        }
        $proc.WaitForExit()
        ConvertTo-AudioCheckResult $proc.ExitCode $out.Result $err.Result $Path
    } catch {
        ConvertTo-AudioCheckResult -1 '' "ffprobe could not start: $($_.Exception.Message)"
    } finally {
        if ($null -ne $proc) {
            if ($null -ne $Track) { $gone = $null; [void]$Track.TryRemove($proc.Id, [ref]$gone) }
            $proc.Dispose()
        }
    }
}

<#
    Probe one file. A "no audio" answer is checked again with -Deep before it counts: ffprobe
    decides which streams exist from the first 5 MB / 5 s, and a file whose sound starts later
    (an FLV with audio from 0:40, found by the Fable review 2026-11-16) looked silent and would
    have been moved. Only "no audio" candidates pay for the deep read.
#>
function Invoke-AudioCheckProbe([AllowNull()][string]$Ffprobe, [string]$Path, [int]$TimeoutSeconds = 60, $Track = $null, $Token = $null, [bool]$CanMove = $true) {
    if (-not $Ffprobe) { return ConvertTo-AudioCheckResult -1 '' 'ffprobe was not found on PATH.' }
    $guard = $null
    try {
        # Pin the source against replacement and writing across both reads.
        # A plain text report without -Move needs no guard or native code.
        if ($CanMove) { $guard = [IO.File]::OpenHandle($Path, 'Open', 'Read', 'Read') }
        $first = Invoke-AudioCheckProbeOnce $Ffprobe $Path $TimeoutSeconds -Track $Track -Token $Token
        if ($first.Status -ne 'NoAudio') { return $first }
        # A quick read can finish just as Q cancels the scan. Never publish that result
        # as silent, and avoid starting a second process (or compiling the move helper).
        if ($null -ne $Token -and $Token.IsCancellationRequested) { return ConvertTo-AudioCheckResult -1 '' 'Check cancelled.' }
        $deep = Invoke-AudioCheckProbeOnce $Ffprobe $Path $TimeoutSeconds -Deep -Track $Track -Token $Token
        if ($CanMove -and $deep.Status -eq 'NoAudio') {
            if ($null -ne $Token -and $Token.IsCancellationRequested) { return ConvertTo-AudioCheckResult -1 '' 'Check cancelled.' }
            # The worker pool shares Track. Only one worker compiles the helper.
            if (-not ('Encode.AudioCheckIdentity' -as [type])) {
                if ($null -ne $Track) { [Threading.Monitor]::Enter($Track) }
                try {
                    if (-not ('Encode.AudioCheckIdentity' -as [type])) {
                        Add-Type -Path (Join-Path $PSScriptRoot 'AudioCheckIdentity.cs') -ErrorAction Stop
                    }
                } finally { if ($null -ne $Track) { [Threading.Monitor]::Exit($Track) } }
            }
            $deep.Identity = [Encode.AudioCheckIdentity]::new($guard)
        }
    } catch {
        return ConvertTo-AudioCheckResult -1 '' "Cannot verify the audio source. $($_.Exception.Message)"
    } finally { if ($null -ne $guard) { $guard.Dispose() } }
    switch ($deep.Status) {
        'NoAudio' { return $deep }
        'Audio' {
            $note = 'Audio found only by a deeper read (it starts late in the file).'
            $deep.Warning = if ($deep.Warning) { "$note`n$($deep.Warning)" } else { $note }
            return $deep
        }
        default {
            $deep.Error = "The quick read found no audio, and the deeper read failed:`n$($deep.Error)"
            return $deep
        }
    }
}

<#
    Background scanner: $Workers threads (a runspace pool) each take the next path, run ffprobe,
    classify the result and queue it. Measured 2026-11-16, 1500 files on NVMe: 12 ffprobe started
    from the screen's own thread took 13.8 s and blocked it while starting each process; 12 worker
    threads took 7.1 s and the screen's thread never waited more than about 35 ms. Most of each
    probe (about 18 of 23 ms) is Windows starting ffprobe, so threads that start them help most.
      Add-AudioCheckScan          queue a path (also again, for a recheck)
      Receive-AudioCheckResults   up to -Max finished @{ Path; Result } without waiting
      Stop-AudioCheckScanner      stop taking paths and kill running ffprobe
#>
$script:AudioCheckLibPath = $PSCommandPath

# The entries and lookup cross the runspace boundary together, only when complete.
function New-AudioCheckEntries($Files) {
    $entries = [object[]]::new($Files.Count)
    $lookup = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $Files.Count; $i++) {
        $file = $Files[$i]
        $entry = @{ Key = $file.FullName; File = $file; Result = $null; Group = 'Pending'; Item = $null; Moved = $null; MoveError = $null }
        $entry.Item = @{ Key = $entry.Key; Search = $file.Name; Cells = $null; Entry = $entry }
        $entries[$i] = $entry
        $lookup[$entry.Key] = $entry
    }
    @{ Entries = $entries; Lookup = $lookup }
}

function Start-AudioCheckDiscovery([string]$Folder, [int]$Jobs) {
    $worker = {
        param($Library, $Folder, $Jobs)
        $ErrorActionPreference = 'Stop'
        . $Library
        if (-not [IO.Directory]::Exists($Folder)) { throw "Folder not found: $Folder" }
        $files = Get-AudioCheckFiles $Folder
        $data = New-AudioCheckEntries $files
        $data.Ffprobe = Get-AudioCheckProbePath
        $data.Policy = Get-AudioCheckParallelCount $Folder $files.Count $Jobs
        $data
    }
    $ps = [powershell]::Create()
    try {
        [void]$ps.AddScript($worker).AddArgument($script:AudioCheckLibPath).AddArgument($Folder).AddArgument($Jobs)
        @{ PS = $ps; Handle = $ps.BeginInvoke() }
    } catch { $ps.Dispose(); throw }
}

function Stop-AudioCheckDiscovery($Discovery) {
    if ($null -eq $Discovery) { return }
    try { if (-not $Discovery.Handle.IsCompleted) { $Discovery.PS.Stop() } }
    finally { $Discovery.PS.Dispose() }
}

function Start-AudioCheckScanner([AllowNull()][string]$Ffprobe, [int]$Workers, [int]$TimeoutSeconds = 60, [bool]$CanMove = $true) {
    if ($Workers -lt 1) { return $null }
    $scanner = @{
        Todo = [Collections.Concurrent.BlockingCollection[string]]::new()
        Done = [Collections.Concurrent.ConcurrentQueue[object]]::new()
        Track = [Collections.Concurrent.ConcurrentDictionary[int, object]]::new()
        Cancel = [Threading.CancellationTokenSource]::new()
        Pool = [runspacefactory]::CreateRunspacePool(1, $Workers)
        Shells = [Collections.Generic.List[object]]::new()
    }
    $scanner.Pool.Open()
    $worker = {
        param($Lib, $Ffprobe, $Timeout, $Todo, $Done, $Track, $Token, $CanMove)
        . $Lib
        while (-not $Token.IsCancellationRequested) {
            # Sleep until a scan or retry arrives. Cancellation wakes every idle worker.
            try { $path = $Todo.Take($Token) }
            catch [OperationCanceledException] { break }
            if ($Token.IsCancellationRequested) { break }
            # Every path gets exactly one result, so a waiting caller can never hang on it.
            try { $result = Invoke-AudioCheckProbe $Ffprobe $path $Timeout $Track $Token $CanMove }
            catch { $result = ConvertTo-AudioCheckResult -1 '' "Check failed: $($_.Exception.Message)" }
            if (-not $Token.IsCancellationRequested) { $Done.Enqueue(@{ Path = $path; Result = $result }) }
        }
    }
    for ($i = 0; $i -lt $Workers; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $scanner.Pool
        [void]$ps.AddScript($worker).AddArgument($script:AudioCheckLibPath).AddArgument($Ffprobe).AddArgument($TimeoutSeconds).AddArgument($scanner.Todo).AddArgument($scanner.Done).AddArgument($scanner.Track).AddArgument($scanner.Cancel.Token).AddArgument($CanMove)
        $scanner.Shells.Add(@{ PS = $ps; Handle = $ps.BeginInvoke() })
    }
    $scanner
}

function Add-AudioCheckScan($Scanner, [string]$Path) { $Scanner.Todo.Add($Path) }

# $false when every worker has ended (they only end on a stop or a crash), so nothing more will come.
function Test-AudioCheckScannerAlive($Scanner) {
    foreach ($s in $Scanner.Shells) { if (-not $s.Handle.IsCompleted) { return $true } }
    $false
}

function Receive-AudioCheckResults($Scanner, [int]$Max = 50) {
    $list = [Collections.Generic.List[object]]::new()
    $item = $null
    while ($list.Count -lt $Max -and $Scanner.Done.TryDequeue([ref]$item)) { $list.Add($item) }
    , $list.ToArray()
}

function Stop-AudioCheckScanner($Scanner) {
    if ($null -eq $Scanner) { return }
    $Scanner.Cancel.Cancel()
    foreach ($p in @($Scanner.Track.Values)) { try { $p.Kill($true) } catch { } }
    # Workers end within a moment (their ffprobe was killed); waiting is bounded, then let go.
    $until = [datetime]::Now.AddSeconds(2)
    foreach ($s in $Scanner.Shells) {
        $left = [int][Math]::Max(0, ($until - [datetime]::Now).TotalMilliseconds)
        try { [void]$s.Handle.AsyncWaitHandle.WaitOne($left) } catch { }
    }
    foreach ($p in @($Scanner.Track.Values)) { try { $p.Kill($true) } catch { } }  # started during the wait
    foreach ($s in $Scanner.Shells) { try { $s.PS.Dispose() } catch { } }
    try { $Scanner.Pool.Dispose() } catch { }
    $Scanner.Todo.Dispose()
    $Scanner.Cancel.Dispose()
}

# Moves one file into <its folder>\no_audio. Never overwrites; the source stays on any failure.
function Move-AudioCheckFile([string]$Path, $Result) {
    try {
        if (-not [IO.File]::Exists($Path)) { return @{ Ok = $false; Destination = $null; Error = 'The file is no longer there.' } }
        if (-not $Result -or $Result.Status -ne 'NoAudio' -or -not $Result.ContainsKey('Identity') -or
            $Result.Identity -isnot [Encode.AudioCheckIdentity]) {
            throw 'The source has no verified silent result. Scan again.'
        }
        $folder = Join-Path ([IO.Path]::GetDirectoryName($Path)) $script:AudioCheckFolderName
        $destination = Join-Path $folder ([IO.Path]::GetFileName($Path))
        if ([IO.File]::Exists($destination) -or [IO.Directory]::Exists($destination)) {
            return @{ Ok = $false; Destination = $destination; Error = "Already exists, not replaced: $destination" }
        }
        $Result.Identity.Move($Path, $destination)
        @{ Ok = $true; Destination = $destination; Error = $null }
    } catch {
        @{ Ok = $false; Destination = $null; Error = $_.Exception.Message }
    }
}

function Format-AudioCheckDuration($Seconds) {
    if ($null -eq $Seconds) { return '' }
    $t = [TimeSpan]::FromSeconds([Math]::Round([double]$Seconds))
    if ($t.TotalHours -ge 1) { '{0}:{1:00}:{2:00}' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds } else { '{0}:{1:00}' -f $t.Minutes, $t.Seconds }
}

function Format-AudioCheckSize([long]$Bytes) {
    $inv = [cultureinfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return ($Bytes / 1GB).ToString('0.00', $inv) + ' GB' }
    if ($Bytes -ge 1MB) { return ($Bytes / 1MB).ToString('0.0', $inv) + ' MB' }
    if ($Bytes -ge 1KB) { return ($Bytes / 1KB).ToString('0', $inv) + ' KB' }
    "$Bytes B"
}

# 'aac 2ch'
function Format-AudioCheckTrack($Track) {
    $ch = if ($Track.Channels) { "$($Track.Channels)ch" } else { '' }
    "$($Track.Codec) $ch".Trim()
}
