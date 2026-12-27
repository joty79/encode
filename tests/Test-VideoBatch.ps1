# Run against private settings and synthetic video only.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Join-Path (Split-Path -Parent $PSScriptRoot) 'Video'
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ("video-batch-" + [guid]::NewGuid().ToString('N'))))
$encoder = Join-Path $dir.FullName 'video_encode.ps1'
$pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
function Assert-Video($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}
try {
    foreach ($sub in 'lib', 'queue', 'mixed [A] & B', 'same', 'retry') {
        [void][IO.Directory]::CreateDirectory((Join-Path $dir.FullName $sub))
    }
    foreach ($src in 'video_encode.ps1', 'lib\VideoBatch.ps1', 'lib\VideoRender.ps1') {
        [IO.File]::Copy((Join-Path $root $src), (Join-Path $dir.FullName $src))
    }
    $settings = Join-Path $dir.FullName 'queue\batch_settings.json'
    '{"EncoderPreference":"x264","GOP":1}' | Set-Content -LiteralPath $settings
    $mixed = Join-Path $dir.FullName 'mixed [A] & B'
    foreach ($rate in 24, 50) {
        $dst = Join-Path $mixed "$rate.mp4"
        & ffmpeg -v error -n -f lavfi -i "color=c=blue:s=320x240:r=$rate" -t 3 -c:v libx264 -pix_fmt yuv420p $dst
        Assert-Video ($LASTEXITCODE -eq 0) 'Fixture generation failed'
    }
    # A folder preflight must retain the user's ordering, literal names, failure
    # entries and overlap handling, even when bypassing provider cmdlets.
    . (Join-Path $dir.FullName 'lib\VideoBatch.ps1')
    $orderDir = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName 'order [2]')).FullName
    foreach ($leaf in 'b.MP4','a.mp4','C.mkv','d.avi','hidden.mp4','readme.txt') {
        [IO.File]::WriteAllText((Join-Path $orderDir $leaf), 'test')
    }
    [IO.File]::SetAttributes((Join-Path $orderDir 'hidden.mp4'), [IO.FileAttributes]::Hidden)
    Push-Location -LiteralPath $dir.FullName
    try {
        $scan = Get-VideoBatch -Paths @('order [2]\C.mkv','order [2]','order [2]\a.mp4','missing.mp4')
        Assert-Video (($scan.Files.Name -join ',') -ceq 'C.mkv,a.mp4,b.MP4,d.avi' -and
            $scan.Entries.Count -eq 5 -and $scan.Entries[-1] -eq 'missing.mp4') 'Order, hidden files, duplicate input or retry changed'
    } finally { Pop-Location }
    $existing = [IO.Directory]::CreateDirectory((Join-Path $orderDir 'encoded\b.mp4'))
    $caught = $false
    try { $null = Get-VideoBatch -Paths @($orderDir) }
    catch { $caught = $_.Exception.Message -like 'Output already exists*' }
    Assert-Video ($caught -and $existing.Exists) 'An existing output directory at a planned filename must block the batch'

    # Replay only the first prompt in a disposable copy. The key stub never
    # supplies Enter. A counter catches unwanted scans even on a fast machine.
    $menu = Join-Path $dir.FullName 'preview.ps1'
    $source = [IO.File]::ReadAllText($encoder)
    $readKey = '$k = [Console]::ReadKey($true)'
    $at = $source.IndexOf($readKey, $source.IndexOf('        Print-IntroScreen', [StringComparison]::Ordinal), [StringComparison]::Ordinal)
    Assert-Video ($at -ge 0) 'Menu prompt missing'
    $keys = @'
if ($previewAction -and -not $sent) {
            $sent = $true
            $k = [ConsoleKeyInfo]::new('i','I',$false,$false,$false)
        } else {
            Write-Host "MENU STOP idet=$script:scans"
            exit 0
        }
'@
    $scan = @'
$script:scans++
    if ($previewAction -eq 'failure') { return @{ Succeeded = $false; ExitCode = 17 } }
    $idetOut = & ffmpeg
