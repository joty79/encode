# Isolated process fixtures for TS pipe stalls and competing output writers.
# The fixture programs are on PATH only in their own test child process.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$tool = Join-Path $repo 'Video\Repair-TsTimestampRemux.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('encode-ts-concurrency-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$shell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$target = Join-Path $root 'target.mp4'
. (Join-Path $repo 'Video\lib\TsRemuxBatch.ps1')

# Exercise automatic storage selection without requiring a second drive.
& {
    function Get-CimInstance {
        param($ClassName)
        if ($ClassName -eq 'MSFT_Disk') {
            [pscustomobject]@{ Number = 0; BusType = 17 }
            [pscustomobject]@{ Number = 1; BusType = 11 }
        } else {
            [pscustomobject]@{ DriveLetter = 'C'; DiskNumber = 0 }
            [pscustomobject]@{ DriveLetter = 'D'; DiskNumber = 1 }
        }
    }
    $plan = @(@{ File = 'C:\a.ts'; Output = 'C:\a.mp4' }, @{ File = 'C:\b.ts'; Output = 'C:\b.mp4' })
    if ((Get-TsRemuxLimit $plan '' 0 $false) -ne 2) { throw 'Two files on NVMe should use two workers.' }
    if ((Get-TsRemuxLimit $plan 'D:\tmp' 0 $false) -ne 1) { throw 'A SATA temp path requires serial auto mode.' }
    if ((Get-TsRemuxLimit $plan 'Z:\tmp' 0 $false) -ne 1) { throw 'An unknown temp path requires serial auto mode.' }
    if ((Get-TsRemuxLimit $plan '' 2 $true) -ne 1) { throw 'Explicit source deletion must be serial.' }
    if ((Get-TsRemuxLimit $plan '' 1 $false) -ne 1) { throw 'Serial rollback must remain available.' }
    $plan[1].Output = '\\server\share\b.mp4'
    if ((Get-TsRemuxLimit $plan '' 0 $false) -ne 1) { throw 'A network output requires serial auto mode.' }
}

function Invoke-IsolatedRepair([string]$Source, [string[]]$Options) {
    $info = [Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.EnvironmentVariables['PATH'] = "$root;$env:PATH"
    $info.EnvironmentVariables['TS_TEST_WINNER'] = $target
    $argv = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$tool,'-Path',$Source) + $Options
    $info.Arguments = ($argv | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $p = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(20000)) {
            if ($PSVersionTable.PSVersion.Major -ge 7) { $p.Kill($true) } else { $p.Kill() }
            throw 'Timeout draining the simulated diagnostic flood.'
        }
        return @{ Code = $p.ExitCode; Text = $stdout.Result + $stderr.Result }
    } finally { $p.Dispose() }
}

