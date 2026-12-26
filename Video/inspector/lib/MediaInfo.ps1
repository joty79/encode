# MediaInfo data layer: ffprobe -> a small, display-ready model and a plain-text summary.
# No terminal code here: inspect.ps1 draws it, tests call it directly.

$script:MediaInfoExtensions = @(
    '.mp4', '.m4v', '.mkv', '.webm', '.avi', '.mov', '.wmv', '.asf', '.flv', '.mpg', '.mpeg', '.vob', '.ts', '.m2ts', '.mts', '.3gp',
    '.aac', '.ac3', '.dts', '.eac3', '.flac', '.m4a', '.mka', '.mp3', '.ogg', '.opus', '.wav', '.wma'
)
$script:Inv = [Globalization.CultureInfo]::InvariantCulture

# These lookups are immutable for the lifetime of a reader.
$script:MediaCodecs = @{
    h264 = 'H.264'; hevc = 'HEVC'; av1 = 'AV1'; vp9 = 'VP9'; vp8 = 'VP8'; mpeg2video = 'MPEG-2'; mpeg1video = 'MPEG-1'
    wmv1 = 'WMV7'; wmv2 = 'WMV8'; wmv3 = 'WMV9'; vc1 = 'VC-1'; mjpeg = 'Motion JPEG'; prores = 'ProRes'; theora = 'Theora'; h263 = 'H.263'
    aac = 'AAC'; ac3 = 'AC-3'; eac3 = 'E-AC-3'; dts = 'DTS'; truehd = 'TrueHD'; mp3 = 'MP3'; mp2 = 'MP2'; opus = 'Opus'; vorbis = 'Vorbis'
    flac = 'FLAC'; alac = 'ALAC'; wmav1 = 'WMA'; wmav2 = 'WMA'; wmapro = 'WMA Pro'; amr_nb = 'AMR'
    subrip = 'SRT'; ass = 'ASS'; ssa = 'SSA'; mov_text = 'MP4 text'; webvtt = 'WebVTT'; hdmv_pgs_subtitle = 'PGS'
    dvd_subtitle = 'VobSub'; dvb_subtitle = 'DVB'; dvb_teletext = 'Teletext'; eia_608 = 'CEA-608'
    mjpeg_cover = 'JPEG'; png = 'PNG'
}
$script:MediaExtensionsByContainer = @{
    MP4 = @('mp4', 'm4v', 'm4a', '3gp', 'mov'); MOV = @('mov', 'mp4', 'm4v'); M4A = @('m4a'); M4V = @('m4v'); '3GP' = @('3gp')
    MKV = @('mkv', 'mka', 'mk3d'); WebM = @('webm'); 'MPEG-TS' = @('ts', 'm2ts', 'mts', 'tsv'); M2TS = @('m2ts', 'mts')
    'MPEG-PS' = @('mpg', 'mpeg', 'vob', 'm2v'); VOB = @('vob'); AVI = @('avi', 'divx'); WMV = @('wmv', 'asf'); WMA = @('wma', 'asf')
    FLV = @('flv'); WAV = @('wav'); Ogg = @('ogg', 'ogv', 'oga', 'opus')
}

function Get-MediaInfoProbeArguments([string]$Path) {
    , @('-v', 'error', '-show_format', '-show_streams', '-show_chapters', '-of', 'json', $Path)
}

