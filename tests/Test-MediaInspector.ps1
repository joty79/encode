#Requires -Version 7.2
# MediaInfo (Video\inspector\inspect.ps1) regression suite: real FFmpeg fixtures, the data model,
# plain-text/JSON output, exit codes, rendered frames at several widths and the key contract.
# Virtual evidence only: it does not prove Windows Terminal painting.
[CmdletBinding()]
param([string]$OutputDirectory = (Join-Path ([IO.Path]::GetTempPath()) ('encode-mediainfo-tests-' + [guid]::NewGuid().ToString('N'))))
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$inspector = Join-Path $root 'Video\inspector\inspect.ps1'
. (Join-Path $root 'Video\inspector\lib\MediaInfo.ps1')
. (Join-Path $root 'Video\inspector\lib\MediaScan.ps1')
Import-Module (Join-Path $root 'Video\inspector\lib\ClaudeTui.psm1') -Force
$script:Passed = 0
function Assert-That($Condition, [string]$Message) { if (-not $Condition) { throw "ASSERT: $Message" }; $script:Passed++; Write-Host "PASS: $Message" }
function Invoke-Fixture([string[]]$Arguments) {
    & ffmpeg -hide_banner -loglevel error -nostdin -n @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Fixture FFmpeg exit $LASTEXITCODE" }
}
function Invoke-Inspector([string[]]$Arguments) {
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $inspector @Arguments 2>&1
    @{ Code = $LASTEXITCODE; Text = ($out | Out-String) }
}
function Get-Plain([string]$Line) { $Line -replace "`e\[[0-9;?]*[A-Za-z]", '' -replace "`e\][^\a]*\a", '' }

New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
Write-Host "Artifacts: $OutputDirectory"

# ---- fixtures --------------------------------------------------------------------------------
$cfr = Join-Path $OutputDirectory 'Ελληνικά space [1] & quote''s.mp4'
$multi = Join-Path $OutputDirectory 'multiple tracks.mkv'
$tsNamedMp4 = Join-Path $OutputDirectory 'transport.mp4'
$audioOnly = Join-Path $OutputDirectory 'sound.m4a'
$srt = Join-Path $OutputDirectory 'captions.srt'
"1`n00:00:00,000 --> 00:00:01,000`nFixture" | Set-Content -LiteralPath $srt
Invoke-Fixture @('-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=25:duration=2', '-c:v', 'libx264', '-profile:v', 'high', '-g', '25', '-bf', '2', '-pix_fmt', 'yuv420p', $cfr)
Invoke-Fixture @('-i', $cfr, '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2', '-i', $srt, '-map', '0:v', '-map', '1:a', '-map', '1:a', '-map', '2:s',
    '-c:v', 'copy', '-c:a', 'aac', '-ac', '2', '-c:s', 'srt', '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=ell', '-metadata:s:a:1', 'title=Director commentary',
    '-metadata:s:s:0', 'language=ell', '-disposition:a:0', 'default', $multi)
Invoke-Fixture @('-i', $cfr, '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2', '-map', '0:v', '-map', '1:a', '-c:v', 'copy', '-c:a', 'aac', '-f', 'mpegts', $tsNamedMp4)
Invoke-Fixture @('-f', 'lavfi', '-i', 'sine=frequency=440:duration=2', '-c:a', 'aac', '-ac', '1', $audioOnly)
$bad = Join-Path $OutputDirectory 'broken.mp4'
'not media' | Set-Content -LiteralPath $bad

# ---- plain text and exit codes ---------------------------------------------------------------------
$r = Invoke-Inspector @($cfr, '-NonInteractive')
Assert-That ($r.Code -eq 0) 'Readable file exits 0'
Assert-That ($r.Text -match '(?m)^File: Ελληνικά space \[1\] & quote''s\.mp4') 'Unicode, spaces, brackets, ampersand and apostrophe survive'
Assert-That ($r.Text -match 'H\.264 High' -and $r.Text -match '320×180' -and $r.Text -match '25 fps' -and $r.Text -match 'Progressive' -and $r.Text -match '(?<!no )B-frames') 'Video line: codec, profile, size, rate, scan, B-frames'
Assert-That ($r.Text -match 'Audio: none') 'Missing audio is stated'
Assert-That ($r.Text -notmatch 'Smart Cut|Avidemux|eligib|repair') 'No Smart Cut or repair verdicts in MediaInfo'

