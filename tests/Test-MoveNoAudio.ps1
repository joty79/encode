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

    # ---- whole script with a fake ffprobe -----------------------------------------------------
    $shim = Join-Path $root 'shim'
    $emptyPath = Join-Path $root 'empty-path'
    New-Item -ItemType Directory -Force $shim, $emptyPath | Out-Null
    Set-Content -LiteralPath (Join-Path $shim 'ffprobe.cmd') -Encoding Ascii -Value @'
@echo off
if "%FFPROBE_TEST_MODE%"=="slow" ( "%CHECKAUDIO_TEST_HOST%" -NoProfile -Command "Start-Sleep -Seconds 30" & exit /b 4 )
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

    # ---- move safety --------------------------------------------------------------------------
    $mv = Join-Path $root 'move'
    New-Item -ItemType Directory -Force $mv | Out-Null
    $src = Join-Path $mv 'clip [1].mp4'
    $fake = Join-Path $shim 'ffprobe.cmd'
    $env:FFPROBE_TEST_MODE = 'noaudio'
    Set-Content -LiteralPath $src -Value 'source' -NoNewline
    $checked = Invoke-AudioCheckProbe $fake $src
    if ($checked.Status -ne 'NoAudio') { throw $checked.Error }
    Check (-not (Move-AudioCheckFile $src).Ok) 'move requires a verified result'
    Check (-not (Move-AudioCheckFile $src (Invoke-AudioCheckProbe $fake $src -CanMove:$false)).Ok) 'report-only result cannot move'
    $m = Move-AudioCheckFile $src $checked
    if (-not $m.Ok) { throw $m.Error }
    Check ($m.Ok -and -not (Test-Path -LiteralPath $src) -and (Get-Content -LiteralPath $m.Destination -Raw) -eq 'source') 'move into no_audio (wildcard characters in name)'
    Set-Content -LiteralPath $src -Value 'second' -NoNewline
    $m = Move-AudioCheckFile $src (Invoke-AudioCheckProbe $fake $src)
    Check (-not $m.Ok -and $m.Error -like 'Already exists*' -and (Test-Path -LiteralPath $src)) 'collision refused, source kept'
    Check ((Get-Content -LiteralPath (Join-Path $mv 'no_audio\clip [1].mp4') -Raw) -eq 'source') 'existing destination unchanged'
    $m = Move-AudioCheckFile (Join-Path $mv 'gone.mp4') $checked
    Check (-not $m.Ok -and $m.Error -like '*no longer there*') 'missing source reported'

    $src = Join-Path $mv 'αλλαγή.mp4'
    $dst = Join-Path $mv 'no_audio\αλλαγή.mp4'
    [IO.File]::WriteAllText($src, 'silent')
    $stamp = [IO.File]::GetLastWriteTimeUtc($src)
    $checked = Invoke-AudioCheckProbe $fake $src
    [IO.File]::Move($src, (Join-Path $mv 'old.mp4'))
    [IO.File]::WriteAllText($src, 'sound!')
    [IO.File]::SetLastWriteTimeUtc($src, $stamp)
    $m = Move-AudioCheckFile $src $checked
    Check (-not $m.Ok -and $m.Error -match 'changed' -and [IO.File]::ReadAllText($src) -eq 'sound!' -and -not [IO.File]::Exists($dst)) 'same-size replacement with restored mtime stays put'
    $checked = Invoke-AudioCheckProbe $fake $src
    [IO.File]::WriteAllText($src, 'edited')
    [IO.File]::SetLastWriteTimeUtc($src, $stamp)
    $m = Move-AudioCheckFile $src $checked
    Check (-not $m.Ok -and $m.Error -match 'changed' -and [IO.File]::Exists($src) -and -not [IO.File]::Exists($dst)) 'in-place change with restored mtime requires rescan'
    $checked = Invoke-AudioCheckProbe $fake $src
    $writer = [IO.File]::OpenHandle($src, 'Open', 'Write', 'ReadWrite,Delete')
    try {
        Check ((Invoke-AudioCheckProbe $fake $src).Status -eq 'Error') 'active writer prevents verified silent status'
        Check (-not (Move-AudioCheckFile $src $checked).Ok -and [IO.File]::Exists($src)) 'active writer prevents a move'
    } finally { $writer.Dispose() }
    $m = Move-AudioCheckFile $src (Invoke-AudioCheckProbe $fake $src)
    Check ($m.Ok -and [IO.File]::ReadAllText($dst) -eq 'edited') 'fresh check permits moving unchanged Unicode source'

    # Deterministically cancel just as a probe finishes, before the next stage can start.
    & {
        function Invoke-AudioCheckProbeOnce($Ffprobe, $Path, $TimeoutSeconds, [switch]$Deep, $Track, $Token) {
            $calls.Add([bool]$Deep)
            if ($cancelQuick -or $Deep) { $stop.Cancel() }
            @{ Status = 'NoAudio' }
        }
        foreach ($cancelQuick in $true, $false) {
            $stop = [Threading.CancellationTokenSource]::new()
            $calls = [Collections.Generic.List[bool]]::new()
            try {
                $result = Invoke-AudioCheckProbe $fake $dst -Token $stop.Token
                $expected = if ($cancelQuick) { 'False' } else { 'False,True' }
                Check (($calls -join ',') -eq $expected -and $result.Status -eq 'Error' -and -not $result.ContainsKey('Identity')) "cancellation after probes $expected never advances or authorizes a move"
            } finally { $stop.Dispose() }
        }
    }

    # Idle workers must wake for a retry, and stop quickly both idle and in a child process.
    $scanner = Start-AudioCheckScanner $fake 4
    try {
        foreach ($mode in 'noaudio','late') {
            $env:FFPROBE_TEST_MODE = $mode
            Add-AudioCheckScan $scanner $dst
            $wait = [Diagnostics.Stopwatch]::StartNew()
            while (-not $scanner.Done.Count -and $wait.Elapsed.TotalSeconds -lt 8) { Start-Sleep -Milliseconds 10 }
            $batch = Receive-AudioCheckResults $scanner
            $expected = if ($mode -eq 'late') { 'Audio' } else { 'NoAudio' }
            Check ($batch.Count -eq 1 -and $batch[0].Result.Status -eq $expected) "worker wakes and deep checks $mode"
        }
    } finally {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        Stop-AudioCheckScanner $scanner
    }
    Check ($wait.Elapsed.TotalSeconds -lt 2 -and -not (Test-AudioCheckScannerAlive $scanner)) 'idle shutdown wakes every worker'
    $previousHost = $env:CHECKAUDIO_TEST_HOST
    $env:CHECKAUDIO_TEST_HOST = Join-Path $PSHOME 'pwsh.exe'
    $env:FFPROBE_TEST_MODE = 'slow'
    $scanner = Start-AudioCheckScanner $fake 1
    try {
        Add-AudioCheckScan $scanner $dst
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (-not $scanner.Track.Count -and $wait.Elapsed.TotalSeconds -lt 5) { Start-Sleep -Milliseconds 10 }
        Check ($scanner.Track.Count -eq 1) 'slow child started before cancellation'
    } finally {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        Stop-AudioCheckScanner $scanner
        $env:CHECKAUDIO_TEST_HOST = $previousHost
    }
    Check ($wait.Elapsed.TotalSeconds -lt 3 -and -not $scanner.Track.Count -and -not $scanner.Done.Count) 'active cancellation closes the probe and does not publish'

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
    # Exercise normalization without enumerating any real drive root.
    Check ((Resolve-AudioCheckDirectory "$drive`"") -eq "$drive\") 'drive root passed as X:" (Explorer %V) resolves to the root'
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
    $startScreen = @(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen discovery -Glyphs Unicode -PreviewWidth 70 -PreviewHeight 20)
    $startText = Plain $startScreen
    Check ($startScreen.Count -eq 20 -and $startText -match 'Finding video files' -and $startText -match 'Quit' -and
        $startText -notmatch 'NO VIDEO FILES|all checked|Move') 'discovery frame offers Quit without reporting a premature result'
    $stop = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen discovery -PreviewKeys 'm,Enter,q'
    Check ($stop -match 'QUIT after q' -and [IO.File]::Exists((Join-Path $dir 'again.mp4'))) 'M cannot move during discovery and Q exits'
    $badPath = Join-Path $root 'missing-folder'
    $badPreview = Plain @(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $badPath -PreviewScreen scan -Glyphs Unicode)
    Check ($badPreview -match 'CANNOT OPEN THE FOLDER' -and $badPreview -notmatch 'NO VIDEO FILES') 'discovery reports folder failure separately from an empty result'

    $checkDir = Join-Path $root 'discovery [test]'
    [void][IO.Directory]::CreateDirectory((Join-Path $checkDir 'subfolder'))
    foreach ($name in 'z.mp4','B.MKV','a.mp4','notes.txt','subfolder\ignore.mp4') {
        [IO.File]::WriteAllText((Join-Path $checkDir $name), 'synthetic')
    }
    [IO.File]::SetAttributes((Join-Path $checkDir 'z.mp4'), [IO.FileAttributes]::Hidden)
    $job = Start-AudioCheckDiscovery $checkDir 12
    try {
        $found = $job.PS.EndInvoke($job.Handle)[0]
        Check ($found.Policy.Count -eq 3 -and ($found.Entries.File.Name -join ',') -ceq 'a.mp4,B.MKV,z.mp4') 'sorted discovery includes hidden files and ignores nested and unrelated files'
        Check ($found.Lookup.Count -eq 3 -and [object]::ReferenceEquals($found.Lookup[$found.Entries[0].Key], $found.Entries[0])) 'worker returns shared entry identities'
    } finally { Stop-AudioCheckDiscovery $job }
    $job = Start-AudioCheckDiscovery $checkDir 1
    Stop-AudioCheckDiscovery $job
    Check ($job.Handle.IsCompleted) 'stopping discovery closes its runspace'
    function Preview([string]$Keys, [int]$W = 120, [int]$H = 30) {
        $lines = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -TargetDirectory $dir -PreviewScreen list -Glyphs Unicode -PreviewWidth $W -PreviewHeight $H -PreviewKeys $Keys
        , @($lines)
    }
    $f = Preview ''
    $t = Plain $f
    Check ($f.Count -eq 30) 'preview has exactly the window height'
    Check ($t -match '1 All 1' -and $t -match '3 No audio 1' -and $t -match '4 Errors 0') 'tabs show the group counts'
    Check ($t -match 'Move 1 to no_audio') 'move chip names the count'
    & {
        $dir = $checkDir
        $t = Plain (Preview 'f,z,Enter,D2,D3')
        Check ($t -match '1 of 3' -and $t -match '1/1' -and $t -match 'z.mp4' -and $t -notmatch 'B.MKV') 'filter survives a switch through an empty group'
        $t = Plain (Preview 'End,f,b,Enter,Escape,DownArrow,Enter')
        Check ($t -match 'z\.mp4' -and $t -notmatch 'B\.MKV') 'clearing a filter restores the selected key, then Down and Enter open the next file'

        # A failed move changes membership in the open group. Successful rows stay visible
        # as moved, but must no longer contribute to the move count.
        [void][IO.Directory]::CreateDirectory((Join-Path $dir 'no_audio'))
        $existing = Join-Path $dir 'no_audio\B.MKV'
        [IO.File]::WriteAllText($existing, 'keep')
        $t = Plain (Preview 'D3,DownArrow,m,Enter')
        Check ($t -match '3 No audio 2' -and $t -match '4 Errors 1' -and $t -match '2/2' -and
            $t -notmatch 'B\.MKV|Move \d+ to no_audio' -and [IO.File]::ReadAllText($existing) -eq 'keep') 'mixed move updates the active group, cursor and counts without overwriting'
    }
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
    $collision = Join-Path $dir 'no_audio\again.mp4'
    [IO.File]::WriteAllText($collision, 'keep')
    $t = Plain (Preview 'D3,m,Enter,D4')
    Check ($t -match '4 Errors 1' -and $t -match '3 No audio 0' -and $t -match 'not moved') 'Failed move discards the old silent result'
    $t = Plain (Preview 'D3,m,Enter,r,D3')
    Check ($t -match '4 Errors 0' -and $t -match '3 No audio 1' -and $t -notmatch 'not moved' -and
        [IO.File]::ReadAllText($collision) -eq 'keep') 'R rescans failed moves and clears stale errors without overwriting'
    [IO.File]::Delete($collision)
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
        function Get-CimInstance($ClassName, $Property, $Namespace, $OperationTimeoutSec, $ErrorAction) {
            if ($ClassName -eq 'MSFT_PhysicalDisk') {
                @{ DeviceId = '12'; MediaType = @{ SSD = 4; HDD = 3; Unspecified = 0 }[$mockDrive]; BusType = 17 }
            } elseif ($ClassName -eq 'MSFT_Partition') {
                @{ DiskNumber = 12; DriveLetter = $dir[0] }
            } else { throw 'Unexpected storage query' }
        }
        # Also cover standalone copies without the shared media storage helper.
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
    $sandbox = [IO.DirectoryInfo]::new($root)
    if ($sandbox.Exists -and $sandbox.Name -match '^CheckAudioTest-[0-9a-f]{32}$' -and
        $sandbox.Parent.FullName.TrimEnd('\') -eq [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')) {
        Remove-Item -LiteralPath $sandbox.FullName -Recurse -Force
    }
}

Write-Host "Check Audio: $pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
