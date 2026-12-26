# Query once per batch. Drive letters on the same physical disk share a key.
# Unknown devices, network paths and failed queries share one conservative pool.
function Get-MediaStorageMap([string[]]$Roots) {
    $map = @{}
    $unknown = @{ Key = 'unknown'; Kind = 'Unknown'; Nvme = $false }
    foreach ($rootPath in $Roots) { $map[$rootPath] = $unknown }
    if (-not $map.Count) { return $map }

    $storage = @{ Namespace = 'root\Microsoft\Windows\Storage'; OperationTimeoutSec = 2; ErrorAction = 'Stop' }
    try {
        $devices = @{}
        foreach ($disk in (Get-CimInstance @storage -ClassName MSFT_PhysicalDisk -Property DeviceId, MediaType, BusType)) {
            $kind = switch ([int]$disk.MediaType) { 3 { 'HDD' } 4 { 'SSD' } }
            if ($kind -and [string]$disk.DeviceId) {
                $bus = if ($disk -is [Collections.IDictionary]) { $disk['BusType'] } else { $disk.BusType }
                $devices[[string]$disk.DeviceId] = @{
                    Key = "disk:$($disk.DeviceId)"; Kind = $kind; Nvme = ($kind -eq 'SSD' -and [int]$bus -eq 17)
                }
            }
        }
        $partitions = Get-CimInstance @storage -ClassName MSFT_Partition -Property DriveLetter, DiskNumber
        foreach ($partition in $partitions) {
            if (-not $partition.DriveLetter) { continue }
            $drive = "$($partition.DriveLetter):\"
            $device = $devices[[string]$partition.DiskNumber]
            if ($map.ContainsKey($drive) -and $device) { $map[$drive] = $device }
        }
    } catch {
        # Storage CIM can be unavailable to a non-admin process.
        foreach ($rootPath in $Roots) { $map[$rootPath] = $unknown }
    }
    $map
}
