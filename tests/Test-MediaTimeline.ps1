[CmdletBinding()]
param()

# Timeline-gap detection shared by Repair-Video and Repair-DamagedVideo (Video\lib\MediaTimeline.ps1).
# Kept from the retired Verify-VideoIntegrity suite on 2026-11-12.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$ffmpeg = (Get-Command ffmpeg -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$ffprobe = (Get-Command ffprobe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
. (Join-Path $repoRoot 'Video\lib\MediaTimeline.ps1')
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("encode-timeline-tests-{0}" -f [guid]::NewGuid())
$assertionCount = 0

function Assert-Condition {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
    $script:assertionCount++
}

[void][IO.Directory]::CreateDirectory($tempRoot)
try {
    $gapped = Join-Path $tempRoot 'stretched duration.mp4'
    & $ffmpeg -hide_banner -loglevel error -n -f lavfi `
        -i 'testsrc2=size=160x90:rate=25:duration=1' -f lavfi `
        -i 'sine=frequency=440:sample_rate=48000:duration=1' `
        -vf "setpts='PTS+2/TB*gte(T,0.5)'" -af "asetpts='PTS+2/TB*gte(T,0.5)'" `
        -fps_mode vfr -c:v libx264 -bf 0 -c:a aac $gapped
    if ($LASTEXITCODE -ne 0) { throw 'Stretched-duration fixture creation failed.' }
    $gappedProbe = & $ffprobe -v error -select_streams v:0 -show_entries packet=duration_time -of json $gapped | Out-String
    if ($LASTEXITCODE -ne 0) { throw 'Stretched-duration fixture probe failed.' }
    $stretchedPackets = @(($gappedProbe | ConvertFrom-Json).packets | Where-Object { [double]$_.duration_time -gt 1.5 })
    Assert-Condition ($stretchedPackets.Count -gt 0) 'Fixture must contain inflated packet duration which conceals a gap from packet-end checks.'

    $timing = Get-MediaTimelineReport -Ffprobe $ffprobe -InputPath $gapped
    $videoTiming = $timing.Streams | Where-Object { $_.Type -eq 'video' }
    $audioTiming = $timing.Streams | Where-Object { $_.Type -eq 'audio' }
    Assert-Condition ($videoTiming.GapCount -eq 1 -and [Math]::Abs($videoTiming.GapExcessSeconds - 2.0) -lt 0.01) 'Video must report the two-second presentation gap despite inflated duration.'
    Assert-Condition ($audioTiming.GapCount -eq 1 -and $audioTiming.GapExcessSeconds -gt 1.9) 'Audio gaps must also be detected independently of declared packet duration.'

    $repairScript = Join-Path $repoRoot 'Video\Repair-DamagedVideo.ps1'
    $currentShell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $repairDiagnostic = & $currentShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $repairScript -Path $gapped -DetectOnly 2>&1 | Out-String
    Assert-Condition ($LASTEXITCODE -eq 3 -and $repairDiagnostic -match 'TIMELINE REVIEW REQUIRED') 'Repair detection must not call a packet-clean but gapped file healthy.'

    Write-Host "PASS: $assertionCount assertions validated media timeline gap detection."
}
finally {
    if (Test-Path -LiteralPath $tempRoot -PathType Container) {
        $resolvedTempRoot = (Resolve-Path -LiteralPath $tempRoot).Path
        $allowedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
        if ($resolvedTempRoot -ne [IO.Path]::GetFullPath($tempRoot) -or -not $resolvedTempRoot.StartsWith($allowedParent, [StringComparison]::OrdinalIgnoreCase) -or
            (Split-Path -Leaf $resolvedTempRoot) -notlike 'encode-timeline-tests-*') { throw 'Unsafe test cleanup path.' }
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force
    }
}
