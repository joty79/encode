param([string]$CurrentFolder)

# ===============================
# CONFIG
# ===============================
$queueDir = Join-Path $PSScriptRoot 'queue'
. (Join-Path $PSScriptRoot 'lib\VideoBatch.ps1')
$queueFile = Join-Path $queueDir "queue.txt"
# 🔸 NEW: Error Log
$errorLog = Join-Path $queueDir "add_errors.log"
$encoder = Join-Path $PSScriptRoot 'video_encode.ps1'
$settings = Join-Path $queueDir "batch_settings.json"

function Set-QueueAfterEncoding {
    param(
        [Parameter(Mandatory)][string]$QueueFilePath,
        [AllowEmptyCollection()][string[]]$FailedItems
    )

    if ($FailedItems.Count -gt 0) {
        $stage = "$QueueFilePath.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [IO.File]::WriteAllLines($stage, $FailedItems, [Text.UTF8Encoding]::new($true))
            [IO.File]::Replace($stage, $QueueFilePath, [NullString]::Value)
        } finally {
            if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
        }
        return $false
    }

    if (Test-Path -LiteralPath $QueueFilePath) {
        Remove-Item -LiteralPath $QueueFilePath -Force -ErrorAction Stop
    }

    return $true
}

# Never discard entries appended while a menu was open or while the encoder was working.
function Get-QueueAdditions {
    param([string]$QueueFilePath, [string[]]$Expected)
    $current = @(Get-VideoQueueItems $QueueFilePath -Locked)
    for ($i = 0; $i -lt $Expected.Count; $i++) {
        if ($i -ge $current.Count -or $current[$i] -cne $Expected[$i]) {
            throw 'The queue has changed. Refresh and review it before retrying.'
        }
    }
    for ($i = $Expected.Count; $i -lt $current.Count; $i++) { $current[$i] }
}

function Remove-VideoQueueItems {
    param([string]$QueueFilePath, [string[]]$Visible, [string]$Item, [switch]$Clear)
    $runnerLock = Enter-VideoQueueLock $QueueFilePath -Runner
    try {
        $writeLock = Enter-VideoQueueLock $QueueFilePath
        try {
            $additions = @(Get-QueueAdditions $QueueFilePath $Visible)
            $keep = @($Visible | Where-Object { -not $Clear -and $_ -ne $Item })
            $empty = Set-QueueAfterEncoding -QueueFilePath $QueueFilePath -FailedItems ($keep + $additions)
            if ($Clear -and $empty) {
                [IO.File]::Delete((Join-Path (Split-Path -Parent $QueueFilePath) 'batch_settings.json'))
            }
            return $empty
        } finally { $writeLock.Dispose() }
    } finally { $runnerLock.Dispose() }
}

function Save-VideoQueueProgress {
    param([hashtable]$State, [Collections.Generic.HashSet[string]]$Published)

    # Rebuild from the ordered plan, never the order in which workers finished.
    if ($State.Saved -eq $Published.Count) { return }
    $pending = @(foreach ($path in $State.Planned) { if (-not $Published.Contains($path)) { $path } })
    $writeLock = Enter-VideoQueueLock $State.File
    try {
        $additions = @(Get-QueueAdditions $State.File $State.Expected)
        $remaining = $pending + $additions
        $null = Set-QueueAfterEncoding -QueueFilePath $State.File -FailedItems $remaining
        $State.Expected = $pending
        $State.Remaining = $remaining.Count
        $State.Saved = $Published.Count
    } finally { $writeLock.Dispose() }
}

# Display only. Never contact UNC roots, mapped shares or removable media while
# drawing the menu. Enter always runs the real preflight on the original paths.
function Get-VideoQueuePathNote([string]$Path, [hashtable]$FixedDrives) {
    if ($Path -match '^[a-z]:[\\/]') {
        $root = [IO.Path]::GetPathRoot($Path)
        if (-not $FixedDrives.ContainsKey($root)) {
            try { $FixedDrives[$root] = [IO.DriveInfo]::new($root).DriveType -eq [IO.DriveType]::Fixed }
            catch { $FixedDrives[$root] = $false }
        }
        if ($FixedDrives[$root]) {
            if ([IO.File]::Exists($Path) -or [IO.Directory]::Exists($Path)) { return '' }
            return 'Missing path'
        }
    }
    'Check deferred to Enter'
}