# Each folder is sorted independently so explicit paths, including repeats, retain their order.
function Resolve-MediaInfoTargets([string[]]$Paths, [hashtable]$Progress = $null) {
    $extensions = [Collections.Generic.HashSet[string]]::new([string[]]$script:MediaInfoExtensions, [StringComparer]::OrdinalIgnoreCase)
    $files = [Collections.Generic.List[IO.FileInfo]]::new()
    $failures = [Collections.Generic.List[object]]::new()
    foreach ($p in $Paths) {
        if ($Progress -and $Progress.Cancelled) { return }
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ([IO.File]::Exists($p)) {
            $files.Add([IO.FileInfo]::new($p))
            if ($Progress) { $Progress.Found = $files.Count }
            continue
        }
        if (-not [IO.Directory]::Exists($p)) {
            $failures.Add(@{ Path = $p; Error = 'File or folder not found.' })
            continue
        }

        $found = [Collections.Generic.List[IO.FileInfo]]::new()
        $pending = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
        $pending.Push([IO.DirectoryInfo]::new($p))
        $previousFailures = $failures.Count
        while ($pending.Count) {
            if ($Progress -and $Progress.Cancelled) { return }
            $dir = $pending.Pop()
            if ($Progress) { $Progress.Folders++ }
            try {
                foreach ($item in $dir.EnumerateFileSystemInfos()) {
                    if ($Progress -and $Progress.Cancelled) { return }
                    if ($item -is [IO.DirectoryInfo]) {
                        # Never follow a nested junction or directory symlink back into the tree.
                        if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $pending.Push($item) }
                    } elseif ($extensions.Contains($item.Extension)) {
                        $found.Add($item)
                        if ($Progress) { $Progress.Found = $files.Count + $found.Count }
                    }
                }
            } catch [IO.IOException], [UnauthorizedAccessException] {
                $failures.Add(@{ Path = $dir.FullName; Error = $_.Exception.Message })
            }
        }
        if (-not $found.Count -and $previousFailures -eq $failures.Count) {
            $failures.Add(@{ Path = $p; Error = 'No media files in this folder.' })
        }
        $batch = $found.ToArray()
        if ($batch.Length -gt 1) {
            # Same case-insensitive, culture-aware FullName order as Sort-Object.
            [Array]::Sort([string[]]$batch.FullName, $batch, [StringComparer]::CurrentCultureIgnoreCase)
        }
        $files.AddRange($batch)
    }
    @{ Files = $files.ToArray(); Failures = $failures.ToArray() }
}

# Runs ffprobe synchronously with a wall-time limit. Returns @{ ExitCode; Stdout; Stderr }.
function Invoke-MediaInfoProbe([string]$Ffprobe, [string]$Path, [int]$TimeoutSeconds = 60, $Scan = $null) {
    $psi = [Diagnostics.ProcessStartInfo]::new($Ffprobe)
    foreach ($a in (Get-MediaInfoProbeArguments $Path)) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = $null
    try {
        $proc = [Diagnostics.Process]::Start($psi)
        if ($Scan) {
            # A stop may arrive between starting the process and registering it.
            $Scan.Active[$proc.Id] = $proc
            if ($Scan.Cancel.IsCancellationRequested) { $proc.Kill($true) }
        }
        $out = $proc.StandardOutput.ReadToEndAsync(); $err = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            $proc.Kill($true)
            return @{ ExitCode = -1; Stdout = ''; Stderr = "ffprobe did not finish within $TimeoutSeconds seconds." }
        }
        $proc.WaitForExit()
        @{ ExitCode = $proc.ExitCode; Stdout = $out.Result; Stderr = $err.Result.Trim() }
    } finally {
        if ($proc) {
            if (-not $proc.HasExited) { try { $proc.Kill($true) } catch { } }
            if ($Scan) { $gone = $null; [void]$Scan.Active.TryRemove($proc.Id, [ref]$gone) }
            $proc.Dispose()
        }
    }
}

function ConvertTo-MediaNumber($Value) {
    $n = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, $script:Inv, [ref]$n) -and -not [double]::IsNaN($n) -and -not [double]::IsInfinity($n)) { return $n }
    $null
}

function ConvertTo-MediaRate($Value) {
    if ([string]$Value -match '^(\d+)/(\d+)$' -and [double]$Matches[1] -gt 0 -and [double]$Matches[2] -gt 0) { return [double]$Matches[1] / [double]$Matches[2] }
    $null
}

