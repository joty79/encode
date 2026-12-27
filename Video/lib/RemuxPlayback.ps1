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
function Get-PlaybackPlan([string]$Ffprobe, [IO.FileInfo]$Source, [hashtable]$Probe = $null) {
    Set-StrictMode -Off
    $file = $Source
    if (-not $Probe) {
        # FileInfo reads lazily. Snapshot the source before ffprobe opens it.
        $file.Refresh()
        $Probe = Invoke-MediaInfoProbe $Ffprobe $file.FullName
    }
    $info = ConvertTo-MediaInfo $file $Probe.ExitCode $Probe.Stdout $Probe.Stderr
    $plan = @{ Ok = $false; Why = ''; Info = $info; Streams = @(); Target = $null; NeedBytes = [long]($file.Length * 1.05); ConvertCount = 0; Source = $file.FullName }
    if (-not $info.Ok) { $plan.Why = "The file cannot be read: $($info.Error)"; return $plan }
    try { Confirm-PlaybackSource $plan }
    catch {
        $info.Ok = $false
        $info.Error = $plan.Why = $_.Exception.Message
        return $plan
    }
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

function Confirm-PlaybackSource([hashtable]$Plan) {
    $file = [IO.FileInfo]::new($Plan.Source)
    if (-not $file.Exists -or $file.Length -ne $Plan.Info.SizeBytes -or $file.LastWriteTimeUtc -ne $Plan.Info.Modified.ToUniversalTime()) {
        throw 'Source changed since the plan was prepared. Reopen the file.'
    }
}

# Starts the copy. Returns a job for Update-PlaybackRemux or Stop-PlaybackRemux.
function Start-PlaybackRemux([hashtable]$Plan, [bool]$ConvertAudio, [string]$Ffmpeg, [string]$Ffprobe, [switch]$SerialProbe) {
    Confirm-PlaybackSource $Plan
    $target = Get-PlaybackTarget $Plan.Source   # again: the name may have been taken since the plan
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $temp = Join-Path ([IO.Path]::GetDirectoryName($target)) ("{0}.remux-tmp-{1}.mp4" -f [IO.Path]::GetFileNameWithoutExtension($Plan.Source), $tag)
    $progress = Join-Path ([IO.Path]::GetTempPath()) "MediaTools-Playback-$tag.progress"
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($target))
    if ($drive.AvailableFreeSpace -lt $Plan.NeedBytes) { throw ("Not enough free space on {0} (needs about {1})." -f $drive.Name, (Format-MediaSize $Plan.NeedBytes)) }
    $job = @{ Plan = $Plan; ConvertAudio = $ConvertAudio; Ffmpeg = $Ffmpeg; Ffprobe = $Ffprobe; Target = $target; Temp = $temp; Progress = $progress
        Stage = 'copy'; Percent = 0; Proc = $null; Probe = $null; NextProgress = 250; SerialProbe = $SerialProbe; Started = [datetime]::Now; Problem = $null; Done = $false; Cancelled = $false; Checks = @() }
    $job.Proc = Start-PlaybackProcess $Ffmpeg (Get-PlaybackArguments $Plan $ConvertAudio $temp $progress)
    $job
}

# Only output stream identity and duration are needed. Do not construct a second
# display model or accept partial JSON from a failed probe.
function Confirm-PlaybackOutput([hashtable]$Job, [hashtable]$Probe) {
    if ($Probe.ExitCode -ne 0 -or $Probe.Stderr) {
        throw "The output probe failed (exit $($Probe.ExitCode)). $($Probe.Stderr)"
    }
    $data = ConvertFrom-Json -InputObject $Probe.Stdout -ErrorAction Stop
    $tracks = @($data.streams | Where-Object codec_type -in 'video','audio','subtitle')
    $want = @($Job.Plan.Streams | Where-Object { $_.Action -in 'copy', 'text' -or ($_.Action -eq 'aac' -and $Job.ConvertAudio) })
    if ($tracks.Count -ne $want.Count) { throw "The new MP4 has $($tracks.Count) tracks; $($want.Count) were planned." }
    for ($i = 0; $i -lt $want.Count; $i++) {
        $codec = switch ($want[$i].Action) { 'aac' { 'aac' } 'text' { 'mov_text' } default { $want[$i].Codec } }
        if ($tracks[$i].codec_type -ne $want[$i].Type -or $tracks[$i].codec_name -ne $codec) {
            throw "Unexpected track $i in the new MP4. Expected $($want[$i].Type) ($codec)."
        }
    }
    $duration = ConvertTo-MediaNumber $data.format.duration
    if (-not ($duration -gt 0)) { throw 'The new MP4 has no valid duration.' }
    $src = $Job.Plan.Info.Duration
    if ($src -gt 0 -and [Math]::Abs($src - $duration) -gt [Math]::Max(1.0, $src * 0.01)) {
        throw ('The new MP4 lasts {0}, the original {1}.' -f (Format-MediaDuration $duration -Precise), (Format-MediaDuration $src -Precise))
    }
    $Job.Checks = @("$($tracks.Count) track$(if ($tracks.Count -ne 1) { 's' }) as planned", "duration $(Format-MediaDuration $duration -Precise)")
}

