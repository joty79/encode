# One bounded scan for the Inspector screen and ordered CLI output. Only the caller
# writes the screen, files or pipeline. Workers share a cursor and return indexed models.
$script:MediaInfoLibrary = Join-Path $PSScriptRoot 'MediaInfo.ps1'
$script:MediaScanLibrary = $PSCommandPath

# Labels can be expensive on large trees. Prepare them alongside the sorted list.
function New-MediaInfoEntries([IO.FileInfo[]]$Files, [string]$RootFolder, [hashtable]$Progress = $null) {
    $entries = [object[]]::new($Files.Length)
    for ($i = 0; $i -lt $Files.Length; $i++) {
        if ($Progress -and $Progress.Cancelled) { return }
        $file = $Files[$i]
        $label = if ($RootFolder -and $file.FullName.StartsWith($RootFolder + '\', [StringComparison]::OrdinalIgnoreCase)) {
            $file.FullName.Substring($RootFolder.Length + 1)
        } else { $file.Name }
        $entries[$i] = @{ Key = [string]$i; File = $file; Search = $label; Info = $null; Cells = $null }
    }
    , $entries
}

# One discovery worker finishes before any probes start, including with -Jobs 1.
function Start-MediaInfoDiscovery([string[]]$Paths, [string]$RootFolder) {
    $progress = [hashtable]::Synchronized(@{ Folders = 0; Found = 0; Cancelled = $false })
    $worker = {
        param($Paths, $RootFolder, $Progress, $Library, $ScanLibrary)
        $ErrorActionPreference = 'Stop'
        . $Library
        . $ScanLibrary
        $result = Resolve-MediaInfoTargets $Paths $Progress
        if (-not $Progress.Cancelled) {
            $result.Entries = New-MediaInfoEntries $result.Files $RootFolder $Progress
            $result
        }
    }
    $ps = [powershell]::Create()
    try {
        [void]$ps.AddScript($worker).AddArgument($Paths).AddArgument($RootFolder).AddArgument($progress).
            AddArgument($script:MediaInfoLibrary).AddArgument($script:MediaScanLibrary)
        @{ PS = $ps; Progress = $progress; Handle = $ps.BeginInvoke() }
    } catch { $ps.Dispose(); throw }
}

function Stop-MediaInfoDiscovery($Discovery) {
    try {
        $Discovery.Progress.Cancelled = $true
        if (-not $Discovery.Handle.IsCompleted) { $Discovery.PS.Stop() }
    } finally { $Discovery.PS.Dispose() }
}

function Get-MediaInfoDriveLimit([IO.FileInfo[]]$Files) {
    # Use the slowest source for a mixed list. Fallback for network or unknown media is 4.
    $limit = 12
    $roots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $Files) { [void]$roots.Add([IO.Path]::GetPathRoot($file.FullName)) }
    $storage = @{ Namespace = 'root\Microsoft\Windows\Storage'; OperationTimeoutSec = 2; ErrorAction = 'Stop' }
    try {
        $disks = @{}
        foreach ($disk in (Get-CimInstance @storage -ClassName MSFT_PhysicalDisk -Property DeviceId, MediaType)) {
            $disks[[string]$disk.DeviceId] = [int]$disk.MediaType
        }
        foreach ($partition in (Get-CimInstance @storage -ClassName MSFT_Partition -Property DriveLetter, DiskNumber)) {
            if ($partition.DriveLetter -and $roots.Remove("$($partition.DriveLetter):\")) {
                switch ($disks[[string]$partition.DiskNumber]) {
                    3 { return 2 } # HDD
                    4 { }          # SSD
                    default { $limit = 4 }
                }
            }
        }
        if ($roots.Count) { return 4 }
        $limit
    } catch { 4 }
}

function Start-MediaInfoScan([string]$Ffprobe, [IO.FileInfo[]]$Files, [ValidateRange(0, 12)][int]$Jobs = 0,
    [int]$TimeoutSeconds = 60, [int]$Focus = 0, [switch]$Batch) {
    # Large CLI scans can use more of a 16-thread machine. Keep UI headroom
    # and use the storage query below before dispatching beyond two readers.
    $auto = if ($Batch -and [Environment]::ProcessorCount -ge 16) { 12 } else { 8 }
    $max = if ($Jobs) { $Jobs } else { [Math]::Min($auto, [Environment]::ProcessorCount) }
    $max = [Math]::Min($Files.Count, $max)
    if (-not $max) { throw 'No files to probe.' }
    $scan = @{
        Pool = [runspacefactory]::CreateRunspacePool(1, $max)
        Workers = [Collections.Generic.List[object]]::new()
        Cancel = [Threading.CancellationTokenSource]::new()
        Active = [Collections.Concurrent.ConcurrentDictionary[int, object]]::new()
        Results = [Collections.Concurrent.ConcurrentQueue[object]]::new()
        Queue = [hashtable]::Synchronized(@{ Next = 0; Focus = $Focus; Taken = [bool[]]::new($Files.Count) })
        Remaining = $Files.Count
        Limit = $max
        Ready = [Threading.ManualResetEventSlim]::new($Jobs -gt 0 -or $max -le 2)
    }
    $worker = {
        param($Scan, $Number, $Library, $ScanLibrary, $Ffprobe, $Files, $Timeout)
        $ErrorActionPreference = 'Stop'
        . $Library
        # In Auto, two readers can start immediately, including on an HDD. The third
        # determines whether to use more. Never block the UI on a storage query.
        if ($Number -ge 2 -and -not $Scan.Ready.IsSet) {
            if ($Number -eq 2) {
                try {
                    . $ScanLibrary
                    $Scan.Limit = [Math]::Min($Scan.Limit, (Get-MediaInfoDriveLimit $Files))
                }
                finally { $Scan.Ready.Set() }
            } else {
                if (-not $Scan.Ready.Wait(5000)) { return }
            }
        }
        if ($Number -ge $Scan.Limit) { return }
        $queue = $Scan.Queue
        while (-not $Scan.Cancel.IsCancellationRequested) {
            # Claim one index under the lock. A new selection jumps ahead on the next
            # free slot. The cursor skips indices already read via that shortcut.
            [Threading.Monitor]::Enter($queue.SyncRoot)
            try {
                $index = $queue.Focus
                if ($index -lt 0 -or $queue.Taken[$index]) {
                    while ($queue.Next -lt $Files.Count -and $queue.Taken[$queue.Next]) { $queue.Next++ }
                    if ($queue.Next -ge $Files.Count) { return }
                    $index = $queue.Next
                    $queue.Next++
                }
                $queue.Taken[$index] = $true
            } finally { [Threading.Monitor]::Exit($queue.SyncRoot) }
            $info = Get-MediaInfo $Ffprobe $Files[$index] $Timeout $Scan
            $Scan.Results.Enqueue(@{ Index = $index; Info = $info })
        }
    }
    try {
        $scan.Pool.Open()
        for ($i = 0; $i -lt $max; $i++) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $scan.Pool
            [void]$ps.AddScript($worker).AddArgument($scan).AddArgument($i).AddArgument($script:MediaInfoLibrary).
                AddArgument($script:MediaScanLibrary).AddArgument($Ffprobe).AddArgument($Files).AddArgument($TimeoutSeconds)
            $scan.Workers.Add(@{ PS = $ps; Handle = $ps.BeginInvoke() })
        }
        $scan
    } catch {
        Stop-MediaInfoScan $scan
        throw
    }
}

