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
        if (target.EndsWith(".mp4")) {
            // Another writer wins after the initial collision check.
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
    Write-Host 'PASS: TS diagnostic flood, empty result, worker isolation, timeout, competing writer and source preservation.'
} finally {
    $prefix = Join-Path ([IO.Path]::GetTempPath()) 'encode-ts-concurrency-'
    if ([IO.Path]::GetFullPath($root).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
