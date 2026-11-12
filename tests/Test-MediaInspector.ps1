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

# ---- model edge cases (strict mode, culture) -------------------------------------------------------------
$fi = Get-Item -LiteralPath $cfr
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
$text = Get-KeyFrame @('DownArrow', 'Enter', 'Escape')
Assert-That ($text -match 'Files' -and $text -match "│ ▶ $([regex]::Escape($second))")'Esc returns to the list on the same file'
$text = Get-KeyFrame @('f', 't', 'r', 'a', 'n', 's')
Assert-That ($text -match '1 of 5' -and $text -match 'transport\.mp4') 'F filters the list by name'
$text = Get-KeyFrame @('f', 't', 'Escape')
Assert-That ($text -notmatch '1 of 5' -and $text -match 'transport\.mp4') 'Esc clears the filter, it does not quit'
Assert-That ((Get-KeyFrame @('Escape')) -match 'Q quits') 'Esc on the top list never quits'
Assert-That ((Get-KeyFrame @('Escape') $cfr 'file') -match 'Q quits') 'Esc on a single file never quits'
Assert-That ((Get-KeyFrame @('q')) -match 'QUIT after q') 'Q quits'
Assert-That ((Get-KeyFrame @('f', 'q')) -notmatch 'QUIT') 'While filtering, Q is typed text'

Write-Host "PASS: MediaInfo suite complete ($script:Passed assertions). Artifacts: $OutputDirectory"
