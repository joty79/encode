#Requires -Version 7.2
# Real FFmpeg/ffprobe files, outputs and queue state stay in an isolated temp folder.
$ErrorActionPreference = 'Stop'
$audio = Join-Path (Split-Path $PSScriptRoot -Parent) 'audio'
. "$audio\AudioQueue.ps1"
. "$audio\AudioBatch.ps1"
$work = Join-Path ([IO.Path]::GetTempPath()) "encode-audio-$([guid]::NewGuid().ToString('N'))"
$queue = Join-Path $work 'queue'
$queueFile = Join-Path $queue 'queue.txt'
$folder = Join-Path $work 'Ελληνικά [1] & space'
[void][IO.Directory]::CreateDirectory($folder)
[void][IO.Directory]::CreateDirectory($queue)
Write-Host "Artifacts: $work"
$count = 0

function Assert-AudioTest($Condition, [string]$Message) {
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:count++
    Write-Host "PASS: $Message"
}
function Invoke-AudioScript([string]$Name, [string[]]$Arguments, [int]$Expected = 0) {
    $out = & pwsh.exe -NoProfile -File "$audio\$Name.ps1" -QueueDirectory $queue @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne $Expected) { throw "$Name exit $code instead of $Expected. $out" }
    $out -join [Environment]::NewLine
}
function New-AudioFixture([string[]]$Arguments) {
    & ffmpeg -nostdin -hide_banner -loglevel error -n @Arguments
    if ($LASTEXITCODE) { throw "Fixture failed with exit $LASTEXITCODE" }
}
function Get-DecodedHash([string]$Path) {
    # Ogg/Opus stream IDs vary, even for the same encoded packets.
    $hash = & ffmpeg -hide_banner -loglevel error -xerror -nostdin -i $Path -map '0:a:0' -f hash -hash sha256 -
    if ($LASTEXITCODE -or $hash -notmatch '^SHA256=[0-9a-f]{64}$') { throw "Decode failed for $Path" }
    $hash
}

Assert-AudioTest ((Get-AudioSsdLimit 16) -eq 8 -and (Get-AudioSsdLimit 32) -eq 8) 'Auto allows at most eight jobs on a 16-thread or larger CPU'
Assert-AudioTest ((Get-AudioSsdLimit 1) -eq 1 -and (Get-AudioSsdLimit 7) -eq 3 -and (Get-AudioSsdLimit 8) -eq 4) 'Auto scales down on smaller CPUs'
& {
    # Local stubs keep the storage policy test independent of the test machine.
    function Get-CimInstance($ClassName, $Property, $Namespace, $OperationTimeoutSec, $ErrorAction) {
        if ($ClassName -eq 'MSFT_PhysicalDisk') {
            @{ DeviceId = 0; MediaType = 4 }
            @{ DeviceId = 1; MediaType = 3 }
        } elseif ($ClassName -eq 'MSFT_Partition') {
            @{ DiskNumber = 0; DriveLetter = 'D' }
            @{ DiskNumber = 1; DriveLetter = 'H' }
        } else { throw "Unexpected storage query $ClassName" }
    }
    $files = @(1..10 | ForEach-Object { @{ Path = "D:\$_.wav" } })
    Assert-AudioTest ((Get-AudioBatchLimit $files 0) -eq (Get-AudioSsdLimit)) 'Auto uses the CPU limit on SSD'
    Assert-AudioTest ((Get-AudioBatchLimit $files[0..1] 0) -eq [Math]::Min(2, (Get-AudioSsdLimit))) 'Auto cannot exceed the number of files'
    foreach ($path in 'H:\slow.wav', 'U:\unknown.wav', '\\server\share\network.wav') {
        $files[0].Path = $path
        Assert-AudioTest ((Get-AudioBatchLimit $files 0) -eq 1) "Mixed queue stays serial with $path"
    }
    Assert-AudioTest ((Get-AudioBatchLimit $files 1) -eq 1 -and (Get-AudioBatchLimit $files 4) -eq 4 -and
        (Get-AudioBatchLimit $files[0..1] 8) -eq 2) 'Manual limits preserve serial fallback, override Auto and respect file count'
}

$wav = Join-Path $folder "John's input.wav"
$wav2 = Join-Path $folder 'Second.wav'
New-AudioFixture @('-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=1','-ac','2',$wav)
[IO.File]::Copy($wav, $wav2)
$before = (Get-FileHash -LiteralPath $wav).Hash
foreach ($format in 'aac','mp3','ac3','flac','wav','opus') {
    $null = Invoke-AudioScript audio_encode @('-InputFile', $folder, '-Batch', '-Format', $format, '-Jobs', '8')
    $a = Join-Path $folder "encoded\John's input.$format"
    $b = Join-Path $folder "encoded\Second.$format"
    Assert-AudioTest ((Get-DecodedHash $a) -eq (Get-DecodedHash $b)) "Both $format outputs fully decode to identical PCM"
}
Assert-AudioTest ((Get-FileHash -LiteralPath $wav).Hash -eq $before) 'Original input bytes preserved'
$encoded = Join-Path $folder "encoded\John's input.aac"
$stamp = [IO.File]::GetLastWriteTimeUtc($encoded)
$null = Invoke-AudioScript audio_encode @('-InputFile', $wav, '-Batch', '-Format', 'aac') 1
Assert-AudioTest ([IO.File]::GetLastWriteTimeUtc($encoded) -eq $stamp) 'Existing output not replaced'
$serial = Join-Path $work 'serial.wav'
[IO.File]::Copy($wav, $serial)
$null = Invoke-AudioScript audio_encode @('-InputFile', $serial, '-Batch', '-Format', 'aac', '-Jobs', '1')
Assert-AudioTest ((Get-FileHash -LiteralPath "$work\encoded\serial.aac").Hash -eq (Get-FileHash -LiteralPath $encoded).Hash) 'Serial and parallel SHA256 match'

