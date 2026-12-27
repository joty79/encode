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
    # The first stream shown in the menu controls the default for the whole queue.
    $scan = [IO.Directory]::CreateDirectory((Join-Path $work 'order [1]')).FullName
    foreach ($name in 'A.wav', 'b.mkv', 'Z.MP4', 'a.MkV', 'A.txt', 'hidden.mp4') {
        [IO.File]::WriteAllText((Join-Path $scan $name), 'fixture')
    }
    [IO.File]::SetAttributes((Join-Path $scan 'hidden.mp4'), [IO.FileAttributes]::Hidden)
    [void][IO.Directory]::CreateDirectory((Join-Path $scan 'folder.mp4'))
    $ext = @('.mp4', '.mkv', '.wav')
    $direct = Join-Path $scan 'A.wav'
    $ordered = @(Get-AudioBatchInputs @($scan, $direct) $ext)
    $names = @(foreach ($entry in $ordered) { [IO.Path]::GetFileName($entry.Path) })
    Assert-AudioTest (($names -join ',') -ceq 'Z.MP4,a.MkV,b.mkv,A.wav') 'Folder discovery preserves video-first, extension and name order and skips hidden, duplicate and unsupported entries'
    Push-Location -LiteralPath $scan
    try {
        $relative = @(Get-AudioBatchInputs @('A.wav', 'hidden.mp4', 'missing.wav') $ext)
        Assert-AudioTest ($relative.Count -eq 3 -and $relative[0].Path -eq $direct -and $relative[0].Size -eq 7 -and
            $relative[1].Error -and $relative[2].Error) 'Relative inputs use the current PowerShell folder and hidden or missing paths stay in the retry list'
    } finally { Pop-Location }
    $explicit = @(Get-AudioBatchInputs @($direct, $scan) $ext)
    Assert-AudioTest ($explicit.Count -eq 4 -and $explicit[0].Path -eq $direct) 'Direct entries keep their queue position before a later folder'
}
& {
    # Local stubs keep the storage policy test independent of the test machine.
    function Get-CimInstance($ClassName, $Property, $Namespace, $OperationTimeoutSec, $ErrorAction) {
        if ($ClassName -eq 'MSFT_PhysicalDisk') {
            @{ DeviceId = 0; MediaType = 4 }
            @{ DeviceId = 1; MediaType = 3 }
        } elseif ($ClassName -eq 'MSFT_Partition') {
            @{ DiskNumber = 0; DriveLetter = 'D' }
            @{ DiskNumber = 1; DriveLetter = 'H' }
            @{ DiskNumber = 1; DriveLetter = 'I' }
        } else { throw "Unexpected storage query $ClassName" }
    }
    $files = @(1..10 | ForEach-Object { @{ Path = "D:\$_.wav" } })
    Assert-AudioTest ((Get-AudioBatchLimit $files 0) -eq (Get-AudioSsdLimit)) 'Auto uses the CPU limit on SSD'
    Assert-AudioTest ((Get-AudioBatchLimit $files[0..1] 0) -eq [Math]::Min(2, (Get-AudioSsdLimit))) 'Auto cannot exceed the number of files'
    foreach ($path in 'H:\slow.wav', 'U:\unknown.wav', '\\server\share\network.wav') {
        $files[0].Path = $path
        Assert-AudioTest ((Get-AudioBatchLimit $files 0) -eq (Get-AudioSsdLimit)) "SSD remains available alongside $path"
    }
    $files[0].Path = 'H:\first.wav'
    $files[1].Path = 'I:\second.wav'
    $files[2].Path = '\\server\share\network.wav'
    $files[3].Path = 'U:\unknown.wav'
    Assert-AudioTest ((Get-AudioBatchLimit $files[0..1] 0) -eq 1) 'HDD partitions share one slot'
    Assert-AudioTest ((Get-AudioBatchLimit $files[2..3] 0) -eq 1) 'Unknown drives and network share one slot'
    $null = Get-AudioBatchLimit $files 0
    $workQueue = New-AudioWorkQueue $files
    Assert-AudioTest ($workQueue.Ready.Count -eq 8 -and $workQueue.Waiting.Count -eq 2) 'Slow disks do not block SSD inputs'
    $head = $workQueue.Ready.First.Value
    $workQueue.Ready.RemoveFirst()
    Assert-AudioTest ($head.Path -eq '\\server\share\network.wav') 'Slow queues get a head start'
    $head = $workQueue.Ready.First.Value
    $workQueue.Ready.RemoveFirst()
    Complete-AudioSlot $workQueue $head
    Assert-AudioTest ($workQueue.Ready.First.Value.Path -eq 'I:\second.wav') 'Next HDD item released before other SSD work'
    Assert-AudioTest ((Get-AudioBatchLimit $files 1) -eq 1 -and (Get-AudioBatchLimit $files 4) -eq 4 -and
        (Get-AudioBatchLimit $files[0..1] 8) -eq 2) 'Manual limits preserve serial fallback, override Auto and respect file count'
    Assert-AudioTest ((New-AudioWorkQueue $files).Ready.Count -eq 10) 'Explicit job limit clears disk restrictions'
}
& {
    $items = @(
        @{ Path = 'short'; Info = @{ Duration = '2.7' } }
        @{ Path = 'disk1'; Info = @{ Duration = '3' }; SerialDisk = 'hdd' }
        @{ Path = 'missing'; Info = @{ Duration = $null } }
        @{ Path = 'long1'; Info = @{ Duration = '12.8' } }
        @{ Path = 'disk2'; Info = @{ Duration = '120' }; SerialDisk = 'hdd' }
        @{ Path = 'long2'; Info = @{ Duration = '12.8000' } }
        @{ Path = 'unknown'; Info = @{ Duration = 'N/A' } }
    )
    $workQueue = New-AudioWorkQueue $items -LongFirst
    $sequence = @(foreach ($entry in $workQueue.Ready) { $entry.Path })
    Assert-AudioTest (($sequence -join ',') -ceq 'disk1,long1,long2,short,missing,unknown' -and
        $workQueue.Waiting.hdd.Peek().Path -eq 'disk2') 'Parallel dispatch uses numeric duration, preserves ties, and keeps each slow disk in order'
    Assert-AudioTest (($items.Path -join ',') -ceq 'short,disk1,missing,long1,disk2,long2,unknown') 'Scheduling leaves retry order intact'

    # Record dispatches without creating native processes or files.
    $started = [Collections.Generic.List[string]]::new()
    function Start-AudioChild($Item) { $started.Add($Item.Path); throw 'Test dispatch only' }
    $parallel = $items[0,2,3,5]
    $fifo = 'short,missing,long1,long2'
    $cases = @('Probe', 'aac', 2, $fifo),
             @('Encode', 'aac', 1, $fifo),
             @('Encode', 'extract', 2, $fifo),
             @('Encode', 'aac', 4, $fifo),
             @('Encode', 'aac', 2, 'long1,long2,short,missing')
    foreach ($case in $cases) {
        $started.Clear()
        Invoke-AudioBatchPhase $parallel $case[0] @{} $case[1] $case[2]
        Assert-AudioTest (($started -join ',') -ceq $case[3]) "Dispatch order for $($case[0]) $($case[1]) at limit $($case[2])"
    }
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
# A default stereo track must not replace the first (mono) track shown in the menu.
$multi = Join-Path $work 'multi.mkv'
New-AudioFixture @('-f','lavfi','-i','sine=f=430:r=44100:d=2','-f','lavfi','-i','sine=f=910:r=48000:d=2',
    '-map','0:a','-map','1:a','-c:a','pcm_s16le','-ac:a:1','2','-disposition:a:0','0','-disposition:a:1','default',$multi)
$mono = Join-Path $work 'mono.wav'
New-AudioFixture @('-i',$multi,'-map','0:a:0','-c:a','copy',$mono)
foreach ($format in 'aac','opus') {
    foreach ($inputPath in $multi,$mono) {
        $null = Invoke-AudioScript audio_encode @('-InputFile', $inputPath, '-Batch', '-Format', $format, '-Jobs', '1')
    }
    Assert-AudioTest ((Get-DecodedHash "$work\encoded\multi.$format") -eq (Get-DecodedHash "$work\encoded\mono.$format")) "First 44.1 kHz track is used for $format"
}
$opusRate = & ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of csv=p=0 "$work\encoded\mono.opus"
Assert-AudioTest ($LASTEXITCODE -eq 0 -and $opusRate -eq '48000') '44.1 kHz source converts to playable Opus at 48 kHz'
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
$fake = @{ Path = $wav; Info = @{ Index = 0; SampleRate = 48000 }; Output = "$work\encoded\failed.aac"; Success = $false; Error = '' }
$tools = @{ Encoder = (Get-Command ffprobe.exe).Source; Probe = (Get-Command ffprobe.exe).Source }
Invoke-AudioBatchPhase @($fake) Encode $tools aac 1
Assert-AudioTest ($fake.Error -match 'Encode failed' -and -not $fake.Success -and -not [IO.File]::Exists($fake.Output)) 'A native conversion failure cannot publish an output'
$tools = @{ Encoder = (Get-Command ffmpeg.exe).Source; Probe = (Get-Command ffmpeg.exe).Source }
$fake.Error = ''
Invoke-AudioBatchPhase @($fake) Encode $tools aac 1
Assert-AudioTest ($fake.Error -match 'Verify failed' -and -not $fake.Success -and -not [IO.File]::Exists($fake.Output)) 'A failed verification cannot publish a stage'
Assert-AudioTest (-not @(Get-ChildItem -LiteralPath $work -Recurse -File -Force -Filter '*.partial.*').Count) 'No partial files left behind'
Write-Host "PASS: $count audio tests"
