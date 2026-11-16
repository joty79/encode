#Requires -Version 7.2
<#
.SYNOPSIS
    ClaudeTui: Claude's PowerShell 7 TUI template for Windows Terminal.

.DESCRIPTION
    Canonical source: D:\Users\joty79\scripts\ClaudeTui\ClaudeTui.psm1 (repo joty79/ClaudeTui)
    Projects pin a copy (for example lib\ClaudeTui.psm1) and record the version below.

    Two layers:
      1. Engine (mechanics proven in real Windows Terminal on 2026-10-04, Sample Twin):
         - alternate screen, hidden cursor, auto-wrap OFF for the whole session;
         - the screen is cleared once at start, never again: every frame rewrites every
           cell (lines exactly the window width, exactly the window height);
         - each frame is one write wrapped in synchronized output (DEC 2026);
         - the hidden cursor is parked at 1;1 after each frame (WT keeps the cursor row
           visible on shrink; a cursor on the last row pushes the header off-screen);
         - redraw waits until the size is stable for SettleMilliseconds, and a frame is
           discarded if the size changed while it was being built;
         - resize is checked before every key; every key is applied once, in order; a run
           of the same held key queued behind a slow frame is applied before the next
           frame (no overshoot after release), keys are read on every loop pass (OnPoll
           cannot starve them) and background redraws are throttled (CT-017);
         - Ctrl+C is read as a key so cleanup always runs; host restored in finally.
      2. Design language: truecolor gradient header, rounded cards with icon titles,
         full-width status banners, powerline key chips, spinner step lists, stacked
         bars, responsive two-column layout, wrapped footer, scroll position in the rule,
         selectable lists (cursor, marks, filter) with a details card for the selected item.

    Glyph modes: Nerd (Windows Terminal + Nerd Font, default inside WT), Unicode (box
    drawing/blocks/arrows only, default elsewhere), Ascii. Override with
    Initialize-TuiGlyphs -Mode, $env:CLAUDE_TUI_GLYPHS = nerd|unicode|ascii, or the
    shared $env:POWERSHELL_TUI_ASCII=1.

    Read README.md next to this file for the contract, lessons and a usage example.
#>

$script:TuiVersion = '1.3.1'
$E = [char]27
$script:Reset = "$E[0m"
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

#region Theme, glyphs, icons ------------------------------------------------------------

# Exported and mutated in place (never reassigned) so importers always see current values.
$TuiTheme = @{
    Text = '#E5E7EB'; Muted = '#9CA3AF'; Dim = '#6B7280'; Border = '#4B5563'; Ink = '#0F172A'
    Violet = '#A78BFA'; Teal = '#2DD4BF'; Pink = '#F472B6'; Amber = '#FBBF24'
    Green = '#4ADE80'; Red = '#F87171'; Blue = '#60A5FA'; Slate = '#334155'
    GradFrom = '#6D28D9'; GradTo = '#0E7490'; Select = '#2E2A4F'
}
$TuiGlyph = @{}
$TuiEmoji = @{}
$script:TuiGlyphMode = $null
$script:ColorCache = @{}

function U([int]$CodePoint) { [char]::ConvertFromUtf32($CodePoint) }

