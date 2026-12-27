function Invoke-FFmpegWithProgress {
    param(
        [Parameter(Mandatory)][string[]]$FFmpegArgs,
        [Parameter(Mandatory)][double]$TotalSec,
        [string]$Label
    )

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $lastPercent = -1
    $speed = "?"
    $percent = 0

    & ffmpeg @FFmpegArgs 2>&1 | ForEach-Object {

        $line = $_.ToString().Trim()

        if ($line -match '^out_time_ms=(\d+)$') {
            $outSec = [double]$matches[1] / 1000000.0
            if ($TotalSec -gt 0) {
                $percent = [math]::Min(100, [math]::Floor(($outSec / $TotalSec) * 100))
            }
        }
        elseif ($line -match '^speed=([\d\.]+)x$') {
            $speed = $matches[1]
        }
        elseif ($line -eq 'progress=continue') {

            if ($Label) {
                if ($lastPercent -eq -1 -or $percent -ge $lastPercent + 10) {
                    Write-Host "[$Label] $percent% | speed ${speed}x" -ForegroundColor Cyan
                    $lastPercent = $percent
                }
            } elseif ($percent -ne $lastPercent) {
                $elapsed = [TimeSpan]::FromMilliseconds($sw.ElapsedMilliseconds).ToString("hh\:mm\:ss")
                Write-Host "`rProgress: " -NoNewline -ForegroundColor White
                Write-Host "$percent%" -NoNewline -ForegroundColor Cyan
                Write-Host " | speed " -NoNewline -ForegroundColor White
                Write-Host "${speed}x" -NoNewline -ForegroundColor Cyan
                Write-Host " | elapsed " -NoNewline -ForegroundColor White
                Write-Host "$elapsed   " -NoNewline -ForegroundColor Cyan

                $lastPercent = $percent
            }
        }
        elseif ($line -eq 'progress=end' -and -not $Label) {
            $elapsed = [TimeSpan]::FromMilliseconds($sw.ElapsedMilliseconds).ToString("hh\:mm\:ss")
            Write-Host "`rProgress: " -NoNewline -ForegroundColor White
            Write-Host "100%" -NoNewline -ForegroundColor Green
            Write-Host " | speed " -NoNewline -ForegroundColor White
            Write-Host "${speed}x" -NoNewline -ForegroundColor Green
            Write-Host " | elapsed= " -NoNewline -ForegroundColor White
            Write-Host "$elapsed    " -ForegroundColor Green

        }

        elseif ($line -and $line -notmatch '^[a-zA-Z0-9_]+=') {
            Write-Host $line -ForegroundColor Yellow
        }
    }
    $ffmpegExitCode = $LASTEXITCODE

    $sw.Stop()
    return $ffmpegExitCode
}