# Keep the original numbering in both menus. Only the main menu shows path notes.
function Write-VideoQueueRows([string[]]$Items, $Notes, [hashtable]$FixedDrives) {
    $text = [Text.StringBuilder]::new()
    $number = $name = $parent = $warning = $reset = ''
    if ($Host.UI.SupportsVirtualTerminal -and $PSStyle -and $PSStyle.OutputRendering -ne 'PlainText') {
        $number = $PSStyle.Foreground.White
        $name = $PSStyle.Foreground.BrightCyan
        $parent = $PSStyle.Foreground.BrightBlack
        $warning = $PSStyle.Foreground.BrightYellow
        $reset = $PSStyle.Reset
    }
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $path = $Items[$i]
        $leaf = [IO.Path]::GetFileName($path)
        if (-not $leaf) { $leaf = $path }
        $folder = [IO.Path]::GetDirectoryName($path)
        [void]$text.AppendLine("$number$($i + 1)) $name$leaf$parent  [$folder]$reset")
        if ($null -ne $Notes) {
            if (-not $Notes.ContainsKey($path)) { $Notes[$path] = Get-VideoQueuePathNote $path $FixedDrives }
            if ($Notes[$path]) { [void]$text.AppendLine("$warning     $($Notes[$path])$reset") }
        }
        if ($text.Length -ge 16384) {
            Write-Host $text.ToString() -NoNewline
            [void]$text.Clear()
        }
    }
    if ($text.Length) { Write-Host $text.ToString() -NoNewline }
}

# Normalize the Explorer argument lexically, without opening a network share.
if (-not $CurrentFolder) { $CurrentFolder = $PWD.Path }
if ($CurrentFolder -match '^[A-Za-z]:"?$') { $CurrentFolder = $CurrentFolder.Substring(0, 2) + '\' }
if (-not [IO.Path]::IsPathFullyQualified($CurrentFolder)) {
    $CurrentFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CurrentFolder)
}
$CurrentFolder = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($CurrentFolder))
$currentName = [IO.Path]::GetFileName($CurrentFolder)
if (-not $currentName) { $currentName = $CurrentFolder }
$notes = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
$fixedDrives = @{}

# ===============================
# PRECHECKS
# ===============================
if (-not [IO.File]::Exists($encoder)) {
    Write-Host "Encoder script not found:" -ForegroundColor Red
    Write-Host $encoder
    Read-Host "Press ENTER to exit"
    exit 1
}

