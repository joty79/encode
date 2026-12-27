# Bounded FFmpeg/ffprobe pipeline. A slot owns one child process at a time.
# Only this PowerShell thread handles input, publishes results or reports progress.

function Get-AudioSsdLimit([int]$LogicalProcessors = [Environment]::ProcessorCount) {
    # One file per pair of available CPU threads, capped at the menu's maximum.
    [Math]::Clamp(($LogicalProcessors -shr 1), 1, 8)
}

function Get-AudioBatchLimit($Files, [int]$Jobs) {
    foreach ($item in $Files) { $item.SerialDisk = $null }
    if ($Jobs) { return [Math]::Min($Files.Count, $Jobs) }
    if ($Files.Count -le 1) { return $Files.Count }
    $storage = Join-Path $PSScriptRoot '..\lib\MediaStorage.ps1'
    if (-not [IO.File]::Exists($storage)) { return 1 }
    . $storage
    $roots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Files) { [void]$roots.Add([IO.Path]::GetPathRoot($item.Path)) }
    $map = Get-MediaStorageMap -Roots @($roots)
    $slowDisks = [Collections.Generic.HashSet[string]]::new()
    $slots = 0
    foreach ($item in $Files) {
        $disk = $map[[IO.Path]::GetPathRoot($item.Path)]
        if ($disk.Kind -eq 'SSD') { $slots++ }
        else {
            $item.SerialDisk = $disk.Key
            if ($slowDisks.Add($disk.Key)) { $slots++ }
        }
    }
    [Math]::Min($slots, (Get-AudioSsdLimit))
}

# Keep only the head of each HDD/unknown queue eligible until its probe or
# encode + verify finishes. The caller's file list stays in retry order.
function New-AudioWorkQueue($Files, [switch]$LongFirst) {
    # Start long conversions early so the last wave doesn't leave most cores
    # idle. Keep serial disks in their original order and never reorder retries.
    if ($LongFirst -and $Files.Where({ $_.Info.Duration -ne $Files[0].Info.Duration }, 'First').Count) {
        $Files = @($Files | Sort-Object -Stable -Descending {
            if (-not $_['SerialDisk'] -and $_.Info.Duration -match '^\d+(\.\d+)?$') { [double]$_.Info.Duration }
            else { 0.0 }
        })
    }
    $ready = [Collections.Generic.LinkedList[object]]::new()
    $waiting = @{}
    foreach ($item in $Files) {
        $key = $item['SerialDisk']
        if ($key -and $waiting.ContainsKey($key)) { $waiting[$key].Enqueue($item) }
        else {
            if ($key) {
                $waiting[$key] = [Collections.Generic.Queue[object]]::new()
                # Start the serial lanes early so they can run alongside long SSD queues.
                [void]$ready.AddFirst($item)
            } else { [void]$ready.AddLast($item) }
        }
    }
    @{ Ready = $ready; Waiting = $waiting }
}

function Complete-AudioSlot($Queue, $Item) {
    $key = $Item['SerialDisk']
    if ($key -and $Queue.Waiting[$key].Count) {
        [void]$Queue.Ready.AddFirst($Queue.Waiting[$key].Dequeue())
    }
}

function Get-AudioBatchInputs([string[]]$Paths, [string[]]$Extensions) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $Paths) {
        try {
            # Explorer supplies absolute filesystem paths. Keep provider resolution for relative inputs.
            $full = if ([IO.Path]::IsPathFullyQualified($path)) { $path }
                    else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path) }
            $entry = [IO.FileInfo]::new($full)
            # Reuse the cached attributes, size and timestamp for direct files.
            $attributes = $entry.Attributes
            if ($attributes -eq -1) { throw 'Input is missing or inaccessible.' }
            if ($attributes -band [IO.FileAttributes]::Hidden) { throw 'Input is hidden.' }
            if ($attributes -band [IO.FileAttributes]::Directory) {
                $directory = [IO.DirectoryInfo]::new($full)
                # One directory enumeration. Preserve the legacy video-first extension order
                # because the first input determines the default output format.
                $byExtension = @{}
                foreach ($ext in $Extensions) { $byExtension[$ext] = [Collections.Generic.List[IO.FileInfo]]::new() }
                foreach ($file in $directory.EnumerateFiles()) {
                    if ($file.Attributes -band [IO.FileAttributes]::Hidden) { continue }
                    $group = $byExtension[$file.Extension]
                    if ($null -ne $group) { $group.Add($file) }
                }
                $files = @(foreach ($ext in $Extensions) {
                    $group = $byExtension[$ext]
                    if ($group.Count -gt 1) { $group | Sort-Object Name }
                    elseif ($group.Count) { $group[0] }
                })
                if (-not $files.Count) { throw 'No supported files in this folder.' }
            } else {
                if ($entry.Extension -notin $Extensions) { throw "Unsupported file format $($entry.Extension)." }
                $files = @($entry)
            }
            foreach ($file in $files) {
                if ($seen.Add($file.FullName)) {
                    @{ Path = $file.FullName; Error = ''; Success = $false; Info = $null
                       Size = $file.Length; Modified = $file.LastWriteTimeUtc; Stage = $null }
                }
            }
        } catch { @{ Path = $path; Error = $_.Exception.Message; Success = $false; Info = $null; Stage = $null } }
    }
}