$r = Invoke-Inspector @($multi, '-NonInteractive')
Assert-That (([regex]::Matches($r.Text, '(?m)^Audio #')).Count -eq 2) 'Both audio tracks listed'
Assert-That ($r.Text -match 'AAC LC · 2\.0 · 44\.1 kHz.*eng.*default' -and $r.Text -match 'ell.*Director commentary') 'Audio language, default flag and title shown'
Assert-That ($r.Text -match '(?m)^Subtitle #3: SRT · ell') 'Subtitle codec and language shown'

$r = Invoke-Inspector @($tsNamedMp4, '-NonInteractive')
Assert-That ($r.Text -match 'Container: MPEG-TS \(named \.mp4\)') 'TS saved as .mp4 is recognized by content'

$r = Invoke-Inspector @($audioOnly, '-NonInteractive')
Assert-That ($r.Code -eq 0 -and $r.Text -match 'Video: none' -and $r.Text -match 'AAC LC · 1\.0') 'Audio-only file: no video, mono AAC'

Assert-That ((Invoke-Inspector @($bad, '-NonInteractive')).Code -eq 1) 'Unreadable file exits 1'
Assert-That ((Invoke-Inspector @((Join-Path $OutputDirectory 'missing.mp4'), '-NonInteractive')).Code -eq 1) 'Missing path exits 1'

$before = (Get-FileHash -LiteralPath $cfr).Hash
$r = Invoke-Inspector @($cfr, '-JsonPath', $cfr)
Assert-That ($r.Code -eq 1 -and (Get-FileHash -LiteralPath $cfr).Hash -eq $before) 'JSON export never overwrites (the media file is preserved)'

$json = Join-Path $OutputDirectory 'report.json'
$r = Invoke-Inspector @($OutputDirectory, '-JsonPath', $json)
$report = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
Assert-That ($r.Code -eq 1) 'Folder with one unreadable file exits 1'
Assert-That (@($report.files).Count -eq 5 -and @($report.files | Where-Object { -not $_.Ok }).Count -eq 1) 'Folder: every media file read, the bad one recorded, the rest kept'

# ---- parallel scan and serial fallback --------------------------------------------------------------
$serialReport = Join-Path $OutputDirectory 'serial.json'
$serial = Invoke-Inspector @($OutputDirectory, '-Jobs', '1', '-JsonPath', $serialReport)
$serialData = Get-Content -LiteralPath $serialReport -Raw | ConvertFrom-Json
# FFmpeg reports a different process-local address on each invocation.
$address = '(?<= @ )(?:0x)?[0-9a-f]{8,16}(?=\])'
Assert-That ($serial.Code -eq $r.Code -and (($serialData.files | ConvertTo-Json -Depth 8) -replace $address, '') -ceq
    (($report.files | ConvertTo-Json -Depth 8) -replace $address, '')) 'Serial and Auto produce the same ordered models and errors'
$ordered = Invoke-Inspector @($multi, $audioOnly, $multi, '-Jobs', '12', '-NonInteractive')
$names = @([regex]::Matches($ordered.Text, '(?m)^File: (.+?)\r?$') | ForEach-Object { $_.Groups[1].Value })
Assert-That ($ordered.Code -eq 0 -and ($names -join ',') -ceq 'multiple tracks.mkv,sound.m4a,multiple tracks.mkv') 'Explicit parallel limit preserves repeated inputs and argument order'
$gone = @(Read-MediaInfoBatch (Join-Path $OutputDirectory 'missing-tool.exe') @((Get-Item -LiteralPath $cfr), (Get-Item -LiteralPath $multi)) 2)
Assert-That ($gone.Count -eq 2 -and -not $gone[0].Ok -and -not $gone[1].Ok) 'Launch failures return one failed model per file'

