param (
    [string]$TargetPath = (Get-Location),
    [switch]$Batch,
    [switch]$SerialProbe,
    [ValidateSet('CPU', 'NVDEC')][string]$Decode = 'NVDEC',
    [ValidateRange(1,2)][int]$Jobs = 1,
    [ValidateSet('CPU', 'CUDA')][string]$ResizeEngine = 'CPU',
    [ValidateRange(0, 16384)][ValidateScript({ $_ % 2 -eq 0 })][int]$ResizeWidth = 0,
    # Queue manager hands over the exact snapshot it has preflighted.
    [Parameter(DontShow)][object]$QueuePlan,
    [Parameter(DontShow)][Collections.Generic.HashSet[string]]$Completed,
    [Parameter(DontShow)][scriptblock]$Checkpoint
)

. (Join-Path $PSScriptRoot 'lib\VideoBatch.ps1')
$renderLibrary = Join-Path $PSScriptRoot 'lib\VideoRender.ps1'
. $renderLibrary

# ===============================
# DEFAULTS
# ===============================
$defaultNvencQP = 22
$defaultX264CRF = 19
$defaultGOPSeconds = 1

$nvencQP = $defaultNvencQP
$x264CRF = $defaultX264CRF
$encoderPreference = "auto"
$gopSeconds = $defaultGOPSeconds

# ===============================
# BATCH SETTINGS FILE
# ===============================
$batchSettingsFile = Join-Path $PSScriptRoot "queue\batch_settings.json"


# ===============================
# FUNCTIONS
# ===============================

function Test-H264NvencAvailable {
    param([switch]$AsJob)
    $ffmpegCommand = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if (-not $ffmpegCommand) {
        return $false
    }

    $probeArgs = @(
        "-nostdin", "-hide_banner",
        "-loglevel", "error",
        "-f", "lavfi",
        "-i", "color=c=black:s=256x256:r=1:d=0.04",
        "-frames:v", "1",
        "-an",
        "-c:v", "h264_nvenc",
        "-f", "null",
        "NUL"
    )

    # The menu can read metadata while the driver initializes. Use the same
    # one-frame encode as the serial probe, without an extra PowerShell worker.
    if ($AsJob) {
        if ($ffmpegCommand.CommandType -ne 'Application' -or $PSVersionTable.PSVersion.Major -lt 7) { return }
        $start = [Diagnostics.ProcessStartInfo]::new($ffmpegCommand.Source)
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardError = $true
        foreach ($arg in $probeArgs) { $start.ArgumentList.Add($arg) }
        $process = $null
        try {
            $process = [Diagnostics.Process]::Start($start)
            return @{ Process = $process; ErrorText = $process.StandardError.ReadToEndAsync() }
        } catch {
            if ($process) { Stop-VideoProbeProcess $process }
            # Fall back to the original synchronous probe if launch failed.
            return
        }
    }

    & ffmpeg @probeArgs 2>&1 | Out-Null
    $ffmpegExitCode = $LASTEXITCODE
    return ($ffmpegExitCode -eq 0)
}

function Stop-VideoProbeProcess($Process) {
    try {
        if (-not $Process.HasExited) { $Process.Kill(); [void]$Process.WaitForExit(1000) }
    } catch { Write-Verbose "Video probe cleanup: $($_.Exception.Message)" }
    finally { $Process.Dispose() }
}

function Resolve-VideoEncoder {
    param(
        [Parameter(Mandatory)][ValidateSet("auto", "nvenc", "x264")][string]$Preference,
        [Parameter(Mandatory)][bool]$NvencAvailable
    )

    if ($Preference -eq "x264") {
        return "x264"
    }

    if ($NvencAvailable) {
        return "nvenc"
    }

    return "x264"
}

function Get-VideoEncoderArguments {
    param(
        [Parameter(Mandatory)][ValidateSet("nvenc", "x264")][string]$Encoder,
        [Parameter(Mandatory)][ValidateRange(0, 51)][int]$NvencQP,
        [Parameter(Mandatory)][ValidateRange(0, 51)][int]$X264CRF,
        [Parameter(Mandatory)][ValidateRange(1, 100000)][int]$MaxMbps,
        [Parameter(Mandatory)][ValidateRange(1, 100000)][int]$GopFrames
    )

    if ($Encoder -eq "nvenc") {
        return @(
            "-c:v", "h264_nvenc", "-rc", "constqp", "-qp", "$NvencQP",
            "-maxrate", "$($MaxMbps)M", "-bufsize", "$($MaxMbps * 2)M",
            "-preset", "p5", "-profile:v", "high", "-pix_fmt", "yuv420p",
            "-g", "$GopFrames", "-bf", "0"
        )
    }

    return @(
        "-c:v", "libx264", "-crf", "$X264CRF",
        "-preset", "fast", "-profile:v", "high", "-pix_fmt", "yuv420p",
        "-g", "$GopFrames", "-bf", "3"
    )
}

function Get-ValidatedIntegerSetting {
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][int]$Minimum,
        [Parameter(Mandatory)][int]$Maximum,
        [Parameter(Mandatory)][int]$DefaultValue,
        [Parameter(Mandatory)][string]$Name
    )

    $parsedValue = 0
    if ([int]::TryParse([string]$Value, [ref]$parsedValue) -and
        $parsedValue -ge $Minimum -and
        $parsedValue -le $Maximum) {
        return $parsedValue
    }

    Write-Host "Invalid saved $Name value. Using default $DefaultValue." -ForegroundColor Yellow
    return $DefaultValue
}