# Name = Nerd glyph, Unicode fallback, ASCII fallback.
$script:GlyphTable = [ordered]@{
    TL = @('╭', '╭', '+'); TR = @('╮', '╮', '+'); BL = @('╰', '╰', '+'); BR = @('╯', '╯', '+')
    H = @('─', '─', '-'); V = @('│', '│', '|'); Block = @('█', '█', '#'); Shade = @('░', '░', '.')
    Ok = @('✓', '✓', 'v'); Bad = @('✗', '✗', 'x'); Warn = @('≈', '≈', '~'); Dot = @('●', '●', '*')
    Pending = @('○', '○', 'o'); Left = @('◀', '◀', '<'); Right = @('▶', '▶', '>')
    Up = @('↑', '↑', '^'); Down = @('↓', '↓', 'v'); LeftArrow = @('←', '←', '<'); RightArrow = @('→', '→', '>')
    Bullet = @('•', '•', '-'); Tick = @('┃', '┃', '|'); Bar = @('━', '━', '='); Sep = @('·', '·', '|')
    Ellipsis = @('…', '…', '~'); Caret = @('▏', '▏', '_')
    CapL = @((U 0xE0B6), '', ''); CapR = @((U 0xE0B4), '', '')
    # Icons (Nerd Font Awesome range, single cell). Fallbacks stay short and recognizable.
    Flask = @((U 0xF0C3), '◆', '*'); Video = @((U 0xF008), '▶', 'V'); Audio = @((U 0xF028), '♪', 'A')
    Box = @((U 0xF1B2), '■', 'C'); Clock = @((U 0xF017), '◷', 'T'); Wand = @((U 0xF0D0), '✦', '+')
    Notes = @((U 0xF15C), '≡', 'N'); Folder = @((U 0xF07C), '▤', 'F'); Gear = @((U 0xF013), '⚙', '@')
    Search = @((U 0xF002), '⌕', '?'); Bolt = @((U 0xF0E7), '↯', '!'); Info = @((U 0xF05A), 'ℹ', 'i')
    Alert = @((U 0xF071), '▲', '!'); Play = @((U 0xF04B), '▶', '>'); Save = @((U 0xF0C7), '▣', 'S')
    Shield = @((U 0xF132), '◈', '#'); Chart = @((U 0xF080), '▥', '#'); List = @((U 0xF03A), '≣', '=')
    Terminal = @((U 0xF120), '›', '>'); Cube = @((U 0xF1B2), '■', '#'); Check = @((U 0xF00C), '✓', 'v')
}
$script:EmojiTable = @{ Film = '🎬'; Ready = '✅'; Receipt = '🧾'; Mismatch = '🔶'; Failed = '⛔'; Stop = '🛑'; Lab = '🧪'; Spark = '✨'; Rocket = '🚀' }
$script:Spinners = @{ Fancy = @('⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'); Ascii = @('|', '/', '-', '\') }

function Initialize-TuiGlyphs {
    [CmdletBinding()]
    param([ValidateSet('Auto', 'Nerd', 'Unicode', 'Ascii')][string]$Mode = 'Auto')
    if ($Mode -eq 'Auto') {
        $requested = [Environment]::GetEnvironmentVariable('CLAUDE_TUI_GLYPHS')
        $asciiFlag = [Environment]::GetEnvironmentVariable('POWERSHELL_TUI_ASCII')
        if ($requested -in 'nerd', 'unicode', 'ascii') { $Mode = (Get-Culture).TextInfo.ToTitleCase($requested) }
        elseif ($asciiFlag -and $asciiFlag -notin '0', 'false', 'off', 'no') { $Mode = 'Ascii' }
        elseif ($env:WT_SESSION) { $Mode = 'Nerd' }
        else { $Mode = 'Unicode' }
    }
    $index = switch ($Mode) { 'Nerd' { 0 } 'Unicode' { 1 } default { 2 } }
    $TuiGlyph.Clear()
    foreach ($name in $script:GlyphTable.Keys) { $TuiGlyph[$name] = $script:GlyphTable[$name][$index] }
    $TuiGlyph['Spin'] = if ($index -eq 2) { $script:Spinners.Ascii } else { $script:Spinners.Fancy }
    $TuiEmoji.Clear()
    foreach ($name in $script:EmojiTable.Keys) { $TuiEmoji[$name] = if ($index -eq 0) { $script:EmojiTable[$name] } else { '' } }
    $script:TuiGlyphMode = $Mode
}

function Get-TuiGlyphMode { $script:TuiGlyphMode }

function Set-TuiTheme([hashtable]$Colors) { foreach ($k in $Colors.Keys) { $TuiTheme[$k] = $Colors[$k] } ; $script:ColorCache.Clear() }

function Get-TuiRgb([string]$Hex) {
    $h = $Hex.TrimStart('#')
    , @([Convert]::ToInt32($h.Substring(0, 2), 16), [Convert]::ToInt32($h.Substring(2, 2), 16), [Convert]::ToInt32($h.Substring(4, 2), 16))
}

# Resolves a theme name or '#RRGGBB' to an SGR sequence.
function TuiFg([string]$Color) {
    $key = "f$Color"
    if (-not $script:ColorCache.ContainsKey($key)) {
        $hex = if ($TuiTheme.ContainsKey($Color)) { $TuiTheme[$Color] } else { $Color }
        $c = Get-TuiRgb $hex
        $script:ColorCache[$key] = "$E[38;2;$($c[0]);$($c[1]);$($c[2])m"
    }
    $script:ColorCache[$key]
}
function TuiBg([string]$Color) {
    $key = "b$Color"
    if (-not $script:ColorCache.ContainsKey($key)) {
        $hex = if ($TuiTheme.ContainsKey($Color)) { $TuiTheme[$Color] } else { $Color }
        $c = Get-TuiRgb $hex
        $script:ColorCache[$key] = "$E[48;2;$($c[0]);$($c[1]);$($c[2])m"
    }
    $script:ColorCache[$key]
}
function TuiPaint([string]$Color, [string]$Text) { "$(TuiFg $Color)$Text$script:Reset" }
function TuiBold([string]$Color, [string]$Text) { "$E[1m$(TuiFg $Color)$Text$script:Reset" }

#endregion
#region Text: safe text, display cells, fit, wrap ---------------------------------------

# Characters that may occupy 0 or 2 cells. Everything else (ASCII, Latin/Greek, box
# drawing, Nerd Font private-use glyphs) is one cell, keeping the common path cheap.
$script:SpecialWidth = [regex]::new('[̀-ͯᄀ-ᅟ​-‏ -‮⁠-⁯⌚⌛⏩-⏳◽◾☔☕⚡⚪-⛽✅✨❌❎❓-❗➕-➗⬛-⭕⺀-꓏가-힣\uD800-\uDFFF豈-﫿︀-️︰-﹏﻿＀-｠]', 'Compiled')
$script:AnsiToken = [regex]::new("$E\[[0-9;?]*[A-Za-z]|$E\][^\a]*\a", 'Compiled')
$script:AnsiSplit = [regex]::new("($E\[[0-9;?]*[A-Za-z])|([^$E]+)", 'Compiled')
$script:UnsafeText = [regex]::new('[\x00-\x08\x0B-\x1F\x7F-\x9F​-‏ -‮⁠-⁩﻿]', 'Compiled')
$script:WideSingles = [System.Collections.Generic.HashSet[int]]::new([int[]]@(
        0x231A, 0x231B, 0x23E9, 0x23EA, 0x23EB, 0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615, 0x26A1,
        0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA,
        0x26FD, 0x2705, 0x2728, 0x274C, 0x274E, 0x2753, 0x2754, 0x2755, 0x2757, 0x2795, 0x2796, 0x2797, 0x2B1B,
        0x2B1C, 0x2B50, 0x2B55))

# External text (file names, helper errors, metadata) can carry tabs, CR/LF, bidi marks
# or other invisible format characters that break width math. Normalize it once.
function ConvertTo-TuiSafeText([AllowNull()][string]$Text, [switch]$SingleLine) {
    if ($null -eq $Text) { return '' }
    $t = $Text.Replace("`t", '    ')
    if ($SingleLine) { $t = $t -replace '\r?\n', ' ' } else { $t = $t -replace '\r\n?', "`n" }
    # The pattern excludes LF (0x0A), so paragraph breaks survive in multi-line mode.
    $script:UnsafeText.Replace($t, '')
}

function Get-TuiRuneWidth([int]$Cp) {
    if ($Cp -lt 0x0300) { return 1 }
    if ($Cp -eq 0x200D -or ($Cp -ge 0xFE00 -and $Cp -le 0xFE0F) -or ($Cp -ge 0x0300 -and $Cp -le 0x036F) -or
        ($Cp -ge 0x200B -and $Cp -le 0x200F) -or ($Cp -ge 0x2028 -and $Cp -le 0x202E) -or ($Cp -ge 0x2060 -and $Cp -le 0x206F) -or $Cp -eq 0xFEFF) { return 0 }
    if (($Cp -ge 0x1F300 -and $Cp -le 0x1F64F) -or ($Cp -ge 0x1F680 -and $Cp -le 0x1F6FF) -or ($Cp -ge 0x1F7E0 -and $Cp -le 0x1F7EB) -or
        ($Cp -ge 0x1F900 -and $Cp -le 0x1FAFF) -or ($Cp -ge 0x1100 -and $Cp -le 0x115F) -or ($Cp -ge 0x2E80 -and $Cp -le 0xA4CF) -or
        ($Cp -ge 0xAC00 -and $Cp -le 0xD7A3) -or ($Cp -ge 0xF900 -and $Cp -le 0xFAFF) -or ($Cp -ge 0xFE30 -and $Cp -le 0xFE4F) -or
        ($Cp -ge 0xFF00 -and $Cp -le 0xFF60) -or $script:WideSingles.Contains($Cp)) { return 2 }
    1
}

# Display cells of a string; SGR/OSC sequences count as zero.
function TuiWidth([AllowNull()][string]$Text) {
    if (-not $Text) { return 0 }
    if ($Text.IndexOf($E) -ge 0) { $Text = $script:AnsiToken.Replace($Text, '') }
    if (-not $script:SpecialWidth.IsMatch($Text)) { return $Text.Length }
    $width = 0
    foreach ($rune in $Text.EnumerateRunes()) { $width += Get-TuiRuneWidth $rune.Value }
    $width
}

# Pads or truncates (with an ellipsis) to exactly $Width cells. Keeps SGR sequences, never
# splits a wide character, and always ends with a reset.
function TuiFit([AllowNull()][string]$Text, [int]$Width) {
    if ($Width -le 0) { return '' }
    if ($null -eq $Text) { $Text = '' }
    $visible = TuiWidth $Text
    if ($visible -le $Width) { return $Text + $script:Reset + (' ' * ($Width - $visible)) }
    $limit = $Width - 1
    $sb = [System.Text.StringBuilder]::new()
    $used = 0
    $full = $false
    foreach ($m in $script:AnsiSplit.Matches($Text)) {
        if ($m.Groups[1].Success) { [void]$sb.Append($m.Value); continue }
        foreach ($rune in $m.Value.EnumerateRunes()) {
            $w = Get-TuiRuneWidth $rune.Value
            if ($used + $w -gt $limit) { $full = $true; break }
            [void]$sb.Append($rune.ToString())
            $used += $w
        }
        if ($full) { break }
    }
    [void]$sb.Append($TuiGlyph['Ellipsis']).Append($script:Reset)
    $used += TuiWidth $TuiGlyph['Ellipsis']
    $sb.ToString() + (' ' * [Math]::Max(0, $Width - $used))
}

# Word-wraps plain text to $Width cells (paragraphs kept, long words split).
function TuiWrap([AllowNull()][string]$Text, [int]$Width) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $Width = [Math]::Max(1, $Width)
    foreach ($paragraph in ((ConvertTo-TuiSafeText $Text) -split "`n")) {
        $line = ''
        foreach ($word in ($paragraph -split ' ')) {
            if ($word -eq '') { continue }
            $candidate = if ($line) { "$line $word" } else { $word }
            if ((TuiWidth $candidate) -le $Width) { $line = $candidate; continue }
            if ($line) { $lines.Add($line) }
            while ((TuiWidth $word) -gt $Width) {
                $take = ''; $used = 0
                foreach ($rune in $word.EnumerateRunes()) { $w = Get-TuiRuneWidth $rune.Value; if ($used + $w -gt $Width) { break }; $take += $rune.ToString(); $used += $w }
                $lines.Add($take); $word = $word.Substring($take.Length)
            }
            $line = $word
        }
        $lines.Add($line)
    }
    , $lines.ToArray()
}

function TuiElapsed([TimeSpan]$Span) {
    if ($Span.TotalHours -ge 1) { return $Span.ToString('h\:mm\:ss', $script:Invariant) }
    $Span.ToString('m\:ss', $script:Invariant)
}

#endregion
#region Components ----------------------------------------------------------------------

function TuiKV([string]$Label, [string]$Value, [int]$LabelWidth = 11) { "$(TuiPaint Muted $Label.PadRight($LabelWidth))$Value" }

# Rounded card: accent icon + title in the top border, muted frame, fitted body rows.
# -Footer puts a muted label at the right of the bottom border (for example a list position).
# -Height makes the card exactly that many lines: short bodies are padded with blank rows,
# long ones are cut and end with a dim ellipsis row.
function TuiCard([string]$Title, [string]$Icon, [string]$Accent, [string[]]$Body, [int]$Width, [string]$Footer = '', [int]$Height = 0) {
    $Width = [Math]::Max(6, $Width)
    $inner = $Width - 4
    $b = TuiFg Border
    $label = if ($Icon) { " $Icon $Title " } else { " $Title " }
    $labelWidth = TuiWidth $label
    if ($labelWidth -gt $Width - 3) { $label = TuiFit $label ($Width - 3); $labelWidth = $Width - 3 }
    $fill = [Math]::Max(0, $Width - 3 - $labelWidth)
    if ($Height -gt 0) {
        $room = [Math]::Max(0, $Height - 2)
        $rows = [System.Collections.Generic.List[string]]::new()
        foreach ($row in $Body) { $rows.Add($row) }
        if ($rows.Count -gt $room) {
            $rows.RemoveRange($room, $rows.Count - $room)
            if ($room -ge 2) { $rows[$room - 1] = TuiPaint Dim $TuiGlyph.Ellipsis }
        }
        while ($rows.Count -lt $room) { $rows.Add('') }
        $Body = $rows.ToArray()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("$b$($TuiGlyph.TL)$($TuiGlyph.H)$script:Reset$E[1m$(TuiFg $Accent)$label$script:Reset$b$($TuiGlyph.H * $fill)$($TuiGlyph.TR)$script:Reset")
    foreach ($row in $Body) { $lines.Add("$b$($TuiGlyph.V)$script:Reset $(TuiFit $row $inner) $b$($TuiGlyph.V)$script:Reset") }
    if ($Footer) {
        $tag = " $Footer "
        $tagWidth = TuiWidth $tag
        if ($tagWidth -gt $Width - 4) { $tag = (TuiFit $tag ($Width - 4)).Replace($script:Reset, ''); $tagWidth = $Width - 4 }
        $lines.Add("$b$($TuiGlyph.BL)$($TuiGlyph.H * ($Width - 3 - $tagWidth))$script:Reset$(TuiFg Muted)$tag$script:Reset$b$($TuiGlyph.H)$($TuiGlyph.BR)$script:Reset")
    } else {
        $lines.Add("$b$($TuiGlyph.BL)$($TuiGlyph.H * ($Width - 2))$($TuiGlyph.BR)$script:Reset")
    }
    , $lines.ToArray()
}

function TuiColumns([string[]]$Left, [int]$LeftWidth, [string[]]$Right, [int]$RightWidth, [int]$Gap = 2) {
    $rows = [Math]::Max($Left.Count, $Right.Count)
    $out = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $rows; $i++) {
        $l = if ($i -lt $Left.Count) { $Left[$i] } else { '' }
        $r = if ($i -lt $Right.Count) { $Right[$i] } else { '' }
        $out.Add((TuiFit $l $LeftWidth) + (' ' * $Gap) + (TuiFit $r $RightWidth))
    }
    , $out.ToArray()
}

# Full-width bar with a per-cell truecolor gradient background and bold white text.
function TuiGradient([string]$Text, [int]$Width, [string]$From = 'GradFrom', [string]$To = 'GradTo') {
    $a = Get-TuiRgb $(if ($TuiTheme.ContainsKey($From)) { $TuiTheme[$From] } else { $From })
    $z = Get-TuiRgb $(if ($TuiTheme.ContainsKey($To)) { $TuiTheme[$To] } else { $To })
    $cells = [System.Collections.Generic.List[string]]::new()
    foreach ($rune in (TuiFit $Text $Width).Replace($script:Reset, '').EnumerateRunes()) {
        $cells.Add($rune.ToString())
        if ((Get-TuiRuneWidth $rune.Value) -eq 2) { $cells.Add('') }
    }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("$E[1m$(TuiFg '#FFFFFF')")
    for ($i = 0; $i -lt [Math]::Min($Width, $cells.Count); $i++) {
        if ($i % 2 -eq 0) {
            $t = if ($Width -gt 1) { $i / ($Width - 1) } else { 0 }
            $r = [int]($a[0] + ($z[0] - $a[0]) * $t); $g = [int]($a[1] + ($z[1] - $a[1]) * $t); $bl = [int]($a[2] + ($z[2] - $a[2]) * $t)
            [void]$sb.Append("$E[48;2;$r;$g;${bl}m")
        }
        [void]$sb.Append($cells[$i])
    }
    [void]$sb.Append($script:Reset)
    $sb.ToString()
}

# Full-width status banner; the background spans the padding too.
function TuiBanner([string]$Accent, [string]$Text, [int]$Width) {
    $fitted = (TuiFit $Text $Width).Replace($script:Reset, '')
    "$(TuiBg $Accent)$E[1m$(TuiFg Ink)$fitted$script:Reset"
}

# Powerline-capped key chip followed by its label.
function TuiChip([string]$Key, [string]$Label, [string]$Accent = 'Violet', [switch]$Disabled) {
    $tone = if ($Disabled) { 'Slate' } else { $Accent }
    $labelTone = if ($Disabled) { 'Dim' } else { 'Text' }
    if (-not $TuiGlyph.CapL) { return "$(TuiFg $tone)[$Key]$script:Reset $(TuiPaint $labelTone $Label)" }
    "$(TuiFg $tone)$($TuiGlyph.CapL)$(TuiBg $tone)$E[1m$(TuiFg Ink)$Key$script:Reset$(TuiFg $tone)$($TuiGlyph.CapR)$script:Reset $(TuiPaint $labelTone $Label)"
}

$script:TuiTick = 0
function TuiSpinner { $TuiGlyph.Spin[$script:TuiTick % $TuiGlyph.Spin.Count] }
function Get-TuiTick { $script:TuiTick }

function New-TuiSteps([string[]]$Labels) { , @($Labels | ForEach-Object { @{ Label = $_; State = 'pending'; Started = $null; Ended = $null } }) }

# Marks steps before $Index done and $Index active. States: pending, active, done, failed.
function Set-TuiStep($Steps, [int]$Index) {
    for ($i = 0; $i -lt $Steps.Count; $i++) {
        $step = $Steps[$i]
        if ($i -lt $Index -and $step.State -ne 'done') { $step.State = 'done'; if (-not $step.Started) { $step.Started = [datetime]::Now }; $step.Ended = [datetime]::Now }
        elseif ($i -eq $Index -and $step.State -eq 'pending') { $step.State = 'active'; $step.Started = [datetime]::Now }
    }
}

function Complete-TuiSteps($Steps, [ValidateSet('done', 'failed')][string]$State = 'done') {
    foreach ($step in $Steps) {
        if ($step.State -eq 'active') { $step.State = $State; $step.Ended = [datetime]::Now }
        elseif ($step.State -eq 'pending' -and $State -eq 'done') { $step.State = 'done' }
    }
}

function TuiSteps($Steps) {
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($step in $Steps) {
        $time = ''
        if ($step.Started) {
            $end = if ($step.Ended) { $step.Ended } else { [datetime]::Now }
            $time = TuiPaint Dim ('  ' + (TuiElapsed ($end - $step.Started)))
        }
        $line = switch ($step.State) {
            'done' { "$(TuiPaint Green $TuiGlyph.Ok)  $(TuiPaint Text $step.Label)$time" }
            'active' { "$(TuiPaint Violet (TuiSpinner))  $(TuiBold Text $step.Label)$time" }
            'failed' { "$(TuiPaint Red $TuiGlyph.Bad)  $(TuiPaint Red $step.Label)$time" }
            default { "$(TuiPaint Dim $TuiGlyph.Pending)  $(TuiPaint Dim $step.Label)" }
        }
        $lines.Add($line)
    }
    , $lines.ToArray()
}

# Proportional stacked bar + legend. Segments: @(@{ Label; Count; Color }, ...).
function TuiStackBar($Segments, [int]$Width) {
    $total = 0
    foreach ($s in $Segments) { $total += [int]$s.Count }
    if ($total -le 0) { return , @((TuiPaint Dim 'no data'), '') }
    $bar = ''; $legend = ''; $used = 0
    $visible = @($Segments | Where-Object { [int]$_.Count -gt 0 })
    for ($i = 0; $i -lt $visible.Count; $i++) {
        $s = $visible[$i]
        $cells = if ($i -eq $visible.Count - 1) { $Width - $used } else { [Math]::Max(1, [int][Math]::Round($Width * [int]$s.Count / $total)) }
        $cells = [Math]::Max(0, [Math]::Min($cells, $Width - $used))
        $glyph = if ($TuiGlyph.Block -eq '#') { ([string]$s.Label).Substring(0, 1) } else { $TuiGlyph.Block }
        $bar += TuiPaint $s.Color ($glyph * $cells)
        $used += $cells
        $pct = (100.0 * [int]$s.Count / $total).ToString('0', $script:Invariant)
        $legend += "$(TuiPaint $s.Color $TuiGlyph.Dot) $(TuiPaint Text ([string]$s.Label)) $(TuiPaint Muted "$($s.Count) ($pct%)")   "
    }
    , @($bar, $legend.TrimEnd())
}

# Simple responsive table. Columns: @(@{ Title; Width = <cells> or 0 for flexible }, ...).
# Rows: arrays of already-colored cell strings. Flexible columns share the remaining width.
function TuiTable($Columns, $Rows, [int]$Width, [int]$Gap = 2) {
    $fixed = 0; $flex = 0
    foreach ($c in $Columns) { if ([int]$c.Width -gt 0) { $fixed += [int]$c.Width } else { $flex++ } }
    $spare = [Math]::Max(0, $Width - $fixed - $Gap * ($Columns.Count - 1))
    $widths = @($Columns | ForEach-Object { if ([int]$_.Width -gt 0) { [int]$_.Width } else { [Math]::Max(4, [int][Math]::Floor($spare / [Math]::Max(1, $flex))) } })
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add((@(for ($i = 0; $i -lt $Columns.Count; $i++) { TuiFit (TuiPaint Dim ([string]$Columns[$i].Title)) $widths[$i] }) -join (' ' * $Gap)))
    foreach ($row in $Rows) { $out.Add((@(for ($i = 0; $i -lt $Columns.Count; $i++) { TuiFit $(if ($i -lt $row.Count) { [string]$row[$i] } else { '' }) $widths[$i] }) -join (' ' * $Gap))) }
    , $out.ToArray()
}

#endregion
#region Frame composition ---------------------------------------------------------------

function New-TuiScroll { @{ Offset = 0; Max = 0; Count = 0; Visible = 0 } }

# Handles Up/Down/PageUp/PageDown/Home/End. Returns $true when the key was a scroll key.
function Invoke-TuiScrollKey([System.ConsoleKeyInfo]$Key, $Scroll) {
    $page = [Math]::Max(1, $Scroll.Visible - 2)
    switch ($Key.Key) {
        'UpArrow' { $Scroll.Offset-- } 'DownArrow' { $Scroll.Offset++ }
        'PageUp' { $Scroll.Offset -= $page } 'PageDown' { $Scroll.Offset += $page }
        'Home' { $Scroll.Offset = 0 } 'End' { $Scroll.Offset = $Scroll.Max }
        default { return $false }
    }
    $Scroll.Offset = [Math]::Min([Math]::Max(0, $Scroll.Offset), $Scroll.Max)
    $true
}

# Moves $Scroll.Offset the least needed to show row $Row, keeping up to $Context rows around
# it. Uses Visible/Max from the last layout (New-TuiFrame and TuiList set them).
function Set-TuiScrollFocus($Scroll, [int]$Row, [int]$Context = 1) {
    $visible = [int]$Scroll.Visible
    if ($visible -le 0 -or $Row -lt 0) { return }
    $ctx = [Math]::Max(0, [Math]::Min($Context, [int][Math]::Floor(($visible - 1) / 2)))
    if ($Row - $ctx -lt $Scroll.Offset) { $Scroll.Offset = $Row - $ctx }
    elseif ($Row + $ctx -gt $Scroll.Offset + $visible - 1) { $Scroll.Offset = $Row + $ctx - $visible + 1 }
    $Scroll.Offset = [Math]::Min([Math]::Max(0, $Scroll.Offset), [int]$Scroll.Max)
}

# Footer chip rows wrapped to $Width; a scrolling body adds the scroll chip.
function Get-TuiFooterRows([string[]]$Chips, [int]$Width, [bool]$Scrolling) {
    $all = @($Chips)
    if ($Scrolling) { $all += TuiChip "$($TuiGlyph.Up)$($TuiGlyph.Down)" 'Scroll' 'Slate' }
    $rows = [System.Collections.Generic.List[string]]::new()
    $line = ''
    foreach ($chip in $all) {
        $candidate = if ($line) { "$line   $chip" } else { " $chip" }
        if ($line -and (TuiWidth $candidate) -gt $Width) { $rows.Add($line); $line = " $chip" } else { $line = $candidate }
    }
    $rows.Add($line)
    , $rows.ToArray()
}

# Body rows New-TuiFrame shows without scrolling, for screens that fit cards to the window.
function Get-TuiBodyHeight([int]$Width, [int]$Height, [int]$HeaderRows, [string[]]$Chips = @()) {
    [Math]::Max(0, $Height - $HeaderRows - 2 - (Get-TuiFooterRows $Chips $Width $false).Count)
}

# Composes exactly $Height lines of exactly $Width cells: header, scrollable body (with a
# left margin), rule with scroll position, status line and wrapped key chips.
# -FocusRow scrolls the body just enough to keep that body row visible (a list selection).
function New-TuiFrame {
    param(
        [int]$Width, [int]$Height,
        [string[]]$Header = @(), [string[]]$Body = @(), [string[]]$Chips = @(),
        [string]$Status = '', $Scroll = $null, [int]$Margin = 2,
        [int]$MinWidth = 60, [int]$MinHeight = 16,
        [int]$FocusRow = -1, [int]$FocusContext = 1
    )
    if ($Width -lt $MinWidth -or $Height -lt $MinHeight) {
        $msg = "Window too small ($Width×$Height). Needs at least $MinWidth×$MinHeight."
        $lines = @(for ($i = 0; $i -lt $Height; $i++) { ' ' * [Math]::Max(0, $Width) })
        if ($Height -gt 0) { $lines[[int][Math]::Floor($Height / 2)] = TuiFit ((' ' * [Math]::Max(0, [int](($Width - (TuiWidth $msg)) / 2))) + (TuiPaint Amber $msg)) $Width }
        return , $lines
    }
    if ($null -eq $Scroll) { $Scroll = New-TuiScroll }
    $Scroll.Count = $Body.Count

    $chipRows = Get-TuiFooterRows $Chips $Width $false
    $visible = $Height - $Header.Count - 2 - $chipRows.Count
    if ($Body.Count -gt $visible) {
        $chipRows = Get-TuiFooterRows $Chips $Width $true
        $visible = $Height - $Header.Count - 2 - $chipRows.Count
    }
    $visible = [Math]::Max(0, $visible)
    $Scroll.Visible = $visible
    $Scroll.Max = [Math]::Max(0, $Body.Count - $visible)
    $Scroll.Offset = [Math]::Min([Math]::Max(0, $Scroll.Offset), $Scroll.Max)
    if ($FocusRow -ge 0) { Set-TuiScrollFocus $Scroll $FocusRow $FocusContext }

    $frame = [System.Collections.Generic.List[string]]::new()
    foreach ($l in $Header) { $frame.Add((TuiFit $l $Width)) }
    $pad = ' ' * $Margin
    for ($i = 0; $i -lt $visible; $i++) {
        $index = $Scroll.Offset + $i
        $frame.Add((TuiFit $(if ($index -lt $Body.Count) { $pad + $Body[$index] } else { '' }) $Width))
    }
    $rule = TuiPaint Border ($TuiGlyph.H * $Width)
    if ($Scroll.Max -gt 0) {
        $where = " $($Scroll.Offset + 1)–$([Math]::Min($Body.Count, $Scroll.Offset + $visible)) of $($Body.Count) "
        $rule = (TuiPaint Border ($TuiGlyph.H * [Math]::Max(0, $Width - (TuiWidth $where) - 2))) + (TuiPaint Muted $where) + (TuiPaint Border ($TuiGlyph.H * 2))
    }
    $frame.Add((TuiFit $rule $Width))
    $frame.Add((TuiFit $(if ($Status) { " $Status" } else { '' }) $Width))
    foreach ($l in $chipRows) { $frame.Add((TuiFit $l $Width)) }
    # Never more rows than the window (a frame row past the viewport would scroll it).
    , @($frame | Select-Object -First $Height)
}

#endregion
#region Selection lists -----------------------------------------------------------------

# Reads a field from a hashtable or an object; a missing field gives $Default (strict-mode safe).
function Get-TuiField($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] }; return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $Default }
}

