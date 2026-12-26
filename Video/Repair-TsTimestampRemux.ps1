param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Path,

    [Parameter()]
    [string]$OutputPath,

    [Parameter()]
    [string]$TempDirectory,

    [Parameter()]
    [switch]$AnalyzeOnly,

    [Parameter()]
    [switch]$SkipInputAnalysis,

    [Parameter()]
    [switch]$Recurse,

    [Parameter()]
    [switch]$MoveProblemFiles,

    [Parameter()]
    [string]$ProblemFolderName = '_TS_TIMESTAMP_PROBLEMS',

    [Parameter()]
    [string]$OutputFolderName = '_TS_FIXED_MP4',

    [Parameter()]
    [switch]$SkipSettsRepair,

    [Parameter()]
    [switch]$KeepSource,

    [Parameter()]
    [switch]$DeleteSource,

    [Parameter()]
    [switch]$KeepTemp,

    [Parameter()]
    [switch]$NoVerify,

    [Parameter()]
    [switch]$PauseAtEnd,

    [Parameter()]
    [ValidateRange(1, 4)]
    [int]$ScanWorkers = 4,

    # Folder repair only. 0 = automatic, 1 = serial, 2 = two independent files.
    [Parameter()]
    [ValidateRange(0, 2)]
    [int]$RemuxWorkers = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Wait-ForUserIfRequested {
    if ($PauseAtEnd) {
        Write-Host ''
        Write-Host 'Press any key to close...' -ForegroundColor Gray
        [void][System.Console]::ReadKey($true)
    }
}

trap {
    Write-Host ''
    Write-Host ('ERROR: {0}' -f $_.Exception.Message) -ForegroundColor Red
    Wait-ForUserIfRequested
    exit 1
}

function Resolve-RequiredCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $command = Get-Command -Name $Name -ErrorAction SilentlyContinue
    if (-not $command) {
        throw "Required command '$Name' was not found in PATH."
    }

    return $command.Source
}

function Write-ToolHeader {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title
    )

    Write-Host ''
    Write-Host '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' -ForegroundColor DarkGray
    Write-Host ('🎞️  {0}' -f $Title) -ForegroundColor Cyan
    Write-Host '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' -ForegroundColor DarkGray
}

function Write-Step {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    Write-Host ''
    Write-Host ('🔧 {0}' -f $Text) -ForegroundColor Cyan
}

function Write-Ok {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    Write-Host ('✅ {0}' -f $Text) -ForegroundColor Green
}

function Write-Warn {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    Write-Host ('⚠️  {0}' -f $Text) -ForegroundColor Yellow
}

function Write-Bad {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    Write-Host ('❌ {0}' -f $Text) -ForegroundColor Red
}

. (Join-Path -Path $PSScriptRoot -ChildPath 'lib\TsSourceCleanup.ps1')
. (Join-Path -Path $PSScriptRoot -ChildPath 'lib\TsRemuxBatch.ps1')

function Format-Seconds {
    param(
        [Parameter(Mandatory = $true)]
        [double]$Seconds
    )

    $span = [TimeSpan]::FromSeconds([Math]::Max(0.0, $Seconds))
    if ($span.TotalHours -ge 1) {
        return '{0:00}:{1:00}:{2:00}.{3:000}' -f [Math]::Floor($span.TotalHours), $span.Minutes, $span.Seconds, $span.Milliseconds
    }

    return '{0:00}:{1:00}.{2:000}' -f $span.Minutes, $span.Seconds, $span.Milliseconds
}

function Invoke-NativeChecked {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Exe,

        [Parameter(Mandatory = $true)]
        [string[]]$CommandArgs,

        [Parameter(Mandatory = $true)]
        [string]$Label,

        [switch]$Buffered
    )

    # Native progress from several consoles would interleave. The parent
    # reports batch progress and replays the complete per-file diagnostics.
    if ($Buffered) { $CommandArgs = @($CommandArgs -ne '-stats') }
    Write-Step $Label
    Write-Host ('  {0} {1}' -f $Exe, ($CommandArgs -join ' '))

    if ($Buffered) {
        $messages = @(& $Exe @CommandArgs 2>&1)
        $code = $LASTEXITCODE
        foreach ($message in $messages) { Write-Host "  $message" }
    } else {
        & $Exe @CommandArgs
        $code = $LASTEXITCODE
    }
    if ($code -ne 0) {
        throw "$Label failed with exit code $code."
    }
}