function Get-MediaCodecName([string]$Type, $Stream) {
    $name = [string]$Stream.codec_name
    $tag = ([string]$Stream.codec_tag_string).ToUpperInvariant()
    if ($name -like 'pcm_*') {
        $bits = if ($name -match '(\d+)') { " $($Matches[1])-bit" } else { '' }
        return "PCM$bits"
    }
    if ($name -eq 'mpeg4') { return $(if ($tag -match '^(XVID|DIVX|DX50|FMP4)$') { "MPEG-4 ($tag)" } else { 'MPEG-4 Part 2' }) }
    if ($script:MediaCodecs.ContainsKey($name)) { return $script:MediaCodecs[$name] }
    if ($name) { return $name.ToUpperInvariant() }
    'Unknown codec'
}

function Get-MediaContainerName($Format, [string]$Extension) {
    $f = [string]$Format.format_name
    $ext = $Extension.TrimStart('.').ToLowerInvariant()
    switch -Regex ($f) {
        '(^|,)mov(,|$)' {
            $brand = ([string]$Format.tags.major_brand).Trim()
            if ($brand -eq 'qt') { return 'MOV' }
            if ($ext -in 'm4a', 'm4v', '3gp') { return $ext.ToUpperInvariant() }
            return 'MP4'
        }
        'matroska' { return $(if ($ext -eq 'webm') { 'WebM' } else { 'MKV' }) }
        '^mpegts$' { return $(if ($ext -in 'm2ts', 'mts') { 'M2TS' } else { 'MPEG-TS' }) }
        '^mpeg$' { return $(if ($ext -eq 'vob') { 'VOB' } else { 'MPEG-PS' }) }
        '^avi$' { return 'AVI' }
        '^asf$' { return $(if ($ext -eq 'wma') { 'WMA' } else { 'WMV' }) }
        '^flv$' { return 'FLV' }
        '^wav$' { return 'WAV' }
        '^ogg$' { return 'Ogg' }
        default { if ($f) { return ($f -split ',')[0].ToUpperInvariant() }; return 'Unknown' }
    }
}

# Whether the content does not match the file name, e.g. MPEG-TS saved as .mp4.
function Test-MediaExtensionMismatch([string]$Container, [string]$Extension) {
    $ext = $Extension.TrimStart('.').ToLowerInvariant()
    if (-not $script:MediaExtensionsByContainer.ContainsKey($Container)) { return $false }
    $script:MediaExtensionsByContainer[$Container] -notcontains $ext
}

function Get-MediaFlags($Stream) {
    $flags = [Collections.Generic.List[string]]::new()
    if ($Stream.disposition.default -eq 1) { $flags.Add('default') }
    if ($Stream.disposition.forced -eq 1) { $flags.Add('forced') }
    if ($Stream.disposition.hearing_impaired -eq 1) { $flags.Add('SDH') }
    if ($Stream.disposition.comment -eq 1) { $flags.Add('commentary') }
    , $flags.ToArray()
}

function Get-MediaLanguage($Stream) {
    $l = [string]$Stream.tags.language
    if ($l -and $l -ne 'und') { return $l }
    ''
}

