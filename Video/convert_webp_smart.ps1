[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$Path,

    [switch]$PauseAtEnd,

    # 0 = automatic. At most two concurrent FFmpeg animation encodes.
    [ValidateRange(0, 8)][int]$Jobs = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$supportedExtensions = @('.webp', '.avif', '.heic', '.heif')
$script:ffprobePath = $null
$imageLibrary = Join-Path $PSScriptRoot 'lib\SmartImage.ps1'
. $imageLibrary

function Wait-ForUserIfRequested {
    if ($PauseAtEnd) {
        Write-Host ''
        Write-Host 'Press any key to close...' -ForegroundColor Gray
        [void][System.Console]::ReadKey($true)
    }
}

function Resolve-Application {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$KnownPatterns = @()
    )

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) {
        return $command.Source
    }

    foreach ($pattern in $KnownPatterns) {
        $candidate = Get-ChildItem -Path $pattern -File -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($candidate) {
            return $candidate.FullName
        }
    }

    throw "$Name was not found on PATH or at a known installation path."
}

trap {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Wait-ForUserIfRequested
    exit 1
}

$Path = $Path -replace '"', ''
$magickPath = Resolve-Application -Name 'magick' `
    -KnownPatterns 'C:\Program Files\ImageMagick-*\magick.exe'

if ([System.IO.Directory]::Exists($Path)) {
    $resolvedPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
    $files = @(Get-ChildItem -LiteralPath $resolvedPath -File | Where-Object {
        $supportedExtensions -contains $_.Extension.ToLowerInvariant()
    } | Sort-Object Name | ForEach-Object { $_.FullName })
}
elseif ([System.IO.File]::Exists($Path)) {
    $resolvedPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
    $extension = [System.IO.Path]::GetExtension($resolvedPath).ToLowerInvariant()
    if ($supportedExtensions -notcontains $extension) {
        throw "Unsupported file type: $extension"
    }
    $files = @($resolvedPath)
}
else {
    throw "Path not found: $Path"
}

if ($files.Count -eq 0) {
    throw 'No compatible WebP, AVIF, HEIC, or HEIF files were found.'
}

try { $script:ffprobePath = Resolve-Application -Name 'ffprobe' } catch { }
# A.webp and A.avif might both create A.jpg. Keep each stem in its original sorted order.
$groups = @($files | Group-Object -Property { [IO.Path]::GetFileNameWithoutExtension($_) })
$limit = if ($Jobs) { $Jobs } else { [Math]::Max(1, [Math]::Min(4, [Environment]::ProcessorCount -shr 2)) }
$limit = [Math]::Min($groups.Count, $limit)
if ($limit -gt 1 -and $PSVersionTable.PSVersion.Major -ge 7) {
    $animationSlots = [Threading.SemaphoreSlim]::new(2)
    try {
        $ffprobeExe = $script:ffprobePath
        $results = @($groups | ForEach-Object -Parallel {
            . $using:imageLibrary
            foreach ($file in $_.Group) {
                Invoke-ImageFile -FilePath $file -MagickPath $using:magickPath -FfprobePath $using:ffprobeExe -AnimationSlots $using:animationSlots
            }
        } -ThrottleLimit $limit)
    } finally { $animationSlots.Dispose() }
}
else {
    $results = @(foreach ($file in $files) {
        Invoke-ImageFile -FilePath $file -MagickPath $magickPath -FfprobePath $script:ffprobePath
    })
}
if ($results.Count -ne $files.Count) { throw 'Some image workers did not return a result.' }

$successCount = 0
$failureCount = 0
foreach ($result in ($results | Sort-Object Source)) {
    try {
        if ($result.Failure) { throw $result.Failure }
        Write-Host "$($result.Format) created: $($result.OutputPath)" -ForegroundColor Green
        $successCount++
    }
    catch {
        $failureCount++
        Write-Host "FAILED: $([IO.Path]::GetFileName($result.Source))" -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
    }
}

Write-Host ''
Write-Host "Completed: $successCount succeeded, $failureCount failed." `
    -ForegroundColor $(if ($failureCount -eq 0) { 'Green' } else { 'Yellow' })
Wait-ForUserIfRequested

if ($failureCount -gt 0) {
    exit 1
}

exit 0
