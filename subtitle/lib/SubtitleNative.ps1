Set-StrictMode -Version Latest

function Resolve-SubtitleTool {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string[]]$KnownPaths = @()
    )

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { return $command.Source }

    foreach ($candidate in $KnownPaths) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    throw "Required command '$Name' was not found on PATH or at a known installation path."
}

function ConvertTo-SubtitleNativeArgument {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)

    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }

    $builder = New-Object Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($backslashes * 2) + 1)))
            [void]$builder.Append('"')
        }
        else {
            if ($backslashes -gt 0) { [void]$builder.Append(('\' * $backslashes)) }
            [void]$builder.Append($character)
        }
        $backslashes = 0
    }
    if ($backslashes -gt 0) { [void]$builder.Append(('\' * ($backslashes * 2))) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Invoke-SubtitleNative {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $Exe
    $startInfo.Arguments = (($Arguments | ForEach-Object {
        ConvertTo-SubtitleNativeArgument -Value $_
    }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true

    $process = [Diagnostics.Process]::Start($startInfo)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()

    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Stdout   = $stdout.GetAwaiter().GetResult()
        Stderr   = $stderr.GetAwaiter().GetResult()
    }
}

function Get-SubtitleNativeFailureText {
    param([Parameter(Mandatory = $true)][object]$Result)

    return (($Result.Stdout, $Result.Stderr | Where-Object {
        -not [string]::IsNullOrWhiteSpace($_)
    }) -join [Environment]::NewLine).Trim()
}

function Convert-SubtitleFile {
    param([string]$FilePath, [string]$SeconvPath)
    $ErrorActionPreference = 'Stop'

    $resolvedPath = (Resolve-Path -LiteralPath $FilePath).Path
    if ([string]::Equals([IO.Path]::GetExtension($resolvedPath), '.srt', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The source is already an SRT file.'
    }

    $outputPath = [IO.Path]::ChangeExtension($resolvedPath, '.srt')
    if (Test-Path -LiteralPath $outputPath) {
        throw "Output already exists; nothing was overwritten: $outputPath"
    }

    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("encode-subtitle-{0}" -f [guid]::NewGuid())
    [void][IO.Directory]::CreateDirectory($tempRoot)
    try {
        $tempOutput = Join-Path $tempRoot ([IO.Path]::GetFileName($outputPath))

        $convertResult = Invoke-SubtitleNative -Exe $SeconvPath -Arguments @(
            $resolvedPath, 'subrip', "--output-folder:$tempRoot",
            "--output-filename:$([IO.Path]::GetFileName($tempOutput))", '--quiet'
        )
        if ($convertResult.ExitCode -ne 0) {
            throw "SeConv conversion failed for '$resolvedPath' with exit code $($convertResult.ExitCode). $(Get-SubtitleNativeFailureText $convertResult)"
        }
        if (-not (Test-Path -LiteralPath $tempOutput -PathType Leaf) -or
            (Get-Item -LiteralPath $tempOutput).Length -le 0) {
            throw "SeConv returned success without creating a non-empty SRT file for '$resolvedPath'."
        }

        $validation = Invoke-SubtitleNative -Exe $SeconvPath -Arguments @('info', $tempOutput, '--json')
        if ($validation.ExitCode -ne 0) {
            throw "SRT validation failed for '$resolvedPath'. $(Get-SubtitleNativeFailureText $validation)"
        }

        [IO.File]::Move($tempOutput, $outputPath)
        Write-Host "Converted subtitle: $outputPath" -ForegroundColor Green
    }
    finally {
        if ($tempRoot -and (Test-Path -LiteralPath $tempRoot -PathType Container)) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-SubtitleConversion {
    param([string]$FilePath, [string]$SeconvPath)
    try {
        Convert-SubtitleFile -FilePath $FilePath -SeconvPath $SeconvPath
        return $true
    }
    catch {
        Write-Warning "$FilePath - $($_.Exception.Message)"
        return $false
    }
}
