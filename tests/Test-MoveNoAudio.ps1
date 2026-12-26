#Requires -Version 7.2
# Check Audio (no_audio\Move-NoAudio.ps1): classification, move safety, non-interactive report and
# screen previews. A fake ffprobe (.cmd shim) gives each probe outcome; real ffmpeg samples run
# too when ffmpeg is on PATH.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path $PSScriptRoot -Parent
$script = Join-Path $repo 'no_audio\Move-NoAudio.ps1'
. (Join-Path $repo 'no_audio\lib\AudioCheck.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) "CheckAudioTest-$([guid]::NewGuid().ToString('N'))"
$originalPath = $env:PATH
$originalMode = $env:FFPROBE_TEST_MODE
$pass = 0; $fail = 0

function Check([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $Name" -ForegroundColor Red }
}
function Plain([string[]]$Lines) { ($Lines | ForEach-Object { $_ -replace "`e\[[0-9;?]*[a-zA-Z]", '' }) -join "`n" }

$audioJson = '{"streams":[{"index":0,"codec_type":"video","codec_name":"h264","disposition":{"attached_pic":0}},{"index":1,"codec_type":"audio","codec_name":"aac","channels":2}],"format":{"duration":"12.5"}}'
$noAudioJson = '{"streams":[{"index":0,"codec_type":"video","codec_name":"h264","disposition":{"attached_pic":0}}],"format":{"duration":"3"}}'
$tsJson = '{"programs":[{"streams":[{"index":0,"codec_type":"video"},{"index":1,"codec_type":"audio"}]}],"streams":[{"index":0,"codec_type":"video","codec_name":"h264"},{"index":1,"codec_type":"audio","codec_name":"aac","channels":1}],"format":{}}'
$coverOnlyJson = '{"streams":[{"index":0,"codec_type":"video","codec_name":"mjpeg","disposition":{"attached_pic":1}}],"format":{}}'
$emptyJson = '{"streams":[],"format":{}}'

try {
    # ---- classification rules (data layer) -------------------------------------------------
    $r = ConvertTo-AudioCheckResult 0 $audioJson ''
    Check ($r.Status -eq 'Audio' -and $r.Audio.Count -eq 1 -and $r.Video -eq 1 -and $r.Duration -eq 12.5) 'audio JSON is Audio'
    Check ((Format-AudioCheckTrack $r.Audio[0]) -eq 'aac 2ch') 'track label'
    Check ((ConvertTo-AudioCheckResult 0 $noAudioJson '').Status -eq 'NoAudio') 'video without audio is NoAudio'
    $r = ConvertTo-AudioCheckResult 0 $tsJson ''
    Check ($r.Status -eq 'Audio' -and $r.Audio.Count -eq 1) '.ts program copies do not make an error or a second track'
    $r = ConvertTo-AudioCheckResult 0 $audioJson '[h264 @ 0000021f5a] corrupt frame'
    Check ($r.Status -eq 'Audio' -and $r.Warning -eq '[h264] corrupt frame') 'stderr on success is a warning, not an error'
    Check ((ConvertTo-AudioCheckResult 0 $coverOnlyJson '').Status -eq 'Error') 'cover picture only is not "no audio"'
    Check ((ConvertTo-AudioCheckResult 0 $emptyJson '').Status -eq 'Error') 'no streams is an error'
    Check ((ConvertTo-AudioCheckResult 0 'video' '').Status -eq 'Error') 'non-JSON output is an error'
    Check ((ConvertTo-AudioCheckResult 0 '' '').Status -eq 'Error') 'empty output is an error (never "no audio")'
    $r = ConvertTo-AudioCheckResult 1 '' 'C:\x\a b.mp4: Invalid data found when processing input' 'C:\x\a b.mp4'
    Check ($r.Status -eq 'Error' -and $r.Error -eq 'Invalid data found when processing input') 'nonzero exit is an error, path removed'
    Check ((ConvertTo-AudioCheckResult 3 '' '').Error -like '*exit code 3*') 'nonzero exit without text names the code'
    Check ((Format-AudioCheckDuration 3725) -eq '1:02:05' -and (Format-AudioCheckDuration 65) -eq '1:05') 'duration format'
    Check ((Format-AudioCheckSize 1536) -eq '2 KB' -and (Format-AudioCheckSize (5MB)) -eq '5.0 MB') 'size format (invariant)'

    # ---- move safety --------------------------------------------------------------------------
    $mv = Join-Path $root 'move'
    New-Item -ItemType Directory -Force $mv | Out-Null
    $src = Join-Path $mv 'clip [1].mp4'
    Set-Content -LiteralPath $src -Value 'source' -NoNewline
    $m = Move-AudioCheckFile $src
    Check ($m.Ok -and -not (Test-Path -LiteralPath $src) -and (Get-Content -LiteralPath $m.Destination -Raw) -eq 'source') 'move into no_audio (wildcard characters in name)'
    Set-Content -LiteralPath $src -Value 'second' -NoNewline
    $m = Move-AudioCheckFile $src
    Check (-not $m.Ok -and $m.Error -like 'Already exists*' -and (Test-Path -LiteralPath $src)) 'collision refused, source kept'
    Check ((Get-Content -LiteralPath (Join-Path $mv 'no_audio\clip [1].mp4') -Raw) -eq 'source') 'existing destination unchanged'
    $m = Move-AudioCheckFile (Join-Path $mv 'gone.mp4')
    Check (-not $m.Ok -and $m.Error -like '*no longer there*') 'missing source reported'

    # ---- whole script with a fake ffprobe -----------------------------------------------------
    $shim = Join-Path $root 'shim'
    $emptyPath = Join-Path $root 'empty-path'
    New-Item -ItemType Directory -Force $shim, $emptyPath | Out-Null
    Set-Content -LiteralPath (Join-Path $shim 'ffprobe.cmd') -Encoding Ascii -Value @'
@echo off
if "%FFPROBE_TEST_MODE%"=="nonzero" ( echo synthetic probe failure 1>&2 & exit /b 23 )
if "%FFPROBE_TEST_MODE%"=="invalid" ( echo video & exit /b 0 )
set DEEP=0
echo %* | "%SystemRoot%\System32\find.exe" "-probesize" >nul && set DEEP=1
if "%FFPROBE_TEST_MODE%%DEEP%"=="late1" ( type "%~dp0audio.json" & exit /b 0 )
if "%FFPROBE_TEST_MODE%%DEEP%"=="late0" ( type "%~dp0noaudio.json" & exit /b 0 )
if "%FFPROBE_TEST_MODE%%DEEP%"=="deepfail1" ( echo deep read failed 1>&2 & exit /b 5 )
if "%FFPROBE_TEST_MODE%%DEEP%"=="deepfail0" ( type "%~dp0noaudio.json" & exit /b 0 )
type "%~dp0%FFPROBE_TEST_MODE%.json"
'@
    foreach ($p in @(@('audio', $audioJson), @('noaudio', $noAudioJson), @('ts', $tsJson))) { Set-Content -LiteralPath (Join-Path $shim "$($p[0]).json") -Value $p[1] -Encoding Ascii }

    function Invoke-Case([string]$Name, [string]$Mode, [switch]$Move, [switch]$Collision) {
        $dir = Join-Path $root $Name
        New-Item -ItemType Directory -Force $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'sample.mp4') -Value 'source' -NoNewline
        Set-Content -LiteralPath (Join-Path $dir 'notes.txt') -Value 'not a video'
        if ($Collision) { New-Item -ItemType Directory -Force (Join-Path $dir 'no_audio') | Out-Null; Set-Content -LiteralPath (Join-Path $dir 'no_audio\sample.mp4') -Value 'existing' -NoNewline }
        $env:FFPROBE_TEST_MODE = $Mode
        $env:PATH = if ($Mode -eq 'missing') { $emptyPath } else { $shim }
        $argv = @('-NoProfile', '-File', $script, '-TargetDirectory', $dir, '-NonInteractive')
        if ($Move) { $argv += '-Move' }
        $out = & (Join-Path $PSHOME 'pwsh.exe') @argv 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
        $env:PATH = $originalPath
        @{ Out = ($out -join "`n"); Code = $code; Source = (Test-Path -LiteralPath (Join-Path $dir 'sample.mp4')); Dest = (Join-Path $dir 'no_audio\sample.mp4') }
    }

    $c = Invoke-Case 'missing' 'missing' -Move
    Check ($c.Code -eq 1 -and $c.Source -and $c.Out -match 'Errors \(1\)' -and $c.Out -match 'not found on PATH') 'no ffprobe: error, not moved, exit 1'
    $c = Invoke-Case 'nonzero' 'nonzero' -Move
    Check ($c.Code -eq 1 -and $c.Source -and $c.Out -match 'synthetic probe failure') 'ffprobe failure: error, not moved'
    $c = Invoke-Case 'invalid' 'invalid' -Move
    Check ($c.Code -eq 1 -and $c.Source -and $c.Out -match 'could not be read') 'unreadable output: error, not moved'
    $c = Invoke-Case 'audio' 'audio' -Move
    Check ($c.Code -eq 0 -and $c.Source -and $c.Out -match 'With audio \(1\)' -and $c.Out -match 'aac 2ch') 'audio: listed, not moved'
    $c = Invoke-Case 'late' 'late' -Move
    Check ($c.Code -eq 0 -and $c.Source -and $c.Out -match 'With audio \(1\)') 'audio found only by the deep read: not moved (Fable review)'
    $c = Invoke-Case 'deepfail' 'deepfail' -Move
    Check ($c.Code -eq 1 -and $c.Source -and $c.Out -match 'Errors \(1\)' -and $c.Out -match 'deeper read failed') 'deep read fails: error, not moved'

    # Relative folder: relative to PowerShell's location (Fable review), and a drive root from "%V".
    $rel = Join-Path $root 'rel'
    New-Item -ItemType Directory -Force (Join-Path $rel 'sub') | Out-Null
    Set-Content -LiteralPath (Join-Path $rel 'sub\x.mp4') -Value 'x' -NoNewline
    $env:FFPROBE_TEST_MODE = 'audio'; $env:PATH = $shim
    $out = (& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -Command "Set-Location -LiteralPath '$rel'; & '$script' -TargetDirectory sub -NonInteractive" 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $env:PATH = $originalPath
    Check ($out -match [regex]::Escape("Check Audio: $rel\sub (1 video file)")) 'relative folder resolves against the current location'
    $drive = $root.Substring(0, 2)
    $out = (& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory "$drive`"" -NonInteractive -Jobs 1 2>&1 | ForEach-Object { "$_" }) -join "`n"
    Check ($out -match [regex]::Escape("Check Audio: $drive\ (")) 'drive root passed as  X:"  (Explorer %V) checks the root'
    $c = Invoke-Case 'ts' 'ts' -Move
    Check ($c.Code -eq 0 -and $c.Source -and $c.Out -match 'With audio \(1\)') 'ts program streams: audio'
    $c = Invoke-Case 'report' 'noaudio'
    Check ($c.Code -eq 0 -and $c.Source -and $c.Out -match 'No audio \(1\)') 'no audio without -Move: reported only'
    $c = Invoke-Case 'moved' 'noaudio' -Move
    Check ($c.Code -eq 0 -and -not $c.Source -and (Get-Content -LiteralPath $c.Dest -Raw) -eq 'source' -and $c.Out -match 'moved to no_audio') 'no audio with -Move: moved'
    $c = Invoke-Case 'collision' 'noaudio' -Move -Collision
    Check ($c.Code -eq 1 -and $c.Source -and (Get-Content -LiteralPath $c.Dest -Raw) -eq 'existing' -and $c.Out -match 'NOT moved') 'collision: not moved, exit 1'
    Check ($c.Out -match '\(1 video file\)') 'non-video files are ignored'

    # ---- screen previews (virtual, not Windows Terminal proof) --------------------------------
    $env:FFPROBE_TEST_MODE = 'noaudio'; $env:PATH = "$shim;$originalPath"
    $dir = Join-Path $root 'moved'
    Set-Content -LiteralPath (Join-Path $dir 'again.mp4') -Value 'x' -NoNewline
    function Preview([string]$Keys, [int]$W = 120, [int]$H = 30) {
        $lines = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen list -Glyphs Unicode -PreviewWidth $W -PreviewHeight $H -PreviewKeys $Keys
        , @($lines)
    }
    $f = Preview ''
    $t = Plain $f
    Check ($f.Count -eq 30) 'preview has exactly the window height'
    Check ($t -match '1 All 1' -and $t -match '3 No audio 1' -and $t -match '4 Errors 0') 'tabs show the group counts'
    Check ($t -match 'Move 1 to no_audio') 'move chip names the count'
    $t = Plain (Preview 'D3,m')
    Check ($t -match 'Move 1 file with no audio' -and $t -match 'Enter\] Move') 'M asks before moving'
    $t = Plain (Preview 'D3,m,Escape')
    Check ($t -match 'Nothing was moved' -and (Test-Path -LiteralPath (Join-Path $dir 'again.mp4'))) 'Esc cancels the move'
    $t = Plain (Preview 'D2')
    Check ($t -match 'No file with audio') 'empty group says so'
    $t = Plain (Preview 'D4,Escape')
    Check ($t -match '1 All 1 ' -and $t -notmatch 'Esc\] All') 'Esc steps back to All'
    $env:FFPROBE_TEST_MODE = 'nonzero'
    $t = Plain @(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory (Join-Path $root 'nonzero') -PreviewScreen list -Glyphs Unicode -PreviewKeys 'D4,r' 2>&1)
    Check ($t -match 'Checking 1 again' -and $t -match '4 Errors 1') 'R rechecks the errors (Fable review: crashed in preview)'
    $env:FFPROBE_TEST_MODE = 'noaudio'
    $t = Plain (Preview 'Escape')
    Check ($t -match 'Q quits') 'Esc on All never quits'
    Check ((Plain (Preview 'q')) -match 'QUIT after q') 'Q quits'
    $f = Preview 'D3' 70 20
    Check ($f.Count -eq 20 -and @((Plain $f) -split "`n" | Where-Object { $_.Length -gt 70 }).Count -eq 0) 'narrow window fits'
    $o = @(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen scan -Glyphs Unicode -Jobs 2)
    $t = Plain $o
    Check ($o[0] -match '^SCAN 1 files, 1 at a time' -and $t -match '3 No audio 1' -and $t -match 'all checked') 'worker count is capped at the number of files'
    $t = Plain (Preview 'D3,m,Enter')
    Check ($t -match 'Moved 1 file' -and -not (Test-Path -LiteralPath (Join-Path $dir 'again.mp4')) -and (Test-Path -LiteralPath (Join-Path $dir 'no_audio\again.mp4'))) 'Enter moves after the confirmation'
    $env:PATH = $originalPath

    $o = @(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen scan -Glyphs Unicode)
    Check ($LASTEXITCODE -eq 0 -and $o[0] -match '^SCAN 0 files, 0 at a time') 'empty folder needs no workers'
    Check ($null -eq (Start-AudioCheckScanner $null 0)) 'zero workers never starts a runspace pool'
    Check ((Get-AudioCheckParallelCount $dir 1).Drive -eq 'file count') 'a single file skips drive detection'
    Check ((Get-AudioCheckParallelCount $dir 1 32).Count -eq 1) 'even an explicit high limit cannot start excess workers'
    Check ((Get-AudioCheckParallelCount $dir 50 1).Count -eq 1) 'explicit serial fallback works on large batches'
    # Test the drive policy independently of this machine's actual mounts.
    & {
        function Get-Partition { [pscustomobject]@{ DiskNumber = 12 } }
        function Get-PhysicalDisk { [pscustomobject]@{ DeviceId = '12'; MediaType = $mockDrive } }
        $mockDrive = 'SSD'
        $limit = [Math]::Max(2, [Math]::Min(12, [Environment]::ProcessorCount))
        Check ((Get-AudioCheckParallelCount $dir 80).Count -eq $limit) 'SSD policy for larger folders'
        Check ((Get-AudioCheckParallelCount $dir 5).Count -eq [Math]::Min(5, $limit)) 'small SSD folders start only useful workers'
        $mockDrive = 'HDD'
        Check ((Get-AudioCheckParallelCount $dir 80).Count -eq 3) 'HDD policy'
        $mockDrive = 'Unspecified'
        Check ((Get-AudioCheckParallelCount $dir 80).Count -eq 4) 'unknown storage policy'
    }

    # ---- real files, when ffmpeg is available ---------------------------------------------------
    $ffmpeg = Get-Command ffmpeg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $ffprobe = Get-Command ffprobe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ffmpeg -and $ffprobe) {
        $real = Join-Path $root 'real'
        New-Item -ItemType Directory -Force $real | Out-Null
        & $ffmpeg.Source -v error -y -f lavfi -i testsrc=size=160x120:rate=25 -f lavfi -i sine -t 2 -c:v libx264 -c:a aac -f mpegts (Join-Path $real 'with audio.ts')
        & $ffmpeg.Source -v error -y -f lavfi -i testsrc=size=160x120:rate=25 -t 2 -c:v libx264 (Join-Path $real 'silent.mp4')
        Set-Content -LiteralPath (Join-Path $real 'broken.mkv') -Value 'not a video'
        Check ((Invoke-AudioCheckProbe $ffprobe.Source (Join-Path $real 'with audio.ts')).Status -eq 'Audio') 'real .ts with audio'
        Check ((Invoke-AudioCheckProbe $ffprobe.Source (Join-Path $real 'silent.mp4')).Status -eq 'NoAudio') 'real silent .mp4'
        Check ((Invoke-AudioCheckProbe $ffprobe.Source (Join-Path $real 'broken.mkv')).Status -eq 'Error') 'real broken file'
    } else { Write-Host 'SKIP: ffmpeg/ffprobe not on PATH, real-file checks not run.' -ForegroundColor Yellow }
} finally {
    $env:PATH = $originalPath
    $env:FFPROBE_TEST_MODE = $originalMode
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}

Write-Host "Check Audio: $pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