function Receive-MediaInfoResults($Scan, [int]$Max = 64) {
    $result = $null
    for ($i = 0; $i -lt $Max -and $Scan.Results.TryDequeue([ref]$result); $i++) {
        $Scan.Remaining--
        $result
    }
    if ($Scan.Remaining -le 0) { return }
    foreach ($worker in $Scan.Workers) { if (-not $worker.Handle.IsCompleted) { return } }
    # A worker may have finished between the last dequeue and checking its handle.
    if ($Scan.Results.IsEmpty) {
        foreach ($worker in $Scan.Workers) { [void]$worker.PS.EndInvoke($worker.Handle) }
        throw "The background scan stopped with $($Scan.Remaining) file(s) unread."
    }
}

function Stop-MediaInfoScan($Scan) {
    if (-not $Scan) { return }
    $Scan.Cancel.Cancel()
    $Scan.Ready.Set()
    foreach ($proc in $Scan.Active.Values) { try { $proc.Kill($true) } catch { } }
    foreach ($worker in $Scan.Workers) { $worker.PS.Dispose() }
    $Scan.Pool.Dispose()
    $Scan.Cancel.Dispose()
    $Scan.Ready.Dispose()
}

function Read-MediaInfoBatch([string]$Ffprobe, [IO.FileInfo[]]$Files, [int]$Jobs = 0) {
    if ($Files.Count -le 1 -or $Jobs -eq 1) {
        foreach ($file in $Files) { Get-MediaInfo $Ffprobe $file }
        return
    }
    $scan = Start-MediaInfoScan $Ffprobe $Files $Jobs -Batch
    $pending = [object[]]::new($Files.Count)
    $next = 0
    try {
        while ($scan.Remaining) {
            foreach ($done in (Receive-MediaInfoResults $scan)) { $pending[$done.Index] = $done.Info }
            while ($next -lt $Files.Count -and $null -ne $pending[$next]) {
                $pending[$next]
                $pending[$next] = $null
                $next++
            }
            if ($scan.Remaining -and $scan.Results.IsEmpty) { Start-Sleep -Milliseconds 10 }
        }
    } finally { Stop-MediaInfoScan $scan }
}
