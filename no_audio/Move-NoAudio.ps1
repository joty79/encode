#Requires -Version 7.2
<#
.SYNOPSIS
    Check Audio: which videos in a folder have sound, which have none, and which cannot be read.

.DESCRIPTION
    Reads every video file directly inside the folder with ffprobe (a few at a time, in the
    background) and sorts it into three groups, each on its own tab: With audio, No audio and
    Errors. M moves the "No audio" files into a no_audio subfolder after a confirmation.

    A file is "No audio" only when ffprobe read it and found video streams and no audio stream.
    A failed, timed-out or unclear read is an error and the file is never moved. A destination
    that already exists is never replaced.

    UI: pinned ClaudeTui template (lib\ClaudeTui.psm1). Canonical source:
    D:\Users\joty79\scripts\ClaudeTui (repo joty79/ClaudeTui).

.PARAMETER TargetDirectory
    The folder to check. The Explorer context menu passes "%V". Default: the current folder.

.PARAMETER NonInteractive
    Print the three groups as plain text instead of the interactive screen. This is also the
    behavior when input or output is redirected. Exit code 1 when a file could not be read or moved.

.PARAMETER Move
    Non-interactive only: also move the "No audio" files into the no_audio subfolder.

.PARAMETER Jobs
    Maximum simultaneous ffprobe processes, capped at the file count. By default, up to 12 on an SSD
    (never more than the CPU threads), 3 on an HDD, 4 on a network or unknown drive.

.PARAMETER Glyphs
    Nerd (Windows Terminal default), Unicode or Ascii.

.PARAMETER PreviewScreen
    Test hook: render one screen to stdout at PreviewWidth x PreviewHeight and exit.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][Alias('Path')][string]$TargetDirectory = $PWD,
    [switch]$NonInteractive,
    [switch]$Move,
    [ValidateRange(0, 32)][int]$Jobs = 0,
    [ValidateSet('Auto', 'Nerd', 'Unicode', 'Ascii')][string]$Glyphs = 'Auto',
    [ValidateSet('list', 'loading', 'file', 'scan', 'discovery')][string]$PreviewScreen,
    [int]$PreviewWidth = 120,
    [int]$PreviewHeight = 34,
    [int]$PreviewIndex = 0,
    [string]$PreviewKeys = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\AudioCheck.ps1')

$Ffprobe = $null
$folderError = $null
$Folder = $null
$files = @()
$interactive = -not $NonInteractive -and -not $Move -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected
$discover = if ($PreviewScreen) { $PreviewScreen -in 'scan','discovery' } else { $interactive }
try {
    $Folder = Resolve-AudioCheckDirectory $TargetDirectory
    if (-not $discover) {
        if (-not [IO.Directory]::Exists($Folder)) { throw "Folder not found: $Folder" }
        $files = Get-AudioCheckFiles $Folder
        $Ffprobe = Get-AudioCheckProbePath
    }
} catch { $folderError = $_.Exception.Message }

# ---- non-interactive: the three groups as text, honest exit code ----------------------------
# ffprobe at once: by drive type (SSD up to 12, HDD 3), unless -Jobs says otherwise.
$parallel = Get-AudioCheckParallelCount -Folder $Folder -FileCount $files.Count -Jobs $Jobs
$MaxJobs = $parallel.Count
$ProbeTimeoutSeconds = 60