function ConvertTo-MediaVideo($s) {
    $fps = ConvertTo-MediaRate $s.r_frame_rate
    $avg = ConvertTo-MediaRate $s.avg_frame_rate
    $depth = ConvertTo-MediaNumber $s.bits_per_raw_sample
    $chroma = ''
    if ([string]$s.pix_fmt -match '^(?:yuva?j?|nv|p0)(420|422|444|12|16|21|10)p?(?:(9|10|12|14|16)(?:le|be))?') {
        $c = $Matches[1]
        $chroma = switch ($c) { '420' { '4:2:0' } '422' { '4:2:2' } '444' { '4:4:4' } '12' { '4:2:0' } '21' { '4:2:0' } '16' { '4:2:2' } '10' { '4:2:0' } }
        if (-not ($depth -gt 0)) { $depth = if ($Matches[2]) { [int]$Matches[2] } elseif ($s.pix_fmt -like 'p010*') { 10 } else { 8 } }
    } elseif ($s.pix_fmt -like 'gray*') { $chroma = 'mono' }
    $hdr = switch ([string]$s.color_transfer) {
        'smpte2084' { 'HDR10' }
        'arib-std-b67' { 'HLG' }
        default { '' }
    }
    $matrix = $null
    foreach ($side in $s.side_data_list) {
        if ($side.side_data_type -match 'DOVI|Dolby') { $hdr = 'Dolby Vision' }
        if (!$matrix -and $side.side_data_type -eq 'Display Matrix') { $matrix = $side }
    }
    $rotation = $null
    if ($matrix -and $null -ne $matrix.rotation) { $rotation = ConvertTo-MediaNumber $matrix.rotation }
    elseif ($s.tags.rotate) { $rotation = ConvertTo-MediaNumber $s.tags.rotate }
    $profile = [string]$s.profile
    if ($profile -eq 'unknown') { $profile = '' }
    $level = ''
    $lv = ConvertTo-MediaNumber $s.level
    if ($lv -gt 0) {
        if ($s.codec_name -eq 'h264') { $level = ($lv / 10).ToString('0.#', $script:Inv) }
        elseif ($s.codec_name -eq 'hevc') { $level = ($lv / 30).ToString('0.#', $script:Inv) }
    }
    $scan = switch ([string]$s.field_order) {
        'progressive' { 'Progressive' }
        { $_ -in 'tt', 'tb' } { 'Interlaced, top field first' }
        { $_ -in 'bb', 'bt' } { 'Interlaced, bottom field first' }
        default { '' }
    }
    $sar = [string]$s.sample_aspect_ratio
    [pscustomobject]@{
        Index = [int]$s.index; Codec = (Get-MediaCodecName 'video' $s); Profile = $profile; Level = $level
        Width = [int](ConvertTo-MediaNumber $s.width); Height = [int](ConvertTo-MediaNumber $s.height)
        Dar = $(if ($s.display_aspect_ratio -and $s.display_aspect_ratio -notin '0:1', 'N/A') { [string]$s.display_aspect_ratio } else { '' })
        Sar = $(if ($sar -and $sar -notin '0:1', '1:1', 'N/A') { $sar } else { '' })
        Fps = $fps; FpsRaw = [string]$s.r_frame_rate; AvgFps = $avg
        Scan = $scan; BitDepth = $(if ($depth -gt 0) { [int]$depth } else { $null }); Chroma = $chroma
        Primaries = [string]$s.color_primaries; Hdr = $hdr; Rotation = $rotation
        Bitrate = (ConvertTo-MediaNumber $s.bit_rate); BFrames = $(if ($null -ne $s.has_b_frames) { [int]$s.has_b_frames -gt 0 } else { $null })
        Language = (Get-MediaLanguage $s); Title = [string]$s.tags.title; Flags = (Get-MediaFlags $s)
    }
}

function ConvertTo-MediaAudio($s) {
    $layout = [string]$s.channel_layout -replace '\(side\)', ''
    $layout = switch ($layout) { 'mono' { '1.0' } 'stereo' { '2.0' } default { $_ } }
    if (-not $layout -and $s.channels) { $layout = "$($s.channels) ch" }
    $profile = [string]$s.profile
    if ($profile -eq 'unknown') { $profile = '' }
    [pscustomobject]@{
        Index = [int]$s.index; Codec = (Get-MediaCodecName 'audio' $s); Profile = $profile; Channels = $layout
        SampleRate = (ConvertTo-MediaNumber $s.sample_rate); Bitrate = (ConvertTo-MediaNumber $s.bit_rate)
        Language = (Get-MediaLanguage $s); Title = [string]$s.tags.title; Flags = (Get-MediaFlags $s)
    }
}