$mixed = Join-Path $work 'mixed'
[void][IO.Directory]::CreateDirectory($mixed)
$ok = Join-Path $mixed 'movie.mp4'
$silent = Join-Path $mixed 'silent.mp4'
$broken = Join-Path $mixed 'broken.mp4'
$missing = Join-Path $work 'not-here.mp4'
New-AudioFixture @('-f','lavfi','-i','testsrc2=size=128x72:duration=1','-c:v','libx264',$silent)
New-AudioFixture @('-i',$silent,'-i',$wav,'-c:v','copy','-c:a','aac',$ok)
[IO.File]::WriteAllText($broken, 'not a video')
$null = Invoke-AudioScript add_to_audio_queue @('-TargetPath', $ok)
$null = Invoke-AudioScript add_to_audio_queue @('-TargetPath', $mixed)
$null = Invoke-AudioScript add_to_audio_queue @('-TargetPath', $ok)
Assert-AudioTest (@(Get-AudioQueueItems $queueFile).Count -eq 1) 'Folder covers direct files only once'
Add-Content -LiteralPath $queueFile -Value $missing
[IO.File]::WriteAllText("$queue\add_errors.log", 'keep this')
$result = Invoke-AudioScript run_audio_queue @('-Batch','-Format','extract') 1
$left = @(Get-AudioQueueItems $queueFile)
Assert-AudioTest ($left.Count -eq 3 -and $broken -in $left -and $silent -in $left -and $missing -in $left) 'Failed folder members and missing entries retained individually for retry'
Assert-AudioTest ($result -match 'Probe failed' -and $result -match 'No audio stream') 'Probe errors remain distinct from absent audio'
Assert-AudioTest ([IO.File]::Exists("$mixed\encoded\movie.aac") -and [IO.File]::Exists("$queue\add_errors.log")) 'Valid stream copy and add-error log preserved'
foreach ($file in $left) { [IO.File]::Copy($ok, $file, $true) }
$null = Invoke-AudioScript run_audio_queue @('-Batch','-Format','extract','-Jobs','2')
Assert-AudioTest (-not [IO.File]::Exists($queueFile)) 'Clean retry clears only the completed queue'

$collision = Join-Path $work 'collision'
[void][IO.Directory]::CreateDirectory($collision)
[IO.File]::Copy($ok, "$collision\same.mp4")
[IO.File]::Copy($wav, "$collision\same.wav")
$result = Invoke-AudioScript audio_encode @('-InputFile', $collision, '-Batch','-Format','aac','-Jobs','4') 1
Assert-AudioTest ($result -match 'Several inputs' -and -not [IO.File]::Exists("$collision\encoded\same.aac")) 'No winner chosen when names collide'
Set-AudioQueueItems $queueFile @($ok, $wav, $wav2)
Update-AudioQueue $queueFile @($ok,$wav) @($wav)
Assert-AudioTest (((Get-AudioQueueItems $queueFile) -join '|') -ceq "$wav|$wav2") 'A concurrent addition survives partial success'
$refused = $false
try { Update-AudioQueue $queueFile @($ok) @() } catch { $refused = $true }
Assert-AudioTest ($refused -and (Get-AudioQueueItems $queueFile).Count -eq 2) 'Conflicting manual queue edit refused'
$fake = @{ Path = $wav; Info = @{ SampleRate = 48000 }; Output = "$work\encoded\failed.aac"; Success = $false; Error = '' }
$tools = @{ Encoder = (Get-Command ffprobe.exe).Source; Probe = (Get-Command ffprobe.exe).Source }
Invoke-AudioBatchPhase @($fake) Encode $tools aac 1
Assert-AudioTest ($fake.Error -match 'Encode failed' -and -not $fake.Success -and -not [IO.File]::Exists($fake.Output)) 'A native conversion failure cannot publish an output'
$tools = @{ Encoder = (Get-Command ffmpeg.exe).Source; Probe = (Get-Command ffmpeg.exe).Source }
$fake.Error = ''
Invoke-AudioBatchPhase @($fake) Encode $tools aac 1
Assert-AudioTest ($fake.Error -match 'Verify failed' -and -not $fake.Success -and -not [IO.File]::Exists($fake.Output)) 'A failed verification cannot publish a stage'
Assert-AudioTest (-not @(Get-ChildItem -LiteralPath $work -Recurse -File -Force -Filter '*.partial.*').Count) 'No partial files left behind'
Write-Host "PASS: $count audio tests"
