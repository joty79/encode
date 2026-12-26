#Requires -Version 7.2
param(
    [Parameter(Position = 0)][string]$CurrentFolder,
    [switch]$Batch,
    [switch]$NoPause,
    [ValidateRange(0, 8)][int]$Jobs = 0,
    [ValidateSet('extract', 'aac', 'mp3', 'ac3', 'flac', 'wav', 'opus')][string]$Format,
    [string]$QueueDirectory = (Join-Path $PSScriptRoot 'queue')
)

$ErrorActionPreference = 'Stop'
$queueDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($QueueDirectory)
$queueFile = Join-Path $queueDir 'queue.txt'
$errorLog = Join-Path $queueDir 'add_errors.log'
$encoder = Join-Path $PSScriptRoot 'audio_encode.ps1'
$settingsFile = Join-Path $queueDir 'batch_settings.json'

. (Join-Path $PSScriptRoot 'AudioQueue.ps1')

# ===============================
# DETECT CURRENT FOLDER
# ===============================
if (-not $CurrentFolder) {
    $CurrentFolder = (Get-Location).Path
}
if (-not [System.IO.Path]::IsPathRooted($CurrentFolder)) {
    $CurrentFolder = Join-Path (Get-Location) $CurrentFolder
}
if (Test-Path -LiteralPath $CurrentFolder) {
    $CurrentFolder = (Resolve-Path -LiteralPath $CurrentFolder).Path
}

# ===============================
# PRECHECKS
# ===============================
if (-not (Test-Path -LiteralPath $encoder)) {
    Write-Host "Encoder script not found:" -ForegroundColor Red
    Write-Host $encoder
    if (-not $Batch -and -not $NoPause) { Read-Host "Press ENTER to exit" }
    exit 1
}

