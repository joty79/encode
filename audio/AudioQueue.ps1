# Serialise only the queue's short read/modify/write operations. Encoding or reading
# keys must never block Explorer's separate silent add processes.
function Invoke-AudioQueueEdit([scriptblock]$Action) {
    $mutex = [Threading.Mutex]::new($false, 'Local\EncodeAudioQueueEdit')
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Another window is updating the audio queue. Please try again.' }
        & $Action
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-AudioQueueItems([string]$Path) {
    if ([IO.File]::Exists($Path)) { [IO.File]::ReadAllLines($Path) | Where-Object { $_.Trim() } }
}

function Set-AudioQueueItems([string]$Path, [string[]]$Items) {
    if (-not $Items.Count) { [IO.File]::Delete($Path); return }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllLines($temp, $Items, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, $Path, $true)
    } finally { [IO.File]::Delete($temp) }
}

function Add-AudioQueueItem([string]$Path, [string]$Target) {
    Invoke-AudioQueueEdit {
        $items = @(Get-AudioQueueItems $Path)
        if ($Target -in $items) { return $false }
        # Folder conversion reads its direct children only. Preserve nested files.
        if ([IO.File]::Exists($Target)) {
            if ([IO.Path]::GetDirectoryName($Target) -in $items) { return $false }
        } else {
            $items = @($items | Where-Object {
                -not [IO.File]::Exists($_) -or [IO.Path]::GetDirectoryName($_) -ne $Target
            })
        }
        Set-AudioQueueItems $Path ($items + $Target)
        $true
    }
}

function Update-AudioQueue([string]$Path, [string[]]$Snapshot, [string[]]$Retry) {
    Invoke-AudioQueueEdit {
        $current = @(Get-AudioQueueItems $Path)
        # Keep additions made during encoding. A manual removal or replacement
        # of an original item means its newer queue should stay untouched.
        $original = [Collections.Generic.HashSet[string]]::new($Snapshot, [StringComparer]::Ordinal)
        if (-not $original.IsSubsetOf([string[]]$current)) {
            throw 'Queue edited during conversion. It was left unchanged.'
        }
        $remaining = @($Retry) + @($current | Where-Object { -not $original.Contains($_) })
        Set-AudioQueueItems $Path $remaining
        if ($remaining.Count) {
            Write-Host "$($remaining.Count) pending item(s) kept in the audio queue." -ForegroundColor Yellow
        }
    }
}