# ===============================
# MENU LOOP
# ===============================
[void][IO.Directory]::CreateDirectory($queueDir)
while ($true) {
    $items = @(Get-VideoQueueItems $queueFile)

    # Check if current folder is in queue
    $inQueue = $items -contains $CurrentFolder
    
    # 🔸 NEW: Check for Errors
    $hasErrors = [IO.File]::Exists($errorLog)

    # Missing entries must be visible and editable. Preflight retains them for retry.
    $validItems = $items

    # Display
    Clear-Host
    Write-Host ""
    Write-Host "=== Encode Queue Manager ===" -ForegroundColor Cyan
    
    # 🔸 NEW: Warning Banner
    if ($hasErrors) {
        Write-Host ""
        Write-Host " ⚠️  WARNING: Errors detected during silent add! Press 'L' to view.  " -BackgroundColor Red -ForegroundColor White
        Write-Host ""
    } else {
        Write-Host ""
    }
    
    if ($validItems.Count -eq 0) {
        Write-Host "Queue is empty (0 items)" -ForegroundColor Gray
    }
    else {
        Write-Host "Queue contents:" -ForegroundColor DarkGray -NoNewline
        Write-Host " Total items: $($validItems.Count)" -ForegroundColor Gray
        Write-Host ""
        
        Write-VideoQueueRows $validItems $notes $fixedDrives
    }
    
    Write-Host ""
    Write-Host "Current folder: " -ForegroundColor DarkGray -NoNewline
    Write-Host $currentName -ForegroundColor Cyan -NoNewline
    if ($inQueue) {
        Write-Host " (IN QUEUE)" -ForegroundColor Green
    }
    else {
        Write-Host " (not in queue)" -ForegroundColor DarkGray
    }
    
    Write-Host ""
    
    # Options
    if ($validItems.Count -gt 0) {
        Write-Host "Press ENTER to start batch encoding" -ForegroundColor Gray
        Write-Host "Press E to EDIT queue (remove items)" -ForegroundColor Magenta
    }
    
    if (-not $inQueue) {
        Write-Host "Press NUMPAD [+] to ADD current folder" -ForegroundColor Yellow
    }
    else {
        Write-Host "Press NUMPAD [-] to REMOVE current folder" -ForegroundColor Yellow
    }
    
    Write-Host "Press R to REFRESH queue and check local paths" -ForegroundColor Cyan
    Write-Host "Press C to CLEAR queue" -ForegroundColor Red
    
    # 🔸 NEW: Log Option
    if ($hasErrors) {
        Write-Host "Press L to VIEW/CLEAR Errors" -ForegroundColor Red
    }

    Write-Host "Press ESC to EXIT without clearing" -ForegroundColor DarkGray
    
    # Get key
    $key = [Console]::ReadKey($true)
    
    # Handle input
    if ($key.Key -eq [ConsoleKey]::Enter -and $validItems.Count -gt 0) {
        # Start encoding
        break
    }
    elseif ($key.Key -eq [ConsoleKey]::Add -and -not $inQueue) {
        & (Join-Path $PSScriptRoot 'add_to_queue.ps1') -TargetPath $CurrentFolder
    }
    elseif ($key.Key -eq [ConsoleKey]::Subtract -and $inQueue) {
        try {
            $null = Remove-VideoQueueItems -QueueFilePath $queueFile -Visible $items -Item $CurrentFolder
        } catch {
            Write-Host $_.Exception.Message -ForegroundColor Red
            Read-Host 'Press ENTER to refresh'
        }
    }
    elseif ($key.Key -eq [ConsoleKey]::Escape) {
        # Exit without clearing
        exit
    }
    elseif ($key.KeyChar -in 'c', 'C') {
        Write-Host 'Press C again to clear the displayed queue. Any other key cancels.' -ForegroundColor Yellow
        if ([Console]::ReadKey($true).Key -eq [ConsoleKey]::C) {
            try {
                $null = Remove-VideoQueueItems -QueueFilePath $queueFile -Visible $items -Clear
            } catch {
                Write-Host $_.Exception.Message -ForegroundColor Red
                Read-Host 'Press ENTER to refresh'
            }
        }
    }
    # 🔸 NEW: Log Viewer Logic
    elseif ($key.KeyChar -in 'l', 'L' -and $hasErrors) {
        Clear-Host
        Write-Host ""
        Write-Host "=== ERROR LOG ===" -ForegroundColor Red
        Write-Host ""
        Get-Content -LiteralPath $errorLog | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
        Write-Host ""
        Write-Host "Press C to CLEAR logs and go back." -ForegroundColor Cyan
        Write-Host "Press any other key to go back (keep logs)." -ForegroundColor Gray
        
        $k2 = [Console]::ReadKey($true)
        if ($k2.KeyChar -in 'c', 'C') {
            Remove-Item -LiteralPath $errorLog -Force
        }
    }
    elseif ($key.KeyChar -in 'e', 'E' -and $validItems.Count -gt 0) {
        # Edit Mode - Remove items by number
        while ($true) {
            $items = @(Get-VideoQueueItems $queueFile)
            if ($items.Count -eq 0) {
                break
            }
            
            # Display
            Clear-Host
            Write-Host ""
            Write-Host "=== EDIT QUEUE ===" -ForegroundColor Magenta
            Write-Host ""
            Write-Host "Queue contents:" -ForegroundColor DarkGray -NoNewline
            Write-Host " Total items: $($items.Count)" -ForegroundColor Gray
            Write-Host ""
            
            Write-VideoQueueRows $items
            
            Write-Host ""
            Write-Host "Type " -ForegroundColor DarkGray -NoNewline
            Write-Host "NUMBER" -ForegroundColor Yellow -NoNewline
            Write-Host " and press " -ForegroundColor DarkGray -NoNewline
            Write-Host "ENTER" -ForegroundColor Green -NoNewline
            Write-Host " to remove. Press " -ForegroundColor DarkGray -NoNewline
            Write-Host "ESC" -ForegroundColor Red -NoNewline
            Write-Host " to go back." -ForegroundColor DarkGray
            Write-Host ""
            Write-Host "> " -ForegroundColor Yellow -NoNewline
            
            # Multi-digit input with ENTER confirmation
            $inputBuffer = ""
            $shouldExitEditMode = $false
            while ($true) {
                $editKey = [Console]::ReadKey($true)
                
                if ($editKey.Key -eq [ConsoleKey]::Escape) {
                    Write-Host ""
                    $shouldExitEditMode = $true
                    break  # Exit input loop
                }
                
                if ($editKey.Key -eq [ConsoleKey]::Enter) {
                    Write-Host ""
                    if ($inputBuffer -match '^\d+$') {
                        $num = [int]$inputBuffer
                        if ($num -ge 1 -and $num -le $items.Count) {
                            # Remove item
                            $removedItem = $items[$num - 1]
                            try {
                                $empty = Remove-VideoQueueItems -QueueFilePath $queueFile -Visible $items -Item $removedItem
                            } catch {
                                Write-Host $_.Exception.Message -ForegroundColor Red
                                Read-Host 'Press ENTER to refresh'
                                break
                            }
                            if ($empty) {
                                Write-Host ""
                                Write-Host "Queue is now empty." -ForegroundColor Green
                                Start-Sleep -Milliseconds 800
                                $shouldExitEditMode = $true
                                break
                            }

                            # Show confirmation
                            Write-Host "Removed: " -ForegroundColor Yellow -NoNewline
                            Write-Host ([IO.Path]::GetFileName($removedItem)) -ForegroundColor Red
                            Start-Sleep -Milliseconds 700
                            break  # Refresh display
                        }
                        else {
                            Write-Host "Invalid number (1-$($items.Count))" -ForegroundColor Red
                            Start-Sleep -Milliseconds 800
                            break  # Refresh display
                        }
                    }
                    else {
                        # Empty or invalid - just refresh
                        break
                    }
                }
                
                if ($editKey.Key -eq [ConsoleKey]::Backspace) {
                    if ($inputBuffer.Length -gt 0) {
                        $inputBuffer = $inputBuffer.Substring(0, $inputBuffer.Length - 1)
                        Write-Host "`b `b" -NoNewline
                    }
                    continue
                }
                
                # Accept digits only
                if ($editKey.KeyChar -ge '0' -and $editKey.KeyChar -le '9') {
                    $inputBuffer += $editKey.KeyChar
                    Write-Host $editKey.KeyChar -NoNewline -ForegroundColor Yellow
                }
            }
            
            # Check if we should exit edit mode
            if ($shouldExitEditMode) {
                break
            }
        }
        # Return to main menu (loop continues)
    }
    elseif ($key.KeyChar -in 'r', 'R') {
        $notes.Clear()
        $fixedDrives.Clear()
        continue
    }
}

