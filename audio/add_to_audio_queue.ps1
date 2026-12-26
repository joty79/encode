#Requires -Version 7.2
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$TargetPath,
    [string]$QueueDirectory = (Join-Path $PSScriptRoot 'queue')
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AudioQueue.ps1')
$queueDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($QueueDirectory)
$queueFile = Join-Path $queueDir 'queue.txt'
$errorLog = Join-Path $queueDir 'add_errors.log'

# Supported formats
$videoExtensions = @('.mp4', '.mkv', '.avi', '.mov', '.wmv', '.mpg', '.mpeg',
    '.vob', '.webm', '.flv', '.m2ts', '.ts')
$audioExtensions = @('.aac', '.mp3', '.flac', '.wav', '.ogg', '.opus',
    '.m4a', '.wma', '.ac3', '.dts')
$allExtensions = $videoExtensions + $audioExtensions

try {
    [void][IO.Directory]::CreateDirectory($queueDir)
    $target = Get-Item -LiteralPath $TargetPath -ErrorAction Stop
    if (-not $target.PSIsContainer -and $target.Extension -notin $allExtensions) {
        throw "Unsupported format $($target.Extension)."
    }
    $fullPath = [IO.Path]::TrimEndingDirectorySeparator($target.FullName)
    if (Add-AudioQueueItem $queueFile $fullPath) {
        Write-Host 'Added to audio queue:' -ForegroundColor Green
        Write-Host $fullPath -ForegroundColor Cyan
    }
} catch {
    $message = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $TargetPath — $($_.Exception.Message)"
    Add-Content -LiteralPath $errorLog -Value $message -Encoding UTF8
    exit 1
}
exit 0