function ConvertTo-WindowsCommandLineArgument {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Argument
    )

    if ($Argument.Length -gt 0 -and $Argument -notmatch '[\s"]') {
        return $Argument
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashCount = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') {
            $backslashCount++
            continue
        }

        if ($character -eq '"') {
            [void]$builder.Append('\', (($backslashCount * 2) + 1))
            [void]$builder.Append('"')
        } else {
            if ($backslashCount -gt 0) {
                [void]$builder.Append('\', $backslashCount)
            }
            [void]$builder.Append($character)
        }
        $backslashCount = 0
    }

    if ($backslashCount -gt 0) {
        [void]$builder.Append('\', ($backslashCount * 2))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Set-ProcessStartInfoArguments {
    param(
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.ProcessStartInfo]$ProcessInfo,

        [Parameter(Mandatory = $true)]
        [string[]]$CommandArgs
    )

    $argumentListProperty = $ProcessInfo.PSObject.Properties['ArgumentList']
    if ($argumentListProperty -and $null -ne $argumentListProperty.Value) {
        foreach ($commandArgument in $CommandArgs) {
            [void]$ProcessInfo.ArgumentList.Add($commandArgument)
        }
        return
    }

    $encodedArguments = foreach ($commandArgument in $CommandArgs) {
        ConvertTo-WindowsCommandLineArgument -Argument $commandArgument
    }
    $ProcessInfo.Arguments = $encodedArguments -join ' '
}

function Invoke-NativeVerificationChecked {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Exe,

        [Parameter(Mandatory = $true)]
        [string[]]$CommandArgs,

        [Parameter(Mandatory = $true)]
        [string]$Label
    )

    Write-Step $Label
    Write-Host ('  {0} {1}' -f $Exe, ($CommandArgs -join ' '))

    $verificationOutput = @(& $Exe @CommandArgs 2>&1)
    $verificationExitCode = $LASTEXITCODE
    foreach ($line in $verificationOutput) {
        Write-Host ('  {0}' -f $line)
    }

    if ($verificationExitCode -ne 0) {
        throw "$Label failed with exit code $verificationExitCode."
    }

    if ($verificationOutput.Count -gt 0) {
        Write-Warn 'Verification completed but FFmpeg reported warning/error output.'
        return $false
    }

    return $true
}

function Get-TimestampMetadata {
    param([string]$Ffprobe, [string]$InputPath)

    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Ffprobe
    $fields = @('-show_format', '-show_streams')
    Set-ProcessStartInfoArguments -ProcessInfo $info -CommandArgs (@('-hide_banner', '-v', 'error') + $fields + @('-of', 'json', $InputPath))
    $reader = [EncodeRepair.TimestampProbe]::new($info, 120000)
    try {
        $json = [Text.StringBuilder]::new()
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($json.Length + $line.Length -gt 8MB) { throw 'Unexpectedly large ffprobe metadata.' }
            [void]$json.AppendLine($line)
        }
        $reader.CheckExit("ffprobe metadata for '$InputPath'")
        $result = $json.ToString() | ConvertFrom-Json -ErrorAction Stop
        if (-not $result.streams) { throw "ffprobe returned no stream map for '$InputPath'." }
        return $result
    } finally { $reader.Dispose() }
}