# Test drive selection independently of the test machine's storage and CIM permissions.
& {
    function Get-CimInstance($ClassName, $Property, $Namespace, $OperationTimeoutSec, $ErrorAction) {
        switch ($ClassName) {
            'MSFT_PhysicalDisk' {
                @{ DeviceId = 0; MediaType = 4; BusType = 17 }
                @{ DeviceId = 1; MediaType = 3 }
                @{ DeviceId = 2; MediaType = 3 }
            }
            'MSFT_Partition' {
                @{ DiskNumber = 0; DriveLetter = 'S' }
                @{ DiskNumber = 1; DriveLetter = 'H' }
                @{ DiskNumber = 1; DriveLetter = 'I' }
                @{ DiskNumber = 2; DriveLetter = 'J' }
            }
        }
    }
    $ssd = [IO.FileInfo]::new('S:\video.mp4')
    $hdd = [IO.FileInfo]::new('H:\video.mp4')
    $unknown = [IO.FileInfo]::new('Z:\video.mp4')
    $partition = [IO.FileInfo]::new('I:\video.mp4')
    $other = [IO.FileInfo]::new('J:\video.mp4')
    $network = [IO.FileInfo]::new('\\example.invalid\test\video.mp4')
    . (Join-Path $root 'lib\MediaStorage.ps1')
    $map = Get-MediaStorageMap @('S:\','H:\','Z:\')
    Assert-That ($map['S:\'].Nvme -and -not $map['H:\'].Nvme -and -not $map['Z:\'].Nvme) 'NVMe requires a confirmed SSD on the NVMe bus'
    Assert-That ((Get-MediaInfoDrivePlan @($ssd)).Limit -eq 12) 'Known SSDs allow twelve batch readers'
    Assert-That ((Get-MediaInfoDrivePlan @($hdd, $partition)).Limit -eq 2) 'Partitions of the same HDD share two slots'
    Assert-That ((Get-MediaInfoDrivePlan @($hdd, $other)).Limit -eq 4) 'Two separate HDDs allow two slots each'
    Assert-That ((Get-MediaInfoDrivePlan @($network, $unknown)).Limit -eq 4) 'Unidentified roots share a conservative pool'
    $plan = Get-MediaInfoDrivePlan @($ssd, $hdd, $partition, $unknown, $network)
    Assert-That ($plan.Limit -eq 12 -and $plan.Mixed.Disks.Count -eq 3 -and
        ($plan.Mixed.ByIndex.Limit -join ',') -eq '12,2,2,4,4') 'Mixed SSD, HDD and unidentified roots have independent limits'

    # Stall two HDD readers while storage detection finishes. Only the mock
    # below sees these invented paths. No drive or network share is accessed.
    if ([Environment]::ProcessorCount -gt 2) {
        function Get-MediaInfo($Signal, $File, $Timeout, $Scan) {
            $letter = $File.FullName[0]
            if ($letter -in 'H','I') {
                $until = [DateTime]::UtcNow.AddSeconds(10)
                while (-not $Scan.Cancel.IsCancellationRequested -and -not [IO.File]::Exists($Signal) -and [DateTime]::UtcNow -lt $until) {
                    [Threading.Thread]::Sleep(5)
                }
            }
            $File.FullName
        }
        $library = $script:MediaInfoLibrary
        $script:MediaInfoLibrary = Join-Path $OutputDirectory 'mock-readers.ps1'
        $signal = Join-Path $OutputDirectory 'release'
        $mock = @(
            "function Get-CimInstance { $((Get-Item Function:Get-CimInstance).Definition) }"
            "function Get-MediaInfo { $((Get-Item Function:Get-MediaInfo).Definition) }"
        )
        Set-Content -LiteralPath $script:MediaInfoLibrary -Value $mock
        $files = @($hdd, $partition, $hdd, $partition, $ssd, $ssd, $ssd)
        $scan = $null
        try {
            $scan = Start-MediaInfoScan $signal $files
            $until = [DateTime]::UtcNow.AddSeconds(5)
            while ($scan.Results.Count -lt 3 -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 5 }
            $early = @(Receive-MediaInfoResults $scan)
            Assert-That ((($early.Index | Sort-Object) -join ',') -eq '4,5,6') 'SSD work finishes while HDD slots are occupied'
            Assert-That ($scan.Queue.Mixed.ByIndex[0].Busy -eq 2 -and -not $scan.Queue.Taken[2] -and
                -not $scan.Queue.Taken[3]) 'The two initial readers count towards the shared HDD cap'
            $scan.Queue.Focus = 3
            [IO.File]::WriteAllText($signal, 'go')
            $all = $early + @(while ($scan.Remaining -and [DateTime]::UtcNow -lt $until) { Receive-MediaInfoResults $scan; Start-Sleep -Milliseconds 5 })
            Assert-That ((($all.Index | Sort-Object) -join ',') -eq '0,1,2,3,4,5,6') 'Mixed scheduling preserves every index exactly once'
        } finally {
            Stop-MediaInfoScan $scan
            $script:MediaInfoLibrary = $library
        }
    }

    function Get-CimInstance { throw 'Synthetic CIM failure' }
    $fallback = Get-MediaInfoDrivePlan @($ssd, $hdd)
    Assert-That ($fallback.Limit -eq 4 -and $null -eq $fallback.Mixed) 'CIM failures use four readers without a mixed plan'
}

# A local test tool holds the selected item until released, making the priority,
# cancellation and timeout checks independent of ffprobe speed.
$source = Join-Path $OutputDirectory 'probe.cs'
$fake = Join-Path $OutputDirectory 'probe.exe'
@'
using System;
using System.IO;
public class Probe {
    public static void Main(string[] args) {
        string file = args[args.Length - 1];
        if (file.EndsWith(".hold")) {
            File.WriteAllText(file + ".started", "started");
            for (int i = 0; i < 1000 && !File.Exists(file + ".release"); ++i)
                System.Threading.Thread.Sleep(10);
        }
        Console.WriteLine("{\"format\":{\"format_name\":\"wav\"},\"streams\":[]}");
    }
}
'@ | Set-Content -LiteralPath $source
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:exe "/out:$fake" $source
if ($LASTEXITCODE) { throw 'Fixture compiler failed.' }
$hold = Join-Path $OutputDirectory 'priority.hold'
Set-Content -LiteralPath $hold -Value 'test'
$targets = @(Get-Item -LiteralPath $cfr, $audioOnly, $multi, $hold)
$scan = Start-MediaInfoScan $fake $targets 1 -Focus 3
try {
    $until = [datetime]::UtcNow.AddSeconds(5)
    while (-not [IO.File]::Exists("$hold.started") -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 10 }
    Assert-That ($scan.Results.IsEmpty -and [IO.File]::Exists("$hold.started")) 'Worker starts with the selected file'
    $scan.Queue.Focus = 2
    Set-Content -LiteralPath "$hold.release" -Value 'go'
    $result = @(while ($scan.Remaining -and [datetime]::UtcNow -lt $until) { Receive-MediaInfoResults $scan; Start-Sleep -Milliseconds 10 })
    Assert-That (($result.Index -join ',') -eq '3,2,0,1') 'Selection changes get the next slot, each input exactly once'
} finally { Stop-MediaInfoScan $scan }
$hold = Join-Path $OutputDirectory 'timeout.hold'
Set-Content -LiteralPath $hold -Value 'test'
$timed = Get-MediaInfo $fake (Get-Item -LiteralPath $hold) 1
Assert-That (-not $timed.Ok -and $timed.Error -match 'within 1 seconds') 'Timeout is reported as an error'
$scan = Start-MediaInfoScan $fake @((Get-Item -LiteralPath $hold)) 12
try {
    $until = [datetime]::UtcNow.AddSeconds(5)
    while (-not $scan.Active.Count -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 10 }
    Assert-That ($scan.Workers.Count -eq 1 -and $scan.Active.Count -eq 1) 'Worker count never exceeds file count'
    $workerProcess = Get-Process -Id @($scan.Active.Keys)[0]
} finally { Stop-MediaInfoScan $scan }
Assert-That ($workerProcess.WaitForExit(2000) -and $scan.Active.Count -eq 0) 'Cancelling terminates the owned process and releases it'
$workerProcess.Dispose()

# Feed completions one at a time to the actual UI callback. The animation tick
# covers other rows, so a busy scan must not request a full frame per file.
& {
    $ast = [scriptblock]::Create([IO.File]::ReadAllText($inspector)).Ast
    foreach ($node in $ast.EndBlock.Statements) {
        if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -in 'Complete-Entry', 'Update-Probes', 'Stop-Probes') {
            . ([scriptblock]::Create($node.Extent.Text))
        }
    }
    function Stop-MediaInfoScan($Scan) { }
    $results = [Collections.Concurrent.ConcurrentQueue[object]]::new()
    $S = @{
        Discovery = $null; Reading = 3; Failed = 0; Rendered = $false
        Entries = New-MediaInfoEntries @([IO.FileInfo]::new($cfr), [IO.FileInfo]::new($multi), [IO.FileInfo]::new($audioOnly)) ''
        Sel = @{ Current = '0' }; Screen = 'list'
        Scanner = @{ Results = $results; Remaining = 3; Queue = @{ Focus = 2 }; Workers = @(@{ Handle = @{ IsCompleted = $false } }) }
    }
    $results.Enqueue(@{ Index = 2; Info = @{ Ok = $true } })
    Assert-That (-not (Update-Probes) -and $S.Reading -eq 3) 'First frame can render before completed results are processed'
    $S.Rendered = $true
    Assert-That (-not (Update-Probes) -and $S.Reading -eq 2 -and $S.Scanner.Queue.Focus -eq 0) 'Unselected results update the model without requesting a frame per file'
    $results.Enqueue(@{ Index = 0; Info = @{ Ok = $true } })
    Assert-That ((Update-Probes) -and $S.Entries[0].Info.Ok) 'Selected results request an immediate frame'
    $results.Enqueue(@{ Index = 1; Info = @{ Ok = $false } })
    Assert-That ((Update-Probes) -and $S.Failed -eq 1 -and $S.Reading -eq 0 -and $null -eq $S.Scanner) 'Last result always updates the screen and releases the scanner'
}

# ---- model edge cases (strict mode, culture) -------------------------------------------------------------
$fi = Get-Item -LiteralPath $cfr
$mixed = @'
{"format":{"format_name":"matroska,webm"},"chapters":[{},null,{}],"streams":[
  {"index":0,"codec_type":"video","disposition":{"attached_pic":1}},
  {"index":1,"codec_type":"audio","codec_name":"aac","profile":"LC","tags":{"title":"Main"},"disposition":{"default":1}},
  {"index":2,"codec_type":"attachment"},null,
  {"index":3,"codec_type":"video","codec_name":"hevc","color_transfer":"arib-std-b67","tags":{"rotate":"180"},
   "side_data_list":[null,{"side_data_type":"Display Matrix","rotation":90},{"side_data_type":"Display Matrix","rotation":0},{"side_data_type":"DOVI configuration record"}]},
  {"index":4,"codec_type":"audio","codec_name":"opus"}
]}
'@
$m = ConvertTo-MediaInfo $fi 0 $mixed ''
Assert-That ($m.Ok -and $m.CoverArt -eq 1 -and $m.Attachments -eq 1 -and $m.Chapters -eq 2) 'Count covers, attachments and non-null chapters separately'
Assert-That ($m.Video -is [array] -and $m.Video.Count -eq 1 -and $m.Video[0].Index -eq 3 -and $m.Subtitles -is [array] -and $m.Subtitles.Count -eq 0) 'One real video and no subtitles retain their array shape'
Assert-That ($m.Video[0].Hdr -eq 'Dolby Vision' -and $m.Video[0].Rotation -eq 90) 'Dolby Vision overrides HLG and the first display matrix overrides the rotate tag'
Assert-That (($m.Audio.Index -join ',') -eq '1,4' -and $m.Audio[0].Title -eq 'Main' -and $m.Audio[0].Flags[0] -eq 'default' -and (Format-MediaAudioLine $m.Audio[0])[0] -eq 'AAC LC') 'Audio order, title, flags and codec profile survive interleaved streams'
$m = ConvertTo-MediaInfo $fi 0 '{"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"10"},"streams":[{"index":0,"codec_type":"video","codec_name":"h264"}]}' ''
Assert-That ($m.Ok -and $null -eq $m.Video[0].Fps -and $null -eq $m.Video[0].BitDepth -and $m.Video[0].Scan -eq '') 'Absent ffprobe fields stay unknown under strict mode'
Assert-That ([Math]::Abs($m.Bitrate - $fi.Length * 8 / 10) -lt 1) 'Overall bitrate falls back to size / duration'
$m = ConvertTo-MediaInfo $fi 0 '{"format":{"format_name":"matroska,webm"},"streams":[{"index":0,"codec_type":"video","codec_name":"hevc","r_frame_rate":"30000/1001","avg_frame_rate":"24000/1001","field_order":"bb","pix_fmt":"yuv420p10le","color_transfer":"smpte2084","color_primaries":"bt2020","width":3840,"height":2160}]}' ''
Assert-That ($m.Video[0].Scan -like 'Interlaced, bottom*' -and $m.Video[0].BitDepth -eq 10 -and $m.Video[0].Hdr -eq 'HDR10' -and (Test-MediaFpsDiffers $m.Video[0])) 'Interlaced, 10-bit, HDR10 and differing rates recognized'
Assert-That ($m.ExtensionMismatch) 'MKV content in a .mp4 name is flagged'
$m = ConvertTo-MediaInfo $fi 0 '{"format":{"format_name":"wav"},"streams":[{"index":0,"codec_type":"audio","codec_name":"pcm_s24le","channels":6,"channel_layout":"5.1(side)"}]}' ''
Assert-That ($m.Audio[0].Codec -eq 'PCM 24-bit' -and $m.Audio[0].Channels -eq '5.1') 'PCM depth and 5.1(side) shown plainly'
$m = ConvertTo-MediaInfo $fi 1 '' 'Invalid data found when processing input'
Assert-That (-not $m.Ok -and $m.Error -match 'Invalid data') 'Failed probe keeps ffprobe''s message'
foreach ($raw in @($null, '0/0', '25/0', 'N/A', '-25/1')) { Assert-That ($null -eq (ConvertTo-MediaRate $raw)) "Invalid rate stays unknown: $raw" }
$saved = [cultureinfo]::CurrentCulture
try {
    [cultureinfo]::CurrentCulture = 'el-GR'
    Assert-That ((Format-MediaFps (24000 / 1001)) -eq '23.976 fps' -and (Format-MediaBitrate 1500000) -eq '1.50 Mb/s' -and (Format-MediaSize 1.5GB) -eq '1.50 GB') 'Numbers use the invariant culture under Greek settings'
} finally { [cultureinfo]::CurrentCulture = $saved }

# ---- rendered frames ------------------------------------------------------------------------------------
function Get-Frame([string[]]$Arguments) { @(& pwsh -NoProfile -File $inspector @Arguments) }
foreach ($glyphs in 'Nerd', 'Ascii') {
    foreach ($size in @(@(120, 34), @(100, 30), @(80, 30), @(60, 20))) {
        foreach ($case in @(@{ Name = 'file'; Args = @($multi, '-PreviewScreen', 'file') }, @{ Name = 'list'; Args = @($OutputDirectory, '-PreviewScreen', 'list') })) {
            $frame = Get-Frame ($case.Args + @('-Glyphs', $glyphs, '-PreviewWidth', $size[0], '-PreviewHeight', $size[1]))
            Initialize-TuiGlyphs -Mode $glyphs
            $wrongRows = @($frame | Where-Object { (TuiWidth $_) -ne $size[0] })
            Assert-That ($frame.Count -eq $size[1] -and -not $wrongRows.Count)"$($case.Name) frame is exactly $($size[0])×$($size[1]) cells ($glyphs)"
        }
    }
}
$text = (Get-Frame @($multi, '-PreviewScreen', 'file', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'MEDIA INFO' -and $text -match 'Video' -and $text -match 'Audio · 2 tracks' -and $text -match 'Subtitles' -and $text -match 'Director commentary') 'File screen shows video, both audio tracks, subtitles and titles'
Assert-That ($text -notmatch 'Smart Cut|Esc\] Back') 'Single file: no Smart Cut section and no Back key'
$text = (Get-Frame @($bad, '-PreviewScreen', 'file', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'CANNOT READ THIS FILE') 'Unreadable file gets a clear failure banner'
$text = (Get-Frame @($OutputDirectory, '-PreviewScreen', 'loading', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'reading 5' -and $text -match 'Reading') 'Before ffprobe answers, the list appears at once with a reading state'
$text = (Get-Frame @($multi, '-PreviewScreen', 'loading', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'multiple tracks\.mkv' -and $text -match 'Reading' -and $text -match 'Quit' -and
    $text -notmatch 'Director commentary') 'Direct file has a usable Reading screen before metadata arrives'

# ---- keys (the same handlers as the interactive loop) ---------------------------------------------------
function Get-KeyFrame([string[]]$Keys, [string]$Target = $OutputDirectory, [string]$Screen = 'list') {
    (Get-Frame @($Target, '-PreviewScreen', $Screen, '-Glyphs', 'Unicode', '-PreviewKeys', ($Keys -join ',')) | ForEach-Object { Get-Plain $_ }) -join "`n"
}
# Sorted by path: broken.mp4, multiple tracks.mkv, sound.m4a, transport.mp4, Ελληνικά...
$second = 'multiple tracks'
$text = Get-KeyFrame @('DownArrow', 'Enter')
Assert-That ($text -match "(?m)^ multiple tracks\.mkv\s+·\s+2 of 5" -and $text -match '\[Esc\] Back') 'Enter opens the selected file, with its position and a Back key'
$text = Get-KeyFrame @('DownArrow', 'Enter', 'RightArrow')
Assert-That ($text -match '3 of 5') 'Right arrow moves to the next file'
$text = Get-KeyFrame @('DownArrow', 'Enter', 'RightArrow', 'Escape')
Assert-That ($text -match '│ ▶ sound\.m4a' -and $text -match '3/5') 'The cached list follows file navigation on return'
$text = Get-KeyFrame @('f', 'm', 'p', '4', 'Enter', 'Enter', 'RightArrow', 'Escape')
Assert-That ($text -match '│ ▶ transport\.mp4' -and $text -match '2/3') 'The cached filtered list preserves its own index'
$text = Get-KeyFrame @('DownArrow', 'Enter', 'Escape')
Assert-That ($text -match 'Files' -and $text -match "│ ▶ $([regex]::Escape($second))")'Esc returns to the list on the same file'
$text = Get-KeyFrame @('f', 't', 'r', 'a', 'n', 's')
Assert-That ($text -match '1 of 5' -and $text -match 'transport\.mp4') 'F filters the list by name'
$text = Get-KeyFrame @('f', 't', 'Escape')
Assert-That ($text -notmatch '1 of 5' -and $text -match 'transport\.mp4') 'Esc clears the filter, it does not quit'
$text = Get-KeyFrame @('f', 'z', 'z')
Assert-That ($text -match 'No matches' -and $text -match '0 of 5') 'A filter with no matches keeps an empty list and details screen'
$text = Get-KeyFrame @('f', 'z', 'z', 'Escape')
Assert-That ($text -notmatch 'No matches' -and $text -match '1/5') 'Clearing an empty filter restores the full list and selection'
Assert-That ((Get-KeyFrame @('Escape')) -match 'Q quits') 'Esc on the top list never quits'
Assert-That ((Get-KeyFrame @('Escape') $cfr 'file') -match 'Q quits') 'Esc on a single file never quits'
Assert-That ((Get-KeyFrame @('q')) -match 'QUIT after q') 'Q quits'
Assert-That ((Get-KeyFrame @('f', 'q')) -notmatch 'QUIT') 'While filtering, Q is typed text'

# ---- folder discovery -----------------------------------------------------------------------
$tree = [IO.Directory]::CreateDirectory((Join-Path $OutputDirectory 'tree [folder]')).FullName
$nested = [IO.Directory]::CreateDirectory((Join-Path $tree 'nested')).FullName
$empty = [IO.Directory]::CreateDirectory((Join-Path $tree 'empty')).FullName
$missing = Join-Path $tree 'missing'
foreach ($name in 'Ä test.MKV', 'Ä test-2.mkv', 'Ζ ήχος.WAV', 'a.Mp4', 'skip.txt', 'nested\file with spaces.AAC') {
    [IO.File]::WriteAllText((Join-Path $tree $name), 'discovery only')
}
$sorted = @([IO.DirectoryInfo]::new($tree).EnumerateFiles('*', [IO.SearchOption]::AllDirectories) |
    Where-Object { $_.Extension -ne '.txt' } | Sort-Object FullName)
$expected = @($cfr) + @($sorted.FullName) + @($cfr)
$inputPaths = @($cfr, $tree, $empty, $missing, $cfr)
$sync = Resolve-MediaInfoTargets $inputPaths
Assert-That (($sync.Files.FullName -join '|') -ceq ($expected -join '|')) 'Discovery preserves folder sort, repeated inputs, mixed case and Unicode'
Assert-That ($sync.Failures.Count -eq 2 -and $sync.Failures[0].Path -ceq $empty -and $sync.Failures[1].Path -ceq $missing) 'Empty and missing folders report failures in order'

$alias = Join-Path $tree 'second path to nested'
$null = New-Item -ItemType Junction -Path $alias -Target $nested -ErrorAction Stop
try {
    $discovery = Start-MediaInfoDiscovery $inputPaths ''
    try {
        Assert-That ($discovery.Handle.AsyncWaitHandle.WaitOne(10000)) 'Background discovery completes with a nested junction'
        $batch = $discovery.PS.EndInvoke($discovery.Handle)[0]
        Assert-That (-not $discovery.PS.HadErrors -and ($batch.Files.FullName -join '|') -ceq ($expected -join '|')) 'Background worker skips nested junctions and preserves synchronous ordering'
        Assert-That ($discovery.Progress.Found -eq 7 -and $batch.Entries.Count -eq 7 -and $batch.Entries[0].Key -eq '0' -and $batch.Entries[-1].Key -eq '6' -and $batch.Failures.Count -eq 2) 'Background entries keep index keys and partial failures'
    } finally { Stop-MediaInfoDiscovery $discovery }
} finally { [IO.Directory]::Delete($alias) }

$singleTree = Resolve-MediaInfoTargets @($tree)
$labels = New-MediaInfoEntries $singleTree.Files $tree
Assert-That ('nested\file with spaces.AAC' -cin $labels.ForEach({ $_.Search })) 'Single-folder labels remain relative'
$discovery = Start-MediaInfoDiscovery (@($tree) * 5000) ''
try {
    $until = [DateTime]::UtcNow.AddSeconds(5)
    while (-not $discovery.Progress.Found -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 5 }
    Assert-That ($discovery.Progress.Found -and -not $discovery.Handle.IsCompleted) 'Discovery reports progress before reading all folders'
} finally { Stop-MediaInfoDiscovery $discovery }
Assert-That ($discovery.Handle.IsCompleted -and $discovery.Progress.Found -lt 25000) 'Cancellation stops the discovery worker without waiting for the whole tree'

Write-Host "PASS: MediaInfo suite complete ($script:Passed assertions). Artifacts: $OutputDirectory"
