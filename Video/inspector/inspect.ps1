#Requires -Version 7.2
<#
.SYNOPSIS
    MediaInfo: what is inside a media file, at a glance.

.DESCRIPTION
    Minimal, read-only file information from ffprobe: container, duration, size, video
    (codec, size, frame rate, scan, picture), audio and subtitle tracks. One file opens its
    details; a folder (searched recursively) or several files open a list with a details card.
    Files are read in the background, a few at a time, so the list appears at once.

    Smart Cut questions are not answered here: use Smart Cut Cases or Avidemux's own check.

    UI: pinned ClaudeTui template (lib\ClaudeTui.psm1). Canonical source:
    D:\Users\joty79\scripts\ClaudeTui (repo joty79/ClaudeTui).

.PARAMETER Paths
    Files and/or folders. The Explorer context menu passes "%1".

.PARAMETER NonInteractive
    Print a plain-text summary per file instead of the interactive screen. This is also the
    behavior when input or output is redirected. Exit code 1 when any file could not be read.

.PARAMETER JsonPath
    Write the model of every file as JSON to this new file (never overwrites). Non-interactive.

.PARAMETER Glyphs
    Nerd (Windows Terminal default), Unicode or Ascii.

.PARAMETER PreviewScreen
    Test hook: render one screen to stdout at PreviewWidth x PreviewHeight and exit.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments)][string[]]$Paths,
    [switch]$NonInteractive,
    [string]$JsonPath,
    [ValidateSet('Auto', 'Nerd', 'Unicode', 'Ascii')][string]$Glyphs = 'Auto',
    [ValidateSet('file', 'list', 'loading')][string]$PreviewScreen,
    [int]$PreviewWidth = 120,
    [int]$PreviewHeight = 34,
    [int]$PreviewIndex = 0,
    [string]$PreviewKeys = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\MediaInfo.ps1')

$ffprobeCommand = Get-Command ffprobe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$Ffprobe = if ($ffprobeCommand) { $ffprobeCommand.Source } else { $null }
if (-not $Paths) { $Paths = @() }
$targets = Resolve-MediaInfoTargets $Paths