# ===============================
# Preflight the entire queue before even the first output. One runner owns the settings and
# the queue. Workers report only successfully published files, including partial folder success.
# ===============================
$completed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$queueState = $null
$runner = $null
try {
    # While the runner owns the batch, additions can still take the short queue lock.
    $runner = Enter-VideoQueueLock $queueFile -Runner
    $writeLock = Enter-VideoQueueLock $queueFile
    try { $null = Get-QueueAdditions $queueFile $items } finally { $writeLock.Dispose() }

    $plan = Get-VideoBatch -Paths $items
    if (-not $plan.Files.Count) { throw 'No readable video files in the queue.' }
    $queueState = @{
        File = $queueFile
        Planned = $plan.Entries
        Expected = $items
        Remaining = $items.Count
        Saved = 0
    }
    $checkpoint = { param($Published) Save-VideoQueueProgress $queueState $Published }
    & $encoder -QueuePlan $plan -Completed $completed -Checkpoint $checkpoint
    $encoderExitCode = $LASTEXITCODE
    if (-not $completed.Count) { throw 'Encoding stopped before any output was published.' }
    Save-VideoQueueProgress $queueState $completed
    if ($encoderExitCode -ne 0 -and -not $queueState.Expected.Count) { throw 'Could not confirm all encodes.' }
    if (Test-Path -LiteralPath $settings) { Remove-Item -LiteralPath $settings -Force }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host 'Check the queue before retrying.' -ForegroundColor Yellow
    $encoderExitCode = 1
} finally {
    if ($runner) { $runner.Dispose() }
}
if ($encoderExitCode -eq 0 -and $queueState.Remaining -eq 0) {
    Write-Host 'All encodes completed. Queue cleared.' -ForegroundColor Green
} elseif ($queueState -and $queueState.Saved) {
    Write-Host "$($queueState.Expected.Count) unfinished. $($queueState.Remaining) entries retained, including any new items." -ForegroundColor Yellow
}
Read-Host 'Press ENTER to close'
if ($encoderExitCode -ne 0 -or $queueState.Expected.Count) { exit 1 }
exit 0
