param(
    [Parameter(Mandatory = $true)]
    [string]$TargetPath
)

# ===============================
# CONFIG
# ===============================
$queueDir = Join-Path $PSScriptRoot 'queue'
. (Join-Path $PSScriptRoot 'lib\VideoBatch.ps1')
$queueFile = Join-Path $queueDir "queue.txt"
# 🔸 NEW: Error Log for silent failures
$errorLog = Join-Path $queueDir "add_errors.log"
[void][IO.Directory]::CreateDirectory($queueDir)

# Helper function to log silent errors
function Log-Error {
    param([string]$Msg)
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "[$timestamp] $Msg" | Add-Content -LiteralPath $errorLog -Encoding UTF8
}

# ===============================
# NORMALIZE PATH
# ===============================
try {
    # 🔸 FIX 1: ErrorAction Stop ensures we catch the error immediately
    # 🔸 FIX 2: LiteralPath ensures [] works
    $fullPath = (Resolve-Path -LiteralPath $TargetPath -ErrorAction Stop).Path
}
catch {
    Log-Error "FAILED to read path (Wildcard/Permission error): $TargetPath"
    exit 1
}

# ===============================
# SMART DUPLICATE DETECTION
# ===============================
$lock = $null
try {
    $extensions = Get-VideoBatchExtensions
    $isFile = Test-Path -LiteralPath $fullPath -PathType Leaf -ErrorAction Stop
    $lock = Enter-VideoQueueLock $queueFile
    $items = @(Get-VideoQueueItems $queueFile -Locked)
    if ($items -contains $fullPath) { exit 0 }
    if ($isFile) {
        if ([IO.Path]::GetExtension($fullPath) -in $extensions -and
            $items -contains [IO.Path]::GetDirectoryName($fullPath)) { exit 0 }
    } elseif (-not [IO.File]::Exists("$queueFile.run.lock")) {
        # Never change the active batch's prefix. Only direct, supported files are covered.
        $items = @($items | Where-Object {
            -not ([IO.Path]::GetExtension($_) -in $extensions -and
                [IO.Path]::GetDirectoryName($_) -eq $fullPath -and [IO.File]::Exists($_))
        })
    }
    $stage = "$queueFile.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllLines($stage, [string[]]($items + $fullPath), [Text.UTF8Encoding]::new($true))
        if ([IO.File]::Exists($queueFile)) { [IO.File]::Replace($stage, $queueFile, [NullString]::Value) }
        else { [IO.File]::Move($stage, $queueFile) }
    } finally {
        if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
    }
} catch {
    Log-Error "Could not update the queue. $($_.Exception.Message)"
    exit 1
} finally {
    if ($lock) { $lock.Dispose() }
}
exit 0
