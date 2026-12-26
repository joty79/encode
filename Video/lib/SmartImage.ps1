# Each still-image worker owns its temporary output. The caller handles animations serially.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-SmartImageFormat {
    param(
        [Parameter(Mandatory = $true)][string]$MagickPath,
        [Parameter(Mandatory = $true)][string]$InputPath,
        [string]$FfprobePath
    )

    # 1. Fast probe via ffprobe to detect animated containers without loading all frames into RAM
    if ($FfprobePath) {
        $probeOut = @(& $FfprobePath -v error -show_entries format=format_name -show_entries stream=codec_name -of json $InputPath 2>&1)
        if ($LASTEXITCODE -eq 0 -and $probeOut.Count -gt 0) {
            try {
                $json = ($probeOut -join "`n") | ConvertFrom-Json
                if ($json.format.format_name -match 'webp_anim|gif|apng') {
                    return 'MP4'
                }
                foreach ($s in $json.streams) {
                    if ($s.codec_name -match 'webp_anim|gif|apng') {
                        return 'MP4'
                    }
                }
            } catch {}
        }
    }

    # 2. ImageMagick identify with fallback
    $identifyOutput = @(& $MagickPath identify `
        -limit thread 4 `
        -limit memory 768MiB `
        -limit map 2GiB `
        -limit disk 2GiB `
        -limit time 240 `
        -format '%n %[opaque]\n' $InputPath 2>&1)
    $identifyExitCode = $LASTEXITCODE

    if ($identifyExitCode -eq 0 -and $identifyOutput.Count -gt 0) {
        # Asking for both properties here avoids a second identify process and a second read.
        if ($identifyOutput[0].ToString().Trim() -match '^(\d+)\s+(True|False)$') {
            if ([int]$Matches[1] -gt 1) { return 'MP4' }
            if ([int]$Matches[1] -eq 1) {
                if ($Matches[2] -eq 'False') { return 'PNG' }
                return 'JPEG'
            }
        }
    }

    # A huge animation can exceed ImageMagick's frame-list limit.
    if ($identifyOutput -join ' ' -match 'list length exceeds limit') {
        return 'MP4'
    }

    throw "Image identification failed with exit code $identifyExitCode. $($identifyOutput -join [Environment]::NewLine)"
}

function Convert-StaticImage {
    param(
        [Parameter(Mandatory = $true)][string]$MagickPath,
        [Parameter(Mandatory = $true)][string]$InputPath,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$TargetFormat
    )

    $quality = if ($TargetFormat -eq 'PNG') { 95 } else { 90 }
    $convertOutput = @(& $MagickPath `
        -limit thread 4 `
        -limit memory 768MiB `
        -limit map 2GiB `
        -limit disk 2GiB `
        -limit time 240 `
        $InputPath -quality $quality $OutputPath 2>&1)
    $convertExitCode = $LASTEXITCODE

    if ($convertExitCode -ne 0) {
        throw "ImageMagick conversion failed with exit code $convertExitCode. $($convertOutput -join [Environment]::NewLine)"
    }

    $validationOutput = @(& $MagickPath identify -format '%m %w %h' $OutputPath 2>&1)
    $validationExitCode = $LASTEXITCODE
    $validationText = ($validationOutput -join ' ').Trim()
    $pattern = if ($TargetFormat -eq 'PNG') { '^PNG\s+\d+\s+\d+$' } else { '^JPEG\s+\d+\s+\d+$' }
    if ($validationExitCode -ne 0 -or $validationText -notmatch $pattern) {
        throw "Static output validation failed. $validationText"
    }
}

function Invoke-ImageFile {
    param([string]$FilePath, [string]$MagickPath, [string]$FfprobePath)
    $name = [IO.Path]::GetFileName($FilePath)
    Write-Host "Processing: $name" -ForegroundColor Cyan
    try {
        $format = Get-SmartImageFormat -InputPath $FilePath -MagickPath $MagickPath -FfprobePath $FfprobePath
        $ext = switch ($format) { 'PNG' { 'png' } 'JPEG' { 'jpg' } 'MP4' { 'mp4' } }
        $folder = if ($format -eq 'MP4') { 'animation' } else { 'converted' }
        $dir = [IO.Path]::Combine([IO.Path]::GetDirectoryName($FilePath), $folder)
        $dest = [IO.Path]::Combine($dir, [IO.Path]::GetFileNameWithoutExtension($name) + ".$ext")
        if ([IO.File]::Exists($dest)) { throw "Output already exists; nothing was overwritten: $dest" }
        [void][IO.Directory]::CreateDirectory($dir)
        if ($format -ne 'MP4') {
            # Same directory for a no-replace rename, even when another process races the existence check.
            $stage = [IO.Path]::Combine($dir, ('.encode-{0}.{1}' -f [guid]::NewGuid(), $ext))
            try {
                Convert-StaticImage -MagickPath $MagickPath -InputPath $FilePath -OutputPath $stage -TargetFormat $format
                [IO.File]::Move($stage, $dest)
            }
            finally {
                if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
            }
        }
        [pscustomobject]@{ Source = $FilePath; OutputPath = $dest; Format = $format; Failure = $null }
    }
    catch {
        [pscustomobject]@{ Source = $FilePath; OutputPath = $null; Format = $null; Failure = $_.Exception.Message }
    }
}
