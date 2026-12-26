<#
.SYNOPSIS
    Converts subtitle files (.vtt, etc.) to validated SubRip (.srt) output with SeConv.

.DESCRIPTION
    Preserves the source, refuses an existing destination, converts through a
    unique temporary directory, validates the result with SeConv, and only then
    moves it beside the source. Supports both single files and directory scans.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Path,

    [ValidateRange(0, 8)][int]$Jobs = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$subtitleLibrary = Join-Path $PSScriptRoot 'lib\SubtitleNative.ps1'
. $subtitleLibrary


try {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Subtitle path not found: $Path"
    }

    $seconv = Resolve-SubtitleTool -Name 'seconv' -KnownPaths @(
        'C:\Program Files\Subtitle Edit CLI\seconv.exe',
        'C:\Program Files\Subtitle Edit\seconv.exe'
    )

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Convert-SubtitleFile -FilePath $Path -SeconvPath $seconv
    }
    elseif (Test-Path -LiteralPath $Path -PathType Container) {
        $vttFiles = @(Get-ChildItem -LiteralPath $Path -Filter '*.vtt' -File)
        if ($vttFiles.Count -eq 0) {
            Write-Host "No .vtt files found in $Path" -ForegroundColor Yellow
            return
        }
        $limit = if ($Jobs) { $Jobs } else { [Math]::Max(1, [Math]::Min(4, [Environment]::ProcessorCount -shr 1)) }
        $limit = [Math]::Min($vttFiles.Count, $limit)
        if ($limit -gt 1 -and $PSVersionTable.PSVersion.Major -ge 7) {
            $results = @($vttFiles | ForEach-Object -Parallel {
                . $using:subtitleLibrary
                Invoke-SubtitleConversion -FilePath $_.FullName -SeconvPath $using:seconv
            } -ThrottleLimit $limit)
        }
        else {
            $results = @(foreach ($file in $vttFiles) {
                Invoke-SubtitleConversion -FilePath $file.FullName -SeconvPath $seconv
            })
        }
        if ($results.Count -ne $vttFiles.Count -or $results -contains $false) {
            throw 'One or more subtitle conversions failed. See the warnings above.'
        }
    }
}
catch {
    Write-Error $_.Exception.Message
    exit 1
}
