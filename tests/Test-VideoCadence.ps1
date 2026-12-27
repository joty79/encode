# Preserve packet timing even when frame intervals differ or audio starts first.
[CmdletBinding()]
param([ValidateSet('auto','nvenc','x264')][string]$Encoder = 'auto')
$ErrorActionPreference = 'Stop'
$root = Join-Path (Split-Path -Parent $PSScriptRoot) 'Video'
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ('video-cadence-' + [guid]::NewGuid().ToString('N'))))

function Read-Timeline([string]$Path) {
    $raw = & ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of json $Path
    if ($LASTEXITCODE) { throw 'Could not read video timestamps.' }
    $pts = [double[]]($raw -join '' | ConvertFrom-Json).packets.pts_time
    # Compare presentation order, not B-frame decode order.
    [Array]::Sort($pts)
    $start = & ffprobe -v error -select_streams a:0 -show_entries stream=start_time -of csv=p=0 $Path
    if ($LASTEXITCODE -or -not $start) { throw 'No audio start time.' }
    $log = & ffmpeg -nostdin -v info -xerror -i $Path -af 'asetpts=PTS-STARTPTS,silencedetect=n=-26dB:d=0.1' -vf 'blackframe=amount=0:threshold=128' -f null - 2>&1
    if ($LASTEXITCODE) { throw 'Could not decode the full video and audio.' }
    $text = $log -join [Environment]::NewLine
    $pulses = [regex]::Matches($text, 'silence_end: ([0-9.]+)')
    if ($pts.Length -ne 120 -or [regex]::Matches($text, 'frame:\s*\d+\s+pblack:').Count -ne 120 -or $pulses.Count -lt 2) {
        throw 'Missing video frames or audio markers.'
    }
    $sound = @(foreach ($i in 0,1) { [double]$start + [double]$pulses[$i].Groups[1].Value - $pts[0] })
    @{ Times = $pts; Audio = $sound }
}

try {
    foreach ($sub in 'lib','queue','sources') { [void][IO.Directory]::CreateDirectory((Join-Path $dir.FullName $sub)) }
    foreach ($part in 'video_encode.ps1','lib\VideoBatch.ps1','lib\VideoRender.ps1') {
        [IO.File]::Copy((Join-Path $root $part), (Join-Path $dir.FullName $part))
    }
    @{ EncoderPreference = $Encoder; GOP = 1 } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir.FullName 'queue\batch_settings.json')
    $sources = Join-Path $dir.FullName 'sources'
    $tone = 'aevalsrc=if(between(t\,0.5\,0.6)+between(t\,3.5\,3.6)\,0.6*sin(2*PI*1000*t)\,0):s=48000:d=4'
    foreach ($case in 'delayed','uneven') {
        $filter = if ($case -eq 'delayed') { 'setpts=PTS+0.2/TB' }
                  else { "settb=1/1000,setpts='floor(N/3)*100+if(eq(mod(N,3),0),0,if(eq(mod(N,3),1),12,66))'" }
        $timeBase = if ($case -eq 'delayed') { '1/30' } else { '1/1000' }
        $source = Join-Path $sources "$case.mp4"
        & ffmpeg -v error -nostdin -n -xerror -f lavfi -i 'testsrc2=s=640x360:r=30:d=4' -itsoffset 0.18 -f lavfi -i $tone -vf $filter -enc_time_base:v $timeBase -fps_mode:v passthrough -c:v libx264 -bf 0 -preset veryfast -c:a aac $source
        if ($LASTEXITCODE) { throw 'Fixture creation failed.' }
    }
    $scriptPath = Join-Path $dir.FullName 'video_encode.ps1'
    $messages = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $scriptPath -Batch -TargetPath $sources -Jobs 2 2>&1
    if ($LASTEXITCODE) { throw "Batch failed. $messages" }
    if ($Encoder -ne 'auto' -and @($messages -match "Encoder: $Encoder").Count -ne 2) { throw 'Unexpected encoder.' }
    foreach ($case in 'delayed','uneven') {
        $a = Read-Timeline (Join-Path $sources "$case.mp4")
        $b = Read-Timeline (Join-Path $sources "encoded\$case.mp4")
        if ($case -eq 'uneven' -and ($a.Times[1] - $a.Times[0]) -gt 0.015) { throw 'Missing short frame interval.' }
        $maxDelta = 0.0
        for ($i = 1; $i -lt $a.Times.Length; $i++) {
            $delta = ($a.Times[$i] - $a.Times[0]) - ($b.Times[$i] - $b.Times[0])
            $maxDelta = [Math]::Max($maxDelta, [Math]::Abs($delta))
        }
        $maxAudio = [Math]::Max([Math]::Abs($a.Audio[0] - $b.Audio[0]), [Math]::Abs($a.Audio[1] - $b.Audio[1]))
        if ($maxDelta -gt 0.0001 -or $maxAudio -gt 0.001) { throw "Unexpected timing shift ($maxDelta video, $maxAudio audio)." }
        Write-Host "PASS $case, 120 frames, max PTS shift $([Math]::Round($maxDelta * 1e6)) us, audio shift $([Math]::Round($maxAudio * 1e6)) us"
    }
} finally {
    if ($dir.Parent.FullName.TrimEnd('\') -eq $base.TrimEnd('\') -and $dir.Name -match '^video-cadence-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