function Invoke-VideoRender {
    param([Parameter(Mandatory)]$Plan, [switch]$Parallel)

    $stage = $null
    $avs = $Plan.Avs
    $file = $Plan.File
    $target = [IO.Path]::Combine($file.DirectoryName, 'encoded', $file.BaseName + '.mp4')
    $label = if ($Parallel) { $file.Name } else { '' }
    try {
        $dir = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        if ($avs) {
            # Use the actual QTGMC timeline. The container duration may describe a
            # longer audio track. AviSynth reports the frame count without a decode pass.
            $raw = & ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames,duration -of json $avs
            if ($LASTEXITCODE -ne 0) { throw 'Cannot probe the QTGMC timeline.' }
            $timeline = (($raw -join '') | ConvertFrom-Json -ErrorAction Stop).streams[0]
            $expectedFrames = [long]$timeline.nb_frames
            $videoEnd = [string]$timeline.duration
            if ($expectedFrames -lt 1 -or $videoEnd -notmatch '^\d+(\.\d+)?$' -or [double]$videoEnd -le 0) {
                throw 'Invalid QTGMC timeline.'
            }
            if ($Plan.HasAudio -and $null -ne $Plan.AudioOffset -and $Plan.AudioOffset -ge [double]$videoEnd) {
                throw 'Audio starts at or after the last video frame ends.'
            }
        }
        $gpu = $Plan.Nvdec
        do {
            $stage = [IO.Path]::Combine($dir.FullName, ".encode-$([guid]::NewGuid().ToString('N')).mp4")
            # Recoverable decoder errors can silently drop frames while preserving duration.
            # Require both the GPU attempt and the software retry to fail on these errors.
            $ffArgs = @('-nostdin', '-n', '-xerror', '-loglevel', 'error', '-progress', 'pipe:1', '-nostats')
            if ($gpu) {
                Write-Host "NVDEC -> NVENC ($($file.Name))" -ForegroundColor Cyan
                $ffArgs += @('-hwaccel', 'cuda', '-hwaccel_output_format', 'cuda')
            }
            if ($avs) { $ffArgs += @('-i', $avs) }
            $audio = if ($avs) { '1:a:0?' } else { '0:a:0?' }
            $ffArgs += @('-i', $file.FullName, '-map', '0:v:0', '-map', $audio, '-avoid_negative_ts', 'make_zero')
            if ($gpu -and $Plan.CudaScale) {
                Write-Host "CUDA resize (Lanczos): $($Plan.CudaScale)" -ForegroundColor Cyan
                $ffArgs += @('-vf', $Plan.CudaScale)
            } else {
                $ffArgs += $Plan.Filters
            }
            if ($gpu) {
                # A software pixel format would force a transfer back from CUDA.
                $ffArgs += @($Plan.EncoderArgs | Where-Object { $_ -notin '-pix_fmt', 'yuv420p' })
            } else {
                $ffArgs += $Plan.EncoderArgs
            }
            $ffArgs += @('-c:a', 'aac', '-b:a', '160k')
            if ($avs -and $Plan.HasAudio) {
                # AviSynth starts video at zero. Restore the original signed A/V offset
                # once, independently of how the source demuxer normalized its timestamps.
                # Pad or trim only the audio so the video determines the end.
                $filter = "apad,atrim=end=$videoEnd"
                if ($null -ne $Plan.AudioOffset) {
                    $offset = $Plan.AudioOffset.ToString('0.######', [Globalization.CultureInfo]::InvariantCulture)
                    $filter = "asetpts=PTS-STARTPTS+($offset)/TB,$filter"
                }
                $ffArgs += @('-af', $filter)
            }
            # Keep fine-grained source timestamps. A 1/fps clock can round away VFR
            # intervals and the initial A/V offset. QTGMC supplies its own cadence.
            $ffArgs += @('-fps_mode:v', 'passthrough')
            if (-not $avs) { $ffArgs += @('-enc_time_base:v', 'demux') }
            $ffArgs += $stage
            $ffmpegExitCode = Invoke-FFmpegWithProgress -FFmpegArgs $ffArgs -TotalSec $Plan.Duration -Label $label
            if ($ffmpegExitCode -eq 0) { break }
            if (-not $gpu) { throw "FFmpeg encoding failed with exit code $ffmpegExitCode." }
            Write-Host "NVDEC attempt failed ($ffmpegExitCode). Retrying with CPU decode." -ForegroundColor Yellow
            [IO.File]::Delete($stage)
            # CPU scaling is exclusive. The owner drains other GPU work and retries
            # this plan once, without launching a second NVDEC attempt.
            if ($Parallel -and $Plan.CudaScale) { return [pscustomobject]@{ RetryCpuScale = $true } }
            $gpu = $false
        } while ($true)

        $result = Get-Item -LiteralPath $stage -ErrorAction Stop
        if ($result.Length -le 0) { throw 'Empty output file.' }
        # The mappings above put video first. Check both streams in the same probe.
        $json = & ffprobe -v error -show_entries stream=codec_type,codec_name,width,height,nb_frames,duration:format=bit_rate -of json $stage
        $outputProbeExitCode = $LASTEXITCODE
        if ($outputProbeExitCode -ne 0) { throw "Output probe failed with exit code $outputProbeExitCode." }
        $probe = ($json -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
        $stream = $probe.streams[0]
        if ($stream.codec_name -ne 'h264' -or [int]$stream.width -le 0 -or [int]$stream.height -le 0) {
            throw 'Invalid video stream in encoded output.'
        }
        if ($avs -and [long]$stream.nb_frames -ne $expectedFrames) {
            throw "QTGMC produced $expectedFrames frames but the MP4 contains $($stream.nb_frames)."
        }
        if ($Plan.HasAudio) {
            $sound = $probe.streams | Where-Object codec_type -eq audio | Select-Object -First 1
            if (-not $sound -or [double]$sound.duration -le 0) { throw 'Missing or empty output audio.' }
        }
        $current = Get-Item -LiteralPath $file.FullName -ErrorAction Stop
        if ($current.Length -ne $file.Length -or $current.LastWriteTimeUtc -ne $file.LastWriteTimeUtc) {
            throw 'Source changed during encoding.'
        }
        $mb = [math]::Round($result.Length / 1MB, 1)
        $rate = if ($probe.format.bit_rate) { [math]::Round($probe.format.bit_rate / 1MB, 2) } else { 'N/A' }
        [IO.File]::Move($stage, $target)
        $stage = $null
        Write-Host "DONE  $($file.Name)  |  $($stream.width)x$($stream.height)  |  $mb MB  |  $rate Mbps" -ForegroundColor Green
        return $file.FullName
    } catch {
        Write-Host "Error encoding $($file.Name). $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        if ($stage) { Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue }
        if ($avs) { Remove-Item -LiteralPath $avs, "$avs.ffindex" -Force -ErrorAction SilentlyContinue }
    }
}