function Get-TimestampStats {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Ffprobe,

        [Parameter(Mandatory = $true)]
        [string]$InputPath
    )

    $processInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $processInfo.FileName = $Ffprobe
    $probeArgs = @(
        '-hide_banner',
        '-v', 'error',
        '-show_packets',
        '-show_entries', 'packet=stream_index,pts_time,dts_time,duration_time:stream=index,codec_type',
        '-of', 'csv=p=1',
        $InputPath
    )

    Set-ProcessStartInfoArguments -ProcessInfo $processInfo -CommandArgs $probeArgs

    $reader = [EncodeRepair.TimestampProbe]::new($processInfo, 120000)
    try {
        $statsByStream = $reader.ReadPackets("ffprobe packet scan for '$InputPath'")
    } finally { $reader.Dispose() }
    if ($statsByStream.Count -eq 0) { throw "No usable timestamps for '$InputPath'." }

    $result = New-Object System.Collections.Generic.List[object]
    foreach ($streamIndex in ($statsByStream.Keys | Sort-Object {[int]$_})) {
        $stat = $statsByStream[$streamIndex]
        $result.Add([pscustomobject]@{
            Stream = $stat.Kind
            Packets = $stat.Packets
            Gaps = $stat.Gaps
            CadenceShort = $stat.CadenceShort
            CadenceLong = $stat.CadenceLong
            CadenceJitter = ($stat.CadenceShort + $stat.CadenceLong)
            MinDeltaSeconds = if ([double]::IsInfinity($stat.MinDeltaSeconds)) { '0.000' } else { '{0:F3}' -f $stat.MinDeltaSeconds }
            MaxDeltaSeconds = '{0:F3}' -f $stat.MaxDeltaSeconds
            ApproxMissingSeconds = '{0:F3}' -f $stat.ApproxMissingSeconds
            MaxGapSeconds = '{0:F3}' -f $stat.MaxGapSeconds
            TinyPts = $stat.TinyPts
            TinyDts = $stat.TinyDts
            PtsBackwards = $stat.PtsBackwards
            DtsBackwards = $stat.DtsBackwards
            FirstPts = '{0:F3}' -f $stat.FirstPts
            LastPts = '{0:F3}' -f $stat.LastPts
        }) | Out-Null
    }

    return $result
}