function ConvertTo-MediaSubtitle($s) {
    [pscustomobject]@{
        Index = [int]$s.index; Codec = (Get-MediaCodecName 'subtitle' $s)
        Language = (Get-MediaLanguage $s); Title = [string]$s.tags.title; Flags = (Get-MediaFlags $s)
    }
}

# Builds the display model. $Json is ffprobe's stdout; a failed probe gives Ok = $false.
function ConvertTo-MediaInfo([IO.FileInfo]$File, [int]$ExitCode, [string]$Json, [string]$Stderr) {
    # ffprobe omits absent fields; reading them must give $null, not a strict-mode error.
    # The setting applies to this call and the converters it calls.
    Set-StrictMode -Off
    $info = [ordered]@{
        Path = $File.FullName; Name = $File.Name; Folder = $File.DirectoryName; SizeBytes = $(if ($File.Exists) { $File.Length })
        Modified = $File.LastWriteTime; Ok = $false; Error = ''; Warning = ''
        Container = ''; ExtensionMismatch = $false; Duration = $null; Bitrate = $null; Chapters = 0; CoverArt = 0; Attachments = 0
        Video = @(); Audio = @(); Subtitles = @()
    }
    $data = $null
    if ($ExitCode -eq 0) { try { $data = ConvertFrom-Json -InputObject $Json } catch { $data = $null } }
    if ($ExitCode -ne 0 -or $null -eq $data -or $null -eq $data.format) {
        $info.Error = if ($Stderr) { $Stderr } elseif ($ExitCode -ne 0) { "ffprobe failed (exit $ExitCode)." } else { 'ffprobe returned no format information.' }
        return [pscustomobject]$info
    }
    $info.Ok = $true
    $info.Warning = $Stderr
    $info.Container = Get-MediaContainerName $data.format $File.Extension
    $info.ExtensionMismatch = Test-MediaExtensionMismatch $info.Container $File.Extension
    $info.Duration = ConvertTo-MediaNumber $data.format.duration
    $info.Bitrate = ConvertTo-MediaNumber $data.format.bit_rate
    if (-not ($info.Bitrate -gt 0) -and $info.Duration -gt 0) { $info.Bitrate = $File.Length * 8 / $info.Duration }
    foreach ($chapter in $data.chapters) {
        if ($null -ne $chapter) { $info.Chapters++ }
    }
    # Keep stream order and the JSON array shape even for zero or one track.
    $video = [Collections.Generic.List[object]]::new()
    $audio = [Collections.Generic.List[object]]::new()
    $subs = [Collections.Generic.List[object]]::new()
    foreach ($stream in $data.streams) {
        switch ($stream.codec_type) {
            'video' {
                if ($stream.disposition.attached_pic -eq 1) { $info.CoverArt++ }
                else { $video.Add((ConvertTo-MediaVideo $stream)) }
            }
            'audio'      { $audio.Add((ConvertTo-MediaAudio $stream)) }
            'subtitle'   { $subs.Add((ConvertTo-MediaSubtitle $stream)) }
            'attachment' { $info.Attachments++ }
        }
    }
    $info.Video = $video.ToArray()
    $info.Audio = $audio.ToArray()
    $info.Subtitles = $subs.ToArray()
    [pscustomobject]$info
}

function Get-MediaInfo([string]$Ffprobe, [IO.FileInfo]$File, [int]$TimeoutSeconds = 60, $Scan = $null) {
    if (-not $Ffprobe) { return ConvertTo-MediaInfo $File -1 '' 'ffprobe was not found on PATH.' }
    try {
        $r = Invoke-MediaInfoProbe $Ffprobe $File.FullName $TimeoutSeconds $Scan
        ConvertTo-MediaInfo $File $r.ExitCode $r.Stdout $r.Stderr
    } catch {
        ConvertTo-MediaInfo $File -1 '' $_.Exception.Message
    }
}

# ---- formatting (invariant culture: the user's culture prints 1.5 as 1,5) ----------------

