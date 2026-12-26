function Enter-VideoQueueLock {
    param([string]$QueueFilePath, [switch]$Runner)
    $lockPath = if ($Runner) { "$QueueFilePath.run.lock" } else { "$QueueFilePath.lock" }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate,
                [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
        } catch [IO.IOException] {
            if ($Runner) { throw 'Another queue operation is in progress. Try again when it finishes.' }
            if ($clock.ElapsedMilliseconds -gt 3000) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

# Hold the short write lock across every read/modify/write. Simple UI reads acquire it here.
function Get-VideoQueueItems {
    param([string]$QueueFilePath, [switch]$Locked)
    $readLock = $null
    try {
        if (-not $Locked) { $readLock = Enter-VideoQueueLock $QueueFilePath }
        if ([IO.File]::Exists($QueueFilePath)) {
            foreach ($line in [IO.File]::ReadAllLines($QueueFilePath)) {
                if ($line.Trim()) { $line }
            }
        }
    } finally {
        if ($readLock) { $readLock.Dispose() }
    }
}

function Get-VideoBatchExtensions {
    '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.mpg', '.mpeg', '.vob', '.ts', '.webm'
}

# Expand a folder once in the established extension order, without changing the caller's location.
function Get-VideoBatch {
    param([Parameter(Mandatory)][string[]]$Paths)

    $extensions = Get-VideoBatchExtensions
    $targets = @{}
    $files = [Collections.Generic.List[IO.FileInfo]]::new()
    $entries = [Collections.Generic.List[string]]::new()
    foreach ($path in $Paths) {
        try {
            $item = Get-Item -LiteralPath $path -ErrorAction Stop
            if ($item.PSIsContainer) {
                $groups = Get-ChildItem -LiteralPath $item.FullName -File -ErrorAction Stop |
                    Group-Object -Property Extension -AsHashTable -AsString
                $found = @(foreach ($ext in $extensions) {
                    if ($groups -and $groups.ContainsKey($ext)) { $groups[$ext] }
                })
            } else {
                $found = @($item)
            }
        } catch {
            Write-Host $_.Exception.Message -ForegroundColor Red
            $found = @()
        }
        if (-not $found.Count) {
            Write-Host "No readable video files in $path. Retaining for retry." -ForegroundColor Yellow
            $entries.Add($path)
            continue
        }
        foreach ($file in $found) {
            $target = [IO.Path]::Combine($file.DirectoryName, 'encoded', $file.BaseName + '.mp4')
            if ($targets.ContainsKey($target)) {
                # The same input can be queued explicitly and via its parent folder.
                if ($targets[$target] -eq $file.FullName) { continue }
                throw "Output collision at $target for $($targets[$target]) and $($file.FullName)."
            }
            if (Test-Path -LiteralPath $target -ErrorAction Stop) {
                throw "Output already exists. Move it or rename the input before encoding. $target"
            }
            $targets[$target] = $file.FullName
            $files.Add($file)
            $entries.Add($file.FullName)
        }
    }
    [pscustomobject]@{ Files = $files.ToArray(); Entries = $entries.ToArray() }
}
