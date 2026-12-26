#Requires -Version 7.2
# End-to-end progressive video and audio timing, including a real queue checkpoint per MP4.
$ErrorActionPreference = 'Stop'
$root = Join-Path (Split-Path -Parent $PSScriptRoot) 'Video'
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ('video-sync-' + [guid]::NewGuid().ToString('N'))))
function Assert-BatchTiming($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Measure-BatchTiming([string]$Path, [int]$Expected) {
    $raw = & ffprobe -v error -count_frames -show_entries stream=codec_type,start_time,nb_read_frames,avg_frame_rate -of json $Path
    Assert-BatchTiming ($LASTEXITCODE -eq 0) 'Could not count frames'
    $streams = ($raw -join '' | ConvertFrom-Json).streams
    $v = $streams | Where-Object codec_type -eq video
    $a = $streams | Where-Object codec_type -eq audio
    Assert-BatchTiming ($a -and $v.avg_frame_rate -eq '30/1' -and [int]$v.nb_read_frames -eq $Expected) 'Lost frames, changed rate or missing audio'
    $log = & ffmpeg -nostdin -v info -xerror -i $Path -vf 'crop=16:16:8:8,blackframe=amount=0:threshold=128' -af 'asetpts=PTS-STARTPTS,silencedetect=n=-26dB:d=0.1' -f null - 2>&1
    Assert-BatchTiming ($LASTEXITCODE -eq 0) 'Decode failed'
    $text = $log -join [Environment]::NewLine
    $flashes = [regex]::Matches($text, 'frame:\s*(\d+)\s+pblack:0\s') | ForEach-Object { [int]$_.Groups[1].Value }
    Assert-BatchTiming (($flashes -join ',') -eq "15,$($Expected-15),$($Expected-1)") 'Video markers shifted or lost'
    $offset = [double]$a.start_time - [double]$v.start_time
    $pulses = [regex]::Matches($text, 'silence_end: ([0-9.]+)')
    # The last silence ends at EOF. Only the two earlier events introduce tones.
    Assert-BatchTiming ($pulses.Count -eq 3) 'Audio markers missing'
    foreach ($i in 0,1) { $offset + [double]$pulses[$i].Groups[1].Value - $flashes[$i]/30.0 }
}

try {
    foreach ($part in 'lib','queue') { [void][IO.Directory]::CreateDirectory((Join-Path $dir.FullName $part)) }
    foreach ($part in 'video_encode.ps1','lib\VideoBatch.ps1','lib\VideoRender.ps1') {
        [IO.File]::Copy((Join-Path $root $part), (Join-Path $dir.FullName $part))
    }
    . (Join-Path $root 'lib\VideoBatch.ps1')
    $encoder = Join-Path $dir.FullName 'video_encode.ps1'
    $samples = @()
    foreach ($seconds in 8,2,4,3) {
        $frames = $seconds * 30
        $delay = if ($seconds -in 2,8) { '0.18' } else { '0' }
        $file = Join-Path $dir.FullName "$seconds.mp4"
        $pattern = "drawbox=x=0:y=0:w=80:h=80:color=black:t=fill,drawbox=x=0:y=0:w=80:h=80:color=white:t=fill:enable='eq(n,15)+eq(n,$($frames-15))+eq(n,$($frames-1))'"
        $audio = 'aevalsrc=if(between(t\,0.5\,0.6)+between(t\,' + $seconds + '-0.5\,' + $seconds + '-0.4)\,0.6*sin(2*PI*1000*t)\,0):s=48000:d=' + $seconds
        & ffmpeg -nostdin -v error -n -f lavfi -i "testsrc2=s=640x360:r=30:d=$seconds" -itsoffset $delay -f lavfi -i $audio -vf $pattern -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac $file
        Assert-BatchTiming ($LASTEXITCODE -eq 0) 'Fixture generation failed'
        $timing = @(Measure-BatchTiming $file $frames)
        if ($delay -ne '0') { Assert-BatchTiming ($timing[0] -gt 0.14) 'Missing source delay' }
        $samples += @{ Input = $file; Frames = $frames; Before = $timing }
    }
    foreach ($width in 0,320,384) {
        if ($width -eq 384) {
            # Break only the CUDA filter in the private script. Both in-flight
            # jobs must request exactly one serial CPU retry with the right width.
            $code = [IO.File]::ReadAllText($encoder).Replace(':use_filters=1', ':nonexistent_option=1')
            [void][scriptblock]::Create($code)
            [IO.File]::WriteAllText($encoder, $code)
        }
        $fixtureFolder = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName "batch-$width")).FullName
        $paths = @(foreach ($sample in $samples) {
            $dest = Join-Path $fixtureFolder ([IO.Path]::GetFileName($sample.Input))
            [IO.File]::Copy($sample.Input, $dest)
            $dest
        })
        $queuePlan = Get-VideoBatch $paths
        $done = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $steps = [Collections.Generic.List[int]]::new()
        $save = {
            param($Published)
            foreach ($path in $Published) {
                Assert-BatchTiming ([IO.File]::Exists((Join-Path $fixtureFolder ('encoded\' + [IO.Path]::GetFileName($path))))) 'Checkpoint before publication'
            }
            $steps.Add($Published.Count)
        }
        if (-not $width) {
            & $encoder -Batch -QueuePlan $queuePlan -Completed $done -Checkpoint $save -Jobs 2
            Assert-BatchTiming ($LASTEXITCODE -eq 0 -and $done.Count -eq 4 -and ($steps -join ',') -eq '1,2,3,4') 'Missing or duplicate checkpoint'
        } else {
            # Collect worker host output as well as messages from the main runspace.
            $messages = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $encoder -Batch -TargetPath $fixtureFolder -Jobs 2 -ResizeEngine CUDA -ResizeWidth $width 2>&1
            Assert-BatchTiming ($LASTEXITCODE -eq 0) "Resize failed at width $width. $messages"
        }
        if ($width -and $messages -match 'Encoder: NVENC') {
            $expectedRetries = if ($width -eq 384) { 4 } else { 0 }
            Assert-BatchTiming (@($messages -match 'CUDA resize').Count -eq 4) 'Wrong GPU attempt count'
            Assert-BatchTiming (@($messages -match 'Retrying with CPU decode').Count -eq $expectedRetries) 'Wrong CPU retry count'
            Assert-BatchTiming (@($messages -match "DONE .* $($width)x").Count -eq 4) 'Unexpected resize width'
            if ($expectedRetries) {
                $events = @(foreach ($line in $messages) {
                    if ($line -match 'Retrying with CPU decode') { 'R' }
                    if ($line -match 'DONE ') { 'D' }
                })
                Assert-BatchTiming (($events -join '') -eq 'RRDDRRDD') 'Both GPU slots must drain before CPU fallback'
            }
        }
        $maxShift = 0.0
        foreach ($sample in $samples) {
            $output = Join-Path $fixtureFolder ('encoded\' + [IO.Path]::GetFileName($sample.Input))
            $after = @(Measure-BatchTiming $output $sample.Frames)
            foreach ($i in 0,1) { $maxShift = [math]::Max($maxShift, [math]::Abs($after[$i] - $sample.Before[$i])) }
        }
        Assert-BatchTiming ($maxShift -lt 0.005) "Audio shift $maxShift seconds"
        Write-Host "PASS width $width, 510 frames, 12 video markers, 8 audio markers, max shift $([math]::Round(1000*$maxShift,3)) ms"
    }

    # Make a successful FFmpeg process omit audio in the isolated renderer.
    # An expected audio track must survive even outside the AviSynth path.
    $library = Join-Path $dir.FullName 'lib\VideoRender.ps1'
    $code = [IO.File]::ReadAllText($library).Replace('$ffArgs += $stage', '$ffArgs += @(''-an'', $stage)')
    [void][scriptblock]::Create($code)
    [IO.File]::WriteAllText($library, $code)
    $bad = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName 'lost-audio')).FullName
    foreach ($sample in $samples[1..2]) { [IO.File]::Copy($sample.Input, (Join-Path $bad ([IO.Path]::GetFileName($sample.Input)))) }
    $messages = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $encoder -Batch -TargetPath $bad -Jobs 2 2>&1
    Assert-BatchTiming ($LASTEXITCODE -eq 1 -and @($messages -match 'Missing or empty output audio').Count -eq 2) 'Expected audio loss was not detected'
    Assert-BatchTiming (-not @(Get-ChildItem -LiteralPath (Join-Path $bad 'encoded') -File -Force).Count) 'Published or leaked a file without expected audio'
    Write-Host 'PASS both outputs missing expected audio rejected'
} finally {
    if ($dir.Parent.FullName.TrimEnd('\') -eq $base.TrimEnd('\') -and $dir.Name -match '^video-sync-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
