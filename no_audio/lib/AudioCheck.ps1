# Data layer for Check Audio (Move-NoAudio.ps1): find videos, read their streams with ffprobe,
# sort each file into Audio / NoAudio / Error, and move a no-audio file safely.
# No UI here, so the tests and the non-interactive mode use the same rules as the screen.

$script:AudioCheckExtensions = @('.mp4', '.m4v', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.ts', '.m2ts', '.mts', '.mpg', '.mpeg', '.vob')
$script:AudioCheckFolderName = 'no_audio'

# Video files directly inside $Folder (not recursive, like the original tool), sorted by name.
function Get-AudioCheckFiles([string]$Folder) {
    , @(Get-ChildItem -LiteralPath $Folder -File -Force -ErrorAction Stop |
            Where-Object { $script:AudioCheckExtensions -contains $_.Extension.ToLowerInvariant() } |
            Sort-Object Name)
}

<#
    How many ffprobe to run at once for files in $Folder. Measured 2026-11-16 (120 files, NVMe,
    16 threads): 3 at a time 3.2 s, 8 1.5 s, 12 1.1 s, 16 1.0 s. An HDD keeps 3 (parallel reads
    make its head seek); an unknown drive (network, failed lookup) gets 4.
#>
function Get-AudioCheckParallelCount([string]$Folder) {
    $ssd = [Math]::Max(2, [Math]::Min(12, [Environment]::ProcessorCount))
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Folder))
        if ($root -notmatch '^([A-Za-z]):\\$') { return @{ Count = 4; Drive = 'network' } }
        $part = Get-Partition -DriveLetter $Matches[1] -ErrorAction Stop
        $disk = Get-PhysicalDisk -ErrorAction Stop | Where-Object DeviceId -eq ([string]$part.DiskNumber) | Select-Object -First 1
        switch ([string]$disk.MediaType) {
            'SSD' { return @{ Count = $ssd; Drive = 'SSD' } }
            'HDD' { return @{ Count = 3; Drive = 'HDD' } }
        }
    } catch { }
    @{ Count = 4; Drive = 'unknown drive' }
}

# JSON output with the top-level "streams" list. The old text output also printed the program
# copies of each stream for .ts/.m2ts, so "audio" came twice and the file was reported as an error.
function Get-AudioCheckProbeArguments([string]$Path) {
    @('-v', 'error', '-show_entries', 'stream=index,codec_type,codec_name,channels:stream_disposition=attached_pic:format=duration', '-of', 'json', $Path)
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

# Synchronous probe (non-interactive mode and previews). Separate stdout/stderr: a warning on
# stderr does not hide a good stream list.
function Invoke-AudioCheckProbe([AllowNull()][string]$Ffprobe, [string]$Path, [int]$TimeoutSeconds = 60) {
    if (-not $Ffprobe) { return ConvertTo-AudioCheckResult -1 '' 'ffprobe was not found on PATH.' }
    try {
        $psi = [Diagnostics.ProcessStartInfo]::new($Ffprobe)
        foreach ($a in (Get-AudioCheckProbeArguments $Path)) { $psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        $proc = [Diagnostics.Process]::Start($psi)
        $out = $proc.StandardOutput.ReadToEndAsync(); $err = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill($true) } catch { }
            return ConvertTo-AudioCheckResult -1 '' "ffprobe did not finish within $TimeoutSeconds seconds."
        }
        $proc.WaitForExit()
        ConvertTo-AudioCheckResult $proc.ExitCode $out.Result $err.Result $Path
    } catch {
        ConvertTo-AudioCheckResult -1 '' "ffprobe could not start: $($_.Exception.Message)"
    }
}

# Moves one file into <its folder>\no_audio. Never overwrites; the source stays on any failure.
function Move-AudioCheckFile([string]$Path) {
    try {
        if (-not [IO.File]::Exists($Path)) { return @{ Ok = $false; Destination = $null; Error = 'The file is no longer there.' } }
        $folder = Join-Path ([IO.Path]::GetDirectoryName($Path)) $script:AudioCheckFolderName
        $destination = Join-Path $folder ([IO.Path]::GetFileName($Path))
        if ([IO.File]::Exists($destination) -or [IO.Directory]::Exists($destination)) {
            return @{ Ok = $false; Destination = $destination; Error = "Already exists, not replaced: $destination" }
        }
        [void][IO.Directory]::CreateDirectory($folder)
        [IO.File]::Move($Path, $destination, $false)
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