function Format-MediaDuration($Seconds, [switch]$Precise) {
    if ($null -eq $Seconds -or $Seconds -lt 0) { return '' }
    $t = [TimeSpan]::FromSeconds($Seconds)
    $h = [int][Math]::Floor($t.TotalHours)
    $text = if ($h -gt 0) { '{0}:{1:00}:{2:00}' -f $h, $t.Minutes, $t.Seconds } else { '{0}:{1:00}' -f $t.Minutes, $t.Seconds }
    if ($Precise) { $text += '.{0:000}' -f $t.Milliseconds }
    $text
}

function Format-MediaSize([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ($Bytes / 1GB).ToString('0.00', $script:Inv) + ' GB' }
    if ($Bytes -ge 1MB) { return ($Bytes / 1MB).ToString('0.0', $script:Inv) + ' MB' }
    if ($Bytes -ge 1KB) { return ($Bytes / 1KB).ToString('0', $script:Inv) + ' KB' }
    "$([long]$Bytes) B"
}

function Format-MediaBitrate($Bits) {
    if ($null -eq $Bits -or $Bits -le 0) { return '' }
    if ($Bits -ge 1e6) { return ($Bits / 1e6).ToString('0.00', $script:Inv) + ' Mb/s' }
    ($Bits / 1e3).ToString('0', $script:Inv) + ' kb/s'
}

function Format-MediaFps($Fps) {
    if ($null -eq $Fps) { return '' }
    $Fps.ToString('0.###', $script:Inv) + ' fps'
}

# The average differs from the nominal rate by more than 0.2 %: worth showing, not a VFR verdict.
function Test-MediaFpsDiffers($Video) {
    $Video.Fps -and $Video.AvgFps -and [Math]::Abs($Video.Fps - $Video.AvgFps) / $Video.Fps -gt 0.002
}

function Get-MediaResolutionLabel($Video) {
    if (-not $Video.Width -or -not $Video.Height) { return '' }
    $h = $Video.Height
    $tag = if ($h -ge 2000) { '4K' } elseif ($h -ge 1400) { '1440p' } elseif ($h -ge 1000) { '1080p' } elseif ($h -ge 700) { '720p' } elseif ($h -ge 560) { '576p' } elseif ($h -ge 470) { '480p' } else { "$($h)p" }
    $tag
}

function Format-MediaVideoCodec($Video) {
    $text = $Video.Codec
    if ($Video.Profile) { $text += " $($Video.Profile)" }
    if ($Video.Level) { $text += " @ L$($Video.Level)" }
    $text
}

function Format-MediaPicture($Video) {
    $parts = [Collections.Generic.List[string]]::new()
    if ($Video.BitDepth) { $parts.Add("$($Video.BitDepth)-bit") }
    if ($Video.Chroma) { $parts.Add($Video.Chroma) }
    $prim = switch ($Video.Primaries) { 'bt709' { 'BT.709' } 'bt2020' { 'BT.2020' } 'smpte170m' { 'BT.601' } 'bt470bg' { 'BT.601' } default { '' } }
    if ($prim) { $parts.Add($prim) }
    if ($Video.Hdr) { $parts.Add($Video.Hdr) }
    $parts -join ' '
}

function Format-MediaSize2D($Video) {
    if (-not $Video.Width -or -not $Video.Height) { return '' }
    $text = "$($Video.Width)×$($Video.Height)"
    if ($Video.Dar) { $text += " ($($Video.Dar))" }
    $text
}

function Format-MediaAudioLine($Audio) {
    $parts = [Collections.Generic.List[string]]::new()
    $codec = $Audio.Codec
    if ($Audio.Profile) { $codec += " $($Audio.Profile)" }
    $parts.Add($codec)
    if ($Audio.Channels) { $parts.Add($Audio.Channels) }
    if ($Audio.SampleRate) { $parts.Add(($Audio.SampleRate / 1000).ToString('0.###', $script:Inv) + ' kHz') }
    $rate = Format-MediaBitrate $Audio.Bitrate
    if ($rate) { $parts.Add($rate) }
    if ($Audio.Language) { $parts.Add($Audio.Language) }
    foreach ($f in $Audio.Flags) { $parts.Add($f) }
    , $parts.ToArray()
}

