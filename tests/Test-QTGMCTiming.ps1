#Requires -Version 7.2
# Integration test for the installed x64 AviSynth+ / FFMS2 / QTGMC stack.
# All video, temporary scripts, indexes and batch settings are disposable.
[CmdletBinding()]
param([ValidateSet('auto','nvenc','x264')][string]$Encoder = 'auto')

$ErrorActionPreference = 'Stop'
$root = Join-Path (Split-Path -Parent $PSScriptRoot) 'Video'
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ('qtgmc-test-' + [guid]::NewGuid().ToString('N'))))
$inputs = Join-Path $dir.FullName 'Δοκιμή [Α] & B'
$previousTemp = $env:TEMP

function Assert-Timing($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function New-InterlacedFixture($Case, $Target) {
    $bottom = $Case.Field -eq 'BFF'
    $rate = if ($bottom) { '60000/1001' } else { '50' }
    $mode = if ($bottom) { 'bottom' } else { 'top' }
    $n = $Case.Frames
    # Put two white flashes and a final-frame sentinel in a black square.
    $filter = "tinterlace=mode=interleave_$mode,setfield=$($Case.Field.ToLowerInvariant()),trim=end_frame=$n," +
        "drawbox=x=0:y=0:w=48:h=48:color=black:t=fill," +
        "drawbox=x=0:y=0:w=48:h=48:color=white:t=fill:enable='eq(n,$($n/5))+eq(n,$($n*7/10))+eq(n,$($n-1))'"
    $options = @('-itsoffset', $Case.VideoDelay, '-f', 'lavfi', '-i', "testsrc2=s=320x240:r=$rate")
    if ($Case.Sound) {
        $pulses = 'aevalsrc=if(between(t\,0.5\,0.6)+between(t\,2.4\,2.5)\,0.6*sin(2*PI*1000*t)\,0):s=48000:d='
        $options += @('-itsoffset', $Case.AudioDelay, '-f', 'lavfi', '-i', ($pulses + $Case.Sound))
    }
    & ffmpeg -nostdin -n -v error @options -vf $filter -fps_mode:v passthrough -c:v mpeg2video -q:v 3 -flags +ildct+ilme -c:a mp2 -b:a 192k -f dvd $Target
    Assert-Timing ($LASTEXITCODE -eq 0) 'Could not generate test input'
}

function Measure-Timing($Path, $Case) {
    $raw = & ffprobe -v error -count_frames -show_entries stream=codec_type,field_order,start_time,duration,avg_frame_rate,nb_read_frames -of json $Path
    Assert-Timing ($LASTEXITCODE -eq 0) 'Stream probe failed'
    $streams = ($raw -join '' | ConvertFrom-Json).streams
    $v = $streams | Where-Object codec_type -eq video
    $a = $streams | Where-Object codec_type -eq audio
    $n = $Case.Frames
    Assert-Timing ([int]$v.nb_read_frames -eq $n) "Expected $n frames, got $($v.nb_read_frames)"
    Assert-Timing ([bool]$a -eq [bool]$Case.Sound) 'Audio stream presence changed'
    # Compare audible pulse positions, not just stream starts (AAC has encoder delay).
    $options = @('-vf', 'crop=16:16:16:16,blackframe=amount=0:threshold=128')
    if ($a) { $options += @('-af', 'asetpts=PTS-STARTPTS,silencedetect=n=-26dB:d=0.1') }
    $log = & ffmpeg -nostdin -v info -xerror -i $Path @options -f null - 2>&1
    Assert-Timing ($LASTEXITCODE -eq 0) 'Full video/audio decode failed'
    $text = $log -join [Environment]::NewLine
    $flashes = [regex]::Matches($text, 'frame:\s*(\d+)\s+pblack:0\s') | ForEach-Object { [int]$_.Groups[1].Value }
    Assert-Timing (($flashes -join ',') -eq "$($n/5),$($n*7/10),$($n-1)") "Missing or shifted frame markers: $flashes"
    $result = @{ Rate = $v.avg_frame_rate; Order = $v.field_order }
    if ($a) {
        $offset = [double]$a.start_time - [double]$v.start_time
        $times = [regex]::Matches($text, 'silence_end: ([0-9.]+)')
        Assert-Timing ($times.Count -ge 2) 'Missing audio markers'
        $result.Pulses = @(foreach ($i in 0,1) { $offset + [double]$times[$i].Groups[1].Value })
        $result.Tail = $offset + [double]$a.duration - [double]$v.duration
        $result.Offset = $offset
    }
    return $result
}

try {
    foreach ($sub in 'lib','queue','temp') { [void][IO.Directory]::CreateDirectory((Join-Path $dir.FullName $sub)) }
    $env:TEMP = Join-Path $dir.FullName 'temp'
    [void][IO.Directory]::CreateDirectory($inputs)
    foreach ($src in 'video_encode.ps1','lib\VideoBatch.ps1','lib\VideoRender.ps1') {
        [IO.File]::Copy((Join-Path $root $src), (Join-Path $dir.FullName $src))
    }
    @{ EncoderPreference = $Encoder; GOP = 1 } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir.FullName 'queue\batch_settings.json')
    $cases = @(
        @{ Name='Μικρό [1].mpg'; Field='TFF'; Frames=100; VideoDelay='0'; AudioDelay='0'; Sound='3.1' }
        @{ Name='early.vob'; Field='TFF'; Frames=100; VideoDelay='0.28'; AudioDelay='0'; Sound='4.2' }
        @{ Name='late.mpeg'; Field='BFF'; Frames=120; VideoDelay='0'; AudioDelay='0.35'; Sound='5.25' }
        @{ Name='silent.mpg'; Field='BFF'; Frames=120; VideoDelay='0'; Sound='' }
    )
    foreach ($case in $cases) { New-InterlacedFixture $case (Join-Path $inputs $case.Name) }
    $encoderScript = Join-Path $dir.FullName 'video_encode.ps1'
    $log = & pwsh -NoProfile -File $encoderScript -TargetPath $inputs -Batch -Jobs 2 2>&1
    Assert-Timing ($LASTEXITCODE -eq 0) "Batch failed: $log"
    if ($Encoder -ne 'auto') {
        Assert-Timing (@($log -match "Encoder: $Encoder").Count -eq $cases.Count) 'Requested encoder unavailable or changed'
    }
    foreach ($field in 'TFF','BFF') {
        Assert-Timing (@($log -match "Deinterlacing $field with QTGMC").Count -eq 2) "Wrong $field detection"
    }
    foreach ($case in $cases) {
        $src = Join-Path $inputs $case.Name
        $dst = Join-Path $inputs ('encoded\' + [IO.Path]::ChangeExtension($case.Name,'mp4'))
        $before = Measure-Timing $src $case
        $after = Measure-Timing $dst $case
        Assert-Timing ($before.Rate -eq $after.Rate -and $after.Order -eq 'progressive') 'Wrong rate or field order'
        if ($case.Sound) {
            if ($case.VideoDelay -ne '0') { Assert-Timing ($before.Offset -lt -0.2) 'Missing audio lead in fixture' }
            if ($case.AudioDelay -ne '0') { Assert-Timing ($before.Offset -gt 0.2) 'Missing audio delay in fixture' }
            foreach ($i in 0,1) {
                Assert-Timing ([math]::Abs($before.Pulses[$i] - $after.Pulses[$i]) -lt 0.005) "A/V shift at pulse $i in $($case.Name)"
            }
            Assert-Timing ([math]::Abs($after.Tail) -lt 0.025) 'Audio end differs from video by more than one AAC packet'
        }
        Write-Host "PASS $($case.Name) $($case.Frames) frames, markers, audio and timing"
    }
    Assert-Timing (-not [IO.Directory]::GetFiles($inputs, '*.ffindex').Length) 'Index leaked beside a source'
    Assert-Timing (-not [IO.Directory]::GetFiles($env:TEMP, 'qtgmc_*').Length) 'AVS script or index leaked'
} finally {
    $env:TEMP = $previousTemp
    if ($dir.Parent.FullName.TrimEnd('\') -eq $base.TrimEnd('\') -and $dir.Name -match '^qtgmc-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