function Get-InterlaceInfo {
    param([string]$InputPath)

    $idetOut = & ffmpeg -nostdin -hide_banner -loglevel info -i "$InputPath" `
        -map 0:v:0 -filter:v idet -frames:v 300 -an -sn -dn -f null - 2>&1
    $ffmpegExitCode = $LASTEXITCODE

    if ($ffmpegExitCode -ne 0) {
        return @{
            Succeeded  = $false
            ExitCode   = $ffmpegExitCode
            Interlaced = $false
            Field      = $null
        }
    }

    $text = $idetOut | Out-String

    $matches = [regex]::Matches(
        $text,
        'Multi frame detection:\s*TFF:\s*(\d+)\s*BFF:\s*(\d+)\s*Progressive:\s*(\d+)\s*Undetermined:\s*(\d+)'
    )

    if ($matches.Count -eq 0) {
        return @{ Succeeded = $true; ExitCode = 0; Interlaced = $null; Field = $null }
    }

    # TAKE LAST BLOCK (IMPORTANT)
    $m = $matches[$matches.Count - 1]

    $tff = [int]$m.Groups[1].Value
    $bff = [int]$m.Groups[2].Value

    if (($tff + $bff) -gt 0) {
        return @{
            Succeeded  = $true
            ExitCode   = 0
            Interlaced = $true
            Field      = if ($bff -gt $tff) { "BFF" } else { "TFF" }
        }
    }

    # No field evidence and no progressive votes means idet was inconclusive.
    $result = if ([int]$m.Groups[3].Value -gt 0) { $false } else { $null }
    return @{ Succeeded = $true; ExitCode = 0; Interlaced = $result; Field = $null }
}

function Test-QTGMCExtension([string]$Extension) {
    $Extension -in '.mpg', '.mpeg', '.vob'
}

function Format-InterlaceStatus($Info, $Scan) {
    if ($Scan) {
        if (-not $Scan.Succeeded) { return "Unknown (idet failed, exit $($Scan.ExitCode))" }
        if ($null -eq $Scan.Interlaced) { return 'Unknown (idet inconclusive)' }
        if ($Scan.Interlaced) { return "Yes, $($Scan.Field) (idet)" }
        return 'No (idet)'
    }
    switch ($Info.FieldOrder) {
        'progressive' { return 'No (metadata)' }
        { $_ -in 'tt','bb','tb','bt' } { return 'Yes (metadata)' }
        default { return 'Unknown (not scanned)' }
    }
}

function New-QTGMCAvs {
    param (
        [string]$InputPath,
        [string]$Field
    )

    $avs = Join-Path $env:TEMP ("qtgmc_" + [guid]::NewGuid() + ".avs")
    $assume = if ($Field -eq "BFF") { "AssumeBFF()" } else { "AssumeTFF()" }

    # Keep one private FFMS2 index for the AVS probe and render. MPEG-PS keyframe
    # seeks can return a neighbouring frame. Bound look-ahead to limit rewinds.
    @"
FFVideoSource("$InputPath", cachefile="$avs.ffindex", seekmode=0)
$assume
QTGMC(Preset="Slow", TR2=2, FPSDivisor=2)
Prefetch(14, 10)
"@ | Set-Content -LiteralPath $avs -Encoding utf8NoBOM -ErrorAction Stop

    return $avs
}

function Get-AudioSyncAnalysis {
    param([Parameter(Mandatory)]$JsonObj)

    # 1. Find Video & Audio Streams
    $vStream = $jsonObj.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1
    $aStream = $jsonObj.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1

    if (-not $aStream) {
        return @{ Text = "No Audio Stream"; IsRisky = $false; HasAudio = $false; Offset = $null }
    }

    # 2. Extract Data
    $codec  = ([string]$aStream.codec_name).ToUpperInvariant()
    $hz     = $aStream.sample_rate
    
    $vStart = $vStream.start_time
    $vDur   = if ($vStream.duration) { [double]$vStream.duration } else { [double]$jsonObj.format.duration }
    
    $aStart = $aStream.start_time
    $aDur   = if ($aStream.duration) { [double]$aStream.duration } else { $vDur }

    # 3. Calculate Differences (Sync Logic)
    $startDiff = if ($aStart -match '^-?\d+(\.\d+)?$' -and $vStart -match '^-?\d+(\.\d+)?$') {
        [double]$aStart - [double]$vStart
    }
    $durDiff   = $aDur - $vDur

    # 4. Format Output
    # Start Time Check (> 60ms is risky)
    if ($null -eq $startDiff) {
        $startStr = "Start: unknown"
        $risk = $true
    } elseif ([math]::Abs($startDiff) -gt 0.06) {
        $startStr = "⚠️ Offset: $($startDiff.ToString('N3'))s"
        $risk = $true
    } else {
        $startStr = "Start: OK"
        $risk = $false
    }

    # Duration Check (> 0.5s is risky)
    if ([math]::Abs($durDiff) -gt 0.5) {
        $durStr = "⚠️ Dur Diff: $($durDiff.ToString('N1'))s"
        $risk = $true
    } else {
        $durStr = "Dur: Match"
    }

    # Return formatted object
    return @{
        Text    = "Audio: $codec | $hz Hz | $startStr | $durStr"
        IsRisky = $risk
        HasAudio = $true
        Offset = $startDiff
    }
}
# ==========================================

# === UI helpers + Video info + Resize helpers (BEGIN) ===

function Write-LabelValue {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$Value
    )
    Write-Host ($Label) -NoNewline
    Write-Host ($Value) -ForegroundColor Green
}

function Read-LineOrEsc {
    param(
        [string]$Prompt = ""
    )

    if ($Prompt) { Write-Host $Prompt }

    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        $k = [Console]::ReadKey($true)

        if ($k.Key -eq [ConsoleKey]::Escape -or $k.Key -eq [ConsoleKey]::Subtract) {
            Write-Host ""
            return $null
        }

        if ($k.Key -eq [ConsoleKey]::Enter) {
            Write-Host ""
            return $sb.ToString()
        }

        if ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($sb.Length -gt 0) {
                $null = $sb.Remove($sb.Length - 1, 1)
                # erase char from console
                Write-Host "`b `b" -NoNewline
            }
            continue
        }

        # accept printable characters
        if ($k.KeyChar -ne [char]0) {
            $null = $sb.Append($k.KeyChar)
            Write-Host $k.KeyChar -NoNewline
        }
    }
}

function Test-NvdecInput {
    param([hashtable]$Video)

    # Keep high bit depth, HDR, alpha, rotation and interlaced material off the
    # direct NV12 -> H.264 path. Some WebM files omit field_order entirely.
    if ($Video['codec_name'] -notin 'h264','hevc','vp9','av1' -or
        $Video['pix_fmt'] -ne 'yuv420p' -or $Video['color_transfer'] -in 'smpte2084','arib-std-b67' -or
        ($Video['tags'] -and $Video.tags.PSObject.Properties['alpha_mode'] -and $Video.tags.alpha_mode -eq '1')) {
        return $false
    }
    foreach ($data in $Video['side_data_list']) {
        if ($data.PSObject.Properties['rotation'] -and $data.rotation -ne 0) { return $false }
    }
    return ($Video['field_order'] -eq 'progressive' -or
        ($Video.codec_name -in 'vp9','av1' -and (!$Video['field_order'] -or $Video['field_order'] -eq 'unknown')))
}

# One local file ahead. Keep probing optional and separate from render slots:
# the queue owner still rechecks the input and publishes in the usual way.
function Start-VideoReadAhead($File) {
    if ($SerialProbe -or $PSVersionTable.PSVersion.Major -lt 7 -or (Test-QTGMCExtension $File.Extension)) { return }
    $proc = $guard = $limit = $null
    $path = $File.FullName
    if ($path -notmatch '^[a-z]:[\\/]') { return }
    try {
        $root = [IO.Path]::GetPathRoot($path)
        if ([IO.DriveInfo]::new($root).DriveType -ne [IO.DriveType]::Fixed) { return }
        $app = $ExecutionContext.InvokeCommand.GetCommand('ffprobe', [Management.Automation.CommandTypes]::Application)
        if (-not $app) { return }
        $start = [Diagnostics.ProcessStartInfo]::new($app.Source)
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.Encoding]::UTF8
        foreach ($arg in (Get-VideoInfo $path -ArgumentsOnly)) { $start.ArgumentList.Add($arg) }
        # A same-size replacement could keep the old timestamp. Protect the
        # input only briefly, even if the current render stalls. The timer
        # calls Dispose in .NET without needing a PowerShell runspace.
        $guard = [IO.File]::OpenHandle($path, 'Open', 'Read', 'Read')
        $limit = [Threading.CancellationTokenSource]::new()
        $registration = $limit.Token.Register([Action]::CreateDelegate([Action], $guard, 'Dispose'))
        $limit.CancelAfter(3000)
        $proc = [Diagnostics.Process]::Start($start)
        @{ Path = $path; Guard = $guard; Limit = $limit; Registration = $registration; Process = $proc
           Out = $proc.StandardOutput.ReadToEndAsync(); Err = $proc.StandardError.ReadToEndAsync() }
    } catch {
        if ($limit) { $limit.Dispose() }
        if ($guard) { $guard.Dispose() }
        if ($proc) { Stop-VideoProbeProcess $proc }
        # A failed launch falls back to the synchronous path. A probe that ran
        # and rejected the media is an input failure and is never retried here.
        Write-Verbose "Could not start the next metadata probe. $($_.Exception.Message)"
    }
}

function Stop-VideoReadAhead($Job) {
    $Job.Limit.Dispose()
    $Job.Guard.Dispose()
    Stop-VideoProbeProcess $Job.Process
}

function Get-VideoInfo {
    param([string]$InputPath, [switch]$ArgumentsOnly, $ProbeJob)

    $entries = 'stream=codec_type,codec_name,start_time,duration,sample_rate,width,height,r_frame_rate,sample_aspect_ratio,display_aspect_ratio,pix_fmt,field_order,color_transfer:stream_side_data=rotation:stream_tags=alpha_mode'
    $probeArgs = @('-v','error','-show_entries',$entries,'-show_entries','format=duration,bit_rate','-of','json',$InputPath)
    if ($ArgumentsOnly) { return $probeArgs }
    if ($ProbeJob) {
        if ($ProbeJob.Path -cne $InputPath) { throw 'Unexpected metadata probe input.' }
        # An expired result is unusable even if the path and timestamps match.
        # Claim the guard atomically before handing any metadata to the planner.
        while (-not $ProbeJob.Limit.IsCancellationRequested) {
            if ($ProbeJob.Process.WaitForExit(100)) { break }
        }
        if ($ProbeJob.Limit.IsCancellationRequested -or -not $ProbeJob.Registration.Unregister()) { return }
        $ffprobeExitCode = $ProbeJob.Process.ExitCode
        $raw = $ProbeJob.Out.GetAwaiter().GetResult()
        $diagnostic = $ProbeJob.Err.GetAwaiter().GetResult().Trim()
        if ($diagnostic) { Write-Host $diagnostic -ForegroundColor Yellow }
    } else {
        $raw = & ffprobe @probeArgs
        $ffprobeExitCode = $LASTEXITCODE
    }
    if ($ffprobeExitCode -ne 0) {
        return @{ Succeeded = $false; ExitCode = $ffprobeExitCode; Error = "ffprobe failed with exit code $ffprobeExitCode." }
    }
    try {
        $json = ($raw -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
        $stream = $json.streams | Where-Object codec_type -eq video | Select-Object -First 1
        if (-not $stream) { throw 'No video stream' }
        # Optional ffprobe properties (including side data) may be absent entirely.
        $v = @{}
        foreach ($p in $stream.PSObject.Properties) { $v[$p.Name] = $p.Value }
        $format = @{}
        foreach ($p in $json.format.PSObject.Properties) { $format[$p.Name] = $p.Value }
        if ([int]$v.width -le 0 -or [int]$v.height -le 0 -or $v.r_frame_rate -notmatch '^([1-9]\d*)/([1-9]\d*)$') {
            throw 'Invalid dimensions or frame rate'
        }
        $fps = [double]$Matches[1] / [double]$Matches[2]
        return @{
            Succeeded = $true
            ExitCode = 0
            Probe = $json
            Width = [int]$v.width
            Height = [int]$v.height
            FPS = [math]::Round($fps, 2)
            FrameRate = $fps
            SAR = if ($v['sample_aspect_ratio']) { $v.sample_aspect_ratio } else { 'N/A' }
            DAR = if ($v['display_aspect_ratio']) { $v.display_aspect_ratio } else { 'N/A' }
            Bitrate = [double]$format['bit_rate']
            Duration = [math]::Max(0.0, [double]$format['duration'])
            FieldOrder = $v['field_order']
            CudaCompatible = Test-NvdecInput $v
        }
    } catch {
        return @{ Succeeded = $false; ExitCode = 0; Error = 'ffprobe returned incomplete or invalid video metadata.' }
    }
}

function Show-LimitWidthMenu {
    param([int]$InputWidth)

    $candidates = @(@(1920, 1280, 960, 640) | Where-Object { $_ -lt $InputWidth })

    while ($true) {
        Write-Host ""
        Write-Host "--- Resize: Limit width ---" -ForegroundColor Cyan
        Write-Host "--------------------------"
        
        Write-LabelValue "Input width: " "$InputWidth px"
        Write-Host ""        

        Write-Host "0) Keep original"
        for ($i = 0; $i -lt $candidates.Count; $i++) {
            Write-Host "$($i + 1)) $($candidates[$i])"
        }
        Write-Host "$($candidates.Count + 1)) Custom"
        Write-Host ""
        Write-Host "Press a " -ForegroundColor DarkGray -NoNewline
        Write-Host "number" -NoNewline
        Write-Host " to choose. Press " -ForegroundColor DarkGray -NoNewline
        Write-Host "ESC/-" -ForegroundColor Red -NoNewline
        Write-Host " to go back." -ForegroundColor DarkGray


        $k = [Console]::ReadKey($true)

        if ($k.Key -eq [ConsoleKey]::Escape -or $k.Key -eq [ConsoleKey]::Subtract) {
            return $null
        }

        # digits
        if ($k.KeyChar -ge '0' -and $k.KeyChar -le '9') {
            $choice = [int]([string]$k.KeyChar)

            if ($choice -eq 0) { return 0 }

            if ($choice -ge 1 -and $choice -le $candidates.Count) {
                return $candidates[$choice - 1]
            }

            if ($choice -eq ($candidates.Count + 1)) {
                Write-Host ""
                Write-Host "Custom width:" -ForegroundColor Cyan
                Write-Host "--------------------------"
            
                Write-Host "New width (even pixels): " -NoNewline
                $line = Read-LineOrEsc
                Write-Host ""                
                if ($null -eq $line) { continue }

                if ($line -match '^\d{1,5}$' -and [int]$line -ge 2 -and [int]$line -le 16384 -and [int]$line % 2 -eq 0) {
                    $cw = [int]$line
                    if ($cw -ge $InputWidth) {
                        Write-Host "Width >= input width. Resize will be skipped." -ForegroundColor Yellow
                        Start-Sleep -Milliseconds 600
                        return 0
                    }
                    return $cw
                }
                else {
                    Write-Host "Invalid value." -ForegroundColor Yellow
                    Start-Sleep -Milliseconds 600
                    continue
                }
            }
        }
    }
}

function Get-ActiveEncoder {
    return Resolve-VideoEncoder -Preference $encoderPreference -NvencAvailable $nvencAvailable
}

function Get-EncoderName {
    $activeEncoder = Get-ActiveEncoder
    if ($activeEncoder -eq "nvenc") {
        return "NVIDIA H.264 (NVENC)"
    }
    return "H.264 (x264 software)"
}

function Get-EncoderSelectionDisplay {
    $activeName = Get-EncoderName
    if ($encoderPreference -eq "auto") {
        return "Auto -> $activeName"
    }
    if ($encoderPreference -eq "nvenc" -and -not $nvencAvailable) {
        return "NVIDIA requested -> x264 fallback (NVENC unavailable)"
    }
    return $activeName
}

function Get-QualityLabel {
    if ((Get-ActiveEncoder) -eq "nvenc") {
        return "NVENC QP"
    }
    return "x264 CRF"
}

function Get-QualityValue {
    if ((Get-ActiveEncoder) -eq "nvenc") {
        return $nvencQP
    }
    return $x264CRF
}

# ===============================
# FILE COLLECTION
# ===============================
# Only MPG/MPEG/VOB need an idet result to decide whether to use QTGMC.
# Skip failed queue entries without carrying detection over to the next file.
$previewIndex = 0
$probeJob = $null
try {
    if (-not $Batch -and -not $SerialProbe) { $probeJob = Test-H264NvencAvailable -AsJob }
    try {
        $plan = if ($QueuePlan) { $QueuePlan } else { Get-VideoBatch -Paths @($TargetPath) }
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
    $files = $plan.Files
    if (-not $files.Count) { exit 1 }
    if ($null -eq $Completed) { $Completed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }

    if (-not $Batch) {
        for (; $previewIndex -lt $files.Count; $previewIndex++) {
            $first = $files[$previewIndex].FullName
            $vi = Get-VideoInfo $first
            if (-not $vi.Succeeded) {
                Write-Host "$first  $($vi.Error)" -ForegroundColor Red
                continue
            }
            $interlaceInfo = $null
            $autoScan = Test-QTGMCExtension $files[$previewIndex].Extension
            if (-not $autoScan) { break }
            Write-Host 'Checking for interlacing (up to 300 frames)...' -ForegroundColor Cyan
            $interlaceInfo = Get-InterlaceInfo $first
            if ($interlaceInfo.Succeeded) { break }
            Write-Host "$first  FFmpeg idet failed with exit code $($interlaceInfo.ExitCode)." -ForegroundColor Red
        }
        if ($previewIndex -eq $files.Count) { exit 1 }
        $firstAvgMbps = if ($vi.Bitrate) { [math]::Round($vi.Bitrate / 1MB, 2) } else { 'N/A' }
    }

    if ($probeJob) {
        $nvencAvailable = $probeJob.Process.WaitForExit(5000) -and $probeJob.Process.ExitCode -eq 0
    } elseif (-not $Batch) {
        $nvencAvailable = Test-H264NvencAvailable
    }
} finally {
    if ($probeJob) { Stop-VideoProbeProcess $probeJob.Process }
}

function Get-ResizeDisplay {
    if ($resizeWidth) { return "$resizeWidth" }
    return "$($vi.Width) (input)"
}

function Print-IntroScreen {
    Write-Host ""
    Write-Host "Input file information:" -ForegroundColor Cyan
    Write-Host "-----------------------"
    Write-LabelValue "File: " "$first"
    Write-LabelValue "Resolution: " "$($vi.Width)x$($vi.Height)"
    Write-LabelValue "Frame rate: " "$($vi.FPS) fps"
    Write-LabelValue "Interlaced: " (Format-InterlaceStatus $vi $interlaceInfo)
    Write-LabelValue "Avg bitrate: " "$firstAvgMbps Mbps"

    # === [NEW] AUDIO SYNC DISPLAY IN MENU ===
    $aCheckMenu = Get-AudioSyncAnalysis -JsonObj $vi.Probe
    
    Write-Host "Audio Status: " -NoNewline
    if ($aCheckMenu.IsRisky) {
        Write-Host $aCheckMenu.Text -ForegroundColor Yellow
    } else {
        Write-Host $aCheckMenu.Text -ForegroundColor Green
    }
    # ========================================

    Write-Host ""
    Write-Host "Default encoding settings:" -ForegroundColor Cyan
    Write-Host "--------------------------"
    Write-LabelValue "Encoder: " "$(Get-EncoderSelectionDisplay)"
    Write-LabelValue "Decode / NVENC jobs: " "$Decode / $Jobs"
    Write-LabelValue "$(Get-QualityLabel): " "$(Get-QualityValue)"
    Write-LabelValue "Resize: " "$(Get-ResizeDisplay) / $ResizeEngine"
    Write-LabelValue "Keyframe (GOP): " "$defaultGOPSeconds second (approx)"
    Write-Host ""
    Write-Host "Press " -ForegroundColor DarkGray -NoNewline
    Write-Host "ENTER" -ForegroundColor Green -NoNewline
    Write-Host " to start encoding with defaults" -ForegroundColor DarkGray

    Write-Host "Press " -ForegroundColor DarkGray -NoNewline
    Write-Host "NUMPAD [+]" -ForegroundColor Red -NoNewline
    Write-Host " to change settings" -ForegroundColor DarkGray
    if (-not $autoScan) {
        Write-Host "I" -ForegroundColor Cyan -NoNewline
        Write-Host "  Check interlacing with idet (up to 300 frames, information only)" -ForegroundColor DarkGray
    }

}

function Show-EncoderMenu {
    while ($true) {
        Write-Host ""
        Write-Host "--- Video encoder ---" -ForegroundColor Cyan
        Write-Host "--------------------------"
        Write-Host "1) Auto (NVENC when available, otherwise x264)"
        Write-Host "2) NVIDIA H.264 (NVENC)" -NoNewline
        if (-not $nvencAvailable) {
            Write-Host " - unavailable" -ForegroundColor Yellow
        }
        else {
            Write-Host ""
        }
        Write-Host "3) H.264 (x264 software)"
        Write-Host ""
        Write-Host "Current: " -NoNewline -ForegroundColor DarkGray
        Write-Host "$(Get-EncoderSelectionDisplay)" -ForegroundColor Green
        Write-Host "Press 1/2/3 to choose, or ESC/- to go back." -ForegroundColor DarkGray

        $key = [Console]::ReadKey($true)
        if ($key.Key -eq [ConsoleKey]::Escape -or $key.Key -eq [ConsoleKey]::Subtract) {
            return
        }

        switch ($key.KeyChar) {
            '1' {
                $script:encoderPreference = "auto"
                return
            }
            '2' {
                if (-not $nvencAvailable) {
                    Write-Host "NVENC is not functional on this system. Auto/x264 will be used." -ForegroundColor Yellow
                    Start-Sleep -Milliseconds 900
                    continue
                }
                $script:encoderPreference = "nvenc"
                return
            }
            '3' {
                $script:encoderPreference = "x264"
                return
            }
        }
    }
}

function Show-SettingsMenu {
    while ($true) {
        Write-Host ""
        Write-Host "Settings menu:" -ForegroundColor Cyan
        Write-Host "--------------------------"

        Write-Host "1) " -NoNewline
        Write-Host "$(Get-QualityLabel): " -NoNewline
        Write-Host "$(Get-QualityValue)" -ForegroundColor Green

        Write-Host "2) " -NoNewline
        Write-Host "Resize: " -NoNewline
        Write-Host "$(Get-ResizeDisplay)" -ForegroundColor Green

        Write-Host "3) " -NoNewline
        Write-Host "GOP: " -NoNewline
        Write-Host "$gopSeconds second(s)" -ForegroundColor Green

        Write-Host "4) " -NoNewline
        Write-Host "Encoder: " -NoNewline
        Write-Host "$(Get-EncoderSelectionDisplay)" -ForegroundColor Green
        Write-Host "5) Decode: $Decode (NVDEC for compatible H.264, HEVC, VP9 and AV1, automatic CPU fallback)"
        Write-Host "6) NVENC jobs: $Jobs (includes CUDA resize, CPU filters and QTGMC stay serial)"
        Write-Host "7) Resize engine: $ResizeEngine (CUDA Lanczos needs NVDEC, otherwise CPU)"

        Write-Host ""
        Write-Host "Press " -ForegroundColor DarkGray -NoNewline
        Write-Host "1/2/3/4/5/6/7" -NoNewline
        Write-Host " to edit. " -ForegroundColor DarkGray -NoNewline
        Write-Host "ENTER" -ForegroundColor Green -NoNewline
        Write-Host " to continue. " -ForegroundColor DarkGray



        $k = [Console]::ReadKey($true)

        if ($k.Key -eq [ConsoleKey]::Enter) {
            return $true
        }
        if ($k.Key -eq [ConsoleKey]::Escape -or $k.Key -eq [ConsoleKey]::Subtract) {
            return $false
        }

        switch ($k.KeyChar) {
            '1' {
                while ($true) {
                    $qualityLabel = Get-QualityLabel
                    Write-Host ""
                    Write-Host "--- $qualityLabel ---" -ForegroundColor Cyan
                    Write-Host "--------------------------"                                     
                    Write-LabelValue "Current ${qualityLabel}: " "$(Get-QualityValue)"
                    Write-Host ""
                    Write-Host "Type new " -ForegroundColor DarkGray -NoNewline
                    Write-Host "$qualityLabel" -NoNewline
                    Write-Host " and press " -ForegroundColor DarkGray -NoNewline
                    Write-Host "ENTER " -ForegroundColor Green -NoNewline
                    Write-Host "Or " -ForegroundColor DarkGray -NoNewline
                    Write-Host "ESC/-" -ForegroundColor Red -NoNewline
                    Write-Host " to go back." -ForegroundColor DarkGray


                    Write-Host "New $qualityLabel value: " -NoNewline
                    $line = Read-LineOrEsc


                    if ($null -eq $line) { break }

                    if ($line -match '^\d+$' -and [int]$line -le 51) {
                        if ((Get-ActiveEncoder) -eq "nvenc") {
                            $script:nvencQP = [int]$line
                        }
                        else {
                            $script:x264CRF = [int]$line
                        }
                        break
                    }
                    else {
                        Write-Host "Invalid value." -ForegroundColor Yellow
                        Start-Sleep -Milliseconds 600
                    }
                }
            }
            '2' {
                $rw = Show-LimitWidthMenu -InputWidth $vi.Width
                if ($null -ne $rw) { $script:resizeWidth = $rw }
            }
            '3' {
                while ($true) {
                    Write-Host ""
                    Write-Host "--- GOP (seconds) ---" -ForegroundColor Cyan
                    Write-Host "--------------------------"                                                         
                    Write-LabelValue "Current GOP: " "$gopSeconds second(s)"
                    Write-Host ""
                    Write-Host "Type new " -ForegroundColor DarkGray -NoNewline
                    Write-Host "GOP" -NoNewline
                    Write-Host " seconds and press " -ForegroundColor DarkGray -NoNewline
                    Write-Host "ENTER " -ForegroundColor Green -NoNewline
                    Write-Host "Press " -ForegroundColor DarkGray -NoNewline
                    Write-Host "ESC/-" -ForegroundColor Red -NoNewline
                    Write-Host " to go back." -ForegroundColor DarkGray


                    Write-Host "New GOP value: " -NoNewline
                    $line = Read-LineOrEsc

                    if ($null -eq $line) { break }

                    if ($line -match '^\d+$') {
                        $script:gopSeconds = [int]$line
                        if ($script:gopSeconds -lt 1) { $script:gopSeconds = 1 }

                        break
                    }
                    else {
                        Write-Host "Invalid value." -ForegroundColor Yellow
                        Start-Sleep -Milliseconds 600
                    }
                }
            }
            '4' { Show-EncoderMenu }
            '5' { $script:Decode = if ($Decode -eq 'CPU') { 'NVDEC' } else { 'CPU' } }
            '6' { $script:Jobs = 3 - $Jobs }
            '7' { $script:ResizeEngine = if ($ResizeEngine -eq 'CPU') { 'CUDA' } else { 'CPU' } }
        }
    }
}


if (-not $Batch) {
    # Intro loop: ENTER = defaults, NUMPAD + = settings, I = optional idet
    while ($true) {
        Print-IntroScreen
        $k = [Console]::ReadKey($true)

        if (-not $autoScan -and $k.Key -eq [ConsoleKey]::I) {
            Write-Host 'Checking for interlacing (up to 300 frames)...' -ForegroundColor Cyan
            $interlaceInfo = Get-InterlaceInfo $first
            continue
        }
        if ($k.Key -eq [ConsoleKey]::Enter) {
            break
        }

        if ($k.Key -eq [ConsoleKey]::Add -or $k.Key -eq [ConsoleKey]::OemPlus) {
            $go = Show-SettingsMenu
            if ($go) { break }
            continue
        }
    }

    # SAVE SETTINGS FOR BATCH
    $settings = @{
        EncoderPreference = $encoderPreference
        NvencQP           = $nvencQP
        X264CRF           = $x264CRF
        QP                = $nvencQP
        ResizeWidth       = $resizeWidth
        ResizeEngine      = $ResizeEngine
        GOP               = $gopSeconds
        Decode            = $Decode
        Jobs              = $Jobs
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $batchSettingsFile))
    $settings | ConvertTo-Json | Set-Content -LiteralPath $batchSettingsFile -Encoding UTF8 -ErrorAction Stop
}
else {
    # LOAD SETTINGS FOR BATCH
    if (Test-Path -LiteralPath $batchSettingsFile) {
        $s = Get-Content -LiteralPath $batchSettingsFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if (-not $PSBoundParameters.ContainsKey('Decode') -and $s.Decode -in 'CPU', 'NVDEC') { $Decode = $s.Decode }
        if (-not $PSBoundParameters.ContainsKey('Jobs') -and $s.Jobs -in 1, 2) { $Jobs = $s.Jobs }

        if ($s.PSObject.Properties.Name -contains "EncoderPreference" -and
            @("auto", "nvenc", "x264") -contains $s.EncoderPreference) {
            $encoderPreference = [string]$s.EncoderPreference
        }
        if ($s.PSObject.Properties.Name -contains "NvencQP") {
            $nvencQP = Get-ValidatedIntegerSetting -Value $s.NvencQP -Minimum 0 -Maximum 51 `
                -DefaultValue $defaultNvencQP -Name "NVENC QP"
        }
        elseif ($s.PSObject.Properties.Name -contains "QP") {
            $nvencQP = Get-ValidatedIntegerSetting -Value $s.QP -Minimum 0 -Maximum 51 `
                -DefaultValue $defaultNvencQP -Name "NVENC QP"
        }
        if ($s.PSObject.Properties.Name -contains "X264CRF") {
            $x264CRF = Get-ValidatedIntegerSetting -Value $s.X264CRF -Minimum 0 -Maximum 51 `
                -DefaultValue $defaultX264CRF -Name "x264 CRF"
        }
        if (-not $PSBoundParameters.ContainsKey('ResizeEngine') -and $s.ResizeEngine -in 'CPU','CUDA') {
            $ResizeEngine = $s.ResizeEngine
        }
        if (-not $PSBoundParameters.ContainsKey('ResizeWidth') -and $s.ResizeWidth) {
            $resizeWidth = $s.ResizeWidth
        }
        $gopSeconds = Get-ValidatedIntegerSetting -Value $s.GOP -Minimum 1 -Maximum 3600 `
            -DefaultValue $defaultGOPSeconds -Name "GOP"
    }
}

# ===============================
# Build a fresh plan per file. Reuse preview data only for the same unchanged input.
# ===============================
function New-VideoPlan {
    param($File, $Preview, $Detection)
    $f = Get-Item -LiteralPath $File.FullName -ErrorAction Stop
    $sourcePath = $f.FullName
    if (-not $Preview -or $File.Length -ne $f.Length -or $File.LastWriteTimeUtc -ne $f.LastWriteTimeUtc) {
        $Preview = Get-VideoInfo $sourcePath
        $Detection = $null
    }
    if (-not $Preview.Succeeded) { throw $Preview.Error }
    $vi = $Preview
    $legacy = Test-QTGMCExtension $f.Extension
    if ($legacy -and -not $Detection) { $Detection = Get-InterlaceInfo $sourcePath }
    if ($Detection -and -not $Detection.Succeeded) { throw "FFmpeg idet failed with exit code $($Detection.ExitCode)." }
    $interlace = Format-InterlaceStatus $vi $Detection
    $mbps = [math]::Max(2.0, [math]::Floor($vi.Bitrate / 1MB))
    $avgMbps = if ($vi.Bitrate) { [math]::Round($vi.Bitrate / 1MB, 2) } else { 'N/A' }
    Write-Host (
        "Input: {0}x{1} @ {2} fps | Interlaced: {3} | Avg: {4} Mbps" -f `
            $vi.Width, $vi.Height, $vi.FPS, $interlace, $avgMbps
    ) -ForegroundColor DarkGray -NoNewline

    if ($activeEncoder -eq "nvenc") {
        Write-Host " | Encoder: NVENC | Cap: $mbps Mbps | QP: $nvencQP" -ForegroundColor DarkGray
    }
    else {
        Write-Host " | Encoder: x264 | Preset: fast | CRF: $x264CRF" -ForegroundColor DarkGray
    }

    # === [NEW] AUDIO SYNC DISPLAY IN LOOP ===
    $aCheck = Get-AudioSyncAnalysis -JsonObj $vi.Probe
    Write-Host "Audio Check: " -NoNewline -ForegroundColor DarkGray
    if ($aCheck.IsRisky) {
        Write-Host $aCheck.Text -ForegroundColor Yellow
    } else {
        Write-Host $aCheck.Text -ForegroundColor Green
    }
    # ========================================

    # GOP (seconds -> frames, approximate)
    $gopFrames = [math]::Max(1, [math]::Round($gopSeconds * $vi.FrameRate))
    $videoEncoderArgs = Get-VideoEncoderArguments `
        -Encoder $activeEncoder `
        -NvencQP $nvencQP `
        -X264CRF $x264CRF `
        -MaxMbps $mbps `
        -GopFrames $gopFrames

    # ===============================
    # VIDEO FILTERS (resize / SAR fix)
    # ===============================

    $vfArgs = @()
    $cudaScale = $null

    # Legacy DVD detection (anamorphic only)
    $isLegacyDVD = (
        $vi.Width -eq 720 -and
        ($vi.Height -eq 480 -or $vi.Height -eq 576) -and
        $vi.SAR -ne "1:1"
    )

    $compatible = $activeEncoder -eq 'nvenc' -and $vi.CudaCompatible -and -not $legacy -and -not $isLegacyDVD
    if ($isLegacyDVD) {

        # Parse DAR (e.g. "4:3", "16:9", "20:11")
        if ($vi.DAR -match '^(\d+):(\d+)$') {
            $darValue = [double]$matches[1] / [double]$matches[2]
        }
        else {
            $darValue = 0
        }

        # --- 16:9 DVD ---
        if ($darValue -gt 1.6) {

            Write-Host "Legacy DVD 16:9 detected – converting to square pixels" -ForegroundColor Red

            if ($vi.Height -eq 480) {
                # NTSC 16:9
                $vfArgs = @("-vf", "scale=854:480,setsar=1")
            }
            elseif ($vi.Height -eq 576) {
                # PAL 16:9
                $vfArgs = @("-vf", "scale=1024:576,setsar=1")
            }
        }
        else {
            # 4:3 DVD – DO NOT force 16:9
            Write-Host "Legacy DVD 4:3 detected – preserving aspect ratio" -ForegroundColor Green
            # no vfArgs → leave as-is
        }
    }
    elseif ($resizeWidth -and $resizeWidth -lt $vi.Width) {
        # Retain a software filter for the retry. Never upscale smaller batch members.
        $vfArgs = @("-vf", "scale=${resizeWidth}:-2")
        if ($compatible -and $Decode -eq 'NVDEC' -and $ResizeEngine -eq 'CUDA') {
            $cudaScale = "scale_cuda=${resizeWidth}:-2:interp_algo=lanczos:use_filters=1"
        }
    }

    $avs = $null
    if ($legacy -and $Detection.Interlaced) {
        Write-Host "Deinterlacing $($Detection.Field) with QTGMC" -ForegroundColor Green
        $avs = New-QTGMCAvs $sourcePath $Detection.Field
    }
    [pscustomobject]@{
        File = $f
        Duration = $vi.Duration
        Filters = $vfArgs
        EncoderArgs = $videoEncoderArgs
        Avs = $avs
        HasAudio = $aCheck.HasAudio
        AudioOffset = $aCheck.Offset
        CudaScale = $cudaScale
        Nvdec = $compatible -and $Decode -eq 'NVDEC' -and (-not $vfArgs.Count -or $cudaScale)
        Parallel = $compatible -and (-not $vfArgs.Count -or $cudaScale) -and $Jobs -eq 2 -and $PSVersionTable.PSVersion.Major -ge 7
    }
}

# Only the queue owner records a file, and only after its no-overwrite publication.
function Save-VideoResult($Path) {
    if ($Path -and $Completed.Add($Path) -and $Checkpoint) { & $Checkpoint $Completed }
}

function Wait-VideoSlot([switch]$Drain) {
    $retries = [Collections.Generic.List[object]]::new()
    while ($pending.Count -and ($Drain -or $pending.Count -eq 2 -or $retries.Count)) {
        $result = Receive-VideoRender $pending
        if ($result -is [string]) { Save-VideoResult $result }
        elseif ($result) { $retries.Add($result) }
    }
    foreach ($retry in $retries) { Save-VideoResult (Invoke-VideoRender -Plan $retry) }
}

$pool = $null
$pending = [Collections.Generic.List[object]]::new()
$readAhead = $null
try {
    if ($Batch) {
        # Read saved settings before touching the driver. CPU-only batches do
        # not need the GPU at all. For Auto/NVENC, overlap the two native probes.
        $nvencAvailable = $false
        if ($encoderPreference -ne 'x264') {
            $readAhead = Start-VideoReadAhead $files[0]
            $nvencAvailable = Test-H264NvencAvailable
        }
    }
    $activeEncoder = Get-ActiveEncoder
    if ($encoderPreference -eq 'nvenc' -and -not $nvencAvailable) {
        Write-Host "NVENC was requested but is unavailable. Falling back to x264 CRF $x264CRF." -ForegroundColor Yellow
    }
    for ($i = $previewIndex; $i -lt $files.Count; $i++) {
        # Release either slot as soon as its render finishes. Drain both before
        # idet/QTGMC so a long analysis cannot delay an earlier checkpoint.
        $f = $files[$i]
        if ($pending.Count) { Wait-VideoSlot -Drain:(Test-QTGMCExtension $f.Extension) }
        Write-Host "[$($i + 1) / $($files.Count)] Encoding: $($f.Name)" -ForegroundColor Cyan
        try {
            if ($i -eq $previewIndex -and -not $Batch) {
                # A failed optional scan does not make a non-QTGMC file unencodable.
                $detection = if ($interlaceInfo -and $interlaceInfo.Succeeded) { $interlaceInfo }
                $job = New-VideoPlan $f $vi $detection
            } elseif ($readAhead) {
                try {
                    $preview = Get-VideoInfo $f.FullName -ProbeJob $readAhead
                    if ($preview) { $job = New-VideoPlan $f $preview }
                } finally { Stop-VideoReadAhead $readAhead; $readAhead = $null }
                if (-not $preview) { $job = New-VideoPlan $f }
            } else {
                $job = New-VideoPlan $f
            }
        } catch {
            Write-Host "Cannot prepare $($f.Name). $($_.Exception.Message)" -ForegroundColor Red
            if ($pending.Count -and $pending[0].Handle.IsCompleted) { Wait-VideoSlot -Drain }
            continue
        }
        if ($job.Parallel -and -not $pool -and $i + 1 -lt $files.Count) {
            try {
                $state = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
                $pool = [runspacefactory]::CreateRunspacePool(1, 2, $state, $Host)
                $pool.Open()
            } catch {
                if ($pool) { $pool.Dispose(); $pool = $null }
                $Jobs = 1
                Write-Warning 'Cannot start video workers. Continuing serially.'
            }
        }
        # Only the two-slot GPU path and short CPU batches benefited in testing.
        # Skip speculative I/O during long renders and deinterlacing.
        if ($i + 1 -lt $files.Count -and -not $job.Avs -and $job.Duration -gt 0 -and $job.Duration -le 60 -and
            (($pool -and $job.Parallel) -or $activeEncoder -eq 'x264')) {
            $readAhead = Start-VideoReadAhead $files[$i + 1]
        }
        if ($pool -and $job.Parallel) {
            if (Start-VideoRender $pool $pending $job $renderLibrary) { continue }
            $Jobs = 1
        }
        Wait-VideoSlot -Drain
        Save-VideoResult (Invoke-VideoRender -Plan $job)
    }
    Wait-VideoSlot -Drain
} finally {
    if ($readAhead) { Stop-VideoReadAhead $readAhead }
    foreach ($task in $pending) { $task.PS.Dispose() }
    if ($pool) { $pool.Dispose() }
}

$encodeFailureCount = $plan.Entries.Count - $Completed.Count
if ($encodeFailureCount -gt 0) {
    Write-Host "Encoding completed with $encodeFailureCount failure(s)." -ForegroundColor Red
} else {
    Write-Host "All encodes completed." -ForegroundColor Green
}
if (-not $Batch -and -not $QueuePlan -and -not $env:RUN_FROM_QUEUE) { Read-Host "Press ENTER to close" }
if ($encodeFailureCount) { exit 1 }
exit 0