function Format-MediaSubtitleLine($Sub) {
    $parts = [Collections.Generic.List[string]]::new()
    $parts.Add($Sub.Codec)
    if ($Sub.Language) { $parts.Add($Sub.Language) }
    foreach ($f in $Sub.Flags) { $parts.Add($f) }
    , $parts.ToArray()
}

# One-line summary of the file, as in the list and the copy text.
function Format-MediaSummary($Info) {
    $parts = [Collections.Generic.List[string]]::new()
    $c = $Info.Container
    if ($Info.ExtensionMismatch) { $c += " (named .$($Info.Name.Split('.')[-1]))" }
    $parts.Add($c)
    $d = Format-MediaDuration $Info.Duration
    if ($d) { $parts.Add($d) }
    $parts.Add((Format-MediaSize $Info.SizeBytes))
    $b = Format-MediaBitrate $Info.Bitrate
    if ($b) { $parts.Add($b) }
    $parts -join ' · '
}

# Plain text for the clipboard and for non-interactive output.
function Format-MediaInfoText($Info) {
    $sep = ' · '
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("File: $($Info.Name)")
    $lines.Add("Folder: $($Info.Folder)")
    if (-not $Info.Ok) { $lines.Add("Error: $($Info.Error)"); return $lines -join [Environment]::NewLine }
    $lines.Add("Container: $(Format-MediaSummary $Info)")
    foreach ($v in $Info.Video) {
        $parts = [Collections.Generic.List[string]]::new()
        $parts.Add((Format-MediaVideoCodec $v))
        $size = Format-MediaSize2D $v
        if ($size) { $parts.Add($size) }
        if ($v.Sar) { $parts.Add("SAR $($v.Sar)") }
        $fps = Format-MediaFps $v.Fps
        if ($fps) { $parts.Add($fps + $(if (Test-MediaFpsDiffers $v) { " (average $(Format-MediaFps $v.AvgFps))" } else { '' })) }
        if ($v.Scan) { $parts.Add($v.Scan) }
        $pic = Format-MediaPicture $v
        if ($pic) { $parts.Add($pic) }
        $rate = Format-MediaBitrate $v.Bitrate
        if ($rate) { $parts.Add($rate) }
        if ($null -ne $v.BFrames) { $parts.Add($(if ($v.BFrames) { 'B-frames' } else { 'no B-frames' })) }
        if ($v.Rotation) { $parts.Add("rotated $($v.Rotation)°") }
        $lines.Add("Video #$($v.Index): $($parts -join $sep)")
    }
    foreach ($a in $Info.Audio) {
        $title = if ($a.Title) { " — $($a.Title)" } else { '' }
        $lines.Add("Audio #$($a.Index): $((Format-MediaAudioLine $a) -join $sep)$title")
    }
    foreach ($s in $Info.Subtitles) {
        $title = if ($s.Title) { " — $($s.Title)" } else { '' }
        $lines.Add("Subtitle #$($s.Index): $((Format-MediaSubtitleLine $s) -join $sep)$title")
    }
    if (-not $Info.Video.Count) { $lines.Add('Video: none') }
    if (-not $Info.Audio.Count) { $lines.Add('Audio: none') }
    $extra = [Collections.Generic.List[string]]::new()
    if ($Info.Chapters) { $extra.Add("$($Info.Chapters) chapters") }
    if ($Info.CoverArt) { $extra.Add('cover art') }
    if ($Info.Attachments) { $extra.Add("$($Info.Attachments) attachments") }
    if ($extra.Count) { $lines.Add("Also: $($extra -join $sep)") }
    if ($Info.Warning) { $lines.Add("ffprobe reported: $($Info.Warning)") }
    $lines -join [Environment]::NewLine
}