function Write-TimestampStats {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [object[]]$Stats
    )

    Write-Host ''
    Write-Host $Title
    $Stats |
        Select-Object `
            Stream,
            Packets,
            Gaps,
            @{Label = 'MaxGap'; Expression = { $_.MaxGapSeconds } },
            @{Label = 'Jitter'; Expression = { $_.CadenceJitter } },
            TinyPts,
            TinyDts,
            @{Label = 'BackPts'; Expression = { $_.PtsBackwards } },
            @{Label = 'BackDts'; Expression = { $_.DtsBackwards } },
            FirstPts |
        Format-Table -AutoSize |
        Out-String |
        Write-Host
}

function Test-StatsCleanForMuxing {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Stats
    )

    foreach ($stat in $Stats) {
        if (($stat.TinyPts -gt 0) -or ($stat.TinyDts -gt 0) -or ($stat.PtsBackwards -gt 0) -or ($stat.DtsBackwards -gt 0)) {
            return $false
        }
    }

    return $true
}

function Get-TimestampIssueInfo {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Stats
    )

    $tinyPts = 0
    $tinyDts = 0
    $ptsBackwards = 0
    $dtsBackwards = 0
    $gaps = 0
    $videoCadenceJitter = 0
    $videoPackets = 0
    $maxGapSeconds = 0.0

    foreach ($stat in $Stats) {
        $tinyPts += [int]$stat.TinyPts
        $tinyDts += [int]$stat.TinyDts
        $ptsBackwards += [int]$stat.PtsBackwards
        $dtsBackwards += [int]$stat.DtsBackwards
        $gaps += [int]$stat.Gaps
        if ($stat.Stream -eq 'video') {
            $videoCadenceJitter += [int]$stat.CadenceJitter
            $videoPackets += [int]$stat.Packets
        }
        $gapValue = 0.0
        [void][double]::TryParse([string]$stat.MaxGapSeconds, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$gapValue)
        if ($gapValue -gt $maxGapSeconds) {
            $maxGapSeconds = $gapValue
        }
    }

    $hardProblems = $tinyPts + $tinyDts + $ptsBackwards + $dtsBackwards
    $videoCadenceRatio = if ($videoPackets -gt 1) { $videoCadenceJitter / [double]($videoPackets - 1) } else { 0.0 }
    $videoCadenceRisk = (($videoCadenceJitter -ge 1000) -or (($videoCadenceJitter -ge 20) -and ($videoCadenceRatio -ge 0.05)))
    $status = if (($hardProblems -gt 0) -or $videoCadenceRisk) {
        'PROBLEM'
    } elseif ($gaps -gt 0) {
        'WARN'
    } else {
        'OK'
    }

    $summaryParts = New-Object System.Collections.Generic.List[string]
    if ($tinyPts -gt 0) { $summaryParts.Add("TinyPts=$tinyPts") | Out-Null }
    if ($tinyDts -gt 0) { $summaryParts.Add("TinyDts=$tinyDts") | Out-Null }
    if ($ptsBackwards -gt 0) { $summaryParts.Add("PtsBackwards=$ptsBackwards") | Out-Null }
    if ($dtsBackwards -gt 0) { $summaryParts.Add("DtsBackwards=$dtsBackwards") | Out-Null }
    if ($gaps -gt 0) { $summaryParts.Add(("Gaps={0}, MaxGap={1:F3}s" -f $gaps, $maxGapSeconds)) | Out-Null }
    if ($videoCadenceRisk) { $summaryParts.Add(("VideoCadenceJitter={0} ({1:P1})" -f $videoCadenceJitter, $videoCadenceRatio)) | Out-Null }
    if ($summaryParts.Count -eq 0) { $summaryParts.Add('No timestamp issues') | Out-Null }

    return [pscustomobject]@{
        Status = $status
        IsProblem = (($hardProblems -gt 0) -or $videoCadenceRisk)
        Summary = ($summaryParts -join ' | ')
        HardProblems = $hardProblems
        Gaps = $gaps
        VideoCadenceRisk = $videoCadenceRisk
        VideoCadenceJitter = $videoCadenceJitter
        VideoCadenceRatio = $videoCadenceRatio
        MaxGapSeconds = $maxGapSeconds
    }
}

function Write-StatusLine {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Index,

        [Parameter(Mandatory = $true)]
        [int]$Total,

        [Parameter(Mandatory = $true)]
        [string]$FileName,

        [Parameter(Mandatory = $true)]
        [object]$IssueInfo
    )

    $prefix = '[{0}/{1}] {2}' -f $Index, $Total, $FileName
    switch ($IssueInfo.Status) {
        'OK' { Write-Host ('✅ {0} — OK — {1}' -f $prefix, $IssueInfo.Summary) -ForegroundColor Green }
        'WARN' { Write-Host ('⚠️  {0} — WARN — {1}' -f $prefix, $IssueInfo.Summary) -ForegroundColor Yellow }
        'PROBLEM' { Write-Host ('❌ {0} — PROBLEM — {1}' -f $prefix, $IssueInfo.Summary) -ForegroundColor Red }
        default { Write-Host ('• {0} — {1} — {2}' -f $prefix, $IssueInfo.Status, $IssueInfo.Summary) }
    }
}

function Get-UniqueDestinationPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Directory,

        [Parameter(Mandatory = $true)]
        [string]$FileName
    )

    $candidate = Join-Path -Path $Directory -ChildPath $FileName
    if (-not (Test-Path -LiteralPath $candidate)) {
        return $candidate
    }

    $baseName = [IO.Path]::GetFileNameWithoutExtension($FileName)
    $extension = [IO.Path]::GetExtension($FileName)
    $index = 1
    do {
        $candidateName = '{0}_{1}{2}' -f $baseName, $index, $extension
        $candidate = Join-Path -Path $Directory -ChildPath $candidateName
        $index++
    } while (Test-Path -LiteralPath $candidate)

    return $candidate
}

function Move-ProblemTsFile {
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo]$File,

        [Parameter(Mandatory = $true)]
        [string]$FolderRoot
    )

    $problemDirectory = Join-Path -Path $FolderRoot -ChildPath $ProblemFolderName
    if (-not (Test-Path -LiteralPath $problemDirectory)) {
        New-Item -ItemType Directory -Path $problemDirectory | Out-Null
    }

    $destinationPath = Get-UniqueDestinationPath -Directory $problemDirectory -FileName $File.Name
    Move-Item -LiteralPath $File.FullName -Destination $destinationPath
    Write-Host ('📦 Moved problem file -> {0}' -f $destinationPath) -ForegroundColor Magenta
    return $destinationPath
}

function Get-ObjectPropertyValue {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Object,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter()]
        [object]$Default = ''
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }

    return $Default
}

function Get-DefaultOutputPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InputPath
    )

    $directory = [IO.Path]::GetDirectoryName($InputPath)
    $baseName = [IO.Path]::GetFileNameWithoutExtension($InputPath)
    $outputDirectory = Join-Path -Path $directory -ChildPath $OutputFolderName
    return (Join-Path -Path $outputDirectory -ChildPath ($baseName + '.mp4'))
}

function Invoke-TsTimestampRemux {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Ffmpeg,

        [Parameter(Mandatory = $true)]
        [string]$Ffprobe,

        [Parameter(Mandatory = $true)]
        [string]$InputPath,

        [Parameter()]
        [string]$RequestedOutputPath,

        [switch]$Buffered
    )

    $resolvedInputPath = (Resolve-Path -LiteralPath $InputPath).Path
    $usingDefaultOutputPath = (-not $RequestedOutputPath)
    $effectiveOutputPath = if ($usingDefaultOutputPath) { Get-DefaultOutputPath -InputPath $resolvedInputPath } else { $RequestedOutputPath }
    $resolvedOutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($effectiveOutputPath)
    if ([string]::Equals($resolvedInputPath, $resolvedOutputPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Input and output paths cannot be the same.'
    }
    if (Test-Path -LiteralPath $resolvedOutputPath) {
        throw "Output already exists; nothing was overwritten: $resolvedOutputPath"
    }

    $outputDirectory = [IO.Path]::GetDirectoryName($resolvedOutputPath)
    if (-not (Test-Path -LiteralPath $outputDirectory)) {
        if ($usingDefaultOutputPath) {
            [void][IO.Directory]::CreateDirectory($outputDirectory)
        } else {
            throw "Output directory does not exist: $outputDirectory"
        }
    }

    $effectiveTempDirectory = if ($TempDirectory) { $TempDirectory } else { $outputDirectory }
    $resolvedTempDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($effectiveTempDirectory)
    if (-not (Test-Path -LiteralPath $resolvedTempDirectory)) {
        throw "Temp directory does not exist: $resolvedTempDirectory"
    }

    $media = Get-TimestampMetadata -Ffprobe $Ffprobe -InputPath $resolvedInputPath
    $videoStream = $media.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1
    $audioStream = $media.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1

    Write-ToolHeader -Title 'TS Timestamp Remux'
    Write-Host ('📄 Input:    {0}' -f $resolvedInputPath)
    Write-Host ('📦 Format:   {0}' -f $media.format.format_name)
    Write-Host ('⏱️  Duration: {0}' -f (Format-Seconds -Seconds ([double]$media.format.duration)))
    if ($videoStream) {
        $videoFrames = Get-ObjectPropertyValue -Object $videoStream -Name 'nb_frames' -Default 'unknown'
        Write-Host ('🎬 Video:    {0} | {1}x{2} | frames: {3}' -f $videoStream.codec_name, $videoStream.width, $videoStream.height, $videoFrames)
    }
    if ($audioStream) {
        $audioFrames = Get-ObjectPropertyValue -Object $audioStream -Name 'nb_frames' -Default 'unknown'
        Write-Host ('🔊 Audio:    {0} | {1} Hz | packets/frames: {2}' -f $audioStream.codec_name, $audioStream.sample_rate, $audioFrames)
    }

    if ((-not $SkipInputAnalysis) -or $AnalyzeOnly) {
        $inputStats = @(Get-TimestampStats -Ffprobe $Ffprobe -InputPath $resolvedInputPath)
        Write-TimestampStats -Title 'Input timestamp diagnosis:' -Stats $inputStats

        if ($AnalyzeOnly) {
            $issueInfo = Get-TimestampIssueInfo -Stats $inputStats
            switch ($issueInfo.Status) {
                'OK' { Write-Ok 'Diagnosis: no timestamp issues found by this analyzer.' }
                'WARN' { Write-Warn ('Diagnosis: timestamp warnings found. {0}' -f $issueInfo.Summary) }
                'PROBLEM' { Write-Bad ('Diagnosis: found timestamp/Avidemux-risk issues. {0}' -f $issueInfo.Summary) }
            }
            return
        }
    } else {
        Write-Warn 'Input timestamp diagnosis skipped for faster remux.'
    }

    $tempName = '{0}.{1}.stage.mkv' -f `
        [IO.Path]::GetFileNameWithoutExtension($resolvedOutputPath), `
        [guid]::NewGuid().ToString('N')
    $tempPath = Join-Path -Path $resolvedTempDirectory -ChildPath $tempName
    # Keep the stage on the destination volume so publication is a single
    # no-overwrite rename. Never delete or overwrite a competing job's file.
    $candidate = Join-Path $outputDirectory ([guid]::NewGuid().ToString('N') + '.stage' + [IO.Path]::GetExtension($resolvedOutputPath))

    try {
        Invoke-NativeChecked -Exe $Ffmpeg -Buffered:$Buffered -Label 'Stage 1/2: TS/container to MKV copy remux' -CommandArgs @(
            '-hide_banner', '-nostdin',
            '-loglevel', 'error',
            '-stats',
            '-n',
            '-i', $resolvedInputPath,
            '-map', '0',
            '-c', 'copy',
            $tempPath
        )

        $finalArgs = @(
            '-hide_banner', '-nostdin',
            '-loglevel', 'error',
            '-stats',
            '-n',
            '-i', $tempPath,
            '-map', '0',
            '-c', 'copy'
        )

        if (-not $SkipSettsRepair) {
            $settsExpression = "setts=ts='if(eq(N,0),TS,if(lt(TS,PREV_OUTDTS+DURATION),PREV_OUTDTS+DURATION,TS))'"
            $finalArgs += @('-bsf:v', $settsExpression)
        }

        $finalArgs += @(
            '-movflags', '+faststart',
            $candidate
        )

        Invoke-NativeChecked -Exe $Ffmpeg -Buffered:$Buffered -Label 'Stage 2/2: MKV to MP4 copy remux with timestamp repair' -CommandArgs $finalArgs

        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf) -or
            (Get-Item -LiteralPath $candidate).Length -le 0) {
            throw 'FFmpeg returned success but did not create a non-empty output file.'
        }

        $outputStats = @(Get-TimestampStats -Ffprobe $Ffprobe -InputPath $candidate)
        Write-TimestampStats -Title 'Output timestamp diagnosis:' -Stats $outputStats

        $verificationPassed = $false
        if (-not $NoVerify) {
            $verificationPassed = Invoke-NativeVerificationChecked -Exe $Ffmpeg -Label 'Verification: copy-mode remux read' -CommandArgs @(
                '-hide_banner', '-nostdin',
                '-v', 'warning',
                '-i', $candidate,
                '-map', '0',
                '-c', 'copy',
                '-f', 'null',
                '-'
            )
        } else {
            Write-Warn 'Output verification was skipped because -NoVerify was used. Source deletion is disabled.'
        }

        $timestampStatsClean = Test-StatsCleanForMuxing -Stats $outputStats
        if ($timestampStatsClean) {
            Write-Ok 'Result: output has no backwards or tiny duplicate PTS/DTS packets.'
        } else {
            Write-Warn 'Result: output was created, but timestamp warnings remain. Try without -SkipSettsRepair, or re-encode as a last resort.'
        }

        [IO.File]::Move($candidate, $resolvedOutputPath)
        Write-Host ('✅ Output: {0}' -f $resolvedOutputPath) -ForegroundColor Green
        [void](Remove-SourceTsAfterSuccess `
            -InputPath $resolvedInputPath `
            -OutputPath $resolvedOutputPath `
            -KeepSource:$KeepSource `
            -DeleteSource:$DeleteSource `
            -VerificationPassed:$verificationPassed `
            -TimestampStatsClean:$timestampStatsClean)
    }
    finally {
        if ((-not $KeepTemp) -and (Test-Path -LiteralPath $tempPath)) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-FolderTimestampScan {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Ffprobe,

        [Parameter(Mandatory = $true)]
        [System.IO.DirectoryInfo]$Folder,

        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo[]]$Files
    )

    Write-ToolHeader -Title 'TS Folder Timestamp Scan'
    Write-Host ('📁 Folder: {0}' -f $Folder.FullName)
    Write-Host ('🔎 Files:  {0}' -f $Files.Count)
    $effectiveScanWorkers = [Math]::Min($ScanWorkers, $Files.Count)
    Write-Host ('⚙️  Workers: {0}' -f $effectiveScanWorkers)
    if ($MoveProblemFiles) {
        Write-Host ('📦 Problem files will move to: {0}' -f (Join-Path -Path $Folder.FullName -ChildPath $ProblemFolderName)) -ForegroundColor Magenta
    }

    $results = New-Object System.Collections.Generic.List[object]
    $scanInvocations = New-Object System.Collections.Generic.List[object]
    $runspacePool = $null
    try {
        $initialSessionState = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        foreach ($functionName in @(
            'ConvertTo-WindowsCommandLineArgument',
            'Set-ProcessStartInfoArguments',
            'Get-TimestampStats',
            'Get-TimestampIssueInfo'
        )) {
            $definition = (Get-Command -Name $functionName -CommandType Function).Definition
            $entry = New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($functionName, $definition)
            $initialSessionState.Commands.Add($entry)
        }

        $runspacePool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(
            1,
            $effectiveScanWorkers,
            $initialSessionState,
            $Host
        )
        $runspacePool.Open()

        $workerScript = {
            param(
                [string]$WorkerFfprobe,
                [string]$WorkerInputPath
            )

            $ErrorActionPreference = 'Stop'
            $workerStats = @(Get-TimestampStats -Ffprobe $WorkerFfprobe -InputPath $WorkerInputPath)
            $workerIssueInfo = Get-TimestampIssueInfo -Stats $workerStats
            return [pscustomobject]@{
                Stats = $workerStats
                IssueInfo = $workerIssueInfo
            }
        }

        foreach ($file in $Files) {
            $workerPowerShell = [PowerShell]::Create()
            $workerPowerShell.RunspacePool = $runspacePool
            [void]$workerPowerShell.AddScript($workerScript.ToString()).AddArgument($Ffprobe).AddArgument($file.FullName)
            $scanInvocations.Add([pscustomobject]@{
                File = $file
                PowerShell = $workerPowerShell
                AsyncResult = $workerPowerShell.BeginInvoke()
            }) | Out-Null
        }

        $index = 0
        foreach ($scanInvocation in $scanInvocations) {
            $index++
            $file = $scanInvocation.File
            $issueInfo = $null
            try {
                $workerOutput = @($scanInvocation.PowerShell.EndInvoke($scanInvocation.AsyncResult))
                if ($workerOutput.Count -ne 1 -or -not $workerOutput[0].IssueInfo) {
                    throw "Timestamp worker returned an invalid result for '$($file.FullName)'."
                }
                $issueInfo = $workerOutput[0].IssueInfo
                Write-StatusLine -Index $index -Total $Files.Count -FileName $file.Name -IssueInfo $issueInfo

                $movedTo = ''
                if ($MoveProblemFiles -and $issueInfo.IsProblem) {
                    $movedTo = Move-ProblemTsFile -File $file -FolderRoot $Folder.FullName
                }

                $results.Add([pscustomobject]@{
                    File = $file.Name
                    Status = $issueInfo.Status
                    Summary = $issueInfo.Summary
                    MovedTo = $movedTo
                }) | Out-Null
            }
            catch {
                Write-Bad ('[{0}/{1}] {2} — SCAN FAILED — {3}' -f $index, $Files.Count, $file.Name, $_.Exception.Message)
                $results.Add([pscustomobject]@{
                    File = $file.Name
                    Status = 'ERROR'
                    Summary = $_.Exception.Message
                    MovedTo = ''
                }) | Out-Null
            }
        }
    }
    finally {
        foreach ($scanInvocation in $scanInvocations) {
            if ($scanInvocation.PowerShell.InvocationStateInfo.State -notin @('Completed', 'Failed', 'Stopped')) {
                $scanInvocation.PowerShell.Stop()
            }
            $scanInvocation.PowerShell.Dispose()
        }
        if ($runspacePool) {
            $runspacePool.Close()
            $runspacePool.Dispose()
        }
    }

    $problemCount = @($results | Where-Object { $_.Status -eq 'PROBLEM' }).Count
    $warningCount = @($results | Where-Object { $_.Status -eq 'WARN' }).Count
    $okCount = @($results | Where-Object { $_.Status -eq 'OK' }).Count
    $errorCount = @($results | Where-Object { $_.Status -eq 'ERROR' }).Count

    Write-Host ''
    Write-Host '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' -ForegroundColor DarkGray
    Write-Host ('📊 Summary: ✅ OK {0} | ⚠️ WARN {1} | ❌ PROBLEM {2} | 🚫 ERROR {3}' -f $okCount, $warningCount, $problemCount, $errorCount)
    if ($MoveProblemFiles -and ($problemCount -gt 0)) {
        Write-Host ('📦 Moved {0} problem file(s) to {1}' -f $problemCount, (Join-Path -Path $Folder.FullName -ChildPath $ProblemFolderName)) -ForegroundColor Magenta
    }
    Write-Host '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' -ForegroundColor DarkGray

    if ($errorCount -gt 0) {
        exit 1
    }
}

Assert-SourceCleanupRequest -KeepSource:$KeepSource -DeleteSource:$DeleteSource -NoVerify:$NoVerify
if (-not ('EncodeRepair.TimestampProbe' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'lib\TimestampProbe.cs') }

$ffmpeg = Resolve-RequiredCommand -Name 'ffmpeg'
$ffprobe = Resolve-RequiredCommand -Name 'ffprobe'
$resolvedPath = (Resolve-Path -LiteralPath $Path).Path
$targetItem = Get-Item -LiteralPath $resolvedPath

if ($MoveProblemFiles -and -not $AnalyzeOnly) {
    throw '-MoveProblemFiles requires -AnalyzeOnly.'
}
if ($MoveProblemFiles -and -not $targetItem.PSIsContainer) {
    throw '-MoveProblemFiles is only supported for folder scans.'
}

if ($targetItem.PSIsContainer) {
    if ($OutputPath) {
        throw '-OutputPath is only supported for single-file mode.'
    }

    $searchMode = if ($Recurse) { 'recursive' } else { 'top-level' }
    $tsFiles = @(Get-ChildItem -LiteralPath $resolvedPath -Filter '*.ts' -File -Recurse:$Recurse | Sort-Object FullName)
    Write-ToolHeader -Title 'TS Folder Batch'
    Write-Host ('📁 Folder: {0}' -f $resolvedPath)
    Write-Host ('🔎 Mode:   {0} .ts scan' -f $searchMode)
    Write-Host ('🎞️  Files:  {0}' -f $tsFiles.Count)

    if ($tsFiles.Count -eq 0) {
        Write-Warn 'No .ts files found.'
        Wait-ForUserIfRequested
        return
    }

    if ($AnalyzeOnly) {
        Invoke-FolderTimestampScan -Ffprobe $ffprobe -Folder $targetItem -Files $tsFiles
        Wait-ForUserIfRequested
        return
    }

    $failures = @(Invoke-TsRemuxBatch -Files $tsFiles -Ffmpeg $ffmpeg -Ffprobe $ffprobe)

    Write-Host ''
    Write-Host ('📊 Batch complete. Files: {0} | Failures: {1}' -f $tsFiles.Count, $failures.Count)
    if ($failures.Count -gt 0) {
        $failures | Format-Table -AutoSize | Out-String | Write-Host
        Wait-ForUserIfRequested
        exit 1
    }

    Wait-ForUserIfRequested
    return
}

Invoke-TsTimestampRemux -Ffmpeg $ffmpeg -Ffprobe $ffprobe -InputPath $resolvedPath -RequestedOutputPath $OutputPath
Wait-ForUserIfRequested
