# Each worker owns a private output. Files with the same stem share a worker.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Only a complete, single-chunk RIFF/WEBP file can skip the animation probe.
# Extended, truncated or unrecognised containers still use the full detection.
function Test-SimpleWebP([string]$Path) {
    if ([IO.Path]::GetExtension($Path) -ine '.webp') { return $false }
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $header = [byte[]]::new(20)
        if ($stream.Read($header, 0, 20) -ne 20) { return $false }
        $ascii = [Text.Encoding]::ASCII
        if ($ascii.GetString($header, 0, 4) -cne 'RIFF' -or
            $ascii.GetString($header, 8, 8) -cnotin 'WEBPVP8 ', 'WEBPVP8L') { return $false }
        $length = [long][BitConverter]::ToUInt32($header, 16)
        return $length -gt 0 -and [BitConverter]::ToUInt32($header, 4) -eq ($stream.Length - 8) -and
            ($length + ($length % 2) + 20) -eq $stream.Length
    } catch { return $false }
    finally { if ($stream) { $stream.Dispose() } }
}

function Get-SmartImageFormat {
    param(
        [Parameter(Mandatory = $true)][string]$MagickPath,
        [Parameter(Mandatory = $true)][string]$InputPath,
        [string]$FfprobePath
    )

    # 1. Fast probe via ffprobe to detect animated containers without loading all frames into RAM
    if ($FfprobePath -and -not (Test-SimpleWebP $InputPath)) {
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

function Convert-AnimatedImage {
    param(
        [Parameter(Mandatory = $true)][string]$InputPath,
        [Parameter(Mandatory = $true)][string]$OutputPath
    )

    $ffmpegPath = (Get-Command ffmpeg -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $ffprobePath = (Get-Command ffprobe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

    $convertOutput = @(& $ffmpegPath -nostdin -hide_banner -xerror -loglevel error -n `
        -i $InputPath -map '0:v:0' -an -c:v libx264 -pix_fmt yuv420p `
        -fps_mode vfr -movflags +faststart $OutputPath 2>&1)
    $convertExitCode = $LASTEXITCODE

    if ($convertExitCode -ne 0) {
        throw "FFmpeg animation conversion failed with exit code $convertExitCode. $($convertOutput -join [Environment]::NewLine)"
    }

    $probeOutput = @(& $ffprobePath -v error `
        -show_entries 'stream=codec_type' -show_entries 'format=duration' `
        -of json $OutputPath 2>&1)
    $probeExitCode = $LASTEXITCODE
    if ($probeExitCode -ne 0) {
        throw "Animated output probe failed with exit code $probeExitCode."
    }

    try {
        $probe = ($probeOutput -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw 'Animated output probe returned invalid JSON.'
    }

    $hasVideo = @($probe.streams | Where-Object { $_.codec_type -eq 'video' }).Count -gt 0
    $duration = 0.0
    $durationIsValid = [double]::TryParse(
        [string]$probe.format.duration,
        [Globalization.NumberStyles]::Float,
        [Globalization.CultureInfo]::InvariantCulture,
        [ref]$duration
    )
    if (-not $hasVideo -or -not $durationIsValid -or $duration -le 0) {
        throw 'Animated output validation did not find a positive-duration video stream.'
    }

    $decodeOutput = @(& $ffmpegPath -nostdin -hide_banner -xerror -v error -i $OutputPath -f null - 2>&1)
    $decodeExitCode = $LASTEXITCODE
    if ($decodeExitCode -ne 0) {
        throw "Animated output full-decode validation failed with exit code $decodeExitCode. $($decodeOutput -join [Environment]::NewLine)"
    }
}

function Invoke-ImageFile {
    param([string]$FilePath, [string]$MagickPath, [string]$FfprobePath, [Threading.SemaphoreSlim]$AnimationSlots)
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
        # Always validate a private output before the same-directory no-overwrite rename.
        $stage = [IO.Path]::Combine($dir, ('.encode-{0}.{1}' -f [guid]::NewGuid(), $ext))
        try {
            if ($format -eq 'MP4') {
                if ($AnimationSlots) { while (-not $AnimationSlots.Wait(100)) { } }
                try {
                    Write-Host "Converting animation: $FilePath" -ForegroundColor Cyan
                    Convert-AnimatedImage -InputPath $FilePath -OutputPath $stage
                } finally { if ($AnimationSlots) { [void]$AnimationSlots.Release() } }
            } else {
                Convert-StaticImage -MagickPath $MagickPath -InputPath $FilePath -OutputPath $stage -TargetFormat $format
            }
            [IO.File]::Move($stage, $dest)
        } finally {
            if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
        }
        [pscustomobject]@{ Source = $FilePath; OutputPath = $dest; Format = $format; Failure = $null }
    }
    catch {
        [pscustomobject]@{ Source = $FilePath; OutputPath = $null; Format = $null; Failure = $_.Exception.Message }
    }
}
