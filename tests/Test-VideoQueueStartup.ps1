# Exercise only the queue helpers. The installed menu and user queue are never opened.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$video = Join-Path (Split-Path -Parent $PSScriptRoot) 'Video'
. (Join-Path $video 'lib\VideoBatch.ps1')
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $video 'run_queue.ps1'), [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($definition in $ast.EndBlock.Statements) {
    if ($definition -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($definition.Extent.Text))
    }
}

function Assert-Queue($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = [IO.Directory]::CreateDirectory((Join-Path $base ('video-queue-start-' + [guid]::NewGuid().ToString('N'))))
try {
    $local = Join-Path $dir.FullName 'α [1].mkv'
    $later = Join-Path $dir.FullName 'later.mp4'
    $added = Join-Path $dir.FullName 'added.mov'
    [IO.File]::WriteAllText($local, '')
    $notes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $drives = @{}
    $drives[[IO.Path]::GetPathRoot($local)] = $true
    $mapped = if ($local -like 'X:*') { 'Y:\' } else { 'X:\' }
    $drives[$mapped] = $false
    $items = @($local, $later, $dir.FullName, '\\example.invalid\test\remote.mp4', ($mapped + 'offline.mp4'))
    $display = (Write-VideoQueueRows $items $notes $drives 6>&1) -join ''
    $display = $display -replace '\x1b\[[0-9;]*m', ''
    Assert-Queue ($display -match '(?s)1\) α \[1\]\.mkv .*2\) later\.mp4 .*4\) remote\.mp4 .*5\) offline\.mp4 ') 'Queue numbering or literal names changed.'
    Assert-Queue ($notes.Count -eq 5 -and -not $notes[$local] -and -not $notes[$dir.FullName]) 'Local file or directory was marked missing.'
    Assert-Queue ($notes[$later] -eq 'Missing path') 'Missing local item should remain visible.'
    Assert-Queue ([regex]::Matches($display, 'Check deferred to Enter').Count -eq 2) 'Network checks should be deferred.'
    $edit = (Write-VideoQueueRows $items 6>&1) -join ''
    Assert-Queue ($edit.Contains('offline.mp4') -and $edit -notmatch 'Missing path|deferred') 'The edit menu should list every item without status checks.'

    # A redraw uses the previous status. Preflight must never rely on that status.
    $visible = @($local, $later)
    $before = Get-VideoBatch -Paths $visible 6>$null
    Assert-Queue ($before.Files.Count -eq 1 -and $before.Entries[1] -eq $later) 'Unreadable input lost from retry plan.'
    [IO.File]::WriteAllText($later, '')
    Write-VideoQueueRows $items $notes $drives 6>$null
    Assert-Queue ($notes[$later] -eq 'Missing path') 'Unrelated redraw repeated a path check.'
    $after = Get-VideoBatch -Paths $visible
    Assert-Queue ($after.Files.Count -eq 2) 'Preflight ignored an input that became available.'
    $notes.Clear()
    Write-VideoQueueRows $items $notes $drives 6>$null
    Assert-Queue (-not $notes[$later]) 'Refreshing did not pick up a newly available input.'

    $out = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName 'encoded'))
    [IO.File]::WriteAllText((Join-Path $out.FullName 'later.mp4'), 'keep')
    try {
        $null = Get-VideoBatch -Paths $visible
        throw 'Preflight accepted an existing output.'
    } catch { if ($_.Exception.Message -notlike 'Output already exists*') { throw } }

    $queue = Join-Path $dir.FullName 'queue.txt'
    [IO.File]::WriteAllLines($queue, [string[]]($visible + $added))
    $null = Remove-VideoQueueItems -QueueFilePath $queue -Visible $visible -Item $visible[1]
    $remaining = @(Get-VideoQueueItems $queue)
    Assert-Queue ($remaining.Count -eq 2 -and $remaining[0] -eq $local -and $remaining[1] -eq $added) 'Removal lost a concurrent addition or removed the wrong row.'
    try {
        $null = Remove-VideoQueueItems -QueueFilePath $queue -Visible $visible -Item $visible[0]
        throw 'Stale selection was not rejected.'
    } catch { if ($_.Exception.Message -notlike 'The queue has changed*') { throw } }
    Write-Host 'PASS: Video Queue startup, local refresh, deferred network checks, preflight and selection.'
} finally {
    if ($dir.Parent.FullName.TrimEnd('\') -eq $base.TrimEnd('\') -and $dir.Name -match '^video-queue-start-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