'@
    $source = $source.Remove($at,$readKey.Length).Insert($at,$keys)
    $source = $source.Replace('$idetOut = & ffmpeg', $scan).Replace('$previewIndex = 0', '$script:scans = 0; $previewIndex = 0')
    $source = $source.Insert($source.IndexOf('param (', [StringComparison]::Ordinal) + 'param ('.Length, '[string]$previewAction,')
    [void][scriptblock]::Create($source)
    [IO.File]::WriteAllText($menu,$source)
    foreach ($action in 'open','manual','failure') {
        [string[]]$options = if ($action -eq 'open') { '-SerialProbe' } else { '-previewAction',$action }
        $log = & $pwsh -NoProfile -File $menu -TargetPath $dst @options
        Assert-Video ($LASTEXITCODE -eq 0 -and ($log -match 'Interlaced: No \(metadata\)') -and ($log -match 'Check interlacing')) 'Missing metadata or I key'
        if ($action -eq 'open') { Assert-Video ($log -match 'MENU STOP idet=0') 'MP4 must not auto-scan' }
        else {
            Assert-Video ($log -match 'MENU STOP idet=1') 'I must run one scan'
            if ($action -eq 'failure') { Assert-Video ($log -match 'Unknown \(idet failed, exit 17\)') 'Scan failure hidden' }
            else { Assert-Video ($log -match 'Interlaced: .*\(idet[\w ]*\)') 'Missing manual scan result' }
        }
    }
    # Reuse the production helpers with private inputs. Check both the serial
    # fallback and the short-lived read guard before exercising the batch.
    & {
        $ast = [Management.Automation.Language.Parser]::ParseFile($encoder, [ref]$null, [ref]$null)
        foreach ($fn in $ast.EndBlock.Statements) {
            if ($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $fn.Name -in 'Test-NvdecInput','Get-VideoInfo','Test-QTGMCExtension','Start-VideoReadAhead','Stop-VideoReadAhead','Stop-VideoProbeProcess') {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
        }
        $testFile = [IO.FileInfo]::new($dst)
        $SerialProbe = $true
        Assert-Video ($null -eq (Start-VideoReadAhead $testFile)) 'Serial mode must skip read-ahead'
        $SerialProbe = $false
        $probe = Start-VideoReadAhead $testFile
        if ($PSVersionTable.PSVersion.Major -ge 7 -and [IO.DriveInfo]::new($dir.Root.FullName).DriveType -eq 'Fixed') {
            Assert-Video ($null -ne $probe) 'Local read-ahead did not start'
        }
        if ($probe) {
            try {
                $info = Get-VideoInfo $dst -ProbeJob $probe
                Assert-Video ($info.Succeeded -and $info.FrameRate -eq 50) 'Read-ahead returned unexpected metadata'
                $probe.Limit.Cancel()
                Assert-Video (-not $probe.Guard.IsClosed) 'Planning must own the guard until the source has been rechecked'
            } finally { Stop-VideoReadAhead $probe }
            Assert-Video $probe.Guard.IsClosed 'The guard must close after planning'
            $probe = Start-VideoReadAhead $testFile
            try {
                $probe.Limit.Cancel()
                Assert-Video $probe.Guard.IsClosed 'A stalled render must not keep the next file locked'
                Assert-Video ($null -eq (Get-VideoInfo $dst -ProbeJob $probe)) 'An expired probe must never provide metadata'
            } finally { Stop-VideoReadAhead $probe }
            $writer = [IO.File]::Open($dst, 'Open', 'ReadWrite', 'None')
            try {
                Assert-Video ($null -eq (Start-VideoReadAhead $testFile)) 'Unavailable read guard must fall back to serial probing'
            } finally { $writer.Dispose() }
        }
    }

    # Keep identical media so only the extension can change the automatic decision.
    foreach ($ext in 'mpg','MPEG','vob') {
        $legacy = Join-Path $dir.FullName "sample.$ext"
        [IO.File]::Copy($dst,$legacy)
        $log = & $pwsh -NoProfile -File $menu -TargetPath $legacy
        Assert-Video ($LASTEXITCODE -eq 0 -and ($log -match 'MENU STOP idet=1') -and -not ($log -match 'information only')) "Missing automatic idet for $ext"
    }
    Write-Host 'PASS: metadata, manual and failed idet, automatic MPG/MPEG/VOB scan.'

    $log = & $pwsh -NoProfile -File $encoder -TargetPath $mixed -Batch -Jobs 2
    Assert-Video ($LASTEXITCODE -eq 0 -and -not ($log -match 'NVDEC ->')) 'x264 must use CPU decode'
    foreach ($rate in 24, 50) {
        $dst = Join-Path $mixed "encoded\$rate.mp4"
        $keys = & ffprobe -v error -select_streams v:0 -skip_frame nokey -show_entries frame=pts_time -of json $dst
        $times = @((($keys -join '') | ConvertFrom-Json).frames.pts_time)
        # B-frames plus make_zero can offset the first PTS. The intervals must still be one second.
        Assert-Video ($LASTEXITCODE -eq 0 -and $times.Count -eq 3 -and
            [math]::Abs(([double]$times[1] - [double]$times[0]) - 1) -lt 0.0001 -and
            [math]::Abs(([double]$times[2] - [double]$times[1]) - 1) -lt 0.0001) "Wrong GOP at $rate fps ($times)"
    }

    $before = (Get-FileHash -LiteralPath $dst).Hash
    $null = & $pwsh -NoProfile -File $encoder -TargetPath $mixed -Batch
    Assert-Video ($LASTEXITCODE -ne 0 -and (Get-FileHash -LiteralPath $dst).Hash -eq $before) 'Existing target replaced'
    $same = Join-Path $dir.FullName 'same'
    foreach ($name in 'a.mp4', 'b.mp4', 'b.mkv') { [IO.File]::Copy($dst, (Join-Path $same $name)) }
    $null = & $pwsh -NoProfile -File $encoder -TargetPath $same -Batch
    Assert-Video ($LASTEXITCODE -ne 0 -and -not [IO.Directory]::Exists((Join-Path $same 'encoded'))) 'Collision must stop the batch before the first encode'

    $retry = Join-Path $dir.FullName 'retry'
    [IO.File]::WriteAllText((Join-Path $retry 'a.mp4'), 'bad video')
    [IO.File]::Copy($dst, (Join-Path $retry 'b.mp4'))
    $null = & $pwsh -NoProfile -File $encoder -TargetPath $retry -Batch 2>$null
    Assert-Video ($LASTEXITCODE -ne 0 -and [IO.File]::Exists((Join-Path $retry 'encoded\b.mp4'))) 'One bad input blocked the next video'
    Assert-Video (@(Get-ChildItem -LiteralPath (Join-Path $retry 'encoded') -File -Force).Count -eq 1) 'Unexpected partial file'

    # Legacy settings omit Decode. An explicit CPU preference must still take precedence.
    foreach ($mode in 'default', 'cpu', 'saved') {
        $source = Join-Path $dir.FullName "$mode.mp4"
        [IO.File]::Copy((Join-Path $mixed '24.mp4'), $source)
        $options = @()
        if ($mode -eq 'saved') {
            '{"EncoderPreference":"auto","GOP":1,"Decode":"CPU"}' | Set-Content -LiteralPath $settings
        } else {
            '{"EncoderPreference":"auto","GOP":1}' | Set-Content -LiteralPath $settings
            if ($mode -eq 'cpu') { $options = @('-Decode', 'CPU') }
        }
        $log = & $pwsh -NoProfile -File $encoder -TargetPath $source -Batch @options
        $status = $LASTEXITCODE
        Assert-Video ($status -eq 0 -and [IO.File]::Exists((Join-Path $dir.FullName "encoded\$mode.mp4"))) "Failed $mode decode"
        $expectGpu = $mode -eq 'default' -and [bool]($log -match 'Encoder: NVENC')
        Assert-Video ([bool]($log -match 'NVDEC -> NVENC') -eq $expectGpu) "Wrong decode choice for $mode"
    }

    # Keep the MP4 index and duration intact but break ten H.264 length prefixes.
    # FFmpeg otherwise returns 0 even though the decoded output loses ten frames.
    $clean = Join-Path $mixed '24.mp4'
    $packets = & ffprobe -v error -select_streams v:0 -show_entries packet=pos,size -of json $clean
    Assert-Video ($LASTEXITCODE -eq 0) 'Could not locate video packets'
    $videoPackets = @(($packets -join '' | ConvertFrom-Json).packets)
    Assert-Video ($videoPackets.Count -eq 72) 'Unexpected video packet count'
    $damaged = [IO.File]::ReadAllBytes($clean)
    foreach ($packet in $videoPackets[24..33]) {
        Assert-Video ([int]$packet.size -gt 4) 'Short fixture packet'
        [array]::Copy([byte[]](127,255,255,255), 0, $damaged, [int]$packet.pos, 4)
    }
    '{"EncoderPreference":"auto","GOP":1}' | Set-Content -LiteralPath $settings
    foreach ($jobCount in 1, 2) {
        $pair = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName "damaged-$jobCount")).FullName
        [IO.File]::WriteAllBytes((Join-Path $pair 'bad.mp4'), $damaged)
        [IO.File]::Copy($clean, (Join-Path $pair 'good.mp4'))
        $log = & $pwsh -NoProfile -File $encoder -TargetPath $pair -Batch -Jobs $jobCount 2>&1
        $exitCode = $LASTEXITCODE
        $outputs = @(Get-ChildItem -LiteralPath (Join-Path $pair 'encoded') -File -Force)
        Assert-Video ($exitCode -eq 1 -and $outputs.Count -eq 1 -and $outputs[0].Name -eq 'good.mp4') "Dropped frames accepted or stage leaked with $jobCount job(s)"
        if ($log -match 'NVDEC -> NVENC \(bad.mp4\)') {
            Assert-Video (@($log -match 'Retrying with CPU decode').Count -eq 1) 'Damaged video needs exactly one CPU retry'
        }
        $frames = & ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 $outputs[0].FullName
        Assert-Video ($LASTEXITCODE -eq 0 -and $frames -eq 72) 'Healthy input lost frames'
    }

    # Saved CUDA preference applies only when resizing and NVDEC are both enabled.
    '{"EncoderPreference":"auto","GOP":1,"ResizeWidth":256,"ResizeEngine":"CUDA"}' | Set-Content -LiteralPath $settings
    foreach ($case in 'saved-gpu','cpu-filter','cpu-decode','smaller','disable') {
        $source = Join-Path $dir.FullName "$case.mp4"
        [IO.File]::Copy($clean, $source)
        $options = switch ($case) {
            'cpu-filter' { '-ResizeEngine','CPU' }
            'cpu-decode' { '-Decode','CPU' }
            'smaller'    { '-ResizeWidth','640' }
            'disable'    { '-ResizeWidth','0' }
            default      { @() }
        }
        $log = & $pwsh -NoProfile -File $encoder -TargetPath $source -Batch @options
        $status = $LASTEXITCODE
        $file = Join-Path $dir.FullName "encoded\$case.mp4"
        Assert-Video ($status -eq 0 -and [IO.File]::Exists($file)) "Failed resize for $case"
        $expected = if ($case -in 'smaller','disable') { '320x240' } else { '256x192' }
        $size = & ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x $file
        Assert-Video ($LASTEXITCODE -eq 0 -and $size -eq $expected) "Unexpected dimensions for $case ($size)"
        $expectScale = $case -eq 'saved-gpu' -and [bool]($log -match 'Encoder: NVENC')
        Assert-Video ([bool]($log -match 'CUDA resize') -eq $expectScale) "Wrong resize engine for $case"
    }

    # Fault injection at the process boundary. Verify retry, late collision and validation failure.
    . (Join-Path $root 'lib\VideoRender.ps1')
    $file = Get-Item -LiteralPath (Join-Path $retry 'b.mp4')
    $plan = @{ File = $file; Avs = $null; Duration = 3; Nvdec = $true; Filters = @('-vf','scale=256:-2')
        CudaScale = 'scale_cuda=256:-2:interp_algo=lanczos:use_filters=1'; EncoderArgs = @('-pix_fmt','yuv420p') }
    $target = Join-Path $retry 'encoded\b.mp4'
    [IO.File]::Delete($target)
    function Invoke-FFmpegWithProgress {
        param($FFmpegArgs, $TotalSec, $Label)
        $script:calls++
        $script:renderArgs.Add($FFmpegArgs)
        [IO.File]::WriteAllText($FFmpegArgs[-1], 'staging')
        if ($FFmpegArgs -contains '-hwaccel') { return 1 }
        if ($script:late) { [IO.File]::WriteAllText($target, 'concurrent writer') }
        return 0
    }
    function ffprobe {
        $script:LASTEXITCODE = $script:probeCode
        '{"streams":[{"codec_name":"h264","width":320,"height":240}],"format":{"bit_rate":"1000"}}'
    }
    foreach ($scenario in 'invalid','late','success') {
        $script:calls = 0
        $script:renderArgs = [Collections.Generic.List[object]]::new()
        $script:late = $scenario -eq 'late'
        $script:probeCode = if ($scenario -eq 'invalid') { 1 } else { 0 }
        $published = @(Invoke-VideoRender $plan)
        Assert-Video ($script:calls -eq 2) 'Expected exactly one CPU fallback'
        $gpuArgs, $cpuArgs = $script:renderArgs
        Assert-Video ($gpuArgs -contains '-xerror' -and $cpuArgs -contains '-xerror') 'Both attempts must reject decode errors'
        Assert-Video ($gpuArgs -contains $plan.CudaScale -and $gpuArgs -notcontains 'scale=256:-2') 'GPU used software filter'
        Assert-Video ($cpuArgs -contains 'scale=256:-2' -and $cpuArgs -notcontains $plan.CudaScale -and
            $cpuArgs -notcontains '-hwaccel' -and $cpuArgs -contains 'yuv420p') 'Incomplete software resize fallback'
        Assert-Video (($published.Count -eq 1) -eq ($scenario -eq 'success')) 'Unexpected success status'
        if ($script:late) {
            Assert-Video ([IO.File]::ReadAllText($target) -eq 'concurrent writer') 'Overwrote a late target'
            [IO.File]::Delete($target)
        }
        Assert-Video (@(Get-ChildItem -LiteralPath (Join-Path $retry 'encoded') -Force -Filter '.encode-*').Count -eq 0) 'Stage leaked'
    }
    # A successful FFmpeg exit must not publish a truncated or silent QTGMC result.
    $src = Join-Path $retry 'guard.mpg'
    [IO.File]::WriteAllText($src, 'test')
    $target = Join-Path $retry 'encoded\guard.mp4'
    $plan.File = Get-Item -LiteralPath $src
    $plan.Nvdec = $false
    $plan.Avs = Join-Path $retry 'test.avs'
    $plan.HasAudio = $true
    function ffprobe {
        $script:LASTEXITCODE = 0
        if ($args[-1] -eq $plan.Avs) {
            return '{"streams":[{"nb_frames":"75","duration":"3.000000"}]}'
        }
        $frames = if ($scenario -eq 'lost-frame') { 74 } else { 75 }
        $streams = @(@{codec_type='video'; codec_name='h264'; width=320; height=240; nb_frames=$frames})
        if ($scenario -ne 'no-audio') { $streams += @{codec_type='audio'; duration='3.000000'} }
        @{ streams=$streams; format=@{bit_rate='1000'} } | ConvertTo-Json -Depth 4 -Compress
    }
    foreach ($scenario in 'no-overlap','lost-frame','no-audio','success') {
        $script:calls = 0
        $plan.AudioOffset = if ($scenario -eq 'no-overlap') { 3.0 } else { -0.125 }
        [IO.File]::WriteAllText($plan.Avs, 'test')
        [IO.File]::WriteAllText("$($plan.Avs).ffindex", 'index')
        $published = @(Invoke-VideoRender $plan)
        Assert-Video ($script:calls -eq [int]($scenario -ne 'no-overlap')) "Wrong render count for $scenario"
        Assert-Video (($published.Count -eq 1) -eq ($scenario -eq 'success')) "Wrong QTGMC status for $scenario"
        Assert-Video ([IO.File]::Exists($target) -eq ($scenario -eq 'success')) "Wrong QTGMC publication for $scenario"
        Assert-Video (-not [IO.File]::Exists($plan.Avs) -and -not [IO.File]::Exists("$($plan.Avs).ffindex")) 'QTGMC temp file leaked'
        Assert-Video (@(Get-ChildItem -LiteralPath (Join-Path $retry 'encoded') -Force -Filter '.encode-*').Count -eq 0) 'Stage leaked'
    }
    Write-Host 'PASS: mixed rates, x264, preflight, damaged packets, NVDEC and resize fallback, late collision and QTGMC validation.'
} finally {
    $expectedParent = [IO.Path]::GetFullPath($base).TrimEnd('\')
    if ($dir.Parent.FullName.TrimEnd('\') -eq $expectedParent -and $dir.Name -match '^video-batch-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