function Set-AudioBatchOutputs($Files, [string]$Format) {
    $owners = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Files) {
        if ($item.Error) { continue }
        $ext = Get-OutputExtension -Codec $item.Info.Codec -Format $Format
        if (-not $ext -or $ext -eq '.audio') {
            $item.Error = "No stream-copy container for $($item.Info.Codec). Choose a conversion format."
            continue
        }
        $dir = [IO.Path]::Combine([IO.Path]::GetDirectoryName($item.Path), 'encoded')
        $item.Output = [IO.Path]::Combine($dir, [IO.Path]::GetFileNameWithoutExtension($item.Path) + $ext)
        if ($owners.ContainsKey($item.Output)) {
            $owners[$item.Output].Error = $item.Error = "Several inputs would write $($item.Output). Rename one first."
        } elseif ([IO.File]::Exists($item.Output) -or [IO.Directory]::Exists($item.Output)) {
            $item.Error = "Output exists, left unchanged: $($item.Output)"
        } else {
            $owners[$item.Output] = $item
        }
    }
}

function Get-AudioEncodeArguments($Item, [string]$Format) {
    $rate = $Item.Info.SampleRate
    $options = switch ($Format) {
        'extract' {
            $codec = if ($Item.Info.Codec -eq 'pcm_dvd') { 'pcm_s16le' } else { 'copy' }
            @('-c:a', $codec)
        }
        'aac'  { @('-c:a', 'aac', '-profile:a', 'aac_low', '-b:a', '192k') }
        'mp3'  { @('-c:a', 'libmp3lame', '-b:a', '192k') }
        'ac3'  { @('-c:a', 'ac3', '-b:a', '384k') }
        'flac' { @('-c:a', 'flac') }
        'wav'  { @('-c:a', 'pcm_s16le') }
        'opus' { @('-c:a', 'libopus', '-b:a', '96k') }
        default { throw "Unknown format $Format." }
    }
    # libopus cannot encode 44.1 kHz. Let FFmpeg negotiate a supported rate.
    if ($Format -in 'aac', 'mp3', 'ac3') { $options += @('-ar', [string]$rate) }
    if ($Format -in 'aac', 'mp3', 'ac3', 'opus') { $options += @('-avoid_negative_ts', 'make_zero') }
    # Match the exact stream inspected by Probe, including for conversions.
    @('-hide_banner', '-nostdin', '-loglevel', 'error', '-xerror', '-n', '-abort_on', 'empty_output',
        '-i', $Item.Path, '-map', "0:$($Item.Info.Index)", '-vn', '-sn') + $options + @($Item.Stage)
}

function Start-AudioChild($Item, [string]$Step, $Tools, [string]$Format) {
    if ($Step -eq 'Encode') {
        $dir = [IO.Path]::GetDirectoryName($Item.Output)
        [void][IO.Directory]::CreateDirectory($dir)
        $Item.Stage = [IO.Path]::Combine($dir, ".audio-$([guid]::NewGuid().ToString('N')).partial$([IO.Path]::GetExtension($Item.Output))")
        $tool = $Tools.Encoder
        $arguments = Get-AudioEncodeArguments $Item $Format
    } else {
        $tool = $Tools.Probe
        $arguments = @('-v', 'error', '-select_streams', 'a:0')
        if ($Step -eq 'Probe') {
            $arguments += @('-show_entries', 'stream=codec_name,channels,sample_rate,bit_rate,duration,index:format=duration,format_name', '-of', 'json', $Item.Path)
        } else {
            $arguments += @('-read_intervals', '%+#1', '-show_entries', 'stream=codec_name,channels,sample_rate:packet=size', '-of', 'json', $Item.Stage)
        }
    }
    $psi = [Diagnostics.ProcessStartInfo]::new($tool)
    foreach ($arg in $arguments) { $psi.ArgumentList.Add($arg) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        @{ Item = $Item; Step = $Step; Process = $proc; EndTask = $proc.WaitForExitAsync(); Started = [Diagnostics.Stopwatch]::StartNew()
           Stdout = $proc.StandardOutput.ReadToEndAsync(); Stderr = $proc.StandardError.ReadToEndAsync() }
    } catch {
        Stop-AudioChild $proc
        throw
    }
}

function Stop-AudioChild($Process) {
    try {
        if (-not $Process.HasExited) { $Process.Kill($true); [void]$Process.WaitForExit(3000) }
    } finally { $Process.Dispose() }
}

