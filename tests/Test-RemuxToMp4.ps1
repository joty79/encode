#Requires -Version 7.2
# Remux to MP4 (Video\Remux-ToMp4.ps1): the playback remux (FFmpeg) on real fixtures, consent in plain mode, rendered
# frames of every screen at several sizes, and, when the published Avidemux build is installed, the verified engine
# (plan for H.264 TS, refusal for MKV) through the async API. Virtual evidence for the UI; not Windows Terminal proof.
[CmdletBinding()]
param(
    [string]$OutputDirectory = (Join-Path ([IO.Path]::GetTempPath()) ('encode-remux-tests-' + [guid]::NewGuid().ToString('N'))),
    [switch]$SkipInstalledEngine
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$script = Join-Path $root 'Video\Remux-ToMp4.ps1'
. (Join-Path $root 'Video\lib\RemuxPlayback.ps1')
. (Join-Path $root 'Video\lib\RemuxEngine.ps1')
Import-Module (Join-Path $root 'Video\lib\ClaudeTui.psm1') -Force
$script:Passed = 0
function Assert-That($Condition, [string]$Message) { if (-not $Condition) { throw "ASSERT: $Message" }; $script:Passed++; Write-Host "PASS: $Message" }
function Invoke-Fixture([string[]]$Arguments) { & ffmpeg -hide_banner -loglevel error -nostdin -n @Arguments; if ($LASTEXITCODE -ne 0) { throw "Fixture FFmpeg exit $LASTEXITCODE" } }
$privatePaths = @('-InstalledDir', (Join-Path $OutputDirectory 'uninstalled'), '-RuntimeRoot', (Join-Path $OutputDirectory 'runtime'),
    '-RecordStore', (Join-Path $OutputDirectory 'fixture.ini'), '-BuildsJson', (Join-Path $OutputDirectory 'fixture.json'))
function Invoke-Remux([string[]]$Arguments) { $o = & pwsh -NoProfile -File $script @privatePaths @Arguments 2>&1; @{ Code = $LASTEXITCODE; Text = ($o | Out-String) } }
function Get-Plain([string]$Line) { $Line -replace "`e\[[0-9;?]*[A-Za-z]", '' -replace "`e\][^\a]*\a", '' }
$ff = (Get-Command ffmpeg).Source; $fp = (Get-Command ffprobe).Source

New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
# Use only a synthetic payload for the inventory tests, including exclusions.
$payload = Join-Path $OutputDirectory 'fixture'
$subdir = [IO.Directory]::CreateDirectory((Join-Path $payload 'Sub')).FullName
$settingsDir = [IO.Directory]::CreateDirectory((Join-Path $payload 'settings')).FullName
foreach ($number in 0..15) {
    [IO.File]::WriteAllText((Join-Path $subdir "δοκιμή [$number].dat"), "payload $number")
}
[IO.File]::WriteAllText((Join-Path $settingsDir 'skip.txt'), 'excluded')
[IO.File]::WriteAllText((Join-Path $payload 'runtime-manifest.json'), '{}')
$serial = Get-RemuxInventory $payload 1
$parallel = Get-RemuxInventory $payload 4
Assert-That ($parallel.Count -eq 16 -and (Test-RemuxInventoryEqual $serial $parallel)) 'Every payload digest matches serial mode and exclusions are preserved'
Assert-That ((Get-RemuxInventoryDigest $serial) -ceq (Get-RemuxInventoryDigest $parallel)) 'Hash completion order does not affect the published build digest'
$one = Join-Path $subdir 'δοκιμή [0].dat'
$mtime = [IO.File]::GetLastWriteTimeUtc($one)
[IO.File]::WriteAllText($one, 'payload X')
[IO.File]::SetLastWriteTimeUtc($one, $mtime)
Assert-That (-not (Test-RemuxInventoryEqual $serial (Get-RemuxInventory $payload 4))) 'A same-size change with matching timestamp invalidates the inventory'
$exclusive = [IO.File]::Open($one, 'Open', 'Read', 'None')
try {
    $rejected = $false
    try { $null = Get-RemuxInventory $payload 4 2>$null } catch { $rejected = $true }
    Assert-That $rejected 'An unreadable file must fail the inventory'
} finally { $exclusive.Dispose() }

Write-Host "Artifacts: $OutputDirectory"
$srt = Join-Path $OutputDirectory 'c.srt'; "1`n00:00:00,000 --> 00:00:01,000`nHi" | Set-Content $srt
$mkv = Join-Path $OutputDirectory 'multi track [1] & ''x''.mkv'
Invoke-Fixture @('-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=25:duration=3', '-f', 'lavfi', '-i', 'sine=f=440:duration=3', '-i', $srt,
    '-map', '0:v', '-map', '1:a', '-map', '1:a', '-map', '2:s', '-c:v', 'libx264', '-bf', '2', '-c:a:0', 'aac', '-c:a:1', 'pcm_s16le', '-c:s', 'ass',
    '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=ell', $mkv)
$ts = Join-Path $OutputDirectory 'plain.ts'
Invoke-Fixture @('-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=25:duration=3', '-f', 'lavfi', '-i', 'sine=f=440:duration=3', '-c:v', 'libx264', '-bf', '2', '-c:a', 'aac', '-f', 'mpegts', $ts)
$wmv = Join-Path $OutputDirectory 'old.wmv'
Invoke-Fixture @('-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=25:duration=2', '-c:v', 'wmv2', $wmv)

# ---- playback plan -------------------------------------------------------------------------------------------
$plan = Get-PlaybackPlan $fp $mkv
$probe = Start-PlaybackProcess $fp (Get-MediaInfoProbeArguments $mkv)
try {
    do {
        $result = Receive-PlaybackProbe $probe
        if (-not $result) { Start-Sleep -Milliseconds 10 }
    } until ($result)
    # A bad executable here would fail if planning tried to read the input twice.
    $asyncPlan = Get-PlaybackPlan 'unused' $mkv -Probe $result
    Assert-That ($asyncPlan.Ok -and $asyncPlan.Target -eq $plan.Target -and
        ($asyncPlan.Streams.Action -join ',') -eq ($plan.Streams.Action -join ',') -and
        ($asyncPlan.Streams.Detail -join ',') -ceq ($plan.Streams.Detail -join ',')) 'One asynchronous probe gives the same plan and track details'
    $snapshot = [IO.FileInfo]::new((Join-Path $OutputDirectory 'changing.mkv'))
    [IO.File]::Copy($mkv, $snapshot.FullName)
    $snapshot.Refresh()
    [IO.File]::AppendAllText($snapshot.FullName, 'changed')
    $stale = Get-PlaybackPlan 'unused' $snapshot -Probe $result
    Assert-That (-not $stale.Ok -and -not $stale.Info.Ok -and $stale.Why -like 'Source changed*') 'A change during the probe invalidates the plan'
} finally { Stop-PlaybackProcess $probe }

$slow = Start-PlaybackProcess (Get-Process -Id $PID).Path @('-NoProfile', '-Command', 'Start-Sleep -Seconds 30')
$childId = $slow.Process.Id
try {
    Assert-That ($null -eq (Receive-PlaybackProbe $slow)) 'An unfinished probe returns immediately without a plan'
    $timeout = Receive-PlaybackProbe $slow -TimeoutSeconds 0
    $failed = Get-PlaybackPlan 'unused' $mkv -Probe $timeout
    Assert-That (-not $failed.Ok -and -not $failed.Info.Ok -and $failed.Info.Error -match 'did not finish') 'A probe timeout cannot enable playback'
} finally { Stop-PlaybackProcess $slow }
Assert-That (-not (Get-Process -Id $childId -ErrorAction SilentlyContinue)) 'Closing a pending probe stops its process'
$by = @{}; foreach ($st in $plan.Streams) { $by[$st.Index] = $st }
Assert-That ($plan.Ok -and $by[0].Action -eq 'copy' -and $by[1].Action -eq 'copy') 'H.264 picture and AAC sound are copied'
Assert-That ($by[2].Action -eq 'aac' -and $plan.ConvertCount -eq 1) 'PCM sound is planned as AAC conversion'
Assert-That ($by[3].Action -eq 'text' -and $by[3].Why -match 'styling') 'ASS subtitles become MP4 text, with the styling note'
Assert-That ($plan.Target -like '*multi track `[1`] & ''x''.remux.mp4') 'Target is <name>.remux.mp4 beside the source'
$wplan = Get-PlaybackPlan $fp $wmv
Assert-That (-not $wplan.Ok -and $wplan.Why -match 'Encode Video') 'A picture codec MP4 cannot carry is refused with the way out'

# ---- playback runs (plain mode) ---------------------------------------------------------------------------------
$hash = (Get-FileHash -LiteralPath $mkv).Hash
$r = Invoke-Remux @('-InputFile', $mkv, '-Playback')
Assert-That ($r.Code -eq 0 -and $r.Text -match 'Plan only' -and -not (Test-Path -LiteralPath $plan.Target)) 'Without -Yes the playback plan writes nothing'
$r = Invoke-Remux @('-InputFile', $mkv, '-Playback', '-Yes', '-PlanOnly')
Assert-That ($r.Code -eq 0 -and $r.Text -match 'Plan only' -and -not (Test-Path -LiteralPath $plan.Target)) 'PlanOnly always wins over Yes'
$r = Invoke-Remux @('-InputFile', $mkv, '-Playback', '-Yes')
Assert-That ($r.Code -eq 0 -and (Test-Path -LiteralPath $plan.Target)) 'Playback remux writes the MP4'
$streams = (& $fp -v error -show_entries stream=codec_name -of csv=p=0 $plan.Target) -join ','
Assert-That ($streams -eq 'h264,aac,aac,mov_text') "Output tracks: picture, both sounds (one converted), MP4 text ($streams)"
Assert-That ((Get-FileHash -LiteralPath $mkv).Hash -eq $hash) 'Source unchanged'
$r = Invoke-Remux @('-InputFile', $mkv, '-Playback', '-Yes', '-DropAudio', '-SerialProbe')
$second = Join-Path $OutputDirectory 'multi track [1] & ''x''.remux-2.mp4'
$streams = (& $fp -v error -show_entries stream=codec_name -of csv=p=0 -- $second) -join ','
Assert-That ($r.Code -eq 0 -and $streams -eq 'h264,aac,mov_text') "Existing output kept; -DropAudio drops the PCM track ($streams)"
Assert-That (-not @(Get-ChildItem -LiteralPath $OutputDirectory -Filter '*remux-tmp*').Count) 'No temporary file left'
$r = Invoke-Remux @('-InputFile', $wmv, '-Playback', '-Yes')
Assert-That ($r.Code -eq 1 -and $r.Text -match 'Not remuxed') 'Refused playback remux exits 1 and writes nothing'

# Even plausible JSON must not authorize publication when the output probe failed.
$probeJson = (& $fp -v error -show_entries stream=codec_type,codec_name:format=duration -of json $plan.Target) -join ''
Assert-That ($LASTEXITCODE -eq 0) 'Read the checked output for fault injection'
foreach ($case in 'exit','error','type','codec','duration','ok') {
    $metadata = @{ ExitCode = 0; Stdout = $probeJson; Stderr = '' }
    switch ($case) {
        'exit' { $metadata.ExitCode = 17 }
        'error' { $metadata.Stderr = 'injected probe error' }
        'type' { $metadata.Stdout = $probeJson.Replace('"audio"', '"video"') }
        'codec' { $metadata.Stdout = $probeJson.Replace('"aac"', '"ac3"') }
        'duration' { $metadata.Stdout = $probeJson -replace '"duration":\s*"[^"]+"', '"duration": "90.0"' }
    }
    $validation = @{ Plan = $plan; ConvertAudio = $true }
    $accepted = $true
    try { Confirm-PlaybackOutput $validation $metadata } catch { $accepted = $false }
    Assert-That ($accepted -eq ($case -eq 'ok')) "Output checks handle $case"
}

# End the run during verification, with both handles still owned by the dispatcher.
$checking = Start-PlaybackRemux $plan $true $ff $fp
try {
    Assert-That ($checking.Proc.Process.WaitForExit(15000) -and $checking.Proc.Err.Wait(5000)) 'Copy completed before the verification test'
    Assert-That ((Update-PlaybackRemux $checking) -and $checking.Stage -eq 'check' -and
        $checking.Proc -and $checking.Probe) 'Metadata probe and full read submitted together'
} finally { Stop-PlaybackRemux $checking }
Assert-That ($checking.Cancelled -and -not [IO.File]::Exists($checking.Temp) -and
    -not [IO.File]::Exists($checking.Target)) 'Cancel during verification never publishes and removes the private MP4'

# A stale preview must never launch a copy with a different source.
$changed = Get-PlaybackPlan $fp $mkv
$changed.Info.SizeBytes++
$rejected = $false
try { $unexpected = Start-PlaybackRemux $changed $true $ff $fp; Stop-PlaybackRemux $unexpected }
catch { $rejected = $_.Exception.Message -like 'Source changed*' }
Assert-That $rejected 'Remux refuses a changed source before copying'

# Simulate a change between copy and publication on a separate fixture.
$latePath = Join-Path $OutputDirectory 'late-change.mkv'
[IO.File]::Copy($mkv, $latePath)
$latePlan = Get-PlaybackPlan $fp $latePath
$late = Invoke-PlaybackRemux $latePlan $true $ff $fp -OnProgress {
    param($phase)
    if ($phase -eq 'check') { [IO.File]::SetLastWriteTimeUtc($latePath, $latePlan.Info.Modified.ToUniversalTime().AddMinutes(1)) }
}
Assert-That ($late.Problem -like 'Source changed*' -and -not [IO.File]::Exists($late.Target) -and
    -not [IO.File]::Exists($late.Temp)) 'A source change during verification prevents publication'

# Cancel: the job stops and its temporary file goes.
$big = Join-Path $OutputDirectory 'long.mkv'
Invoke-Fixture @('-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=25:duration=120', '-c:v', 'libx264', '-preset', 'ultrafast', $big)
$job = Start-PlaybackRemux (Get-PlaybackPlan $fp $big) $true $ff $fp
Start-Sleep -Milliseconds 300; Stop-PlaybackRemux $job
Assert-That ($job.Cancelled -and -not (Test-Path -LiteralPath $job.Temp)) 'Cancel stops FFmpeg and removes the partial file'

# ---- frames --------------------------------------------------------------------------------------------------------
function Get-Frame([string[]]$Arguments) { @(& pwsh -NoProfile -File $script @privatePaths @Arguments) }
foreach ($glyphs in 'Nerd', 'Ascii') {
    foreach ($size in @(@(120, 34), @(100, 30), @(80, 30), @(60, 20))) {
        foreach ($case in @(@('plan', 'checking'), @('plan', 'ok'), @('plan', 'refused'), @('plan', 'unavailable'), @('run', 'ok'), @('result', 'ok'))) {
            $frame = Get-Frame @('-InputFile', $mkv, '-PreviewScreen', $case[0], '-PreviewEngine', $case[1], '-Glyphs', $glyphs, '-PreviewWidth', $size[0], '-PreviewHeight', $size[1])
            Initialize-TuiGlyphs -Mode $glyphs
            $wrong = @($frame | Where-Object { (TuiWidth $_) -ne $size[0] })
            Assert-That ($frame.Count -eq $size[1] -and -not $wrong.Count) "$($case -join '/') frame is exactly $($size[0])×$($size[1]) ($glyphs)"
        }
    }
}
$text = (Get-Frame @('-InputFile', $mkv, '-PreviewScreen', 'plan', '-PreviewEngine', 'refused', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'AVIDEMUX CANNOT VERIFY' -and $text -match 'Not supported yet') 'Refusal banner and Avidemux''s reason are shown'
Assert-That ($text -match 'Tracks · 4' -and $text -match 'ell' -and $text -match 'AAC' -and $text -match 'MP4 text') 'Every track is listed with its playback action'
Assert-That ($text -match '\[A\] Drop unsupported audio') 'Audio choice offered when a track needs converting'
$text = (Get-Frame @('-InputFile', $mkv, '-PreviewScreen', 'plan', '-PreviewEngine', 'checking', '-Glyphs', 'Unicode') | ForEach-Object { Get-Plain $_ }) -join "`n"
Assert-That ($text -match 'CHECKING' -and $text -match '\[P\] Playback remux') 'While Avidemux is checking, the plan and the playback choice are already there'

# Exercise the dispatcher using a private test mutex and a second thread.
# No installed Avidemux or real runtime is needed to check the ownership transitions.
$ast = [Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
foreach ($name in 'Set-Result', 'Close-IdleRemuxRuntime') {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
function Test-FreeMutex([string]$Name) {
    $worker = [PowerShell]::Create()
    try {
        [void]$worker.AddScript({
            param($Name)
            $mutex = [Threading.Mutex]::new($false, $Name)
            try {
                if (-not $mutex.WaitOne(0)) { return $false }
                $mutex.ReleaseMutex()
                return $true
            } finally { $mutex.Dispose() }
        }).AddArgument($Name)
        $values = $worker.Invoke()
        if ($worker.HadErrors -or $values.Count -ne 1) { throw 'Mutex observation worker failed.' }
        return $values[0]
    } finally { $worker.Dispose() }
}
$originalMutexName = $script:RemuxRuntimeMutexName
$script:RemuxRuntimeMutexName = 'Local\encode-test-' + [guid]::NewGuid().ToString('N')
$S = @{ Lock = Enter-RemuxRuntimeLock 0; Screen = 'plan'; Engine = 'ok'; EngineJob = $null; InitJob = $null; Mode = 'verified' }
try {
    Close-IdleRemuxRuntime
    Assert-That (-not (Test-FreeMutex $script:RemuxRuntimeMutexName)) 'A usable verified plan retains exclusive settings'
    $S.Screen = 'run'
    Close-IdleRemuxRuntime
    Assert-That (-not (Test-FreeMutex $script:RemuxRuntimeMutexName)) 'A verified run retains exclusive settings'
    Set-Result 'published' 'test'
    Assert-That (($S.Screen -eq 'result') -and (Test-FreeMutex $script:RemuxRuntimeMutexName)) 'The result screen immediately frees the runtime'
    $S.Lock = Enter-RemuxRuntimeLock 0
    $S.Screen = 'plan'; $S.Engine = 'refused'
    Close-IdleRemuxRuntime
    Assert-That (Test-FreeMutex $script:RemuxRuntimeMutexName) 'An unusable verified plan frees the runtime'
    $S.Lock = Enter-RemuxRuntimeLock 0
    $S.Mode = 'playback'; $S.Screen = 'run'
    $S.EngineJob = @{ Process = [Diagnostics.Process]::GetCurrentProcess() }
    Close-IdleRemuxRuntime
    Assert-That (-not (Test-FreeMutex $script:RemuxRuntimeMutexName)) 'Playback waits for an active planner before unlocking'
    $S.EngineJob.Process.Dispose()
    $S.EngineJob = $null
    Close-IdleRemuxRuntime
    Assert-That (Test-FreeMutex $script:RemuxRuntimeMutexName) 'Playback alone needs no Avidemux lock'
} finally {
    Exit-RemuxRuntimeLock $S.Lock
    $script:RemuxRuntimeMutexName = $originalMutexName
}

# ---- verified engine (only with the installed, published build) ------------------------------------------------------
$installed = 'C:\Program Files\avidemux_64'
$builds = 'Z:\ChatGPT\Avidemux\versions\builds.json'
if ($SkipInstalledEngine) { Write-Host 'SKIP: installed engine disabled for isolated testing' }
elseif ((Test-Path "$installed\avidemux.exe") -and (Test-Path $builds)) {
    $lock = Enter-RemuxRuntimeLock 60000
    try {
        $rt = Initialize-RemuxRuntime -InstalledDir $installed -RuntimeRoot (Join-Path $env:LOCALAPPDATA 'MediaTools\RemuxRuntime') -BuildsJson $builds
        Assert-That (-not $rt.Problem) "Engine runtime ready ($($rt.Build))"
        $work = Join-Path $OutputDirectory 'engine'; New-Item -ItemType Directory $work | Out-Null
        $p = Invoke-RemuxEngine -Runtime $rt -Mode plan -File $ts -WorkDir $work
        Assert-That ($p.Report.outcome -eq 'plan') 'Verified plan for an H.264 TS'
        $p = Invoke-RemuxEngine -Runtime $rt -Mode plan -File $mkv -WorkDir $work
        Assert-That ($p.Report.outcome -eq 'refused' -and $p.Report.why -match 'Not supported') 'Verified remux refuses MKV with a reason'
        $old = @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'MediaTools\RemuxRuntime') -Directory)
        Assert-That ($old.Count -eq 1) 'Only the current build''s runtime copy is kept'
    } finally { Exit-RemuxRuntimeLock $lock }
} else { Write-Host 'SKIP: verified engine (installed build or builds.json not reachable)' }

Write-Host "PASS: Remux to MP4 suite complete ($script:Passed assertions). Artifacts: $OutputDirectory"
