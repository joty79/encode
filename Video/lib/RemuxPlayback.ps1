# Playback remux: an MP4 for watching, made with FFmpeg when Avidemux's verified remux does not take the file
# (MKV, MPEG-2, VP9/AV1, several tracks with subtitles...). No console UI here; Video\Remux-ToMp4.ps1 shows it.
#
# Rules: picture is always copied (a codec MP4 cannot carry is refused: that needs Encode Video). Sound is copied when
# MP4 can carry it; otherwise it is converted to AAC only when the caller says so (else dropped). Text subtitles become
# MP4 text (styling is lost); picture subtitles, data and cover art are dropped. Every decision is in the plan with its
# reason. The result is checked (tracks, duration, a full read without errors), not packet by packet.
Set-StrictMode -Version Latest
. "$PSScriptRoot\..\inspector\lib\MediaInfo.ps1"

$script:PlaybackVideoCopy = @('h264', 'hevc', 'av1', 'vp9', 'mpeg4', 'mpeg2video', 'mpeg1video', 'mjpeg')
$script:PlaybackAudioCopy = @('aac', 'mp3', 'mp2', 'ac3', 'eac3', 'opus', 'flac', 'alac', 'dts')
$script:PlaybackTextSubs = @('subrip', 'ass', 'ssa', 'webvtt', 'mov_text', 'text')

# The output name next to the source, as the Avidemux remux names it: <name without extension>.remux.mp4, then -2, -3...
function Get-PlaybackTarget([string]$Source) {
    $dir = [IO.Path]::GetDirectoryName($Source)
    $stem = [IO.Path]::GetFileNameWithoutExtension($Source)
    for ($n = 1; $n -lt 1000; $n++) {
        $name = if ($n -eq 1) { "$stem.remux.mp4" } else { "$stem.remux-$n.mp4" }
        $path = Join-Path $dir $name
        if (-not (Test-Path -LiteralPath $path)) { return $path }
    }
    throw 'No free output name.'
}

function Get-PlaybackStreamDetail($s) {
    Set-StrictMode -Off
    $bits = [Collections.Generic.List[string]]::new()
    switch ($s.codec_type) {
        'video' {
            if ($s.width) { $bits.Add("$($s.width)×$($s.height)") }
            $fps = ConvertTo-MediaRate $s.r_frame_rate
            if ($fps) { $bits.Add((Format-MediaFps $fps)) }
            if ($s.field_order -in 'tt', 'bb', 'tb', 'bt') { $bits.Add('interlaced') }
        }
        'audio' {
            $a = ConvertTo-MediaAudio $s
            if ($a.Channels) { $bits.Add($a.Channels) }
            if ($a.SampleRate) { $bits.Add(($a.SampleRate / 1000).ToString('0.###', [cultureinfo]::InvariantCulture) + ' kHz') }
        }
    }
    $lang = [string]$s.tags.language
    if ($lang -and $lang -ne 'und') { $bits.Add($lang) }
    if ($s.disposition.default -eq 1) { $bits.Add('default') }
    if ($s.disposition.forced -eq 1) { $bits.Add('forced') }
    if ($s.tags.title) { $bits.Add('"' + [string]$s.tags.title + '"') }
    $bits -join ' · '
}