# ===============================
# MENU LOOP
# ===============================
while ($true) {
    # Load queue
    $items = @(Invoke-AudioQueueEdit { Get-AudioQueueItems $queueFile })

    if ($Batch) { break }

    # Check if current folder is in queue
    $inQueue = $items -contains $CurrentFolder

    # Check for SILENT ERRORS
    $hasErrors = Test-Path -LiteralPath $errorLog

    # Show stale entries as well, so they can be repaired or removed.
    # Display
    Clear-Host
    Write-Host ""
    Write-Host "=== Audio Queue Manager ===" -ForegroundColor Cyan

    # 🔸 WARNING BANNER IF ERRORS EXIST
    if ($hasErrors) {
        Write-Host ""
        Write-Host " ⚠️  WARNING: Errors detected during silent add! Press 'L' to view.  " -BackgroundColor Red -ForegroundColor White
        Write-Host ""
    } else {
        Write-Host ""
    }

    if ($items.Count -eq 0) {
        Write-Host "Queue is empty (0 items)" -ForegroundColor Gray
    }
    else {
        Write-Host "Queue contents:" -ForegroundColor DarkGray -NoNewline
        Write-Host " Total items: $($items.Count)" -ForegroundColor Gray
        Write-Host ""

        $i = 1
        foreach ($p in $items) {
            $basename = Split-Path $p -Leaf
            $parent = Split-Path $p -Parent

            Write-Host ("{0}) " -f $i) -ForegroundColor Gray -NoNewline
            Write-Host $basename -ForegroundColor Cyan -NoNewline
            Write-Host "  [$parent]" -NoNewline -ForegroundColor DarkGray
            if ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) { Write-Host "" } else { Write-Host "  Missing" -ForegroundColor Yellow }
            $i++
        }
    }

    Write-Host ""
    Write-Host "Current folder: " -ForegroundColor DarkGray -NoNewline
    Write-Host (Split-Path $CurrentFolder -Leaf) -ForegroundColor Cyan -NoNewline
    if ($inQueue) {
        Write-Host " (IN QUEUE)" -ForegroundColor Green
    }
    else {
        Write-Host " (not in queue)" -ForegroundColor DarkGray
    }

    Write-Host ""

    # Options
    if ($items.Count -gt 0) {
        Write-Host "Press ENTER to start batch processing" -ForegroundColor Gray
        Write-Host "Press E to EDIT queue (remove items)" -ForegroundColor Magenta
    }

    if (-not $inQueue) {
        Write-Host "Press NUMPAD [+] to ADD current folder" -ForegroundColor Yellow
    }
    else {
        Write-Host "Press NUMPAD [-] to REMOVE current folder" -ForegroundColor Yellow
    }

    Write-Host "Press R to REFRESH queue" -ForegroundColor Cyan
    Write-Host "Press C to CLEAR queue" -ForegroundColor Red

    if ($hasErrors) {
        Write-Host "Press L to VIEW/CLEAR Errors" -ForegroundColor Red
    }

    Write-Host "Press ESC to EXIT without clearing" -ForegroundColor DarkGray

    # Get key
    $key = [Console]::ReadKey($true)

    # Handle input
    if ($key.Key -eq [ConsoleKey]::Enter -and $items.Count -gt 0) {
        break
    }
    elseif ($key.Key -eq [ConsoleKey]::Add -and -not $inQueue) {
        [void](Add-AudioQueueItem $queueFile $CurrentFolder)
    }
    elseif ($key.Key -eq [ConsoleKey]::Subtract -and $inQueue) {
        Invoke-AudioQueueEdit {
            Set-AudioQueueItems $queueFile @(Get-AudioQueueItems $queueFile | Where-Object { $_ -ne $CurrentFolder })
        }
    }
    elseif ($key.Key -eq [ConsoleKey]::Escape) {
        exit
    }
    elseif ($key.KeyChar -in 'r', 'R') {
        continue
    }
    elseif ($key.KeyChar -in 'c', 'C') {
        Write-Host 'Press C again to clear the queue, settings and error log. Any other key goes back.' -ForegroundColor Yellow
        if ([Console]::ReadKey($true).Key -ne 'C') { continue }
        Update-AudioQueue $queueFile $items @()
        if (Test-Path -LiteralPath $settingsFile) { Remove-Item -LiteralPath $settingsFile -Force }
        if (Test-Path -LiteralPath $errorLog) { Remove-Item -LiteralPath $errorLog -Force } # Clear errors on clear queue
    }
    # 🔸 LOG VIEWER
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
    # 🔸 UPDATED PRETTY EDIT MODE
    elseif ($key.KeyChar -in 'e', 'E' -and $items.Count -gt 0) {
        # Edit Mode - Remove items by number
        while ($true) {
            # Reload items
            $items = @(Invoke-AudioQueueEdit { Get-AudioQueueItems $queueFile })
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

            for ($i = 0; $i -lt $items.Count; $i++) {
                $p = $items[$i]
                $basename = Split-Path $p -Leaf
                $parent = Split-Path $p -Parent

                Write-Host ("{0}) " -f ($i + 1)) -ForegroundColor Gray -NoNewline
                Write-Host $basename -ForegroundColor Cyan -NoNewline
                Write-Host "  [$parent]" -ForegroundColor DarkGray
            }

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
                            Invoke-AudioQueueEdit {
                                Set-AudioQueueItems $queueFile @(Get-AudioQueueItems $queueFile | Where-Object { $_ -ne $removedItem })
                            }
                            if ($items.Count -eq 1) { $shouldExitEditMode = $true }

                            # Show confirmation
                            Write-Host "Removed: " -ForegroundColor Yellow -NoNewline
                            Write-Host (Split-Path $removedItem -Leaf) -ForegroundColor Red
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
}

# Flatten folders and individual paths in the same batch so all files share
# the selected settings, concurrency budget and output collision preflight.
if (-not $items.Count) { Write-Host 'Audio queue is empty.'; exit 0 }
$exitCode = 1
try {
    $run = @{}
    $options = @{ InputFile = $items; Batch = $Batch; Jobs = $Jobs; QueueDirectory = $queueDir; NoPause = $true; RunState = $run }
    if ($Format) { $options.Format = $Format }
    & $encoder @options
    if (-not $run.ContainsKey('ExitCode')) { throw 'The encoder did not return a result. Queue unchanged.' }
    if ($run.Completed -gt 0) { Update-AudioQueue $queueFile $items $run.Retry }
    $exitCode = $run.ExitCode
} catch {
    Write-Host "Audio queue stopped. $($_.Exception.Message)" -ForegroundColor Red
}
if (-not $Batch -and -not $NoPause -and $exitCode -ne 130) {
    Write-Host 'Press any key to exit...'
    [void][Console]::ReadKey($true)
}
exit $exitCode