function Complete-AudioChild($Child, [string]$Format) {
    $item = $Child.Item
    $code = $Child.Process.ExitCode
    $stderr = $Child.Stderr.GetAwaiter().GetResult().Trim()
    if ($code -ne 0) { throw "$($Child.Step) failed (exit $code). $stderr" }
    if ($Child.Step -eq 'Encode') {
        if (-not [IO.File]::Exists($item.Stage) -or [IO.FileInfo]::new($item.Stage).Length -le 0) {
            throw 'FFmpeg returned no audio output.'
        }
        return
    }
    $probe = $Child.Stdout.GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop
    if (-not $probe.streams) {
        if ($Child.Step -eq 'Probe' -and $probe.format.format_name -and $null -ne $probe.streams -and -not $stderr) {
            throw 'No audio stream found.'
        }
        throw "Cannot verify an audio stream. $stderr"
    }
    $stream = $probe.streams[0]
    if (-not $stream.codec_name -or [int]$stream.channels -le 0 -or [int]$stream.sample_rate -le 0) {
        throw 'Invalid audio stream metadata.'
    }
    if ($Child.Step -eq 'Probe') {
        if ($null -eq $stream.index -or [int]$stream.index -lt 0) { throw 'Missing audio stream index.' }
        $item.Info = @{
            Codec = $stream.codec_name; Channels = [int]$stream.channels; SampleRate = [int]$stream.sample_rate
            Index = [int]$stream.index; Bitrate = $stream.bit_rate
            Duration = $(if ($stream.duration) { $stream.duration } else { $probe.format.duration })
        }
        return
    }
    $expected = if ($Format -eq 'extract') { $item.Info.Codec } else { $Format }
    if ($expected -in 'wav', 'pcm_dvd') { $expected = 'pcm_s16le' }
    if ($stream.codec_name -ne $expected -or -not $probe.packets -or [long]$probe.packets[0].size -le 0 -or $stderr) {
        throw "Output verification failed (expected $expected with audio data). $stderr"
    }
    $source = [IO.FileInfo]::new($item.Path)
    if (-not $source.Exists -or $source.Length -ne $item.Size -or $source.LastWriteTimeUtc -ne $item.Modified) {
        throw 'Source changed during conversion. Retry with the current file.'
    }
    # Same directory, atomic no-replace move even if another run published after preflight.
    [IO.File]::Move($item.Stage, $item.Output, $false)
    $item.Stage = $null
    $item.Success = $true
}

function Invoke-AudioBatchPhase($Files, [string]$Step, $Tools, [string]$Format, [int]$Limit) {
    $active = [Collections.Generic.List[object]]::new()
    $longFirst = $Step -eq 'Encode' -and $Format -ne 'extract' -and $Limit -gt 1 -and $Files.Count -gt $Limit
    $queue = New-AudioWorkQueue $Files -LongFirst:$longFirst
    $cursor = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $nextUpdate = 1
    try {
        while ($queue.Ready.Count -or $active.Count) {
            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq 'Escape' -or ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))) {
                    throw [OperationCanceledException]::new('Stopped. Finished outputs were kept.')
                }
            }
            while ($queue.Ready.Count -and $active.Count -lt $Limit) {
                $item = $queue.Ready.First.Value
                $queue.Ready.RemoveFirst()
                $cursor++
                try { $active.Add((Start-AudioChild $item $Step $Tools $Format)) }
                catch { $item.Error = $_.Exception.Message; Complete-AudioSlot $queue $item }
            }
            for ($n = $active.Count - 1; $n -ge 0; $n--) {
                $child = $active[$n]
                $finished = $child.Process.HasExited
                if (-not $finished -and ($child.Step -eq 'Encode' -or $child.Started.Elapsed.TotalSeconds -lt 60)) { continue }
                $active.RemoveAt($n)
                $item = $child.Item
                try {
                    if (-not $finished) { throw "$($child.Step) timed out after 60 seconds." }
                    Complete-AudioChild $child $Format
                    if ($child.Step -eq 'Encode') {
                        $active.Add((Start-AudioChild $item 'Verify' $Tools $Format))
                        continue
                    } elseif ($item.Success) {
                        Write-Host "Saved $($item.Output)" -ForegroundColor Green
                    }
                } catch { $item.Error = $_.Exception.Message }
                finally { Stop-AudioChild $child.Process }
                Complete-AudioSlot $queue $item
            }
            if ($clock.Elapsed.TotalSeconds -ge $nextUpdate) {
                Write-Host "$Step  $($cursor - $active.Count)/$($Files.Count) finished, $($active.Count) running   $($clock.Elapsed.ToString('hh\:mm\:ss'))" -ForegroundColor DarkGray
                $nextUpdate += 5
            }
            if ($active.Count -and ($active.Count -eq $Limit -or -not $queue.Ready.Count)) {
                [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$active.EndTask, 15)
            }
        }
    } finally {
        foreach ($child in $active) {
            try { Stop-AudioChild $child.Process } catch { Write-Warning $_.Exception.Message }
        }
        foreach ($item in $Files) {
            if ($item.Stage) {
                try { [IO.File]::Delete($item.Stage) } catch { Write-Warning "Could not remove temporary audio $($item.Stage)" }
            }
        }
    }
}