# Reads the source and decides every stream. Returns @{ Ok; Why; Info (MediaInfo model); Streams; Target; NeedBytes;
# ConvertCount; Source }. Streams: @{ Index; Type; Codec; Label; Detail; Action (copy|aac|text|drop); Why }.
function Get-PlaybackPlan([string]$Ffprobe, [string]$Source, [hashtable]$Probe = $null) {
    Set-StrictMode -Off
    $file = [IO.FileInfo]::new($Source)
    if (-not $Probe) { $Probe = Invoke-MediaInfoProbe $Ffprobe $file.FullName }
    $info = ConvertTo-MediaInfo $file $Probe.ExitCode $Probe.Stdout $Probe.Stderr
    $plan = @{ Ok = $false; Why = ''; Info = $info; Streams = @(); Target = $null; NeedBytes = [long]($file.Length * 1.05); ConvertCount = 0; Source = $file.FullName }
    if (-not $info.Ok) { $plan.Why = "The file cannot be read: $($info.Error)"; return $plan }
    $data = $Probe.Stdout | ConvertFrom-Json
    $streams = foreach ($s in @($data.streams)) {
        $type = [string]$s.codec_type; $codec = [string]$s.codec_name
        $label = if ($type -in 'video', 'audio', 'subtitle') { Get-MediaCodecName $type $s } else { (Get-Culture).TextInfo.ToTitleCase($type) }
        $action = 'drop'; $why = ''
        switch ($type) {
            'video' {
                if ($s.disposition.attached_pic -eq 1) { $why = 'cover art is not kept' }
                elseif ($script:PlaybackVideoCopy -contains $codec) { $action = 'copy' }
                else { $action = 'refuse'; $why = "MP4 cannot carry $label picture: use Encode Video" }
            }
            'audio' {
                if ($script:PlaybackAudioCopy -contains $codec) {
                    $action = 'copy'
                    if ($codec -eq 'dts') { $why = 'some players do not play DTS in MP4' }
                } else { $action = 'aac'; $why = "MP4 cannot carry $label sound: converted to AAC" }
            }
            'subtitle' {
                if ($script:PlaybackTextSubs -contains $codec) { $action = 'text'; $why = $(if ($codec -in 'ass', 'ssa') { 'becomes MP4 text; styling is lost' } else { 'becomes MP4 text' }) }
                else { $why = "picture subtitles ($label) cannot go into MP4" }
            }
            default { $why = "not a picture or sound track ($type)" }
        }
        @{ Index = [int]$s.index; Type = $type; Codec = $codec; Label = $label; Detail = (Get-PlaybackStreamDetail $s); Action = $action; Why = $why }
    }
    $plan.Streams = @($streams)
    $refused = @($plan.Streams | Where-Object { $_.Action -eq 'refuse' })
    if ($refused) { $plan.Why = $refused[0].Why; return $plan }
    if (-not @($plan.Streams | Where-Object { $_.Type -eq 'video' -and $_.Action -eq 'copy' })) { $plan.Why = 'There is no picture track to copy.'; return $plan }
    $plan.ConvertCount = @($plan.Streams | Where-Object { $_.Action -eq 'aac' }).Count
    $plan.Target = Get-PlaybackTarget $file.FullName
    $plan.Ok = $true
    $plan
}

# FFmpeg arguments for the plan. -ConvertAudio $false drops the tracks that would need converting.
function Get-PlaybackArguments([hashtable]$Plan, [bool]$ConvertAudio, [string]$Output, [string]$ProgressFile) {
    $a = [Collections.Generic.List[string]]::new()
    foreach ($x in '-hide_banner', '-nostdin', '-v', 'error', '-nostats', '-progress', $ProgressFile, '-i', $Plan.Source) { $a.Add($x) }
    $kept = @($Plan.Streams | Where-Object { $_.Action -in 'copy', 'text' -or ($_.Action -eq 'aac' -and $ConvertAudio) })
    foreach ($s in $kept) { $a.Add('-map'); $a.Add("0:$($s.Index)") }
    $a.Add('-c'); $a.Add('copy')
    for ($i = 0; $i -lt $kept.Count; $i++) {
        $s = $kept[$i]
        if ($s.Action -eq 'aac') { $a.Add("-c:$i"); $a.Add('aac'); $a.Add("-b:$i"); $a.Add('256k') }
        if ($s.Action -eq 'text') { $a.Add("-c:$i"); $a.Add('mov_text') }
        if ($s.Codec -eq 'hevc') { $a.Add("-tag:$i"); $a.Add('hvc1') }
    }
    foreach ($x in '-map_metadata', '0', '-map_chapters', '0', '-movflags', '+faststart', '-f', 'mp4', $Output) { $a.Add($x) }
    , $a.ToArray()
}

