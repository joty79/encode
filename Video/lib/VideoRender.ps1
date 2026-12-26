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
            if ($avs) { $ffArgs += '-shortest' }
            $ffArgs += $stage
            $ffmpegExitCode = Invoke-FFmpegWithProgress -FFmpegArgs $ffArgs -TotalSec $Plan.Duration -Label $label
            if ($ffmpegExitCode -eq 0) { break }
            if (-not $gpu) { throw "FFmpeg encoding failed with exit code $ffmpegExitCode." }
            Write-Host "NVDEC attempt failed ($ffmpegExitCode). Retrying with CPU decode." -ForegroundColor Yellow
            [IO.File]::Delete($stage)
            $gpu = $false
        } while ($true)

        $result = Get-Item -LiteralPath $stage -ErrorAction Stop
        if ($result.Length -le 0) { throw 'Empty output file.' }
        $json = & ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height:format=bit_rate -of json $stage
        $outputProbeExitCode = $LASTEXITCODE
        if ($outputProbeExitCode -ne 0) { throw "Output probe failed with exit code $outputProbeExitCode." }
        $probe = ($json -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop
        $stream = $probe.streams[0]
        if ($stream.codec_name -ne 'h264' -or [int]$stream.width -le 0 -or [int]$stream.height -le 0) {
            throw 'Invalid video stream in encoded output.'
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
        if ($avs) { Remove-Item -LiteralPath $avs -Force -ErrorAction SilentlyContinue }
    }
}