function Start-PlaybackRead([hashtable]$Job) {
    $Job.Proc = Start-PlaybackProcess $Job.Ffmpeg @('-hide_banner', '-nostdin', '-v', 'error', '-i', $Job.Temp, '-map', '0', '-c', 'copy', '-f', 'null', '-')
}

# Poll without blocking the keyboard. The metadata check and full packet read
# inspect the same closed staging file. Both must succeed before publication.
function Update-PlaybackRemux([hashtable]$Job) {
    if ($Job.Done) { return $false }
    try {
        if ($Job.Stage -eq 'copy') {
            $p = $Job.Proc.Process
            if (-not $p.HasExited) {
                # FFmpeg updates the progress file twice a second. Avoid a disk read on every UI tick.
                $now = $Job.Proc.Timer.ElapsedMilliseconds
                if ($now -ge $Job.NextProgress -and $Job.Plan.Info.Duration -gt 0) {
                    $Job.NextProgress = $now + 250
                    try {
                        $last = Get-Content -LiteralPath $Job.Progress -Tail 12 -ErrorAction Stop | Where-Object { $_ -like 'out_time_us=*' } | Select-Object -Last 1
                        $us = 0L
                        if ($last -and [long]::TryParse($last.Substring(12), [ref]$us)) {
                            $Job.Percent = [int][Math]::Clamp($us / 1e6 / $Job.Plan.Info.Duration * 100, 0.0, 99.0)
                        }
                    } catch { }
                }
                return $true
            }
            if (-not $Job.Proc.Err.IsCompleted) { return $true }
            $err = $Job.Proc.Err.Result.Trim()
            if ($p.ExitCode -ne 0 -or $err -or -not [IO.File]::Exists($Job.Temp)) {
                throw "FFmpeg could not copy the file (exit $($p.ExitCode)). $err"
            }
            $p.Dispose()
            $Job.Proc = $null
            $Job.Stage = 'check'; $Job.Percent = 0
            $Job.Probe = Start-PlaybackProcess $Job.Ffprobe @('-v','error','-show_entries','stream=codec_type,codec_name:format=duration','-of','json',$Job.Temp)
            if (-not $Job.SerialProbe) { Start-PlaybackRead $Job }
            return $true
        }

        if ($Job.Probe) {
            $result = Receive-PlaybackProbe $Job.Probe
            if (-not $result) { return $true }
            Stop-PlaybackProcess $Job.Probe
            $Job.Probe = $null
            Confirm-PlaybackOutput $Job $result
            if (-not $Job.Proc) { Start-PlaybackRead $Job }
        }
        if (-not $Job.Proc.Process.HasExited -or -not $Job.Proc.Err.IsCompleted) { return $true }
        $err = $Job.Proc.Err.Result.Trim()
        if ($Job.Proc.Process.ExitCode -ne 0 -or $err) { throw "Reading the new MP4 reported errors: $err" }
        $Job.Proc.Process.Dispose()
        $Job.Proc = $null
        Confirm-PlaybackSource $Job.Plan
        $Job.Checks += 'full read without errors'
        # The move is atomic and never replaces an existing output.
        try { [IO.File]::Move($Job.Temp, $Job.Target, $false) }
        catch [IO.IOException] {
            $Job.Target = Get-PlaybackTarget $Job.Plan.Source
            [IO.File]::Move($Job.Temp, $Job.Target, $false)
        }
        $Job.Temp = $null
        $Job.Stage = 'done'; $Job.Percent = 100
    } catch {
        $Job.Problem = $_.Exception.Message
    }
    Close-PlaybackRemux $Job
    $false
}

function Close-PlaybackRemux([hashtable]$Job) {
    try {
        if ($Job.Probe) { Stop-PlaybackProcess $Job.Probe }
    } finally {
        if ($Job.Proc) { Stop-PlaybackProcess $Job.Proc }
        foreach ($f in $Job.Temp, $Job.Progress) {
            if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
        $Job.Done = $true
    }
}

function Stop-PlaybackRemux([hashtable]$Job) {
    if ($Job.Done) { return }
    Close-PlaybackRemux $Job
    $Job.Cancelled = $true; $Job.Stage = 'cancelled'
}

# Waits for the job (automation and tests). Returns the job.
function Invoke-PlaybackRemux([hashtable]$Plan, [bool]$ConvertAudio, [string]$Ffmpeg, [string]$Ffprobe, [scriptblock]$OnProgress, [switch]$SerialProbe) {
    $job = Start-PlaybackRemux $Plan $ConvertAudio $Ffmpeg $Ffprobe -SerialProbe:$SerialProbe
    try {
        while (Update-PlaybackRemux $job) {
            if ($OnProgress) { & $OnProgress $job.Stage $job.Percent }
            $active = if ($job.Probe) { $job.Probe } else { $job.Proc }
            [void]$active.Process.WaitForExit(150)
        }
        $job
    } finally {
        if (-not $job.Done) { Stop-PlaybackRemux $job }
    }
}