function Start-PlaybackProcess([string]$Exe, [string[]]$Arguments) {
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($x in $Arguments) { $psi.ArgumentList.Add($x) }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    try {
        @{ Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync()
           Timer = [Diagnostics.Stopwatch]::StartNew() }
    } catch {
        Stop-PlaybackProcess @{ Process = $p }
        throw
    }
}

# Return the same result as Invoke-MediaInfoProbe, or nothing while the process or its pipes are busy.
function Receive-PlaybackProbe([hashtable]$Job, [int]$TimeoutSeconds = 60) {
    if ($Job.Process.HasExited -and $Job.Out.IsCompleted -and $Job.Err.IsCompleted) {
        return @{ ExitCode = $Job.Process.ExitCode; Stdout = $Job.Out.Result; Stderr = $Job.Err.Result.Trim() }
    }
    if ($Job.Timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
        return @{ ExitCode = -1; Stdout = ''; Stderr = "ffprobe did not finish within $TimeoutSeconds seconds." }
    }
}

function Stop-PlaybackProcess([hashtable]$Job) {
    $p = $Job.Process
    try {
        if (-not $p.HasExited) { $p.Kill($true); [void]$p.WaitForExit(2000) }
    } catch [InvalidOperationException] {
        # The probe may finish between HasExited and Kill.
    } finally { $p.Dispose() }
}

# Starts the copy. Returns a job for Update-PlaybackRemux / Stop-PlaybackRemux / Complete-PlaybackRemux.
function Start-PlaybackRemux([hashtable]$Plan, [bool]$ConvertAudio, [string]$Ffmpeg, [string]$Ffprobe) {
    $target = Get-PlaybackTarget $Plan.Source   # again: the name may have been taken since the plan
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $temp = Join-Path ([IO.Path]::GetDirectoryName($target)) ("{0}.remux-tmp-{1}.mp4" -f [IO.Path]::GetFileNameWithoutExtension($Plan.Source), $tag)
    $progress = Join-Path ([IO.Path]::GetTempPath()) "MediaTools-Playback-$tag.progress"
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($target))
    if ($drive.AvailableFreeSpace -lt $Plan.NeedBytes) { throw ("Not enough free space on {0} (needs about {1})." -f $drive.Name, (Format-MediaSize $Plan.NeedBytes)) }
    $job = @{ Plan = $Plan; ConvertAudio = $ConvertAudio; Ffmpeg = $Ffmpeg; Ffprobe = $Ffprobe; Target = $target; Temp = $temp; Progress = $progress
        Stage = 'copy'; Percent = 0; Proc = $null; Started = [datetime]::Now; Problem = $null; Done = $false; Cancelled = $false; Checks = @() }
    $job.Proc = Start-PlaybackProcess $Ffmpeg (Get-PlaybackArguments $Plan $ConvertAudio $temp $progress)
    $job
}

