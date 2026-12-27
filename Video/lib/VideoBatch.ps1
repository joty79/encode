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

# Workers return a published path or request an exclusive CPU scale retry.
function Start-VideoRender($Pool, $Pending, $Plan, $Library) {
    $worker = {
        param($Library, $Plan)
        . $Library
        Invoke-VideoRender -Plan $Plan -Parallel
    }
    $ps = $null
    try {
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $Pool
        [void]$ps.AddScript($worker).AddArgument($Library).AddArgument($Plan)
        $handle = $ps.BeginInvoke()
    } catch {
        if ($ps) { $ps.Dispose() }
        Write-Warning "Video worker could not start: $($_.Exception.Message)"
        return $false
    }
    # Once submitted, a render must never be resubmitted on scheduling errors.
    $Pending.Add(@{ PS = $ps; Handle = $handle; Wait = $handle.AsyncWaitHandle; Plan = $Plan })
    return $true
}

function Receive-VideoRender($Pending) {
    $handles = [Threading.WaitHandle[]]$Pending.Wait
    do { $index = [Threading.WaitHandle]::WaitAny($handles, 250) } while ($index -eq [Threading.WaitHandle]::WaitTimeout)
    $task = $Pending[$index]
    $Pending.RemoveAt($index)
    try {
        $results = $task.PS.EndInvoke($task.Handle)
        if ($results.Count -eq 1) {
            if ($results[0] -ceq $task.Plan.File.FullName) { return $task.Plan.File.FullName }
            if ($results[0].PSObject.Properties['RetryCpuScale'] -and $results[0].RetryCpuScale) {
                $task.Plan.Nvdec = $false
                return $task.Plan
            }
        }
        if ($task.PS.HadErrors) { Write-Warning "Video worker failed: $($task.PS.Streams.Error[0])" }
    } catch {
        Write-Warning "Video worker failed: $($_.Exception.Message)"
    } finally { $task.PS.Dispose() }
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
            $full = if ($PSVersionTable.PSVersion.Major -ge 7 -and [IO.Path]::IsPathFullyQualified($path)) { $path }
                    else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path) }
            $item = [IO.FileInfo]::new($full)
            if ($item.Attributes -eq -1 -or $item.Attributes -band [IO.FileAttributes]::Hidden) {
                throw "Missing or inaccessible input: $path"
            }
            if ($item.Attributes -band [IO.FileAttributes]::Directory) {
                # Read file metadata once. Keep the existing extension priority and
                # name order because the first readable file drives the preview.
                $groups = @{}
                foreach ($ext in $extensions) { $groups[$ext] = [Collections.Generic.List[IO.FileInfo]]::new() }
                foreach ($file in [IO.DirectoryInfo]::new($full).EnumerateFiles()) {
                    if ($file.Attributes -band [IO.FileAttributes]::Hidden) { continue }
                    $group = $groups[$file.Extension]
                    if ($null -ne $group) { $group.Add($file) }
                }
                $found = @(foreach ($ext in $extensions) {
                    $group = $groups[$ext]
                    if ($group.Count -gt 1) {
                        $sorted = $group.ToArray()
                        [Array]::Sort([string[]]$sorted.Name, $sorted, [StringComparer]::CurrentCultureIgnoreCase)
                        $sorted
                    } elseif ($group.Count) { $group[0] }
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
        # A non-recursive scan has one destination. When it doesn't exist,
        # avoid a failed filesystem lookup for every file. Check again below.
        $outputDir = [IO.Path]::Combine($found[0].DirectoryName, 'encoded')
        $newFolder = $found.Count -gt 1 -and [IO.FileInfo]::new($outputDir).Attributes -eq -1
        foreach ($file in $found) {
            $target = [IO.Path]::Combine($outputDir, [IO.Path]::GetFileNameWithoutExtension($file.Name) + '.mp4')
            if ($targets.ContainsKey($target)) {
                # The same input can be queued explicitly and via its parent folder.
                if ($targets[$target] -eq $file.FullName) { continue }
                throw "Output collision at $target for $($targets[$target]) and $($file.FullName)."
            }
            if (-not $newFolder -and [IO.FileInfo]::new($target).Attributes -ne -1) {
                throw "Output already exists. Move it or rename the input before encoding. $target"
            }
            $targets[$target] = $file.FullName
            $files.Add($file)
            $entries.Add($file.FullName)
        }
        if ($newFolder -and [IO.FileInfo]::new($outputDir).Attributes -ne -1) {
            throw 'The output folder appeared during preflight. Run the check again.'
        }
    }
    [pscustomobject]@{ Files = $files.ToArray(); Entries = $entries.ToArray() }
}
