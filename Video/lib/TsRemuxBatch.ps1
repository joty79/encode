# Folder remux uses the same complete per-file pipeline as single-file mode.
# Only the caller writes to the console. Analysis has its own separate pool.
function Get-TsRemuxLimit($Plan, [string]$TempPath, [int]$Requested, [bool]$Delete) {
    if ($Delete -or $Plan.Count -lt 2 -or $Requested -eq 1) { return 1 }
    if ($Requested -eq 2) { return 2 }
    # Account for the MKV and MP4 writes too. Unknown and network drives
    # stay serial. Windows reports BusType 17 for NVMe.
    $roots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Plan) {
        [void]$roots.Add([IO.Path]::GetPathRoot($item.File))
        [void]$roots.Add([IO.Path]::GetPathRoot($item.Output))
    }
    if ($TempPath) { [void]$roots.Add([IO.Path]::GetPathRoot($TempPath)) }
    $storage = @{ Namespace = 'root\Microsoft\Windows\Storage'; OperationTimeoutSec = 2; ErrorAction = 'Stop' }
    try {
        $nvme = @{}
        foreach ($disk in (Get-CimInstance @storage -ClassName MSFT_Disk -Property Number, BusType)) {
            if ($disk.BusType -eq 17) { $nvme[[string]$disk.Number] = $true }
        }
        foreach ($partition in (Get-CimInstance @storage -ClassName MSFT_Partition -Property DriveLetter, DiskNumber)) {
            if ($partition.DriveLetter -and $nvme[[string]$partition.DiskNumber]) {
                [void]$roots.Remove("$($partition.DriveLetter):\")
            }
        }
    } catch { return 1 }
    if ($roots.Count) { return 1 }
    return 2
}

function New-TsRemuxPool {
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in @(
        'Write-ToolHeader', 'Write-Step', 'Write-Ok', 'Write-Warn', 'Format-Seconds',
        'Invoke-NativeChecked', 'ConvertTo-WindowsCommandLineArgument', 'Set-ProcessStartInfoArguments',
        'Invoke-NativeVerificationChecked', 'Get-TimestampMetadata', 'Get-TimestampStats',
        'Write-TimestampStats', 'Test-StatsCleanForMuxing', 'Get-ObjectPropertyValue',
        'Get-DefaultOutputPath', 'Remove-SourceTsAfterSuccess', 'Invoke-TsTimestampRemux'
    )) {
        $definition = (Get-Command -Name $name -CommandType Function -ErrorAction Stop).Definition
        $state.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $definition))
    }
    $pool = [runspacefactory]::CreateRunspacePool(1, 2, $state, $Host)
    try { $pool.Open() } catch { $pool.Dispose(); throw }
    return $pool
}