$fixture = @'
using System;
using System.IO;
using System.Threading;
class TestTool {
    public static int Main(string[] args) {
        string target = args[args.Length - 1];
        if (target == "--stall") { Thread.Sleep(15000); return 0; }
        if (Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]) == "ffprobe") {
            if (Array.IndexOf(args, "-show_packets") < 0) {
                Console.WriteLine("{\"streams\":[{\"index\":0,\"codec_type\":\"video\",\"codec_name\":\"h264\",\"width\":64,\"height\":64}],\"format\":{\"format_name\":\"mpegts\",\"duration\":\"1.0\"}}");
                return 0;
            }
            if (target.EndsWith("empty.ts")) return 0;
            if (target.Contains("flood")) Console.Error.Write("DIAGNOSTIC-" + new string('x', 1024 * 1024));
            Console.WriteLine("packet,0,0.0,0.0,0.04");
            if (target == "fixture.ts") {
                Console.WriteLine("packet,0,0.08,0.04,0.04");
                Console.WriteLine("packet,0,0.04,0.04,0.04");
                Console.WriteLine("packet,0,0.08,N/A,0.04");
                Console.WriteLine("packet,0,1.00,0.01,0.04");
            }
            Console.WriteLine("program,stream,0,video");
            if (!target.EndsWith("no-map.ts")) Console.WriteLine("stream,0,video");
            return target.EndsWith("bad-flood.ts") ? 17 : 0;
        }
        if (target == "-") return 0;
        if (target.EndsWith(".stage.mkv") && target.Contains("overlap-")) {
            // Both inputs must reach the first FFmpeg stage before either
            // can finish. A serial worker disguised as a pool times out.
            string dir = Path.GetDirectoryName(target);
            File.WriteAllText(target + ".ready", "started");
            for (int i = 0; i < 80 && Directory.GetFiles(dir, "*.ready").Length < 2; i++) Thread.Sleep(50);
            if (Directory.GetFiles(dir, "*.ready").Length != 2) return 42;
        }
        if (target.EndsWith(".mp4")) {
            // Another writer wins after the initial collision check.
            if (!target.Contains("overlap-"))
                File.WriteAllText(Environment.GetEnvironmentVariable("TS_TEST_WINNER"), "winner");
        }
        if (File.Exists(target)) return 1;
        File.WriteAllText(target, "ours");
        return 0;
    }
}
'@
try {
    $sourceCode = Join-Path $root 'test-tool.cs'
    $probe = Join-Path $root 'ffprobe.exe'
    [IO.File]::WriteAllText($sourceCode, $fixture)
    $compiler = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    & $compiler /nologo /target:exe "/out:$probe" $sourceCode
    if ($LASTEXITCODE -ne 0) { throw 'Fixture compilation failed.' }
    Copy-Item -LiteralPath $probe -Destination (Join-Path $root 'ffmpeg.exe')
    foreach ($name in 'a-bad-flood.ts', 'b-flood.ts', 'c-empty.ts', 'd-clean.ts', 'e-no-map.ts') {
        [IO.File]::WriteAllText((Join-Path $root $name), 'source')
    }
    $batch = Invoke-IsolatedRepair $root @('-AnalyzeOnly', '-ScanWorkers', '4')
    if ($batch.Code -eq 0 -or $batch.Text.Length -gt 30000 -or $batch.Text -notmatch 'DIAGNOSTIC-' -or
        $batch.Text -notmatch 'exit 17' -or $batch.Text -notmatch 'diagnostics truncated' -or
        $batch.Text -notmatch 'OK 1 .* ERROR 4') {
        throw "Expected one healthy item and four isolated failures. $($batch.Text.Substring(0,[Math]::Min(800,$batch.Text.Length)))"
    }
    $clean = Join-Path $root 'd-clean.ts'
    $collision = Invoke-IsolatedRepair $clean @('-OutputPath', $target, '-SkipInputAnalysis', '-DeleteSource')
    if ($collision.Code -eq 0 -or [IO.File]::ReadAllText($target) -ne 'winner' -or
        [IO.File]::ReadAllText($clean) -ne 'source' -or @(Get-ChildItem -LiteralPath $root -Filter '*.stage.*').Count) {
        throw "Collision handling damaged the winning output, source, or staging cleanup. $($collision.Text)"
    }
    $parallel = Join-Path $root 'overlap-test'
    [void][IO.Directory]::CreateDirectory($parallel)
    foreach ($name in 'a.ts', 'b.ts') { [IO.File]::WriteAllText((Join-Path $parallel $name), 'source') }
    $paired = Invoke-IsolatedRepair $parallel @('-RemuxWorkers', '2')
    if ($paired.Code -ne 0 -or $paired.Text -notmatch 'Remux workers: 2' -or
        $paired.Text -notmatch '(?s)\[1/2\].*?a\.ts.*?Output: .*?a\.mp4.*?\[2/2\].*?b\.ts.*?Output: .*?b\.mp4' -or
        [regex]::Matches($paired.Text, 'Verification: copy-mode remux read').Count -ne 2) {
        throw "Two FFmpeg stages did not overlap or their reports interleaved. $($paired.Text)"
    }
    $conflicts = Join-Path $root 'collisions'
    foreach ($child in 'left', 'right') {
        $dir = Join-Path $conflicts $child
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Join-Path $dir 'same.ts'), 'source')
    }
    $duplicate = Invoke-IsolatedRepair $conflicts @('-Recurse', '-OutputFolderName', '..\shared', '-RemuxWorkers', '2')
    if ($duplicate.Code -eq 0 -or $duplicate.Text -notmatch 'Failures: 2' -or
        (Test-Path -LiteralPath (Join-Path $conflicts 'shared\same.mp4'))) {
        throw 'Overlapping output paths must be rejected before either writer starts.'
    }
    # Deletion is deliberately serial even under an explicit two-worker request.
    $serial = Invoke-IsolatedRepair $conflicts @('-Recurse', '-RemuxWorkers', '2', '-DeleteSource')
    if ($serial.Code -ne 0 -or $serial.Text -notmatch 'Remux workers: 1' -or
        @(Get-ChildItem -LiteralPath $conflicts -Recurse -Filter '*.ts').Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $conflicts -Recurse -Filter '*.mp4').Count -ne 2) {
        throw "Explicit source cleanup must use the serial path. $($serial.Text)"
    }
    if (-not ('EncodeRepair.TimestampProbe' -as [type])) { Add-Type -Path (Join-Path $repo 'Video\lib\TimestampProbe.cs') }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $reader = [EncodeRepair.TimestampProbe]::new([Diagnostics.ProcessStartInfo]::new($probe, '--stall'), 500)
    $timedOut = $false
    try { $null = $reader.ReadLine() }
    catch { $timedOut = $_.Exception.GetBaseException() -is [TimeoutException] }
    finally { $reader.Dispose() }
    if (-not $timedOut -or $watch.ElapsedMilliseconds -gt 8000) { throw 'Stalled ffprobe did not time out.' }
    $reader = [EncodeRepair.TimestampProbe]::new([Diagnostics.ProcessStartInfo]::new($probe, '--stall'), 500)
    $timedOut = $false
    try { $null = $reader.ReadPackets('stalled scan') }
    catch { $timedOut = $_.Exception.GetBaseException() -is [TimeoutException] }
    finally { $reader.Dispose() }
    if (-not $timedOut) { throw 'Stalled packet reader did not time out.' }
    $reader = [EncodeRepair.TimestampProbe]::new([Diagnostics.ProcessStartInfo]::new($probe, '-show_packets fixture.ts'), 5000)
    try { $result = $reader.ReadPackets('presentation order') }
    finally { $reader.Dispose() }
    $video = $result['0']
    if ($video.Kind -ne 'video' -or $video.Packets -ne 5 -or $video.DtsBackwards -ne 1 -or
        $video.TinyPts -ne 1 -or $video.TinyDts -ne 1 -or $video.Gaps -ne 1 -or
        $video.CadenceShort -or $video.CadenceLong -or [math]::Abs($video.ApproxMissingSeconds - 0.88) -gt 1e-6) {
        throw 'DTS order, PTS order, repeated timestamps or gap calculation changed.'
    }
    Write-Host 'PASS: TS diagnostic flood, worker overlap, ordered reporting, collisions, serial deletion, timeout and source preservation.'
} finally {
    $prefix = Join-Path ([IO.Path]::GetTempPath()) 'encode-ts-concurrency-'
    if ([IO.Path]::GetFullPath($root).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
