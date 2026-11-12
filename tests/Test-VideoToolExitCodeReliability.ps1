[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$inspectScript = Join-Path $repoRoot 'Video\inspector\inspect.ps1'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("encode-video-exit-tests-{0}" -f [guid]::NewGuid())
$assertionCount = 0

function Assert-Condition {
    param(
        [Parameter(Mandatory = $true)]
        [bool]$Condition,

        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }

    $script:assertionCount++
}

function Invoke-VideoScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,

        [Parameter(Mandatory = $true)]
        [string[]]$ArgumentList,

        [hashtable]$Environment = @{},

        [string]$HostPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $HostPath
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true

    $processArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $ArgumentList
    $startInfo.Arguments = ($processArguments | ForEach-Object {
        '"' + $_.Replace('"', '\"') + '"'
    }) -join ' '

    $startInfo.EnvironmentVariables['PATH'] = "$tempRoot;$env:PATH"
    foreach ($name in $Environment.Keys) {
        $startInfo.EnvironmentVariables[$name] = [string]$Environment[$name]
    }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()

    [PSCustomObject]@{
        ExitCode = $process.ExitCode
        Stdout   = $stdoutTask.GetAwaiter().GetResult()
        Stderr   = $stderrTask.GetAwaiter().GetResult()
        Combined = $stdoutTask.GetAwaiter().GetResult() + $stderrTask.GetAwaiter().GetResult()
    }
}

New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null

try {
    $fakeToolSource = @'
using System;
using System.IO;

public static class FakeVideoTool
{
    private static int ReadExitCode(string name)
    {
        int exitCode;
        return Int32.TryParse(Environment.GetEnvironmentVariable(name), out exitCode) ? exitCode : 0;
    }

    public static int Main(string[] args)
    {
        string toolName = Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]);
        string arguments = String.Join(" ", args);

        if (String.Equals(toolName, "ffprobe", StringComparison.OrdinalIgnoreCase))
        {
            string outputName = arguments.Contains("frame=pts_time")
                ? "FAKE_FFPROBE_KEYFRAMES"
                : arguments.Contains("stream=nb_frames")
                    ? "FAKE_FFPROBE_NB_FRAMES"
                    : "FAKE_FFPROBE_DURATION";

            Console.Out.Write(Environment.GetEnvironmentVariable(outputName));
            Console.Error.Write(Environment.GetEnvironmentVariable("FAKE_FFPROBE_STDERR"));
            return ReadExitCode("FAKE_FFPROBE_EXIT");
        }

        Console.Error.Write(Environment.GetEnvironmentVariable("FAKE_FFMPEG_STDERR"));
        return ReadExitCode("FAKE_FFMPEG_EXIT");
    }
}
'@

    $compiledTool = Join-Path $tempRoot 'fake-video-tool.exe'
    $fakeToolSourcePath = Join-Path $tempRoot 'fake-video-tool.cs'
    [System.IO.File]::WriteAllText($fakeToolSourcePath, $fakeToolSource)

    $compilerPath = @(
        "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
        "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe"
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1

    if (-not $compilerPath) {
        throw 'The Windows C# compiler required by this focused test was not found.'
    }

    $compilerOutput = & $compilerPath /nologo /target:exe "/out:$compiledTool" $fakeToolSourcePath 2>&1
    $compilerExitCode = $LASTEXITCODE
    if ($compilerExitCode -ne 0) {
        throw "Fake video tool compilation failed with exit code $compilerExitCode.`n$($compilerOutput -join [Environment]::NewLine)"
    }

    Copy-Item -LiteralPath $compiledTool -Destination (Join-Path $tempRoot 'ffmpeg.exe')
    Copy-Item -LiteralPath $compiledTool -Destination (Join-Path $tempRoot 'ffprobe.exe')

    $inputPath = Join-Path $tempRoot 'input.mp4'
    [System.IO.File]::WriteAllBytes($inputPath, [byte[]](0x00))

    $pwshPath = (Get-Command pwsh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $inspectorFailure = Invoke-VideoScript -HostPath $pwshPath -ScriptPath $inspectScript -ArgumentList @($inputPath) -Environment @{
        FAKE_FFPROBE_EXIT   = '11'
        FAKE_FFPROBE_STDERR = 'simulated inspector probe failure'
    }
    Assert-Condition ($inspectorFailure.ExitCode -ne 0) 'Inspector must fail when ffprobe exits nonzero.'
    Assert-Condition ($inspectorFailure.Combined -match 'simulated inspector probe failure') 'Inspector must preserve ffprobe diagnostics.'
    Assert-Condition ($inspectorFailure.Combined -notmatch '(?m)^File:') 'Inspector must not render successful media details after ffprobe failure.'

    $validInspectorJson = '{"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080,"r_frame_rate":"30/1","avg_frame_rate":"30/1","field_order":"progressive","bit_rate":"5000000","sample_aspect_ratio":"1:1","display_aspect_ratio":"16:9"},{"codec_type":"audio","sample_rate":"48000"}],"format":{"duration":"10","bit_rate":"5000000"}}'
    $inspectorSuccess = Invoke-VideoScript -HostPath $pwshPath -ScriptPath $inspectScript -ArgumentList @($inputPath) -Environment @{
        FAKE_FFPROBE_EXIT     = '0'
        FAKE_FFPROBE_DURATION = $validInspectorJson
    }
    Assert-Condition ($inspectorSuccess.ExitCode -eq 0) 'Inspector must retain successful metadata rendering.'
    Assert-Condition ($inspectorSuccess.Combined -match '(?m)^File:') 'Inspector success must render the file row.'
    Assert-Condition ($inspectorSuccess.Combined -match 'Progressive') 'Inspector success must render scan metadata.'

    Write-Host "PASS: $assertionCount assertions validated MediaInfo failure handling and retained success behavior."
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