function Invoke-TsRemuxBatch([IO.FileInfo[]]$Files, [string]$Ffmpeg, [string]$Ffprobe) {
    $owners = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $plan = @(foreach ($file in $Files) {
        $output = [IO.Path]::GetFullPath((Get-DefaultOutputPath $file.FullName))
        $item = @{ File = $file.FullName; Output = $output; Error = ''; Log = $null; Done = $false }
        if ($owners.ContainsKey($output)) {
            $owners[$output].Error = $item.Error = "Several sources would write the same output: $output"
        } else { $owners.Add($output, $item) }
        $item
    })
    $tempPath = if ($TempDirectory) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TempDirectory) }
    $limit = Get-TsRemuxLimit $plan $tempPath $RemuxWorkers $DeleteSource.IsPresent
    $pool = $null
    if ($limit -eq 2) {
        # A pool creation failure occurs before dispatch. Never replay a
        # batch after any work has been started or an output published.
        try { $pool = New-TsRemuxPool }
        catch { Write-Warn "Starting the worker pool failed. Using serial remux. $($_.Exception.Message)"; $limit = 1 }
    }
    Write-Host "Remux workers: $limit" -ForegroundColor Cyan
    if ($DeleteSource -and $RemuxWorkers -eq 2) { Write-Warn 'Source deletion always runs serially.' }
    $settings = @{
        Ffmpeg = $Ffmpeg; Ffprobe = $Ffprobe; TempDirectory = $tempPath; OutputFolderName = $OutputFolderName
        SkipInputAnalysis = $SkipInputAnalysis.IsPresent; SkipSettsRepair = $SkipSettsRepair.IsPresent
        KeepSource = $KeepSource.IsPresent; KeepTemp = $KeepTemp.IsPresent; NoVerify = $NoVerify.IsPresent
    }
    $worker = {
        param($Options, $SourcePath)
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        $TempDirectory = $Options.TempDirectory
        $OutputFolderName = $Options.OutputFolderName
        $SkipInputAnalysis = $Options.SkipInputAnalysis
        $SkipSettsRepair = $Options.SkipSettsRepair
        $KeepSource = $Options.KeepSource
        $KeepTemp = $Options.KeepTemp
        $NoVerify = $Options.NoVerify
        $DeleteSource = $false
        $AnalyzeOnly = $false
        $log = [Collections.Generic.List[string]]::new()
        $failure = ''
        try {
            $lease = [IO.File]::Open($SourcePath, 'Open', 'Read', 'Read')
            try {
                Invoke-TsTimestampRemux -Ffmpeg $Options.Ffmpeg -Ffprobe $Options.Ffprobe -InputPath $SourcePath -Buffered 6>&1 |
                    ForEach-Object { $log.Add([string]$_) }
            } finally { $lease.Dispose() }
        } catch { $failure = $_.Exception.Message }
        [pscustomobject]@{ Log = $log; Error = $failure }
    }

    $active = [Collections.Generic.List[object]]::new()
    $next = 0
    $reported = 0
    try {
        while ($reported -lt $plan.Count) {
            while ($next -lt $plan.Count -and $active.Count -lt $limit) {
                $item = $plan[$next++]
                if ($item.Error) { $item.Done = $true; continue }
                if ($limit -eq 1) {
                    try { Invoke-TsTimestampRemux -Ffmpeg $Ffmpeg -Ffprobe $Ffprobe -InputPath $item.File }
                    catch { $item.Error = $_.Exception.Message }
                    $item.Done = $true
                    break
                }
                $ps = [PowerShell]::Create()
                try {
                    $ps.RunspacePool = $pool
                    [void]$ps.AddScript($worker.ToString()).AddArgument($settings).AddArgument($item.File)
                    $active.Add(@{ Shell = $ps; Handle = $ps.BeginInvoke(); Item = $item })
                } catch { $ps.Dispose(); $item.Error = $_.Exception.Message; $item.Done = $true }
            }
            if ($active.Count) {
                $handles = [Threading.WaitHandle[]]@(foreach ($job in $active) { $job.Handle.AsyncWaitHandle })
                $index = [Threading.WaitHandle]::WaitAny($handles, 5000)
                if ($index -eq [Threading.WaitHandle]::WaitTimeout) {
                    Write-Host ('Remuxing: ' + (($active | ForEach-Object { [IO.Path]::GetFileName($_.Item.File) }) -join ', '))
                    continue
                }
                $job = $active[$index]
                $active.RemoveAt($index)
                try {
                    $result = @($job.Shell.EndInvoke($job.Handle))
                    if ($result.Count -ne 1 -or $job.Shell.HadErrors) { throw 'Worker failed to return a complete remux result.' }
                    $job.Item.Log = $result[0].Log
                    $job.Item.Error = $result[0].Error
                } catch { $job.Item.Error = $_.Exception.Message }
                finally { $job.Shell.Dispose(); $job.Item.Done = $true }
            }
            while ($reported -lt $plan.Count -and $plan[$reported].Done) {
                $item = $plan[$reported++]
                if ($limit -gt 1) {
                    Write-Host "[$reported/$($plan.Count)] $($item.File)" -ForegroundColor Cyan
                    foreach ($line in $item.Log) { Write-Host $line }
                    $item.Log = $null
                }
                if ($item.Error) {
                    Write-Bad "FAILED: $($item.File)"
                    Write-Host $item.Error -ForegroundColor Red
                    [pscustomobject]@{ File = $item.File; Error = $item.Error }
                }
            }
        }
    } finally {
        foreach ($job in $active) { $job.Shell.Stop(); $job.Shell.Dispose() }
        if ($pool) { $pool.Dispose() }
    }
}