# ---- non-interactive: plain text, optional JSON, honest exit code -------------------------
$interactive = -not $NonInteractive -and -not $JsonPath -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
if (-not $interactive -and -not $PreviewScreen) {
    $failed = $targets.Failures.Count
    foreach ($f in $targets.Failures) { Write-Warning "$($f.Path): $($f.Error)" }
    if (-not $Paths.Count) { Write-Warning 'No file or folder was given.'; $failed++ }
    if (-not $Ffprobe -and $targets.Files.Count) { Write-Warning 'ffprobe was not found on PATH.'; exit 1 }
    $infos = [Collections.Generic.List[object]]::new()
    foreach ($file in $targets.Files) {
        $info = Get-MediaInfo $Ffprobe $file
        $infos.Add($info)
        if (-not $info.Ok) { $failed++; Write-Warning "$($info.Path): $($info.Error)" }
        else { Write-Output (Format-MediaInfoText $info); Write-Output '' }
    }
    if ($JsonPath) {
        $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($JsonPath)
        $json = [ordered]@{ generatedUtc = [DateTime]::UtcNow.ToString('o'); files = $infos.ToArray(); failures = $targets.Failures } | ConvertTo-Json -Depth 8
        try {
            # CreateNew refuses every existing file, including the media itself.
            $stream = [IO.File]::Open($full, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try { $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
            Write-Output "Saved: $full"
        } catch { Write-Warning "JSON not written: $($_.Exception.Message)"; $failed++ }
    }
    exit $(if ($failed) { 1 } else { 0 })
}

# ---- interactive ------------------------------------------------------------------------
Import-Module (Join-Path $PSScriptRoot 'lib\ClaudeTui.psm1') -Force
Initialize-TuiGlyphs -Mode $Glyphs
$G = $TuiGlyph
$Dash = if ((Get-TuiGlyphMode) -eq 'Ascii') { '-' } else { '—' }
$MaxJobs = 3
$ProbeTimeoutSeconds = 60

# Folder given: list names relative to it; otherwise just file names.
$rootFolder = if ($Paths.Count -eq 1 -and [IO.Directory]::Exists($Paths[0])) { [IO.Path]::GetFullPath($Paths[0]).TrimEnd('\') } else { $null }
$entries = @(foreach ($file in $targets.Files) {
        $label = if ($rootFolder -and $file.FullName.StartsWith($rootFolder + '\', [StringComparison]::OrdinalIgnoreCase)) { $file.FullName.Substring($rootFolder.Length + 1) } else { $file.Name }
        @{ Key = $file.FullName; File = $file; Label = $label; Info = $null; Job = $null; Lines = $null; Started = $null }
    })
$byKey = @{}
foreach ($e in $entries) { $byKey[$e.Key] = $e }

$S = @{
    Screen = $(if ($entries.Count -eq 1 -and -not $rootFolder) { 'file' } else { 'list' })
    HasList = -not ($entries.Count -eq 1 -and -not $rootFolder)
    Current = $(if ($entries.Count) { $entries[0].Key } else { $null })
    Sel = (New-TuiSelection); ListScroll = (New-TuiScroll); FileScroll = (New-TuiScroll)
    Toast = $null; ToastUntil = [datetime]::MinValue
    Title = $(if ($rootFolder) { Split-Path $rootFolder -Leaf } elseif ($entries.Count -gt 1) { "$($entries.Count) files" } else { '' })
}
if (-not $S.Title -and $rootFolder) { $S.Title = $rootFolder }

function Show-Toast([string]$Text) { $S.Toast = $Text; $S.ToastUntil = [datetime]::Now.AddSeconds(4) }
function Get-Entry([string]$Key) { if ($Key -and $byKey.ContainsKey($Key)) { $byKey[$Key] } else { $null } }
function Get-Running { , @($entries | Where-Object { $null -ne $_.Job }) }  # always an array, also when empty

# ---- background reading: a few ffprobe processes, the file in view first -----------------
function Complete-Entry($Entry, [int]$ExitCode, [string]$Stdout, [string]$Stderr) {
    $Entry.Info = ConvertTo-MediaInfo $Entry.File $ExitCode $Stdout $Stderr
    $Entry.Job = $null; $Entry.Lines = $null
}

function Update-Probes {
    $changed = $false
    foreach ($e in (Get-Running)) {
        foreach ($l in (Receive-TuiProcessLines $e.Job)) { $e.Lines.Add($l) }
        if ($e.Job.Done) { Complete-Entry $e $e.Job.ExitCode ($e.Lines -join "`n") $e.Job.StdErr.Trim(); $changed = $true }
        elseif (([datetime]::Now - $e.Started).TotalSeconds -gt $ProbeTimeoutSeconds) {
            Stop-TuiProcess $e.Job -GraceMilliseconds 0
            Complete-Entry $e -1 '' "ffprobe did not finish within $ProbeTimeoutSeconds seconds."
            $changed = $true
        }
    }
    $free = $MaxJobs - (Get-Running).Count
    if ($free -le 0) { return $changed }
    $focus = if ($S.Screen -eq 'file') { $S.Current } else { $S.Sel.Current }
    $queue = [Collections.Generic.List[object]]::new()
    $first = Get-Entry $focus
    if ($first -and $null -eq $first.Info -and $null -eq $first.Job) { $queue.Add($first) }
    foreach ($e in $entries) { if ($queue.Count -ge $free) { break }; if ($null -eq $e.Info -and $null -eq $e.Job -and $e -ne $first) { $queue.Add($e) } }
    foreach ($e in ($queue | Select-Object -First $free)) {
        if (-not $Ffprobe) { Complete-Entry $e -1 '' 'ffprobe was not found on PATH.'; $changed = $true; continue }
        try {
            $e.Lines = [Collections.Generic.List[string]]::new()
            $e.Started = [datetime]::Now
            $e.Job = Start-TuiProcess $Ffprobe (Get-MediaInfoProbeArguments $e.File.FullName)
        } catch { Complete-Entry $e -1 '' $_.Exception.Message; $changed = $true }
    }
    $changed
}

function Stop-Probes { foreach ($e in (Get-Running)) { Stop-TuiProcess $e.Job -GraceMilliseconds 0 } }

# ---- text pieces ----------------------------------------------------------------------------
function Safe([string]$Text) { ConvertTo-TuiSafeText $Text -SingleLine }
function Join-Parts([string[]]$Parts, [string]$Tone = 'Text') {
    (@($Parts | Where-Object { $_ } | ForEach-Object { TuiPaint $Tone (Safe $_) })) -join (TuiPaint Dim " $($G.Sep) ")
}
function Get-Reading { "$(TuiPaint Violet (TuiSpinner)) $(TuiPaint Muted 'Reading')" }

# ---- cards for one file ---------------------------------------------------------------------
function Get-VideoCard($Video, [string]$Title, [int]$Width) {
    $rows = [Collections.Generic.List[string]]::new()
    $codec = TuiBold Text (Safe (Format-MediaVideoCodec $Video))
    if ($null -ne $Video.BFrames) { $codec += TuiPaint Dim "  $($G.Sep) $(if ($Video.BFrames) { 'B-frames' } else { 'no B-frames' })" }
    $rows.Add((TuiKV 'Codec' $codec))
    if ($Video.Width) {
        $size = TuiPaint Text "$($Video.Width)×$($Video.Height)"
        if ($Video.Dar) { $size += TuiPaint Muted "  $($Video.Dar)" }
        if ($Video.Sar) { $size += TuiPaint Amber "  SAR $($Video.Sar)" }
        $rows.Add((TuiKV 'Size' $size))
    }
    if ($Video.Fps) {
        $fps = TuiPaint Text (Format-MediaFps $Video.Fps)
        if (Test-MediaFpsDiffers $Video) { $fps += TuiPaint Amber "  average $(Format-MediaFps $Video.AvgFps)" }
        $rows.Add((TuiKV 'Frame rate' $fps))
    }
    $rows.Add((TuiKV 'Scan' $(if ($Video.Scan) { TuiPaint Text $Video.Scan } else { TuiPaint Dim 'not reported' })))
    $pic = Format-MediaPicture $Video
    if ($pic) { $rows.Add((TuiKV 'Picture' (TuiPaint Text $pic))) }
    $rate = Format-MediaBitrate $Video.Bitrate
    if ($rate) { $rows.Add((TuiKV 'Bitrate' (TuiPaint Text $rate))) }
    if ($Video.Rotation) { $rows.Add((TuiKV 'Rotation' (TuiPaint Amber "$($Video.Rotation.ToString([cultureinfo]::InvariantCulture))°"))) }
    if ($Video.Language -or $Video.Title) { $rows.Add((TuiKV 'Track' (Join-Parts @($Video.Language, $Video.Title) 'Muted'))) }
    TuiCard $Title $G.Video 'Blue' $rows.ToArray() $Width
}

function Get-TrackRows($Tracks, [scriptblock]$Format, [int]$Inner) {
    $rows = [Collections.Generic.List[string]]::new()
    foreach ($t in $Tracks) {
        $parts = & $Format $t  # the formatter returns one array object; @() would nest it
        $line = "$(TuiPaint Dim "#$($t.Index)") $(TuiBold Text (Safe $parts[0]))"
        if ($parts.Count -gt 1) { $line += (TuiPaint Dim " $($G.Sep) ") + (Join-Parts $parts[1..($parts.Count - 1)]) }
        $rows.Add($line)
        if ($t.Title) { foreach ($w in (TuiWrap (Safe $t.Title) ($Inner - 4))) { $rows.Add("    $(TuiPaint Muted $w)") } }
    }
    , $rows.ToArray()
}

function Get-FileCard($Entry, [int]$Width) {
    $i = $Entry.Info
    $inv = [cultureinfo]::InvariantCulture
    $rows = [Collections.Generic.List[string]]::new()
    $format = TuiBold Text $i.Container
    if ($i.ExtensionMismatch) { $format += TuiPaint Amber "  content does not match the .$($Entry.File.Extension.TrimStart('.')) name" }
    $rows.Add((TuiKV 'Format' $format))
    $d = Format-MediaDuration $i.Duration -Precise
    if ($d) { $rows.Add((TuiKV 'Duration' (TuiPaint Text $d))) }
    $rows.Add((TuiKV 'Size' "$(TuiPaint Text (Format-MediaSize $i.SizeBytes))$(TuiPaint Dim "  $($i.SizeBytes.ToString('N0', $inv)) bytes")"))
    $b = Format-MediaBitrate $i.Bitrate
    if ($b) { $rows.Add((TuiKV 'Bitrate' (TuiPaint Text $b))) }
    $extra = @()
    if ($i.Chapters) { $extra += "$($i.Chapters) chapters" }
    if ($i.CoverArt) { $extra += 'cover art' }
    if ($i.Attachments) { $extra += "$($i.Attachments) attachments" }
    if ($extra) { $rows.Add((TuiKV 'Also' (Join-Parts $extra 'Muted'))) }
    $rows.Add((TuiKV 'Modified' (TuiPaint Muted $i.Modified.ToString('yyyy-MM-dd HH:mm', $inv))))
    $folder = TuiWrap (Safe $i.Folder) ($Width - 4 - 11)
    for ($n = 0; $n -lt $folder.Count; $n++) { $rows.Add((TuiKV $(if ($n -eq 0) { 'Folder' } else { '' }) (TuiPaint Dim $folder[$n]))) }
    TuiCard 'File' $G.Box 'Violet' $rows.ToArray() $Width
}

function Get-FileBody($Entry, [int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    if ($null -eq $Entry) { $out.Add((TuiPaint Dim 'Nothing selected.')); return , $out.ToArray() }
    $i = $Entry.Info
    if ($null -eq $i) { $out.Add(''); $out.Add("  $(Get-Reading)"); return , $out.ToArray() }
    if (-not $i.Ok) {
        $out.Add((TuiBanner Red "  $($G.Bad)  CANNOT READ THIS FILE" $Width))
        $out.Add('')
        foreach ($l in (TuiWrap (ConvertTo-TuiSafeText $i.Error) $Width)) { $out.Add((TuiPaint Text $l)) }
        return , $out.ToArray()
    }
    $out.Add((TuiBold Text (Safe (Format-MediaSummary $i))))
    if ($i.Warning) {
        $first = ($i.Warning -split '\r?\n')[0]
        $out.Add((TuiFit (TuiPaint Amber "$($G.Warn) ffprobe reported: $(Safe $first)") $Width))
    }
    $out.Add('')
    $two = $Width -ge 104
    $col = if ($two) { [int][Math]::Floor(($Width - 2) / 2) } else { $Width }
    $videoCards = [Collections.Generic.List[string]]::new()
    foreach ($v in $i.Video) {
        if ($videoCards.Count) { $videoCards.Add('') }
        $title = if ($i.Video.Count -gt 1) { "Video #$($v.Index)" } else { 'Video' }
        foreach ($l in (Get-VideoCard $v $title $col)) { $videoCards.Add($l) }
    }
    $audioTitle = if ($i.Audio.Count -gt 1) { "Audio $($G.Sep) $($i.Audio.Count) tracks" } else { 'Audio' }
    $audioRows = if ($i.Audio.Count) { Get-TrackRows $i.Audio { param($t) Format-MediaAudioLine $t } ($col - 4) } else { , @((TuiPaint Dim 'No audio')) }
    $audioCard = TuiCard $audioTitle $G.Audio 'Pink' $audioRows $col
    $subCard = @()
    if ($i.Subtitles.Count) {
        $subTitle = if ($i.Subtitles.Count -gt 1) { "Subtitles $($G.Sep) $($i.Subtitles.Count)" } else { 'Subtitles' }
        $subCard = TuiCard $subTitle $G.Notes 'Teal' (Get-TrackRows $i.Subtitles { param($t) Format-MediaSubtitleLine $t } ($col - 4)) $col
    }
    $fileCard = Get-FileCard $Entry $col
    if ($two) {
        $left = [Collections.Generic.List[string]]::new()
        foreach ($l in $videoCards) { $left.Add($l) }
        if ($left.Count) { $left.Add('') }
        foreach ($l in $fileCard) { $left.Add($l) }
        $right = [Collections.Generic.List[string]]::new()
        foreach ($l in $audioCard) { $right.Add($l) }
        if ($subCard.Count) { $right.Add(''); foreach ($l in $subCard) { $right.Add($l) } }
        foreach ($l in (TuiColumns $left.ToArray() $col $right.ToArray() ($Width - $col - 2))) { $out.Add($l) }
    } else {
        foreach ($block in @($videoCards.ToArray(), $audioCard, $subCard, $fileCard)) {
            if (-not $block.Count) { continue }
            foreach ($l in $block) { $out.Add($l) }
            $out.Add('')
        }
    }
    , $out.ToArray()
}

# ---- list ---------------------------------------------------------------------------------
$ListColumns = @(
    @{ Title = 'File'; Width = 0 }, @{ Title = 'Length'; Width = 8; Align = 'Right' },
    @{ Title = 'Video'; Width = 13 }, @{ Title = 'Audio'; Width = 11; HideBelow = 66 },
    @{ Title = 'Size'; Width = 8; Align = 'Right'; HideBelow = 56 }
)

function Get-ListItems {
    $items = foreach ($e in $entries) {
        $i = $e.Info
        $name = Safe $e.Label
        if ($null -eq $i) {
            $wait = TuiPaint Dim $G.Ellipsis
            $cells = @((TuiPaint Text $name), $wait, $wait, $wait, (TuiPaint Muted (Format-MediaSize $e.File.Length)))
        } elseif (-not $i.Ok) {
            $cells = @((TuiPaint Red $name), (TuiPaint Dim $Dash), (TuiPaint Red "$($G.Bad) unreadable"), '', (TuiPaint Muted (Format-MediaSize $e.File.Length)))
        } else {
            $v = $i.Video | Select-Object -First 1
            $video = if ($v) { TuiPaint Text "$($v.Codec) $(Get-MediaResolutionLabel $v)".Trim() } else { TuiPaint Dim $Dash }
            $a = $i.Audio | Select-Object -First 1
            $audio = if ($a) { TuiPaint Text "$($a.Codec) $($a.Channels)".Trim() } else { TuiPaint Dim $Dash }
            if ($i.Audio.Count -gt 1) { $audio += TuiPaint Dim " +$($i.Audio.Count - 1)" }
            $dur = Format-MediaDuration $i.Duration
            $cells = @((TuiPaint Text $name), (TuiPaint Muted $(if ($dur) { $dur } else { $Dash })), $video, $audio, (TuiPaint Muted (Format-MediaSize $i.SizeBytes)))
        }
        @{ Key = $e.Key; Search = $e.Label; Cells = $cells }
    }
    , @($items)
}

function Get-CompactRows($Entry, [int]$Inner) {
    $rows = [Collections.Generic.List[string]]::new()
    $i = $Entry.Info
    if ($null -eq $i) { $rows.Add((Get-Reading)); return , $rows.ToArray() }
    if (-not $i.Ok) { foreach ($l in (TuiWrap (ConvertTo-TuiSafeText $i.Error) $Inner)) { $rows.Add((TuiPaint Red $l)) }; return , $rows.ToArray() }
    foreach ($l in (TuiWrap (Format-MediaSummary $i) $Inner)) { $rows.Add((TuiPaint Muted $l)) }
    foreach ($v in $i.Video) {
        $rows.Add("$(TuiPaint Blue $G.Video) $(TuiBold Text (Safe (Format-MediaVideoCodec $v)))")
        $rows.Add("  $(Join-Parts @((Format-MediaSize2D $v), (Format-MediaFps $v.Fps), $v.Scan))")
    }
    foreach ($a in $i.Audio) { $rows.Add("$(TuiPaint Pink $G.Audio) $(Join-Parts (Format-MediaAudioLine $a))") }
    if ($i.Subtitles.Count) {
        $langs = @($i.Subtitles | ForEach-Object { if ($_.Language) { $_.Language } else { $_.Codec } }) -join ', '
        $rows.Add("$(TuiPaint Teal $G.Notes) $(TuiPaint Text "$($i.Subtitles.Count) subtitle$(if ($i.Subtitles.Count -gt 1) { 's' }): $(Safe $langs)")")
    }
    , $rows.ToArray()
}

function Get-ListBody([int]$Width, [int]$Height) {
    $out = [Collections.Generic.List[string]]::new()
    $items = Get-ListItems
    [void](Sync-TuiSelection $S.Sel $items)
    $listLines = Get-TuiListHeight $S.Sel
    $layout = Get-TuiDetailLayout $Width $Height $listLines 0 -ListShare 0.62
    $current = Get-Entry $S.Sel.Current
    $details = Get-CompactRows $current ($layout.DetailWidth - 4)
    $layout = Get-TuiDetailLayout $Width $Height $listLines $details.Count -ListShare 0.62
    $list = TuiList $ListColumns $items $S.Sel ($layout.ListWidth - 4) -MaxRows ($layout.ListHeight - 2) -NoMarks -Empty 'No media files'
    $listCard = TuiCard 'Files' $G.List 'Violet' $list $layout.ListWidth -Footer (Get-TuiListStatus $S.Sel) -Height $layout.ListHeight
    $title = if ($current) { Safe $current.File.Name } else { 'Details' }
    $accent = if ($current -and $current.Info -and -not $current.Info.Ok) { 'Red' } else { 'Blue' }
    $detailCard = TuiCard $title $G.Info $accent $details $layout.DetailWidth -Height $layout.DetailHeight
    if ($layout.SideBySide) { foreach ($l in (TuiColumns $listCard $layout.ListWidth $detailCard $layout.DetailWidth)) { $out.Add($l) } }
    else {
        foreach ($l in $listCard) { $out.Add($l) }
        if ($layout.DetailHeight -gt 0) { $out.Add(''); foreach ($l in $detailCard) { $out.Add($l) } }
    }
    $focus = if ($S.Sel.Line -ge 0) { 1 + $S.Sel.Line } else { -1 }
    @{ Lines = $out.ToArray(); Focus = $focus }
}

function Get-EmptyBody([int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    $out.Add((TuiBanner Red "  $($G.Bad)  NOTHING TO SHOW" $Width))
    $out.Add('')
    if (-not $Paths.Count) { $out.Add((TuiPaint Text 'No file or folder was given.')) }
    foreach ($f in $targets.Failures) {
        foreach ($l in (TuiWrap (Safe "$($f.Path): $($f.Error)") $Width)) { $out.Add((TuiPaint Text $l)) }
    }
    , $out.ToArray()
}

# ---- frame ----------------------------------------------------------------------------------
function Get-Chips {
    if (-not $entries.Count) { return , @((TuiChip 'Q' 'Quit' 'Red')) }
    if ($S.Screen -eq 'list') {
        if ($S.Sel.Editing) { return , @((TuiChip "$($G.Up)$($G.Down)" 'Select' 'Violet'), (TuiChip 'Enter' 'Keep filter' 'Teal'), (TuiChip 'Esc' 'Clear filter' 'Red')) }
        $chips = @((TuiChip "$($G.Up)$($G.Down)" 'Select' 'Violet'), (TuiChip 'Enter' 'Details' 'Green'), (TuiChip 'F' 'Filter' 'Blue'), (TuiChip 'C' 'Copy' 'Teal'))
        if ($S.Sel.Filter) { $chips += TuiChip 'Esc' 'Clear filter' 'Violet' }
        return , @($chips + (TuiChip 'Q' 'Quit' 'Red'))
    }
    $chips = @((TuiChip 'C' 'Copy' 'Teal'))
    if ($S.HasList -and $S.Sel.Count -gt 1) { $chips += TuiChip "$($G.LeftArrow)$($G.RightArrow)" 'Previous/next' 'Blue' }
    if ($S.HasList) { $chips += TuiChip 'Esc' 'Back' 'Violet' }
    , @($chips + (TuiChip 'Q' 'Quit' 'Red'))
}

function Get-Screen([int]$Width, [int]$Height) {
    $identity = if (-not $entries.Count) { TuiPaint Muted 'no input' }
    elseif ($S.Screen -eq 'file') {
        $e = Get-Entry $S.Current
        $pos = if ($S.HasList -and $S.Sel.Count) { TuiPaint Dim "  $($G.Sep)  $([Array]::IndexOf($S.Sel.Keys, $S.Current) + 1) of $($S.Sel.Count)" } else { '' }
        "$(TuiBold Text (Safe $e.File.Name))$pos"
    } else {
        $reading = @($entries | Where-Object { $null -eq $_.Info }).Count
        $failed = @($entries | Where-Object { $_.Info -and -not $_.Info.Ok }).Count
        $text = "$(TuiBold Text (Safe $S.Title))$(TuiPaint Dim "  $($G.Sep)  $($entries.Count) file$(if ($entries.Count -ne 1) { 's' })")"
        if ($reading) { $text += TuiPaint Violet "  $($G.Sep)  $(TuiSpinner) reading $reading" }
        if ($failed) { $text += TuiPaint Red "  $($G.Sep)  $failed unreadable" }
        $text
    }
    $header = @((TuiGradient "  $($G.Video)  MEDIA INFO" $Width), (TuiFit " $identity" $Width), '')
    $chips = Get-Chips
    $status = if ($S.Toast -and [datetime]::Now -lt $S.ToastUntil) { TuiPaint Teal $S.Toast } else { '' }
    if (-not $entries.Count) {
        return New-TuiFrame -Width $Width -Height $Height -Header $header -Body (Get-EmptyBody ($Width - 4)) -Chips $chips -Status $status -Scroll $S.FileScroll
    }
    if ($S.Screen -eq 'list') {
        $bodyHeight = Get-TuiBodyHeight $Width $Height $header.Count $chips
        $view = Get-ListBody ($Width - 4) $bodyHeight
        return New-TuiFrame -Width $Width -Height $Height -Header $header -Body $view.Lines -Chips $chips -Status $status -Scroll $S.ListScroll -FocusRow $view.Focus
    }
    New-TuiFrame -Width $Width -Height $Height -Header $header -Body (Get-FileBody (Get-Entry $S.Current) ($Width - 4)) -Chips $chips -Status $status -Scroll $S.FileScroll
}

# ---- keys -----------------------------------------------------------------------------------
# Shortcuts use the physical key, so they also work on the Greek keyboard layout.
function Test-Quit([ConsoleKeyInfo]$Key) {
    (Test-TuiQuitKey $Key) -or ($Key.Key -eq [ConsoleKey]::Q -and -not ($Key.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)))
}

function Copy-Entry($Entry) {
    if ($null -eq $Entry -or $null -eq $Entry.Info) { Show-Toast 'Still reading this file.'; return }
    try { Set-Clipboard -Value (Format-MediaInfoText $Entry.Info); Show-Toast "$($G.Ok) Copied to the clipboard" }
    catch { Show-Toast "Copy failed: $($_.Exception.Message)" }
}

function Invoke-ListKey([ConsoleKeyInfo]$Key) {
    if (Invoke-TuiSelectionKey $Key $S.Sel -NoMarks) { return $true }
    if ($Key.Key -eq 'Escape') { Show-Toast 'Q quits.'; return $true }
    if (Test-Quit $Key) { return $false }
    if ($Key.Key -eq 'Enter' -and $S.Sel.Current) { $S.Current = $S.Sel.Current; $S.FileScroll.Offset = 0; $S.Screen = 'file'; return $true }
    switch ($Key.Key) {
        { $_ -in 'F', 'Oem2', 'Divide' } { $S.Sel.Editing = $true }
        'C' { Copy-Entry (Get-Entry $S.Sel.Current) }
    }
    $true
}

function Invoke-FileKey([ConsoleKeyInfo]$Key) {
    if ($Key.Key -eq 'Escape') {
        if ($S.HasList) { $S.Sel.Current = $S.Current; $S.Screen = 'list' } else { Show-Toast 'Q quits.' }
        return $true
    }
    if (Test-Quit $Key) { return $false }
    if (Invoke-TuiScrollKey $Key $S.FileScroll) { return $true }
    switch ($Key.Key) {
        'C' { Copy-Entry (Get-Entry $S.Current) }
        { $_ -in 'LeftArrow', 'RightArrow' } {
            if ($S.HasList -and $S.Sel.Count -gt 1) {
                $at = [Array]::IndexOf($S.Sel.Keys, $S.Current)
                $at = [Math]::Min([Math]::Max(0, $at + $(if ($_ -eq 'LeftArrow') { -1 } else { 1 })), $S.Sel.Count - 1)
                $S.Current = $S.Sel.Keys[$at]; $S.Sel.Current = $S.Current; $S.FileScroll.Offset = 0
            }
        }
    }
    $true
}

# Returns $false to leave the program.
function Invoke-Key([ConsoleKeyInfo]$Key) {
    if (-not $entries.Count) { if ($Key.Key -eq 'Escape') { Show-Toast 'Q quits.'; return $true }; return -not (Test-Quit $Key) }
    if ($S.Screen -eq 'list') { return Invoke-ListKey $Key }
    Invoke-FileKey $Key
}

# Test hook (-PreviewKeys 'DownArrow,Enter,q'): key names such as Enter, Escape, RightArrow,
# or a single character such as f or q.
function ConvertTo-PreviewKey([string]$Name) {
    if ($Name.Length -eq 1) { return [ConsoleKeyInfo]::new($Name[0], [ConsoleKey][int][char]::ToUpperInvariant($Name[0]), $false, $false, $false) }
    $char = switch ($Name) { 'Enter' { "`r" } 'Escape' { [char]27 } 'Spacebar' { ' ' } 'Backspace' { [char]8 } default { [char]0 } }
    [ConsoleKeyInfo]::new([char]$char, [ConsoleKey]$Name, $false, $false, $false)
}

# ---- preview hook: one frame to stdout --------------------------------------------------------
if ($PreviewScreen) {
    if ($PreviewScreen -ne 'loading') {
        foreach ($e in $entries) {
            if (-not $Ffprobe) { Complete-Entry $e -1 '' 'ffprobe was not found on PATH.'; continue }
            $e.Info = Get-MediaInfo $Ffprobe $e.File
        }
    }
    if ($entries.Count) {
        $S.Sel.Index = [Math]::Min($PreviewIndex, $entries.Count - 1)
        [void](Sync-TuiSelection $S.Sel (Get-ListItems))
        $S.Current = $S.Sel.Current
    }
    if ($PreviewScreen -eq 'file') { $S.Screen = 'file' } elseif ($PreviewScreen -eq 'list' -and $S.HasList) { $S.Screen = 'list' }
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    foreach ($name in @($PreviewKeys -split ',' | Where-Object { $_ })) {
        [void](Get-Screen $PreviewWidth $PreviewHeight)  # layout first, as the loop does
        if (-not (Invoke-Key (ConvertTo-PreviewKey $name))) { [Console]::Out.Write("QUIT after $name`n"); exit 0 }
    }
    [Console]::Out.Write(((Get-Screen $PreviewWidth $PreviewHeight) -join "`n") + "`n")
    exit 0
}

# ---- interactive session ----------------------------------------------------------------------
$failure = $null
try {
    Start-TuiSession -Title 'Media Info'
    Invoke-TuiLoop -Render { param($w, $h) Get-Screen $w $h } -OnPoll {
        $changed = Update-Probes
        if ($S.Toast -and [datetime]::Now -ge $S.ToastUntil) { $S.Toast = $null; $changed = $true }
        $changed
    } -Animate { (Get-Running).Count -gt 0 } -OnKey { param($key) Invoke-Key $key }
} catch {
    $failure = $_
} finally {
    Stop-Probes
    Stop-TuiSession
}
if ($failure) {
    Write-Host "MediaInfo stopped: $($failure.Exception.Message)" -ForegroundColor Red
    Write-Host $failure.ScriptStackTrace -ForegroundColor DarkGray
    exit 1
}