# Polls the job; returns $true while it is still working. Stage: copy -> check -> done.
function Update-PlaybackRemux([hashtable]$Job) {
    if ($Job.Done) { return $false }
    $p = $Job.Proc.Process
    if ($Job.Stage -eq 'copy') {
        $dur = $Job.Plan.Info.Duration
        try {
            $last = (Get-Content -LiteralPath $Job.Progress -Tail 12 -ErrorAction Stop | Where-Object { $_ -like 'out_time_us=*' } | Select-Object -Last 1)
            if ($last -and $dur -gt 0) { $us = 0L; if ([long]::TryParse($last.Substring(12), [ref]$us)) { $Job.Percent = [int][Math]::Min(99, [Math]::Max(0, $us / 1e6 / $dur * 100)) } }
        } catch { }
        if (-not $p.HasExited) { return $true }
        $p.WaitForExit()
        if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Job.Temp)) {
            $Job.Problem = "FFmpeg could not copy the file (exit $($p.ExitCode)). $($Job.Proc.Err.Result.Trim())"
            Remove-PlaybackTemp $Job; $Job.Done = $true; return $false
        }
        # Quick checks first: the tracks and the duration of the new file.
        $want = @($Job.Plan.Streams | Where-Object { $_.Action -in 'copy', 'text' -or ($_.Action -eq 'aac' -and $Job.ConvertAudio) })
        $out = ConvertTo-MediaInfo ([IO.FileInfo]::new($Job.Temp)) 0 ((Invoke-MediaInfoProbe $Job.Ffprobe $Job.Temp).Stdout) ''
        $got = $out.Video.Count + $out.Audio.Count + $out.Subtitles.Count
        if (-not $out.Ok -or $got -ne $want.Count) { $Job.Problem = "The new MP4 has $got tracks; $($want.Count) were planned."; Remove-PlaybackTemp $Job; $Job.Done = $true; return $false }
        $src = $Job.Plan.Info.Duration
        if ($src -gt 0 -and $out.Duration -gt 0 -and [Math]::Abs($src - $out.Duration) -gt [Math]::Max(1.0, $src * 0.01)) {
            $Job.Problem = ('The new MP4 lasts {0}, the original {1}.' -f (Format-MediaDuration $out.Duration -Precise), (Format-MediaDuration $src -Precise))
            Remove-PlaybackTemp $Job; $Job.Done = $true; return $false
        }
        $Job.Checks = @("$got track$(if ($got -ne 1) { 's' }) as planned", "duration $(Format-MediaDuration $out.Duration -Precise)")
        $Job.Stage = 'check'; $Job.Percent = 0
        $Job.Proc = Start-PlaybackProcess $Job.Ffmpeg @('-hide_banner', '-nostdin', '-v', 'error', '-i', $Job.Temp, '-map', '0', '-c', 'copy', '-f', 'null', '-')
        return $true
    }
    if ($Job.Stage -eq 'check') {
        if (-not $p.HasExited) { return $true }
        $p.WaitForExit()
        $err = $Job.Proc.Err.Result.Trim()
        if ($p.ExitCode -ne 0 -or $err) { $Job.Problem = "Reading the new MP4 reported errors: $err"; Remove-PlaybackTemp $Job; $Job.Done = $true; return $false }
        $Job.Checks += 'full read without errors'
        # Publish without overwriting: the move fails if the name was taken meanwhile.
        try { [IO.File]::Move($Job.Temp, $Job.Target, $false) }
        catch {
            $Job.Target = Get-PlaybackTarget $Job.Plan.Source
            try { [IO.File]::Move($Job.Temp, $Job.Target, $false) } catch { $Job.Problem = "The MP4 could not be renamed: $($_.Exception.Message)"; Remove-PlaybackTemp $Job }
        }
        if (Test-Path -LiteralPath $Job.Progress) { Remove-Item -LiteralPath $Job.Progress -Force -ErrorAction SilentlyContinue }
        $Job.Stage = 'done'; $Job.Percent = 100; $Job.Done = $true
        return $false
    }
    $false
}

function Remove-PlaybackTemp([hashtable]$Job) {
    foreach ($f in $Job.Temp, $Job.Progress) { if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
}

function Stop-PlaybackRemux([hashtable]$Job) {
    if ($Job.Done) { return }
    $p = $Job.Proc.Process
    if (-not $p.HasExited) { try { $p.Kill($true); $p.WaitForExit(5000) | Out-Null } catch { } }
    Remove-PlaybackTemp $Job
    $Job.Cancelled = $true; $Job.Done = $true; $Job.Stage = 'cancelled'
}

# Waits for the job (automation and tests). Returns the job.
function Invoke-PlaybackRemux([hashtable]$Plan, [bool]$ConvertAudio, [string]$Ffmpeg, [string]$Ffprobe, [scriptblock]$OnProgress) {
    $job = Start-PlaybackRemux $Plan $ConvertAudio $Ffmpeg $Ffprobe
    while (Update-PlaybackRemux $job) {
        if ($OnProgress) { & $OnProgress $job.Stage $job.Percent }
        [void]$job.Proc.Process.WaitForExit(150)
    }
    if (Test-Path -LiteralPath $job.Progress) { Remove-Item -LiteralPath $job.Progress -Force -ErrorAction SilentlyContinue }
    $job
}