if (-not $interactive -and -not $PreviewScreen) {
    if ($folderError) { Write-Warning $folderError; exit 1 }
    Write-Output "Check Audio: $Folder ($($files.Count) video file$(if ($files.Count -ne 1) { 's' }))"
    if (-not $files.Count) { exit 0 }
    $groups = @{ Audio = [Collections.Generic.List[string]]::new(); NoAudio = [Collections.Generic.List[string]]::new(); Error = [Collections.Generic.List[string]]::new() }
    $failed = 0
    # Ordinal keys: a case-sensitive folder can hold A.mp4 and a.mp4.
    $results = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $scanner = Start-AudioCheckScanner $Ffprobe $MaxJobs $ProbeTimeoutSeconds -CanMove:$Move
    try {
        foreach ($file in $files) { Add-AudioCheckScan $scanner $file.FullName }
        $got = 0
        while ($got -lt $files.Count -and (Test-AudioCheckScannerAlive $scanner)) {
            foreach ($d in (Receive-AudioCheckResults $scanner 500)) { $results[$d.Path] = $d.Result; $got++ }
            if ($got -lt $files.Count) { Start-Sleep -Milliseconds 20 }
        }
        foreach ($d in (Receive-AudioCheckResults $scanner 100000)) { $results[$d.Path] = $d.Result }
    } finally { Stop-AudioCheckScanner $scanner }
    foreach ($file in $files) {
        $r = if ($results.ContainsKey($file.FullName)) { $results[$file.FullName] } else { ConvertTo-AudioCheckResult -1 '' 'The check stopped before this file was read.' }
        switch ($r.Status) {
            'Audio' { $groups.Audio.Add("  $($file.Name)  [$((@($r.Audio | ForEach-Object { Format-AudioCheckTrack $_ })) -join ', ')]") }
            'NoAudio' {
                $line = "  $($file.Name)"
                if ($Move) {
                    $m = Move-AudioCheckFile $file.FullName $r
                    if ($m.Ok) { $line += "  -> moved to $($script:AudioCheckFolderName)\" } else { $line += "  -> NOT moved: $($m.Error)"; $failed++ }
                }
                $groups.NoAudio.Add($line)
            }
            default { $groups.Error.Add("  $($file.Name): $(($r.Error -split "`n") -join ' / ')"); $failed++ }
        }
    }
    foreach ($g in @(@('With audio', 'Audio'), @('No audio', 'NoAudio'), @('Errors', 'Error'))) {
        Write-Output ''
        Write-Output "$($g[0]) ($($groups[$g[1]].Count))"
        foreach ($l in $groups[$g[1]]) { Write-Output $l }
    }
    exit $(if ($failed) { 1 } else { 0 })
}

# ---- interactive ------------------------------------------------------------------------------
Import-Module (Join-Path $PSScriptRoot 'lib\ClaudeTui.psm1') -Force
Initialize-TuiGlyphs -Mode $Glyphs
$G = $TuiGlyph
$Dash = if ((Get-TuiGlyphMode) -eq 'Ascii') { '-' } else { '—' }

# Group is kept with the result and Item caches the list row, so a frame never re-derives them.
$listData = New-AudioCheckEntries $files
$entries = $listData.Entries
$byKey = $listData.Lookup

function New-CheckStats([int]$Count) {
    @{ All = $Count; Pending = $Count; Audio = 0; NoAudio = 0; Error = 0; ToMove = 0 }
}

$Tabs = @(
    @{ Id = 'All'; Label = 'All'; Accent = 'Violet' }
    @{ Id = 'Audio'; Label = 'With audio'; Accent = 'Green' }
    @{ Id = 'NoAudio'; Label = 'No audio'; Accent = 'Amber' }
    @{ Id = 'Error'; Label = 'Errors'; Accent = 'Red' }
)
$S = @{
    Discovery = $null
    Stats = (New-CheckStats $entries.Count); Visible = $null
    Screen = 'list'; Tab = 'All'; Current = $null; Confirm = $false
    Sel = (New-TuiSelection); ListScroll = (New-TuiScroll); FileScroll = (New-TuiScroll)
    Toast = $null; ToastUntil = [datetime]::MinValue
    ProbeDirty = $false; ProbeFrameAt = [datetime]::MinValue
}
$Scanner = $null
$script:Waiting = 0   # files queued to the scanner and not back yet
# While files are being read, results reach the screen at most this often. A frame for every
# finished ffprobe kept the loop drawing, and keys waited behind the frames (John: input lag).
$ProbeFrameMilliseconds = 300

function Show-Toast([string]$Text) { $S.Toast = $Text; $S.ToastUntil = [datetime]::Now.AddSeconds(4) }
function Get-Entry([string]$Key) { if ($Key -and $byKey.ContainsKey($Key)) { $byKey[$Key] } else { $null } }
function Set-EntryResult($Entry, $Result) {
    # Only the UI thread changes groups. Count each transition once, including retries.
    $from = $Entry.Group
    $to = if ($null -eq $Result) { 'Pending' } else { $Result.Status }
    if ($from -ne $to) {
        $S.Stats[$from]--
        $S.Stats[$to]++
        if ($from -eq 'NoAudio' -and -not $Entry.Moved) { $S.Stats.ToMove-- }
        if ($to -eq 'NoAudio' -and -not $Entry.Moved) { $S.Stats.ToMove++ }
        if ($S.Tab -eq $from -or $S.Tab -eq $to) { $S.Visible = $null }
        $Entry.Group = $to
    }
    $Entry.Result = $Result
    $Entry.Item.Cells = $null
}
function Get-InTab([string]$Tab) {
    $list = [Collections.Generic.List[object]]::new()
    foreach ($e in $entries) { if ($Tab -eq 'All' -or $e.Group -eq $Tab) { $list.Add($e) } }
    , $list.ToArray()
}
function Get-ToMove {
    $list = [Collections.Generic.List[object]]::new()
    foreach ($e in $entries) { if ($e.Group -eq 'NoAudio' -and -not $e.Moved) { $list.Add($e) } }
    , $list.ToArray()
}

# ---- background reading: worker threads (lib\AudioCheck.ps1 scanner) --------------------------
function Start-Discovery {
    if (-not $folderError) { $S.Discovery = Start-AudioCheckDiscovery $Folder $Jobs }
}

function Update-Discovery {
    $job = $S.Discovery
    if (-not $job.Handle.IsCompleted) { return $false }
    try {
        $data = $job.PS.EndInvoke($job.Handle)[0]
        if (-not $data) { throw 'Folder scan stopped before returning a list.' }
    } catch {
        $script:folderError = $_.Exception.Message
        return $true
    } finally {
        Stop-AudioCheckDiscovery $job
        $S.Discovery = $null
    }
    $script:Ffprobe = $data.Ffprobe
    $script:entries = $data.Entries
    $script:byKey = $data.Lookup
    $S.Stats = New-CheckStats $entries.Count
    $S.Visible = $null
    $script:parallel = $data.Policy
    $script:MaxJobs = $parallel.Count
    $script:Scanner = Start-AudioCheckScanner $Ffprobe $MaxJobs $ProbeTimeoutSeconds
    $script:Waiting = $entries.Count
    # Initial rows are already pending. Only retries need Request-Check.
    foreach ($entry in $entries) { $Scanner.Todo.Add($entry.Key) }
    return $true
}

function Request-Check($Entry) {
    $Entry.MoveError = $null
    if ($null -eq $Scanner) {  # previews: read it now, on this thread
        Set-EntryResult $Entry (Invoke-AudioCheckProbe $Ffprobe $Entry.Key $ProbeTimeoutSeconds)
        return
    }
    Set-EntryResult $Entry $null
    Add-AudioCheckScan $Scanner $Entry.Key
    $script:Waiting++
}

# Takes finished results (a bounded number per turn, so a key never waits long) and returns
# $true when the screen should be redrawn: at most every $ProbeFrameMilliseconds while reading.
function Update-Probes {
    if ($S.Discovery) { return Update-Discovery }
    if ($null -eq $Scanner) { return $false }
    foreach ($d in (Receive-AudioCheckResults $Scanner 50)) {
        $e = Get-Entry $d.Path
        if ($e) { Set-EntryResult $e $d.Result }
        $script:Waiting--; $S.ProbeDirty = $true
    }
    if ($script:Waiting -gt 0 -and -not (Test-AudioCheckScannerAlive $Scanner)) {
        # Workers ended without answering (should not happen): never leave files "checking" forever.
        foreach ($e in $entries) { if ($e.Group -eq 'Pending') { Set-EntryResult $e (ConvertTo-AudioCheckResult -1 '' 'The background check stopped before this file was read.') } }
        $script:Waiting = 0; $S.ProbeDirty = $true
    }
    if (-not $S.ProbeDirty) { return $false }
    $now = [datetime]::Now
    if ($script:Waiting -gt 0 -and ($now - $S.ProbeFrameAt).TotalMilliseconds -lt $ProbeFrameMilliseconds) { return $false }
    $S.ProbeDirty = $false; $S.ProbeFrameAt = $now
    $true
}

function Stop-Probes {
    try { Stop-AudioCheckDiscovery $S.Discovery } finally { Stop-AudioCheckScanner $Scanner }
}

# ---- text pieces --------------------------------------------------------------------------------
function Safe([string]$Text) { ConvertTo-TuiSafeText $Text -SingleLine }

function Get-ResultCell($Entry) {
    if ($null -eq $Entry.Result) { return TuiPaint Violet "$($G.Pending) checking" }  # no spinner: rows are cached
    if ($Entry.MoveError) { return TuiPaint Red "$($G.Bad) not moved" }
    if ($Entry.Moved) { return TuiPaint Teal "$($G.Ok) moved" }
    switch ($Entry.Result.Status) {
        'Audio' { if ($Entry.Result.Warning) { TuiPaint Green "$($G.Ok) audio $(TuiPaint Amber $G.Warn)" } else { TuiPaint Green "$($G.Ok) audio" } }
        'NoAudio' { TuiPaint Amber "$($G.Dot) no audio" }
        default { TuiPaint Red "$($G.Bad) error" }
    }
}

function Get-AudioCell($Entry) {
    $r = $Entry.Result
    if ($null -eq $r) { return TuiPaint Dim $G.Ellipsis }
    if (-not $r.Audio.Count) { return TuiPaint Dim $Dash }
    $text = TuiPaint Text (Safe (Format-AudioCheckTrack $r.Audio[0]))
    if ($r.Audio.Count -gt 1) { $text += TuiPaint Dim " +$($r.Audio.Count - 1)" }
    $text
}

# ---- tabs ---------------------------------------------------------------------------------------
function Get-TabLine([int]$Width, $Stats) {
    $parts = for ($i = 0; $i -lt $Tabs.Count; $i++) {
        $t = $Tabs[$i]
        $count = $Stats[$t.Id]
        $text = " $($i + 1) $($t.Label) $count "
        if ($t.Id -eq $S.Tab) { TuiBanner $t.Accent $text (TuiWidth $text) }
        elseif ($count -eq 0 -and $t.Id -ne 'All') { TuiPaint Dim $text }
        else { "$(TuiPaint $t.Accent " $($i + 1)") $(TuiPaint Text $t.Label) $(TuiPaint Muted "$count ")" }
    }
    TuiFit (" " + ($parts -join ' ')) $Width
}

function Set-Tab([string]$Id) {
    if ($S.Tab -eq $Id) { return }
    $S.Visible = $null
    $S.Tab = $Id; $S.Sel.Index = 0; $S.Sel.Current = $null; $S.ListScroll.Offset = 0
}

function Step-Tab([int]$By) {
    $at = [Array]::IndexOf(@($Tabs | ForEach-Object { $_.Id }), $S.Tab)
    Set-Tab $Tabs[($at + $By + $Tabs.Count) % $Tabs.Count].Id
}

# ---- list and details ---------------------------------------------------------------------------
$ListColumns = @(
    @{ Title = 'Result'; Width = 12 }, @{ Title = 'File'; Width = 0 },
    @{ Title = 'Audio'; Width = 12; HideBelow = 64 },
    @{ Title = 'Length'; Width = 8; Align = 'Right'; HideBelow = 56 },
    @{ Title = 'Size'; Width = 9; Align = 'Right'; HideBelow = 72 }
)

# A row's cells are built only when the row is on screen, and kept until its file changes.
function Get-RowCells($Entry) {
    $r = $Entry.Result
    $tone = if ($r -and $r.Status -eq 'Error') { 'Red' } else { 'Text' }
    $dur = if ($r) { Format-AudioCheckDuration $r.Duration } else { '' }
    , @((Get-ResultCell $Entry), (TuiPaint $tone (Safe $Entry.File.Name)), (Get-AudioCell $Entry),
        (TuiPaint Muted $(if ($dur) { $dur } else { $Dash })), (TuiPaint Muted (Format-AudioCheckSize $Entry.File.Length)))
}

function Get-VisibleItems {
    # Keys and search text are fixed. Reuse live row references for cursor moves, resizes
    # and result updates unless the current group or filter changed membership.
    if ($null -eq $S.Visible -or -not [string]::Equals($S.Sel.Filter, $S.Sel.LastFilter, [StringComparison]::Ordinal)) {
        $list = [Collections.Generic.List[object]]::new()
        foreach ($e in $entries) { if ($S.Tab -eq 'All' -or $e.Group -eq $S.Tab) { $list.Add($e.Item) } }
        $S.Visible = Sync-TuiSelection $S.Sel $list
    }
    , $S.Visible
}

function Add-Wrapped($Rows, [string]$Text, [string]$Tone, [int]$Inner, [string]$Indent = '') {
    foreach ($line in ($Text -split "`n")) {
        foreach ($w in (TuiWrap (ConvertTo-TuiSafeText $line -SingleLine) ($Inner - $Indent.Length))) { $Rows.Add("$Indent$(TuiPaint $Tone $w)") }
    }
}

function Get-DetailRows($Entry, [int]$Inner) {
    $rows = [Collections.Generic.List[string]]::new()
    if ($null -eq $Entry) { $rows.Add((TuiPaint Dim 'Nothing selected.')); return , $rows.ToArray() }
    $r = $Entry.Result
    if ($null -eq $r) { $rows.Add("$(TuiPaint Violet (TuiSpinner)) $(TuiPaint Muted 'Checking')"); return , $rows.ToArray() }
    switch ($r.Status) {
        'Audio' { $rows.Add((TuiBold Green "$($G.Ok) Has audio $($G.Sep) $($r.Audio.Count) track$(if ($r.Audio.Count -ne 1) { 's' })")) }
        'NoAudio' { $rows.Add((TuiBold Amber "$($G.Dot) No audio track")) }
        default {
            $reason = if ($Entry.MoveError) { 'Move failed. Press R in the list to check again.' } else { 'Cannot read this file' }
            $rows.Add((TuiBold Red "$($G.Bad) $reason"))
        }
    }
    if ($r.Status -ne 'Error') {
        $rows.Add('')
        foreach ($t in $r.Audio) { $rows.Add((TuiKV $(if ($t -eq $r.Audio[0]) { 'Audio' } else { '' }) "$(TuiPaint Dim "#$($t.Index)") $(TuiPaint Text (Safe (Format-AudioCheckTrack $t)))")) }
        $rows.Add((TuiKV 'Video' (TuiPaint Text "$($r.Video) stream$(if ($r.Video -ne 1) { 's' })")))
        $dur = Format-AudioCheckDuration $r.Duration
        if ($dur) { $rows.Add((TuiKV 'Length' (TuiPaint Text $dur))) }
    }
    $rows.Add((TuiKV 'Size' (TuiPaint Text (Format-AudioCheckSize $Entry.File.Length))))
    if ($Entry.Moved) { $rows.Add(''); $rows.Add((TuiPaint Teal "$($G.Ok) Moved to:")); Add-Wrapped $rows $Entry.Moved 'Muted' $Inner '  ' }
    if ($Entry.MoveError) { $rows.Add(''); $rows.Add((TuiPaint Red "$($G.Bad) Not moved:")); Add-Wrapped $rows $Entry.MoveError 'Text' $Inner '  ' }
    elseif ($r.Error) { $rows.Add(''); $rows.Add((TuiPaint Red 'ffprobe:')); Add-Wrapped $rows $r.Error 'Text' $Inner '  ' }
    if ($r.Warning) { $rows.Add(''); $rows.Add((TuiPaint Amber "$($G.Warn) ffprobe warnings:")); Add-Wrapped $rows $r.Warning 'Muted' $Inner '  ' }
    , $rows.ToArray()
}

function Get-ConfirmLines([int]$Width) {
    $n = $S.Stats.ToMove
    , @((TuiBanner Amber "  $($G.Alert)  Move $n file$(if ($n -ne 1) { 's' }) with no audio into $($script:AudioCheckFolderName)\ ?  Enter moves, Esc cancels." $Width), '')
}

function Get-ListBody([int]$Width, [int]$Height) {
    $out = [Collections.Generic.List[string]]::new()
    if ($S.Confirm) { foreach ($l in (Get-ConfirmLines $Width)) { $out.Add($l) }; $Height -= 2 }
    $top = $out.Count
    $visible = Get-VisibleItems
    $tab = $Tabs | Where-Object { $_.Id -eq $S.Tab }
    $empty = switch ($S.Tab) { 'Audio' { 'No file with audio' } 'NoAudio' { 'No file without audio' } 'Error' { 'No errors' } default { 'No video files in this folder' } }
    $listLines = Get-TuiListHeight $S.Sel
    $layout = Get-TuiDetailLayout $Width $Height $listLines 0 -ListShare 0.6
    $current = Get-Entry $S.Sel.Current
    $details = Get-DetailRows $current ($layout.DetailWidth - 4)
    $layout = Get-TuiDetailLayout $Width $Height $listLines $details.Count -ListShare 0.6
    # Build cells only for rows that can be on screen: any window that holds the cursor lies
    # within ListHeight rows of it. 1500 rows built at once took about 180 ms.
    $reach = $layout.ListHeight
    $from = [Math]::Max(0, $S.Sel.Index - $reach); $to = [Math]::Min($visible.Count - 1, $S.Sel.Index + $reach)
    for ($i = $from; $i -le $to; $i++) { $it = $visible[$i]; if ($null -eq $it.Cells) { $it.Cells = Get-RowCells $it.Entry } }
    $list = TuiList $ListColumns $visible $S.Sel ($layout.ListWidth - 4) -MaxRows ($layout.ListHeight - 2) -NoMarks -Empty $empty -Accent $tab.Accent -Synced
    $listCard = TuiCard $tab.Label $G.List $tab.Accent $list $layout.ListWidth -Footer (Get-TuiListStatus $S.Sel) -Height $layout.ListHeight
    $title = if ($current) { Safe $current.File.Name } else { 'Details' }
    $accent = if ($current -and $current.Result) { switch ($current.Result.Status) { 'Audio' { 'Green' } 'NoAudio' { 'Amber' } default { 'Red' } } } else { 'Violet' }
    $detailCard = TuiCard $title $G.Audio $accent $details $layout.DetailWidth -Height $layout.DetailHeight
    if ($layout.SideBySide) { foreach ($l in (TuiColumns $listCard $layout.ListWidth $detailCard $layout.DetailWidth)) { $out.Add($l) } }
    else {
        foreach ($l in $listCard) { $out.Add($l) }
        if ($layout.DetailHeight -gt 0) { $out.Add(''); foreach ($l in $detailCard) { $out.Add($l) } }
    }
    $focus = if ($S.Sel.Line -ge 0) { $top + 1 + $S.Sel.Line } else { -1 }
    @{ Lines = $out.ToArray(); Focus = $focus }
}

function Get-FileBody($Entry, [int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    foreach ($l in (TuiCard (Safe $Entry.File.Name) $G.Audio 'Violet' (Get-DetailRows $Entry ($Width - 4)) $Width)) { $out.Add($l) }
    $out.Add('')
    foreach ($w in (TuiWrap (Safe $Entry.File.FullName) $Width)) { $out.Add((TuiPaint Dim $w)) }
    , $out.ToArray()
}

function Get-EmptyBody([int]$Width) {
    $out = [Collections.Generic.List[string]]::new()
    if ($folderError) {
        $out.Add((TuiBanner Red "  $($G.Bad)  CANNOT OPEN THE FOLDER" $Width)); $out.Add('')
        foreach ($l in (TuiWrap (Safe $folderError) $Width)) { $out.Add((TuiPaint Text $l)) }
    } else {
        $out.Add((TuiBanner Amber "  $($G.Info)  NO VIDEO FILES IN THIS FOLDER" $Width)); $out.Add('')
        foreach ($l in (TuiWrap "Checked: $($script:AudioCheckExtensions -join ' ')" $Width)) { $out.Add((TuiPaint Muted $l)) }
        $out.Add((TuiPaint Muted 'Subfolders are not searched.'))
    }
    , $out.ToArray()
}

# ---- frame --------------------------------------------------------------------------------------
function Get-Chips($Stats) {
    if (-not $entries.Count) { return , @((TuiChip 'Q' 'Quit' 'Red')) }
    if ($S.Screen -eq 'file') { return , @((TuiChip 'Esc' 'Back' 'Violet'), (TuiChip 'Q' 'Quit' 'Red')) }
    if ($S.Confirm) { return , @((TuiChip 'Enter' 'Move' 'Amber'), (TuiChip 'Esc' 'Cancel' 'Violet')) }
    if ($S.Sel.Editing) { return , @((TuiChip "$($G.Up)$($G.Down)" 'Select' 'Violet'), (TuiChip 'Enter' 'Keep filter' 'Teal'), (TuiChip 'Esc' 'Clear filter' 'Red')) }
    $toMove = $Stats.ToMove
    $pending = $Stats.Pending
    $errors = $Stats.Error
    $chips = @(
        (TuiChip '1-4' 'Group' 'Violet'), (TuiChip 'Enter' 'Details' 'Green'),
        (TuiChip 'M' $(if ($toMove) { "Move $toMove to $($script:AudioCheckFolderName)" } else { 'Move' }) 'Amber' -Disabled:($toMove -eq 0 -or $pending -gt 0)),
        (TuiChip 'C' 'Copy names' 'Teal'), (TuiChip 'F' 'Filter' 'Blue'),
        (TuiChip 'R' 'Recheck errors' 'Pink' -Disabled:($errors -eq 0 -or $pending -gt 0))
    )
    if ($S.Sel.Filter) { $chips += TuiChip 'Esc' 'Clear filter' 'Violet' }
    elseif ($S.Tab -ne 'All') { $chips += TuiChip 'Esc' 'All' 'Violet' }
    , @($chips + (TuiChip 'Q' 'Quit' 'Red'))
}

function Get-Screen([int]$Width, [int]$Height) {
    if ($S.Discovery -or $PreviewScreen -eq 'discovery') {
        $heading = TuiGradient "  $($G.Audio)  CHECK AUDIO" $Width
        $body = TuiPaint Violet "  $(TuiSpinner)  Finding video files"
        return New-TuiFrame -Width $Width -Height $Height -Header @($heading,'') -Body @($body) -Chips @((TuiChip 'Q' 'Quit' 'Red')) -Scroll $S.FileScroll
    }
    $leaf = if ($Folder) { Split-Path $Folder -Leaf } else { '' }
    $name = Safe $(if ($leaf) { $leaf } elseif ($Folder) { $Folder } else { $TargetDirectory })
    $identity = "$(TuiBold Text $name)$(TuiPaint Dim "  $($G.Sep)  $($entries.Count) video file$(if ($entries.Count -ne 1) { 's' })")"
    $stats = $S.Stats
    $pending = $stats.Pending
    if ($pending) { $identity += TuiPaint Violet "  $($G.Sep)  $(TuiSpinner) checked $($entries.Count - $pending) of $($entries.Count)$(TuiPaint Dim "  $($G.Sep)  $MaxJobs at a time ($($parallel.Drive))")" }
    elseif ($entries.Count) { $identity += TuiPaint Green "  $($G.Sep)  $($G.Ok) all checked" }
    $header = [Collections.Generic.List[string]]::new()
    $header.Add((TuiGradient "  $($G.Audio)  CHECK AUDIO" $Width)); $header.Add((TuiFit " $identity" $Width))
    if ($entries.Count -and $S.Screen -eq 'list') { $header.Add((Get-TabLine $Width $stats)) }
    $header.Add('')
    $chips = Get-Chips $stats
    $status = if ($S.Toast -and [datetime]::Now -lt $S.ToastUntil) { TuiPaint Teal $S.Toast } else { '' }
    if (-not $entries.Count) {
        return New-TuiFrame -Width $Width -Height $Height -Header $header.ToArray() -Body (Get-EmptyBody ($Width - 4)) -Chips $chips -Status $status -Scroll $S.FileScroll
    }
    if ($S.Screen -eq 'file') {
        return New-TuiFrame -Width $Width -Height $Height -Header $header.ToArray() -Body (Get-FileBody (Get-Entry $S.Current) ($Width - 4)) -Chips $chips -Status $status -Scroll $S.FileScroll
    }
    $bodyHeight = Get-TuiBodyHeight $Width $Height $header.Count $chips
    $view = Get-ListBody ($Width - 4) $bodyHeight
    New-TuiFrame -Width $Width -Height $Height -Header $header.ToArray() -Body $view.Lines -Chips $chips -Status $status -Scroll $S.ListScroll -FocusRow $view.Focus
}

# ---- actions ------------------------------------------------------------------------------------
function Invoke-MoveNoAudio {
    $moved = 0; $failed = 0
    foreach ($e in (Get-ToMove)) {
        $m = Move-AudioCheckFile $e.Key $e.Result
        $e.Item.Cells = $null
        if ($m.Ok) { $e.Moved = $m.Destination; $e.MoveError = $null; $S.Stats.ToMove--; $moved++ }
        else {
            # Never offer a failed move again against the previous silent result.
            # R checks the current file and captures a fresh identity if still silent.
            Set-EntryResult $e (ConvertTo-AudioCheckResult -1 '' $m.Error)
            $e.MoveError = $m.Error
            $failed++
        }
    }
    if ($failed) { Show-Toast "Moved $moved, $failed not moved. R checks errors again." } else { Show-Toast "$($G.Ok) Moved $moved file$(if ($moved -ne 1) { 's' }) to $($script:AudioCheckFolderName)\" }
}

function Copy-Names {
    # What the list shows: the group, narrowed by the filter when one is set.
    $names = @(foreach ($k in $S.Sel.Keys) { $e = Get-Entry $k; if ($e) { $e.File.Name } })
    if (-not $names.Count) { Show-Toast 'Nothing to copy in this list.'; return }
    try { Set-Clipboard -Value ($names -join [Environment]::NewLine); Show-Toast "$($G.Ok) Copied $($names.Count) file name$(if ($names.Count -ne 1) { 's' })" }
    catch { Show-Toast "Copy failed: $($_.Exception.Message)" }
}

# ---- keys ---------------------------------------------------------------------------------------
# Shortcuts use the physical key, so they also work on the Greek keyboard layout.
function Test-Quit([ConsoleKeyInfo]$Key) {
    (Test-TuiQuitKey $Key) -or ($Key.Key -eq [ConsoleKey]::Q -and -not ($Key.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)))
}

function Invoke-ListKey([ConsoleKeyInfo]$Key) {
    if ($S.Confirm) {
        if ($Key.Key -eq 'Enter') { $S.Confirm = $false; Invoke-MoveNoAudio; return $true }
        if ($Key.Key -eq 'Escape') { $S.Confirm = $false; Show-Toast 'Nothing was moved.'; return $true }
        if ([bool](Test-TuiQuitKey $Key)) { return $false }
        return $true
    }
    if (Invoke-TuiSelectionKey $Key $S.Sel -NoMarks) { return $true }
    if ($Key.Key -eq 'Escape') { if ($S.Tab -ne 'All') { Set-Tab 'All' } else { Show-Toast 'Q quits.' }; return $true }
    if (Test-Quit $Key) { return $false }
    $shift = [bool]($Key.Modifiers -band [ConsoleModifiers]::Shift)
    switch ($Key.Key) {
        { $_ -in 'D1', 'NumPad1' } { Set-Tab 'All' }
        { $_ -in 'D2', 'NumPad2' } { Set-Tab 'Audio' }
        { $_ -in 'D3', 'NumPad3' } { Set-Tab 'NoAudio' }
        { $_ -in 'D4', 'NumPad4' } { Set-Tab 'Error' }
        'Tab' { Step-Tab $(if ($shift) { -1 } else { 1 }) }
        'RightArrow' { Step-Tab 1 }
        'LeftArrow' { Step-Tab -1 }
        'Enter' { if ($S.Sel.Current) { $S.Current = $S.Sel.Current; $S.FileScroll.Offset = 0; $S.Screen = 'file' } }
        { $_ -in 'F', 'Oem2', 'Divide' } { $S.Sel.Editing = $true }
        'C' { Copy-Names }
        'M' {
            $pending = $S.Stats.Pending
            if ($pending) { Show-Toast "Still checking $pending file$(if ($pending -ne 1) { 's' })." }
            elseif (-not $S.Stats.ToMove) { Show-Toast 'No file without audio is left to move.' }
            else { $S.Confirm = $true }
        }
        'R' {
            if ($S.Stats.Pending) { Show-Toast 'Wait until the check finishes.' }
            else {
                $again = Get-InTab 'Error'
                foreach ($e in $again) { Request-Check $e }
                Show-Toast $(if ($again.Count) { "Checking $($again.Count) again." } else { 'No errors to check again.' })
            }
        }
    }
    $true
}

function Invoke-FileKey([ConsoleKeyInfo]$Key) {
    if ($Key.Key -eq 'Escape') { $S.Sel.Current = $S.Current; $S.Screen = 'list'; return $true }
    if (Test-Quit $Key) { return $false }
    [void](Invoke-TuiScrollKey $Key $S.FileScroll)
    $true
}

# Returns $false to leave the program.
function Invoke-Key([ConsoleKeyInfo]$Key) {
    if (-not $entries.Count) { if ($Key.Key -eq 'Escape') { Show-Toast 'Q quits.'; return $true }; return -not (Test-Quit $Key) }
    if ($S.Screen -eq 'list') { return Invoke-ListKey $Key }
    Invoke-FileKey $Key
}

# Test hook (-PreviewKeys 'DownArrow,Enter,q'): key names such as Enter, Escape, RightArrow, D3,
# or a single character such as f or q.
function ConvertTo-PreviewKey([string]$Name) {
    if ($Name.Length -eq 1) { return [ConsoleKeyInfo]::new($Name[0], [ConsoleKey][int][char]::ToUpperInvariant($Name[0]), $false, $false, $false) }
    $char = switch ($Name) { 'Enter' { "`r" } 'Escape' { [char]27 } 'Spacebar' { ' ' } 'Backspace' { [char]8 } 'Tab' { "`t" } default { [char]0 } }
    [ConsoleKeyInfo]::new([char]$char, [ConsoleKey]$Name, $false, $false, $false)
}

# ---- preview hook: one frame to stdout ----------------------------------------------------------
if ($PreviewScreen -eq 'scan') {
    # The real background scan and the loop's poll/draw work, without a terminal: prints the time,
    # the longest single turn of the screen's thread, and the last frame.
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    try {
        Start-Discovery
        $sw = [Diagnostics.Stopwatch]::StartNew(); $longest = 0.0; $frames = 0; $slow = [Collections.Generic.List[string]]::new()
        while ($S.Discovery -or $script:Waiting -gt 0 -or $S.ProbeDirty) {
            $t = $sw.Elapsed.TotalMilliseconds
            $poll = Update-Probes; $tp = $sw.Elapsed.TotalMilliseconds - $t
            if ($poll) { [void](Get-Screen $PreviewWidth $PreviewHeight); $frames++ }
            $turn = $sw.Elapsed.TotalMilliseconds - $t
            if ($turn -gt 60) { $slow.Add(('{0:0} ms at {1:0.0} s (poll {2:0}, frame {3})' -f $turn, ($t / 1000), $tp, $poll)) }
            $longest = [Math]::Max($longest, $turn)
            Start-Sleep -Milliseconds 15
        }
        [Console]::Out.Write(("SCAN {0} files, {1} at a time: {2:0.00} s, {3} frames, longest turn {4:0} ms; slow turns: {5}`n" -f $entries.Count, $MaxJobs, $sw.Elapsed.TotalSeconds, $frames, $longest, $(if ($slow.Count) { $slow -join '; ' } else { 'none' })))
    } finally { Stop-Probes }
    [Console]::Out.Write(((Get-Screen $PreviewWidth $PreviewHeight) -join "`n") + "`n")
    exit 0
}
if ($PreviewScreen) {
    if ($PreviewScreen -ne 'loading') { foreach ($e in $entries) { Set-EntryResult $e (Invoke-AudioCheckProbe $Ffprobe $e.Key $ProbeTimeoutSeconds) } }
    if ($entries.Count) {
        $S.Sel.Index = [Math]::Min($PreviewIndex, $entries.Count - 1)
        [void](Get-VisibleItems)
        $S.Current = $S.Sel.Current
    }
    if ($PreviewScreen -eq 'file' -and $entries.Count) { $S.Screen = 'file' }
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    foreach ($name in @($PreviewKeys -split ',' | Where-Object { $_ })) {
        [void](Get-Screen $PreviewWidth $PreviewHeight)  # layout first, as the loop does
        if (-not (Invoke-Key (ConvertTo-PreviewKey $name))) { [Console]::Out.Write("QUIT after $name`n"); exit 0 }
    }
    [Console]::Out.Write(((Get-Screen $PreviewWidth $PreviewHeight) -join "`n") + "`n")
    exit 0
}

# ---- interactive session --------------------------------------------------------------------------
$failure = $null
try {
    Start-TuiSession -Title 'Check Audio'
    Start-Discovery
    Invoke-TuiLoop -Render { param($w, $h) Get-Screen $w $h } -OnPoll {
        $changed = Update-Probes
        if ($S.Toast -and [datetime]::Now -ge $S.ToastUntil) { $S.Toast = $null; $changed = $true }
        $changed
    } -Animate { $S.Discovery -or $script:Waiting -gt 0 } -TickMilliseconds 250 -PollFrameMilliseconds 0 -OnKey { param($key) Invoke-Key $key }
} catch {
    $failure = $_
} finally {
    try { Stop-TuiSession } finally { Stop-Probes }
}
if ($failure) {
    Write-Host "Check Audio stopped: $($failure.Exception.Message)" -ForegroundColor Red
    Write-Host $failure.ScriptStackTrace -ForegroundColor DarkGray
    exit 1
}
