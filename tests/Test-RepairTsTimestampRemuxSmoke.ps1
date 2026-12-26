[CmdletBinding()]
param(
    [Parameter()]
    [string]$PowerShellPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ffmpegPath = (Get-Command -Name 'ffmpeg' -ErrorAction Stop).Source
$pwshPath = if ($PowerShellPath) {
    (Get-Item -LiteralPath $PowerShellPath -ErrorAction Stop).FullName
} else {
    (Get-Command -Name 'pwsh' -ErrorAction Stop).Source
}
$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$repairScript = Join-Path -Path $repoRoot -ChildPath 'Video\Repair-TsTimestampRemux.ps1'

$systemTempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$smokeRoot = Join-Path -Path $systemTempRoot -ChildPath ('encode-ts-smoke-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $smokeRoot | Out-Null

try {
    $keepInput = Join-Path -Path $smokeRoot -ChildPath 'keep.ts'
    $deleteInput = Join-Path -Path $smokeRoot -ChildPath 'delete.ts'

    & $ffmpegPath @(
        '-hide_banner',
        '-loglevel', 'error',
        '-y',
        '-f', 'lavfi',
        '-i', 'testsrc2=size=160x90:rate=25',
        '-f', 'lavfi',
        '-i', 'sine=frequency=1000:sample_rate=48000',
        '-t', '1',
        '-c:v', 'libx264',
        '-pix_fmt', 'yuv420p',
        '-c:a', 'aac',
        '-f', 'mpegts',
        $keepInput
    )
    $fixtureExitCode = $LASTEXITCODE
    if ($fixtureExitCode -ne 0) {
        throw "Fixture creation failed with exit code $fixtureExitCode."
    }
    Copy-Item -LiteralPath $keepInput -Destination $deleteInput

    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $keepInput -SkipInputAnalysis
    $keepExitCode = $LASTEXITCODE
    $keepOutput = Join-Path -Path $smokeRoot -ChildPath '_TS_FIXED_MP4\keep.mp4'
    if ($keepExitCode -ne 0) {
        throw "Default keep smoke failed with exit code $keepExitCode."
    }
    if (-not (Test-Path -LiteralPath $keepInput)) {
        throw 'Default keep smoke deleted the source.'
    }
    if (-not (Test-Path -LiteralPath $keepOutput)) {
        throw 'Default keep smoke did not create output.'
    }

    $existingOutputHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $keepOutput).Hash
    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $keepInput -SkipInputAnalysis
    $collisionExitCode = $LASTEXITCODE
    if ($collisionExitCode -eq 0) {
        throw 'Existing default output was not rejected.'
    }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $keepOutput).Hash -ne $existingOutputHash) {
        throw 'Existing default output changed after collision rejection.'
    }
    if (-not (Test-Path -LiteralPath $keepInput)) {
        throw 'Collision rejection changed the source.'
    }

    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $deleteInput -SkipInputAnalysis -DeleteSource
    $deleteExitCode = $LASTEXITCODE
    $deleteOutput = Join-Path -Path $smokeRoot -ChildPath '_TS_FIXED_MP4\delete.mp4'
    if ($deleteExitCode -ne 0) {
        throw "Explicit delete smoke failed with exit code $deleteExitCode."
    }
    if (Test-Path -LiteralPath $deleteInput) {
        throw 'Explicit clean delete smoke preserved the source unexpectedly.'
    }
    if (-not (Test-Path -LiteralPath $deleteOutput)) {
        throw 'Explicit delete smoke did not create output.'
    }

    $invalidInput = Join-Path -Path $smokeRoot -ChildPath 'invalid.ts'
    [IO.File]::WriteAllText($invalidInput, 'not media')
    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $invalidInput -SkipInputAnalysis
    $invalidExitCode = $LASTEXITCODE
    if ($invalidExitCode -eq 0) {
        throw 'Invalid TS input returned success.'
    }
    if (-not (Test-Path -LiteralPath $invalidInput)) {
        throw 'Invalid TS input was not preserved.'
    }
    if (Test-Path -LiteralPath (Join-Path $smokeRoot '_TS_FIXED_MP4\invalid.mp4')) {
        throw 'Invalid TS input left a partial MP4.'
    }
    if (@(Get-ChildItem -LiteralPath (Join-Path $smokeRoot '_TS_FIXED_MP4') -Filter 'invalid.*.stage.mkv' -File -ErrorAction SilentlyContinue).Count -gt 0) {
        throw 'Invalid TS input left a temporary MKV.'
    }

    $batchRoot = Join-Path -Path $smokeRoot -ChildPath 'batch'
    New-Item -ItemType Directory -Path $batchRoot | Out-Null
    Copy-Item -LiteralPath $keepInput -Destination (Join-Path $batchRoot 'one.ts')
    Copy-Item -LiteralPath $keepInput -Destination (Join-Path $batchRoot 'two.ts')
    $cleanScanOutput = @(& $pwshPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $repairScript -Path $batchRoot -AnalyzeOnly -MoveProblemFiles -ScanWorkers 4 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw 'Clean folder analyze-and-move smoke failed.'
    }
    $cleanScanText = $cleanScanOutput -join [Environment]::NewLine
    $oneStatusIndex = $cleanScanText.IndexOf('[1/2] one.ts — OK', [StringComparison]::Ordinal)
    $twoStatusIndex = $cleanScanText.IndexOf('[2/2] two.ts — OK', [StringComparison]::Ordinal)
    if ($oneStatusIndex -lt 0 -or $twoStatusIndex -le $oneStatusIndex) {
        throw 'Parallel clean folder results were not printed in deterministic file order.'
    }
    if (Test-Path -LiteralPath (Join-Path $batchRoot '_TS_TIMESTAMP_PROBLEMS')) {
        throw 'Clean folder scan created a problem folder unexpectedly.'
    }

    $failureRoot = Join-Path -Path $smokeRoot -ChildPath 'failure-isolation'
    New-Item -ItemType Directory -Path $failureRoot | Out-Null
    Copy-Item -LiteralPath $keepInput -Destination (Join-Path $failureRoot 'a-clean.ts')
    [IO.File]::WriteAllText((Join-Path $failureRoot 'b-invalid.ts'), 'not media')
    Copy-Item -LiteralPath $keepInput -Destination (Join-Path $failureRoot 'c-clean.ts')
    $failureScanOutput = @(& $pwshPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $repairScript -Path $failureRoot -AnalyzeOnly -ScanWorkers 4 2>&1)
    if ($LASTEXITCODE -eq 0) {
        throw 'Mixed valid/invalid parallel folder scan returned success.'
    }
    $failureScanText = $failureScanOutput -join [Environment]::NewLine
    $firstCleanIndex = $failureScanText.IndexOf('[1/3] a-clean.ts — OK', [StringComparison]::Ordinal)
    $failedFileIndex = $failureScanText.IndexOf('[2/3] b-invalid.ts — SCAN FAILED', [StringComparison]::Ordinal)
    $lastCleanIndex = $failureScanText.IndexOf('[3/3] c-clean.ts — OK', [StringComparison]::Ordinal)
    if ($firstCleanIndex -lt 0 -or $failedFileIndex -le $firstCleanIndex -or $lastCleanIndex -le $failedFileIndex) {
        throw 'Parallel folder failure isolation or deterministic result order failed.'
    }

    $mixed = @(& $pwshPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $repairScript -Path $failureRoot -RemuxWorkers 2 2>&1)
    $mixedExit = $LASTEXITCODE
    $mixedText = $mixed -join [Environment]::NewLine
    if ($mixedExit -eq 0 -or $mixedText -notmatch 'Remux workers: 2' -or $mixedText -notmatch 'Failures: 1' -or
        $mixedText -notmatch '(?s)\[1/3\].*?a-clean\.mp4.*?\[2/3\].*?FAILED: .*?b-invalid\.ts.*?\[3/3\].*?c-clean\.mp4') {
        throw "Mixed folder repair did not isolate and report its failed file in order. $mixedText"
    }
    if (@(Get-ChildItem -LiteralPath $failureRoot -File -Filter '*.ts').Count -ne 3 -or
        @(Get-ChildItem -LiteralPath (Join-Path $failureRoot '_TS_FIXED_MP4') -File).Count -ne 2) {
        throw 'Mixed folder repair must retain three sources and publish only the two successful MP4 files.'
    }

    $problemRoot = Join-Path -Path $smokeRoot -ChildPath 'problem-scan'
    New-Item -ItemType Directory -Path $problemRoot | Out-Null
    $problemPart = Join-Path $problemRoot 'part.ts'
    $problemInput = Join-Path $problemRoot 'bad.ts'
    & $ffmpegPath @(
        '-hide_banner', '-loglevel', 'error', '-y',
        '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=25',
        '-t', '1', '-c:v', 'libx264', '-an', '-f', 'mpegts', $problemPart
    )
    if ($LASTEXITCODE -ne 0) {
        throw 'Timestamp-problem fixture creation failed.'
    }
    $partBytes = [IO.File]::ReadAllBytes($problemPart)
    $problemBytes = New-Object byte[] ($partBytes.Length * 2)
    [Array]::Copy($partBytes, 0, $problemBytes, 0, $partBytes.Length)
    [Array]::Copy($partBytes, 0, $problemBytes, $partBytes.Length, $partBytes.Length)
    [IO.File]::WriteAllBytes($problemInput, $problemBytes)
    Remove-Item -LiteralPath $problemPart -Force
    $problemFolder = Join-Path $problemRoot '_TS_TIMESTAMP_PROBLEMS'
    New-Item -ItemType Directory -Path $problemFolder | Out-Null
    $existingProblem = Join-Path $problemFolder 'bad.ts'
    $problemSentinel = [byte[]](9, 8, 7, 6)
    [IO.File]::WriteAllBytes($existingProblem, $problemSentinel)
    $problemScanOutput = @(& $pwshPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $repairScript -Path $problemRoot -AnalyzeOnly -MoveProblemFiles -ScanWorkers 4 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw 'Timestamp-problem folder scan failed.'
    }
    $problemScanText = $problemScanOutput -join [Environment]::NewLine
    $problemStatusIndex = $problemScanText.IndexOf('[1/1] bad.ts — PROBLEM', [StringComparison]::Ordinal)
    $problemMoveIndex = $problemScanText.IndexOf('Moved problem file ->', [StringComparison]::Ordinal)
    if ($problemStatusIndex -lt 0 -or $problemMoveIndex -le $problemStatusIndex) {
        throw 'Problem file moved before its completed classification was reported.'
    }
    if (Test-Path -LiteralPath $problemInput) {
        throw 'Detected timestamp-problem file was not moved.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $problemFolder 'bad_1.ts'))) {
        throw 'Problem-file destination collision did not create a unique name.'
    }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($existingProblem)) -ne
        [Convert]::ToBase64String($problemSentinel)) {
        throw 'Existing problem-folder file changed during collision handling.'
    }

    # The repeated TS section resets the video timestamps. Repair the same
    # damaged payload alongside a healthy sibling and compare with serial.
    $resetFolder = Join-Path $smokeRoot 'timestamp-reset'
    [void][IO.Directory]::CreateDirectory($resetFolder)
    $resetSource = Join-Path $resetFolder 'reset.ts'
    [IO.File]::WriteAllBytes($resetSource, $problemBytes)
    $resetHash = (Get-FileHash -LiteralPath $resetSource).Hash
    Copy-Item -LiteralPath $keepInput -Destination (Join-Path $resetFolder 'clean.ts')
    foreach ($workers in 1, 2) {
        $repairLog = @(& $pwshPath -NoLogo -NoProfile -File $repairScript -Path $resetFolder -RemuxWorkers $workers -OutputFolderName "fixed-$workers" 2>&1)
        if ($LASTEXITCODE -ne 0 -or [regex]::Matches(($repairLog -join ' '), 'output has no backwards').Count -ne 2) {
            throw "Repair of synthetic video timestamp reset failed with $workers workers. $repairLog"
        }
        $digest = (Get-FileHash -LiteralPath (Join-Path $resetFolder "fixed-$workers\reset.mp4")).Hash
        if ($workers -eq 1) { $serialDigest = $digest }
        if ($digest -ne $serialDigest -or $resetHash -ne (Get-FileHash -LiteralPath $resetSource).Hash) {
            throw 'The timestamp-reset output differed or the input changed.'
        }
    }

    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $batchRoot -SkipInputAnalysis
    if ($LASTEXITCODE -ne 0) {
        throw 'Folder repair smoke failed.'
    }
    foreach ($batchName in 'one', 'two') {
        if (-not (Test-Path -LiteralPath (Join-Path $batchRoot "$batchName.ts"))) {
            throw "Folder repair did not preserve $batchName.ts."
        }
        if (-not (Test-Path -LiteralPath (Join-Path $batchRoot "_TS_FIXED_MP4\$batchName.mp4"))) {
            throw "Folder repair did not create $batchName.mp4."
        }
    }
    $serial = @(& $pwshPath -NoLogo -NoProfile -File $repairScript -Path $batchRoot -SkipInputAnalysis -OutputFolderName 'serial' -RemuxWorkers 1 2>&1)
    if ($LASTEXITCODE -ne 0 -or ($serial -join ' ') -notmatch 'Remux workers: 1') { throw 'Serial rollback failed.' }
    foreach ($batchName in 'one', 'two') {
        $autoHash = (Get-FileHash -LiteralPath (Join-Path $batchRoot "_TS_FIXED_MP4\$batchName.mp4")).Hash
        $serialHash = (Get-FileHash -LiteralPath (Join-Path $batchRoot "serial\$batchName.mp4")).Hash
        if ($autoHash -ne $serialHash) { throw 'Automatic remux differs from serial output.' }
    }

    & $pwshPath -NoLogo -NoProfile -File $repairScript -Path $keepInput -DeleteSource -NoVerify
    $blockedExitCode = $LASTEXITCODE
    if ($blockedExitCode -eq 0) {
        throw 'DeleteSource plus NoVerify was not rejected.'
    }
    if (-not (Test-Path -LiteralPath $keepInput)) {
        throw 'Rejected unsafe invocation changed the source.'
    }

    Write-Host 'PASS: TS remux source-preservation smoke test.' -ForegroundColor Green
}
finally {
    $resolvedSmokeRoot = [IO.Path]::GetFullPath($smokeRoot)
    $expectedPrefix = Join-Path -Path $systemTempRoot -ChildPath 'encode-ts-smoke-'
    if ((Test-Path -LiteralPath $resolvedSmokeRoot) -and $resolvedSmokeRoot.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolvedSmokeRoot -Recurse -Force
    }
}