<#
    Selection state for TuiList (one per list, kept in the script state):
      Index    position of the cursor in the visible (filtered) items
      Current  key of the item under the cursor ($null when the list is empty)
      Marked   HashSet of marked keys; marks survive filtering
      Filter   filter text; Editing is $true while the user types it
      View     the list's own scroll window (New-TuiScroll shape), set by TuiList
      Line     row of the selected item inside TuiList's output (-1 when empty)
#>
function New-TuiSelection {
    @{
        Index = 0; Current = $null; Keys = [string[]]@(); Count = 0; Total = 0
        Marked = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        Filter = ''; Editing = $false; LastFilter = ''; View = (New-TuiScroll); Line = -1
    }
}

# $true when every whitespace-separated term of $Filter occurs in $Text (case-insensitive).
function Test-TuiFilterMatch([string]$Filter, [string]$Text) {
    foreach ($term in ($Filter -split '\s+')) {
        if ($term -and $Text.IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
    }
    $true
}

<#
    Applies the filter to the items and syncs the selection; returns the visible items.
    Items: @(@{ Key = 'id'; Cells = @(...); Search = 'text' }, ...). Search is optional; the
    filter otherwise matches the cells' plain text. The cursor stays on the same key when it is
    still visible; a new filter that hides it moves the cursor to the first match.
    TuiList calls it; call it yourself when the layout needs Count/Current before drawing.
#>
function Sync-TuiSelection($Selection, $Items) {
    $visible = [System.Collections.Generic.List[object]]::new()
    $keys = [System.Collections.Generic.List[string]]::new()
    $total = 0
    # Same rule as Test-TuiFilterMatch, with the terms split once per sync instead of once per item.
    $terms = [string[]]@(if ($Selection.Filter) { foreach ($t in ([string]$Selection.Filter -split '\s+')) { if ($t) { $t } } })
    foreach ($item in $Items) {
        if ($null -eq $item) { continue }
        $total++
        # Hashtable items (the documented shape) are read directly: this runs for every item, every frame.
        $map = $item -is [System.Collections.IDictionary]
        if ($terms.Count) {
            $search = if ($map) { $item['Search'] } else { Get-TuiField $item 'Search' }
            $search = if ($null -eq $search) { $script:AnsiToken.Replace((@(Get-TuiField $item 'Cells' @()) -join ' '), '') } else { [string]$search }
            $match = $true
            foreach ($t in $terms) { if ($search.IndexOf($t, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $match = $false; break } }
            if (-not $match) { continue }
        }
        $visible.Add($item)
        $keys.Add([string]$(if ($map) { $item['Key'] } else { Get-TuiField $item 'Key' }))
    }
    $Selection.Keys = $keys.ToArray()
    $Selection.Count = $keys.Count
    $Selection.Total = $total
    $found = if ($null -ne $Selection.Current) { $keys.IndexOf([string]$Selection.Current) } else { -1 }
    if ($found -ge 0) { $Selection.Index = $found }
    elseif ($Selection.Filter -ne $Selection.LastFilter) { $Selection.Index = 0 }
    $Selection.LastFilter = $Selection.Filter
    $Selection.Index = [Math]::Min([Math]::Max(0, $Selection.Index), [Math]::Max(0, $keys.Count - 1))
    $Selection.Current = if ($keys.Count) { $keys[$Selection.Index] } else { $null }
    , $visible.ToArray()
}

<#
    List keys. Returns $true when the key was handled. Call it BEFORE the screen's own keys and
    the quit check: while the filter is being edited, letters (Q too) and Space are typed text.
      Up/Down/PageUp/PageDown/Home/End  move the cursor (also while editing the filter)
      Space        toggles the mark of the current item
      A            marks every visible item, or unmarks them when all are marked (-MarkAllKey '' to disable)
      Esc          clears an active filter, else the marks (-KeepMarksOnEscape keeps them). With neither
                   set it returns $false, and the screen steps back: Esc never quits (CT-016)
      Editing:     printable keys type, Backspace deletes, Enter keeps the filter, Esc clears it
    Start editing from the screen's own key, for example F or '/': $Selection.Editing = $true.
#>
function Invoke-TuiSelectionKey([System.ConsoleKeyInfo]$Key, $Selection, [string]$MarkAllKey = 'A', [switch]$NoMarks, [switch]$KeepMarksOnEscape) {
    $mods = $Key.Modifiers
    $ctrl = [bool]($mods -band [ConsoleModifiers]::Control)
    $alt = [bool]($mods -band [ConsoleModifiers]::Alt)
    $printable = $Key.KeyChar -ge ' ' -and [int]$Key.KeyChar -ne 127 -and (($ctrl -and $alt) -or -not ($ctrl -or $alt))
    if ($Selection.Editing) {
        switch ($Key.Key) {
            'Enter' { $Selection.Editing = $false; return $true }
            'Escape' { $Selection.Filter = ''; $Selection.Editing = $false; return $true }
            'Backspace' {
                $info = [System.Globalization.StringInfo]::new([string]$Selection.Filter)
                $Selection.Filter = if ($info.LengthInTextElements -le 1) { '' } else { $info.SubstringByTextElements(0, $info.LengthInTextElements - 1) }
                return $true
            }
        }
        if ($printable) { $Selection.Filter += [string]$Key.KeyChar; return $true }
    }
    $page = [Math]::Max(1, [int]$Selection.View.Visible - 1)
    $index = [int]$Selection.Index
    switch ($Key.Key) {
        'UpArrow' { $index-- } 'DownArrow' { $index++ }
        'PageUp' { $index -= $page } 'PageDown' { $index += $page }
        'Home' { $index = 0 } 'End' { $index = $Selection.Count - 1 }
        default { $index = $null }
    }
    if ($null -ne $index) {
        $Selection.Index = [Math]::Min([Math]::Max(0, $index), [Math]::Max(0, $Selection.Count - 1))
        $Selection.Current = if ($Selection.Count) { $Selection.Keys[$Selection.Index] } else { $null }
        return $true
    }
    if ($Selection.Editing) { return $false }
    if (-not $NoMarks -and $Key.Key -eq 'Spacebar' -and -not ($ctrl -or $alt)) {
        if ($null -ne $Selection.Current -and -not $Selection.Marked.Remove([string]$Selection.Current)) { [void]$Selection.Marked.Add([string]$Selection.Current) }
        return $true
    }
    if (-not $NoMarks -and $MarkAllKey -and $printable -and [string]::Equals([string]$Key.KeyChar, $MarkAllKey, [StringComparison]::OrdinalIgnoreCase)) {
        $all = $Selection.Count -gt 0
        foreach ($k in $Selection.Keys) { if (-not $Selection.Marked.Contains($k)) { $all = $false; break } }
        foreach ($k in $Selection.Keys) { if ($all) { [void]$Selection.Marked.Remove($k) } else { [void]$Selection.Marked.Add($k) } }
        return $true
    }
    if ($Key.Key -eq 'Escape' -and $Selection.Filter) { $Selection.Filter = ''; return $true }
    if ($Key.Key -eq 'Escape' -and -not ($NoMarks -or $KeepMarksOnEscape) -and $Selection.Marked.Count) { $Selection.Marked.Clear(); return $true }
    $false
}

# Natural line count of TuiList for the synced selection: filter line, header, item rows.
function Get-TuiListHeight($Selection, [switch]$NoHeader) {
    $(if ($Selection.Editing -or $Selection.Filter) { 1 } else { 0 }) + $(if ($NoHeader) { 0 } else { 1 }) + [Math]::Max(1, [int]$Selection.Count)
}

# Short position text for a list card footer: '4/12 · 2 marked'.
function Get-TuiListStatus($Selection) {
    $where = if ($Selection.Count) { "$($Selection.Index + 1)/$($Selection.Count)" } else { "0/$($Selection.Count)" }
    if ($Selection.Marked.Count) { $where += " $($TuiGlyph.Sep) $($Selection.Marked.Count) marked" }
    $where
}

<#
    Selectable list: optional filter line, muted header, one row per visible item with a cursor
    (Right glyph) and a mark column (Dot glyph), the selected row bold on the Select tint.
    Columns use TuiTable's model, @{ Title; Width = <cells> or 0 for flexible }, plus optional
    Align = 'Right' and HideBelow = <list width under which the column is dropped>. The first
    flexible column takes the rounding remainder, so a right-aligned last column ends exactly
    at the edge. -MaxRows (0 = all) windows the item rows around the cursor; the window and the
    selected row's line are recorded in $Selection.View and $Selection.Line.
    -Synced: $Items is what Sync-TuiSelection just returned for this frame, so the list skips
    a second filter pass (a screen that syncs first for its layout should pass it).
#>
function TuiList {
    param(
        $Columns, $Items, $Selection, [int]$Width, [int]$MaxRows = 0, [int]$Gap = 2,
        [string]$Accent = 'Violet', [string]$MarkAccent = 'Teal', [switch]$NoMarks, [switch]$NoHeader,
        [string]$Empty = 'Nothing to show', [switch]$Synced
    )
    $Width = [Math]::Max(8, $Width)
    # Assign inside the branches: an if-statement's output unrolls a one-item array to the bare item.
    if ($Synced) { [object[]]$visibleItems = @($Items) } else { [object[]]$visibleItems = Sync-TuiSelection $Selection $Items }
    if ($Synced -and $visibleItems.Count -ne $Selection.Count) { throw 'TuiList -Synced: pass the items Sync-TuiSelection returned for this frame.' }
    $lines = [System.Collections.Generic.List[string]]::new()

    if ($Selection.Editing -or $Selection.Filter) {
        $count = TuiPaint Muted "$($Selection.Count) of $($Selection.Total)"
        $text = if ($Selection.Filter) { TuiBold Text (ConvertTo-TuiSafeText $Selection.Filter -SingleLine) } else { '' }
        $caret = if ($Selection.Editing) { TuiPaint $Accent $TuiGlyph.Caret } else { '' }
        $hint = if ($Selection.Editing -and -not $Selection.Filter) { TuiPaint Dim 'type to filter' } else { '' }
        $countWidth = TuiWidth $count
        $lines.Add((TuiFit "$(TuiPaint $Accent $TuiGlyph.Search) $text$caret$hint" ($Width - $countWidth - 1)) + ' ' + $count)
    }

    # Cells keep their column positions: a hidden column's cell is skipped, not shifted left.
    $Columns = @($Columns)
    $source = @(for ($i = 0; $i -lt $Columns.Count; $i++) { if ([int](Get-TuiField $Columns[$i] 'HideBelow' 0) -le $Width) { $i } })
    $active = @(foreach ($i in $source) { $Columns[$i] })
    $prefix = if ($NoMarks) { 2 } else { 4 }
    $avail = [Math]::Max(0, $Width - $prefix - $Gap * [Math]::Max(0, $active.Count - 1))
    $fixed = 0; $flex = 0
    foreach ($c in $active) { $w = [int](Get-TuiField $c 'Width' 0); if ($w -gt 0) { $fixed += $w } else { $flex++ } }
    $share = if ($flex) { [int][Math]::Floor([Math]::Max(0, $avail - $fixed) / $flex) } else { 0 }
    $extra = if ($flex) { [Math]::Max(0, $avail - $fixed - $share * $flex) } else { 0 }
    $widths = [int[]]::new($active.Count)
    $aligns = [string[]]::new($active.Count)
    for ($i = 0; $i -lt $active.Count; $i++) {
        $w = [int](Get-TuiField $active[$i] 'Width' 0)
        if ($w -le 0) { $w = [Math]::Max(3, $share + $extra); $extra = 0 }
        $widths[$i] = $w
        $aligns[$i] = [string](Get-TuiField $active[$i] 'Align' 'Left')
    }
    $cellsOf = {
        param($Cells, [switch]$Visible)
        $parts = for ($i = 0; $i -lt $active.Count; $i++) {
            $at = if ($Visible) { $i } else { $source[$i] }
            $cell = if ($at -lt $Cells.Count) { [string]$Cells[$at] } else { '' }
            $cw = TuiWidth $cell
            if ($aligns[$i] -eq 'Right' -and $cw -lt $widths[$i]) { (' ' * ($widths[$i] - $cw)) + $cell + $script:Reset } else { TuiFit $cell $widths[$i] }
        }
        $parts -join (' ' * $Gap)
    }
    if (-not $NoHeader) {
        $titles = @(foreach ($c in $active) { TuiPaint Dim ([string](Get-TuiField $c 'Title' '')) })
        $lines.Add((TuiFit ((' ' * $prefix) + (& $cellsOf $titles -Visible)) $Width))
    }
    $top = $lines.Count

    $view = $Selection.View
    $rows = if ($MaxRows -gt 0) { [Math]::Max(1, $MaxRows - $top) } else { [Math]::Max(1, $Selection.Count) }
    $view.Count = $Selection.Count
    $view.Visible = [Math]::Min($rows, [Math]::Max(1, $Selection.Count))
    $view.Max = [Math]::Max(0, $Selection.Count - $rows)
    Set-TuiScrollFocus $view $Selection.Index 1

    if ($Selection.Count -eq 0) {
        $Selection.Line = -1
        $message = if ($Selection.Filter) { 'No matches' } else { $Empty }
        $lines.Add((TuiFit ((' ' * $prefix) + (TuiPaint Dim $message)) $Width))
        return , $lines.ToArray()
    }
    $tint = "$(TuiBg Select)$E[1m"
    $last = [Math]::Min($Selection.Count, $view.Offset + $rows) - 1
    for ($i = $view.Offset; $i -le $last; $i++) {
        $item = $visibleItems[$i]
        # -Synced: a same-length but different array would draw one item and mark/open another.
        if ($Synced -and [string](Get-TuiField $item 'Key') -cne $Selection.Keys[$i]) { throw 'TuiList -Synced: the items do not match the last Sync-TuiSelection (row keys differ).' }
        $selected = $i -eq $Selection.Index
        $cursor = if ($selected) { TuiBold $Accent $TuiGlyph.Right } else { ' ' }
        $mark = ''
        if (-not $NoMarks) { $mark = if ($Selection.Marked.Contains($Selection.Keys[$i])) { TuiPaint $MarkAccent $TuiGlyph.Dot } else { ' ' }; $mark += ' ' }
        $row = TuiFit "$cursor $mark$(& $cellsOf @(Get-TuiField $item 'Cells' @()))" $Width
        if ($selected) { $row = "$tint$($row.Replace($script:Reset, "$script:Reset$tint"))$script:Reset" }
        $lines.Add($row)
    }
    $Selection.Line = $top + $Selection.Index - $view.Offset
    , $lines.ToArray()
}

<#
    Geometry for a list card plus a details card in $Height body rows. From -SideBySideFrom
    columns the cards sit side by side at the same height; below it they stack with one blank
    row between them and the details card gets about 40% of the height when space is short.
    When even the minimum sizes do not fit, DetailHeight is 0: draw the list alone.
    ListLines/DetailLines are content rows without the card borders (Get-TuiListHeight, the
    details body count). Widths do not depend on the line counts, so a screen can call this
    once for DetailWidth, wrap its details to it, and call it again with the real count.
#>
function Get-TuiDetailLayout([int]$Width, [int]$Height, [int]$ListLines, [int]$DetailLines, [int]$SideBySideFrom = 104, [double]$ListShare = 0.58, [int]$MinListRows = 4, [int]$MinDetailRows = 3) {
    if ($Width -ge $SideBySideFrom) {
        $listWidth = [int][Math]::Floor(($Width - 2) * $ListShare)
        $h = [Math]::Max(3, [Math]::Min($Height, [Math]::Max($ListLines, $DetailLines) + 2))
        return @{ SideBySide = $true; ListWidth = $listWidth; DetailWidth = $Width - $listWidth - 2; ListHeight = $h; DetailHeight = $h }
    }
    $list = $ListLines + 2
    $detail = $DetailLines + 2
    if ($Height -lt $MinListRows + $MinDetailRows + 5 -and $list + 1 + $detail -gt $Height) {
        # Too short for both: the list keeps the room and DetailHeight 0 means "no details card".
        return @{ SideBySide = $false; ListWidth = $Width; DetailWidth = $Width; ListHeight = [Math]::Max(3, [Math]::Min($list, $Height)); DetailHeight = 0 }
    }
    if ($list + 1 + $detail -gt $Height) {
        $detail = [Math]::Min($detail, [Math]::Max($MinDetailRows + 2, [int][Math]::Floor($Height * 0.4)))
        $list = [Math]::Min($list, [Math]::Max($MinListRows + 2, $Height - 1 - $detail))
        $detail = [Math]::Min($DetailLines + 2, [Math]::Max($MinDetailRows + 2, $Height - 1 - $list))
    }
    @{ SideBySide = $false; ListWidth = $Width; DetailWidth = $Width; ListHeight = $list; DetailHeight = $detail }
}

#endregion
#region Engine --------------------------------------------------------------------------

$script:Session = $null

function Get-TuiWindowSize {
    try { return , @([Console]::WindowWidth, [Console]::WindowHeight) } catch { return , @(120, 40) }
}

function Start-TuiSession([string]$Title = '') {
    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { throw 'This TUI needs an interactive console (Windows Terminal).' }
    if (-not $script:TuiGlyphMode) { Initialize-TuiGlyphs }
    $script:Session = @{ Encoding = [Console]::OutputEncoding; CtrlC = [Console]::TreatControlCAsInput }
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::TreatControlCAsInput = $true
    $titleSeq = if ($Title) { "$E]0;$(ConvertTo-TuiSafeText $Title -SingleLine)$([char]7)" } else { '' }
    # Alternate screen, hidden cursor, auto-wrap off; the only clear of the session.
    [Console]::Out.Write("$titleSeq$E[?1049h$E[?25l$E[?7l$E[2J$E[1;1H")
    [Console]::Out.Flush()
}

function Stop-TuiSession {
    if ($null -eq $script:Session) { return }
    try { [Console]::Out.Write("$script:Reset$E[?2026l$E[?7h$E[?25h$E[?1049l"); [Console]::Out.Flush() } catch { }
    try { [Console]::TreatControlCAsInput = $script:Session.CtrlC } catch { }
    try { [Console]::OutputEncoding = $script:Session.Encoding } catch { }
    $script:Session = $null
}

# Returns the exact escape stream for one frame (exposed for tests).
function Get-TuiFrameText([string[]]$Lines, [int]$Width, [int]$Height) {
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("$E[?2026h$E[?25l")
    $blank = ' ' * [Math]::Max(0, $Width)
    for ($i = 0; $i -lt $Height; $i++) {
        $line = if ($i -lt $Lines.Count) { $Lines[$i] } else { $blank }
        [void]$sb.Append("$E[$($i + 1);1H").Append($line)
    }
    [void]$sb.Append("$E[1;1H$E[?2026l")
    $sb.ToString()
}

function Write-TuiFrame([string[]]$Lines, [int]$Width, [int]$Height) {
    [Console]::Out.Write((Get-TuiFrameText $Lines $Width $Height))
    [Console]::Out.Flush()
}

<#
    Quit keys: Q or Ctrl+C. Esc never quits; it steps back (key contract, CT-016):
      list screen     Esc clears the filter, then the marks (Invoke-TuiSelectionKey), then goes back;
                      a top-level screen has nowhere to go and shows a hint such as 'Q quits.'
      detail/result   Esc goes back to the previous screen
      long operation  Esc cancels or stops the operation
    Every screen that can quit shows a 'Q Quit' chip; a back action reads 'Esc Back'.
#>
function Test-TuiQuitKey([System.ConsoleKeyInfo]$Key) {
    [char]::ToUpperInvariant($Key.KeyChar) -eq 'Q' -or
    ($Key.Key -eq 'C' -and ($Key.Modifiers -band [ConsoleModifiers]::Control))
}

# Host access used by Invoke-TuiLoop. Kept as separate functions so the regression suite can
# replace them inside the module with a virtual clock and keyboard (loop simulation, CT-017).
function Get-TuiNow { [datetime]::Now }
function Test-TuiKeyAvailable { [Console]::KeyAvailable }
function Read-TuiKey { [Console]::ReadKey($true) }
function Wait-TuiIdle([int]$Milliseconds) { Start-Sleep -Milliseconds $Milliseconds }

$script:TuiLoopStats = @{ Frames = 0; Keys = 0; Coalesced = 0; LastFrameMs = 0.0; MaxFrameMs = 0.0 }

# Counters of the current/last Invoke-TuiLoop run (for timing hooks and tests): Frames
# written, Keys applied, Coalesced (keys applied in a run behind a slow frame), LastFrameMs and
# MaxFrameMs (Render plus write).
function Get-TuiLoopStats { $script:TuiLoopStats.Clone() }

<#
    Runs the event loop until -OnKey returns $false.
      -Render  { param($Width, $Height) ... return lines (use New-TuiFrame) }
      -OnKey   { param([ConsoleKeyInfo]$Key) ... return $false to leave }
      -OnPoll  { ... return $true when background state changed }      (optional)
      -Animate { ... return $true while a spinner/clock must keep moving } (optional)
    Callbacks run in the caller's scope, so they can update the caller's state.

    Keys (CT-017). Every key is applied once, in order; none is dropped. Keys are read on every
    pass, also right after a frame, so an OnPoll that keeps reporting changes cannot starve them.
    When a frame takes longer than the key repeat (about 33 ms), a held key queues up; the
    queued run of that same key (one of -CoalesceKeys, default Up/Down arrows and Backspace) is
    applied before the next frame instead of one frame per key, so the selection stops when the
    key is released. Add a key to -CoalesceKeys only when its handler needs nothing that Render
    refreshes: PageUp/PageDown page by View.Visible, which the layout of the newly selected item
    can change, and Left/Right often switch tabs or screens, so they are not in the default. A different key ends the run and waits for the next frame,
    and a size change ends it too (the size is checked before every key). With fast frames
    nothing is queued and the loop stays one key -> one frame. -CoalesceKeys @() turns it off.
    A run also ends after -MaxKeysPerFrame keys or -MaxRunMilliseconds (50), so a slow OnKey
    still gets a frame between runs (the run's remaining keys wait, none is dropped).
    -PollFrameMilliseconds: an OnPoll change redraws at most this often (keys, resizes and the
    spinner still redraw at once). Raise it when background results arrive in bursts.
#>
function Invoke-TuiLoop {
    param(
        [Parameter(Mandatory)][scriptblock]$Render,
        [Parameter(Mandatory)][scriptblock]$OnKey,
        [scriptblock]$OnPoll,
        [scriptblock]$Animate,
        [int]$TickMilliseconds = 100,
        [int]$SettleMilliseconds = 30,
        [int]$IdleMilliseconds = 15,
        [int]$PollFrameMilliseconds = 100,
        [ConsoleKey[]]$CoalesceKeys = @('UpArrow', 'DownArrow', 'Backspace'),
        [int]$MaxKeysPerFrame = 64,
        [int]$MaxRunMilliseconds = 50
    )
    $stats = $script:TuiLoopStats = @{ Frames = 0; Keys = 0; Coalesced = 0; LastFrameMs = 0.0; MaxFrameMs = 0.0 }
    $coalesce = [System.Collections.Generic.HashSet[ConsoleKey]]::new([ConsoleKey[]]@($CoalesceKeys))
    $lastSize = ''
    $resizedAt = [datetime]::MinValue
    $lastTick = [datetime]::MinValue
    $lastFrame = [datetime]::MinValue
    $dirty = $true
    $pollDirty = $false
    $pending = $null
    while ($true) {
        if ($OnPoll -and [bool](& $OnPoll)) { $pollDirty = $true }
        $size = Get-TuiWindowSize
        $w = $size[0]; $h = $size[1]
        $now = Get-TuiNow
        $sizeKey = "$w x $h"
        if ($sizeKey -ne $lastSize) { $lastSize = $sizeKey; $resizedAt = $now; $dirty = $true }
        if ($Animate -and ($now - $lastTick).TotalMilliseconds -ge $TickMilliseconds -and [bool](& $Animate)) {
            $script:TuiTick++; $lastTick = $now; $dirty = $true
        }
        if ($pollDirty -and ($now - $lastFrame).TotalMilliseconds -ge $PollFrameMilliseconds) { $dirty = $true }
        # During a resize drag keep the last frame (it clips, never wraps) and redraw once
        # the size has been stable briefly; drop frames built for a size that changed.
        $drew = $false
        if ($dirty -and ($now - $resizedAt).TotalMilliseconds -ge $SettleMilliseconds) {
            $frame = [string[]](& $Render $w $h)
            $after = Get-TuiWindowSize
            if ($after[0] -eq $w -and $after[1] -eq $h) {
                Write-TuiFrame $frame $w $h
                $dirty = $false; $pollDirty = $false
                $lastFrame = Get-TuiNow
                $ms = ($lastFrame - $now).TotalMilliseconds
                $stats.Frames++; $stats.LastFrameMs = $ms
                if ($ms -gt $stats.MaxFrameMs) { $stats.MaxFrameMs = $ms }
            } else {
                continue  # the size changed during the build: notice it before the next key
            }
            $drew = $true
        }
        # Keys on every pass, also right after a frame: OnPoll cannot starve them (CT-017).
        $key = $pending
        $pending = $null
        if ($null -eq $key -and (Test-TuiKeyAvailable)) { $key = Read-TuiKey }
        if ($null -eq $key) {
            if (-not $drew) { Wait-TuiIdle $IdleMilliseconds }
            continue
        }
        $applied = 0
        $runStart = Get-TuiNow
        while ($true) {
            $result = & $OnKey $key
            if ($result -is [bool] -and -not $result) { return }
            $dirty = $true; $applied++; $stats.Keys++
            # A held key queued behind a slow frame: apply the rest of its run before drawing.
            # The time budget keeps a slow handler from holding the screen still for the whole hold.
            if (-not $coalesce.Contains($key.Key) -or $applied -ge $MaxKeysPerFrame -or -not (Test-TuiKeyAvailable)) { break }
            if (((Get-TuiNow) - $runStart).TotalMilliseconds -ge $MaxRunMilliseconds) { break }
            $sizeNow = Get-TuiWindowSize
            if ($sizeNow[0] -ne $w -or $sizeNow[1] -ne $h) { break }  # resize first; the key stays queued
            $next = Read-TuiKey
            if ($next.Key -ne $key.Key -or $next.Modifiers -ne $key.Modifiers -or $next.KeyChar -cne $key.KeyChar) { $pending = $next; break }
            $key = $next
            $stats.Coalesced++
        }
    }
}

#endregion
#region Background process (JSON-lines or plain stdout) ---------------------------------

function Start-TuiProcess([string]$FilePath, [string[]]$ArgumentList, [hashtable]$Environment = @{}) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    foreach ($k in $Environment.Keys) { $psi.Environment[$k] = [string]$Environment[$k] }
    $proc = [System.Diagnostics.Process]::Start($psi)
    @{ Proc = $proc; ReadTask = $proc.StandardOutput.ReadLineAsync(); ErrTask = $proc.StandardError.ReadToEndAsync(); Done = $false; ExitCode = $null; StdErr = '' }
}

# Returns the stdout lines available now, without blocking. Sets Done/ExitCode/StdErr at EOF.
function Receive-TuiProcessLines($Job) {
    $lines = [System.Collections.Generic.List[string]]::new()
    while (-not $Job.Done -and $Job.ReadTask.IsCompleted) {
        $line = $Job.ReadTask.Result
        if ($null -eq $line) {
            $Job.Proc.WaitForExit()
            $Job.Done = $true; $Job.ExitCode = $Job.Proc.ExitCode; $Job.StdErr = $Job.ErrTask.Result
            break
        }
        $lines.Add($line)
        $Job.ReadTask = $Job.Proc.StandardOutput.ReadLineAsync()
    }
    , $lines.ToArray()
}

function Send-TuiProcessLine($Job, [string]$Line) {
    if ($null -eq $Job -or $Job.Done) { return }
    try { $Job.Proc.StandardInput.WriteLine($Line); $Job.Proc.StandardInput.Flush() } catch { }
}

# Asks politely (optional line), then kills the whole tree after the grace period.
function Stop-TuiProcess($Job, [string]$CancelLine = '', [int]$GraceMilliseconds = 5000) {
    if ($null -eq $Job -or $Job.Proc.HasExited) { return }
    if ($CancelLine) { Send-TuiProcessLine $Job $CancelLine }
    if (-not $Job.Proc.WaitForExit($GraceMilliseconds)) { try { $Job.Proc.Kill($true) } catch { } }
}

#endregion
#region Preview (virtual rendering for review, not Windows Terminal proof) --------------

function ConvertTo-TuiHtml([System.Collections.IDictionary]$Frames, [string]$Font = 'CaskaydiaCove Nerd Font') {
    $sgr = [regex]::new("$E\[([0-9;?]*)([A-Za-z])|$E\][^\a]*\a")
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("<!doctype html><meta charset=`"utf-8`"><title>ClaudeTui preview</title><style>body{background:#0c0c0c;color:#ccc;margin:8px;font-family:'$Font',Consolas,monospace}pre{font-family:inherit;font-size:13px;line-height:1.2;margin:0 0 22px}.l{color:#777;font:12px sans-serif;margin:0 0 4px}</style>")
    foreach ($name in $Frames.Keys) {
        [void]$sb.Append("<div class=`"l`">$([System.Net.WebUtility]::HtmlEncode([string]$name))</div><pre>")
        $fg = $null; $bg = $null; $bold = $false
        foreach ($line in $Frames[$name]) {
            $pos = 0
            foreach ($m in $sgr.Matches($line)) {
                $chunk = $line.Substring($pos, $m.Index - $pos)
                if ($chunk) {
                    $style = @(); if ($fg) { $style += "color:$fg" }; if ($bg) { $style += "background:$bg" }; if ($bold) { $style += 'font-weight:bold' }
                    [void]$sb.Append("<span style=`"$($style -join ';')`">$([System.Net.WebUtility]::HtmlEncode($chunk))</span>")
                }
                $pos = $m.Index + $m.Length
                if ($m.Groups[2].Value -ne 'm') { continue }
                $codes = @(($m.Groups[1].Value -split ';') | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
                if ($codes.Count -eq 0) { $codes = @(0) }
                for ($i = 0; $i -lt $codes.Count; $i++) {
                    switch ($codes[$i]) {
                        0 { $fg = $null; $bg = $null; $bold = $false }
                        1 { $bold = $true }
                        38 { if ($codes[$i + 1] -eq 2) { $fg = '#{0:x2}{1:x2}{2:x2}' -f $codes[$i + 2], $codes[$i + 3], $codes[$i + 4]; $i += 4 } }
                        48 { if ($codes[$i + 1] -eq 2) { $bg = '#{0:x2}{1:x2}{2:x2}' -f $codes[$i + 2], $codes[$i + 3], $codes[$i + 4]; $i += 4 } }
                    }
                }
            }
            $rest = $line.Substring($pos)
            if ($rest) {
                $style = @(); if ($fg) { $style += "color:$fg" }; if ($bg) { $style += "background:$bg" }; if ($bold) { $style += 'font-weight:bold' }
                [void]$sb.Append("<span style=`"$($style -join ';')`">$([System.Net.WebUtility]::HtmlEncode($rest))</span>")
            }
            [void]$sb.Append("`n")
        }
        [void]$sb.Append('</pre>')
    }
    $sb.ToString()
}

function Export-TuiPreview([System.Collections.IDictionary]$Frames, [string]$Path) {
    Set-Content -LiteralPath $Path -Value (ConvertTo-TuiHtml $Frames) -Encoding utf8NoBOM
    $Path
}

#endregion

Initialize-TuiGlyphs
Export-ModuleMember -Variable TuiTheme, TuiGlyph, TuiEmoji -Function @(
    'Initialize-TuiGlyphs', 'Get-TuiGlyphMode', 'Set-TuiTheme', 'Get-TuiRgb', 'TuiFg', 'TuiBg', 'TuiPaint', 'TuiBold',
    'ConvertTo-TuiSafeText', 'Get-TuiRuneWidth', 'TuiWidth', 'TuiFit', 'TuiWrap', 'TuiElapsed',
    'TuiKV', 'TuiCard', 'TuiColumns', 'TuiGradient', 'TuiBanner', 'TuiChip', 'TuiSpinner', 'Get-TuiTick',
    'New-TuiSteps', 'Set-TuiStep', 'Complete-TuiSteps', 'TuiSteps', 'TuiStackBar', 'TuiTable',
    'New-TuiScroll', 'Invoke-TuiScrollKey', 'Set-TuiScrollFocus', 'Get-TuiBodyHeight', 'New-TuiFrame',
    'New-TuiSelection', 'Test-TuiFilterMatch', 'Sync-TuiSelection', 'Invoke-TuiSelectionKey', 'Get-TuiListHeight',
    'Get-TuiListStatus', 'TuiList', 'Get-TuiDetailLayout',
    'Get-TuiWindowSize', 'Start-TuiSession', 'Stop-TuiSession', 'Get-TuiFrameText', 'Write-TuiFrame', 'Test-TuiQuitKey', 'Invoke-TuiLoop', 'Get-TuiLoopStats',
    'Start-TuiProcess', 'Receive-TuiProcessLines', 'Send-TuiProcessLine', 'Stop-TuiProcess',
    'ConvertTo-TuiHtml', 'Export-TuiPreview'
)
