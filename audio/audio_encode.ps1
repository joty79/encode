#Requires -Version 7.2
param(
    [Parameter(Position = 0)][string[]]$InputFile,
    [switch]$Batch,
    [switch]$NoPause,
    [ValidateRange(0, 8)][int]$Jobs = 0,
    [ValidateSet('extract', 'aac', 'mp3', 'ac3', 'flac', 'wav', 'opus')][string]$Format,
    [string]$QueueDirectory = [IO.Path]::Combine($PSScriptRoot, 'queue'),
    [Parameter(DontShow)][hashtable]$RunState
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\AudioBatch.ps1"
$batchSettingsFile = [IO.Path]::Combine($QueueDirectory, 'batch_settings.json')
$videoExtensions = @('.mp4', '.mkv', '.avi', '.mov', '.wmv', '.mpg', '.mpeg',
    '.vob', '.webm', '.flv', '.m2ts', '.ts')
$audioExtensions = @('.aac', '.mp3', '.flac', '.wav', '.ogg', '.opus',
    '.m4a', '.wma', '.ac3', '.dts')

function Get-ChannelName {
    param([int]$Channels)

    switch ($Channels) {
        1 { return "Mono" }
        2 { return "Stereo" }
        6 { return "5.1 Surround" }
        8 { return "7.1 Surround" }
        default { return "$Channels channels" }
    }
}

function Get-DurationString {
    param([string]$Seconds)

    if (-not $Seconds -or $Seconds -eq "N/A") { return "Unknown" }

    try {
        $ts = [TimeSpan]::FromSeconds([double]$Seconds)
        return $ts.ToString("hh\:mm\:ss")
    }
    catch {
        return "Unknown"
    }
}

function Get-OutputExtension {
    param(
        [string]$Codec,
        [string]$Format
    )

    if ($Format -eq "extract") {
        # Map codec to extension for stream copy
        switch ($Codec.ToLower()) {
            'aac' { return '.aac' }
            'mp3' { return '.mp3' }
            'ac3' { return '.ac3' }
            'eac3' { return '.eac3' }
            'dts' { return '.dts' }
            'flac' { return '.flac' }
            'pcm_s16le' { return '.wav' }
            'pcm_s24le' { return '.wav' }
            'pcm_dvd' { return '.wav' }
            'opus' { return '.opus' }
            'vorbis' { return '.ogg' }
            'wmav2' { return '.wma' }
            default { return '.audio' }
        }
    }
    else {
        # Use selected format extension
        switch ($Format.ToLower()) {
            'aac' { return '.aac' }
            'mp3' { return '.mp3' }
            'ac3' { return '.ac3' }
            'flac' { return '.flac' }
            'wav' { return '.wav' }
            'opus' { return '.opus' }
        }
    }
}

function Print-IntroScreen {
    param(
        [hashtable]$AudioInfo,
        [string]$InputType,
        [string]$FileName,
        [string]$SelectedFormat
    )

    Clear-Host
    Write-Host ""
    Write-Host "Input file information:" -ForegroundColor Cyan
    Write-Host "-----------------------------"

    $typeDisplay = if ($InputType -eq 'video') { "Video file" } else { "Audio file" }
    $ext = [System.IO.Path]::GetExtension($FileName).ToUpper().TrimStart('.')
    Write-Host "Type: " -NoNewline
    Write-Host "$typeDisplay ($ext)" -ForegroundColor Green

    if (-not $AudioInfo) {
        Write-Host "No usable audio in the first file. Remaining files can still be processed." -ForegroundColor Yellow
    } else {
        Write-Host "Codec: " -NoNewline
        Write-Host $AudioInfo.Codec.ToUpper() -ForegroundColor Green

        Write-Host "Channels: " -NoNewline
        Write-Host (Get-ChannelName -Channels $AudioInfo.Channels) -ForegroundColor Green

        Write-Host "Sample Rate: " -NoNewline
        Write-Host "$($AudioInfo.SampleRate) Hz" -ForegroundColor Green

        if ($AudioInfo.Bitrate) {
            $bitrateKbps = [math]::Round([double]$AudioInfo.Bitrate / 1000)
            Write-Host "Bitrate: " -NoNewline
            Write-Host "$bitrateKbps kbps" -ForegroundColor Green
        }

        if ($AudioInfo.Duration) {
            Write-Host "Duration: " -NoNewline
            Write-Host (Get-DurationString -Seconds $AudioInfo.Duration) -ForegroundColor Green
        }

    }
    Write-Host ""
    Write-Host "Output options:" -ForegroundColor Cyan
    Write-Host "--------------------------"

    # Display current selection
    if ($InputType -eq 'video') {
        if ($SelectedFormat -eq "extract") {
            Write-Host "Press " -NoNewline -ForegroundColor DarkGray
            Write-Host "ENTER" -NoNewline -ForegroundColor Green
            Write-Host " to extract audio (stream copy - original format)" -ForegroundColor DarkGray
            Write-Host "  → Keeps the original audio, except DVD PCM is converted to WAV" -ForegroundColor Gray
        }
        else {
            $formatDesc = Get-FormatDescription -Format $SelectedFormat
            Write-Host "Press " -NoNewline -ForegroundColor DarkGray
            Write-Host "ENTER" -NoNewline -ForegroundColor Green
            Write-Host " to convert to $formatDesc" -ForegroundColor DarkGray
        }

        Write-Host ""
        Write-Host "Or press number to select:" -ForegroundColor DarkGray
        Write-Host "1) AAC (192 kbps - Avidemux safe)" -ForegroundColor Gray
        Write-Host "2) MP3 (192 kbps - universal)" -ForegroundColor Gray
        Write-Host "3) AC3 (384 kbps - DVD/theater)" -ForegroundColor Gray
        Write-Host "4) FLAC (lossless archival)" -ForegroundColor Gray
        Write-Host "5) WAV (uncompressed - pro editing)" -ForegroundColor Gray
        Write-Host "6) Opus (96 kbps - modern efficient)" -ForegroundColor Gray
    }
    else {
        # Audio input
        if ($SelectedFormat -eq "extract") {
            Write-Host "Press " -NoNewline -ForegroundColor DarkGray
            Write-Host "ENTER" -NoNewline -ForegroundColor Green
            Write-Host " to convert to AAC (192 kbps - Avidemux safe)" -ForegroundColor DarkGray
            Write-Host "  → Standard conversion for audio replacement" -ForegroundColor Gray
        }
        else {
            $formatDesc = Get-FormatDescription -Format $SelectedFormat
            Write-Host "Press " -NoNewline -ForegroundColor DarkGray
            Write-Host "ENTER" -NoNewline -ForegroundColor Green
            Write-Host " to convert to $formatDesc" -ForegroundColor DarkGray
        }

        Write-Host ""
        Write-Host "Or press number to select:" -ForegroundColor DarkGray
        Write-Host "1) MP3 (192 kbps - universal)" -ForegroundColor Gray
        Write-Host "2) AC3 (384 kbps - DVD/theater)" -ForegroundColor Gray
        Write-Host "3) FLAC (lossless archival)" -ForegroundColor Gray
        Write-Host "4) WAV (uncompressed - pro editing)" -ForegroundColor Gray
        Write-Host "5) Opus (96 kbps - modern efficient)" -ForegroundColor Gray
    }
}

function Get-FormatDescription {
    param([string]$Format)

    switch ($Format) {
        "aac" { return "AAC (192 kbps - Avidemux safe)" }
        "mp3" { return "MP3 (192 kbps - universal)" }
        "ac3" { return "AC3 (384 kbps - DVD/theater)" }
        "flac" { return "FLAC (lossless archival)" }
        "wav" { return "WAV (uncompressed - pro editing)" }
        "opus" { return "Opus (96 kbps - modern efficient)" }
    }
}

function Resolve-AudioTool([string]$Name) {
    $app = $ExecutionContext.InvokeCommand.GetCommand($Name, [Management.Automation.CommandTypes]::Application)
    if (-not $app) { throw "Required tool missing from PATH: $Name" }
    return $app.Source
}

function Read-AudioSettings($First, $Type, $Count, $Choice, $Jobs, $Tools) {
    # Keep the first probe outside the batch scheduler. While it runs, resolve
    # the encoder and retain menu keys that would otherwise be consumed as progress input.
    $child = $null
    try {
        try { $child = Start-AudioChild $First Probe $Tools $Choice }
        catch { $First.Error = $_.Exception.Message }
        Write-Host 'Reading the first audio stream...  Esc  Stop' -ForegroundColor Cyan
        $Tools.Encoder = Resolve-AudioTool ffmpeg
        $keys = [Collections.Generic.Queue[ConsoleKeyInfo]]::new()
        if ($child) {
            $nextUpdate = 5
            while (-not $child.Process.WaitForExit(20)) {
                if ($child.Started.Elapsed.TotalSeconds -ge 60) {
                    $First.Error = 'Probe timed out after 60 seconds.'
                    break
                }
                if ($child.Started.Elapsed.TotalSeconds -ge $nextUpdate) {
                    Write-Host "Still reading audio... $nextUpdate s    Esc  Stop" -ForegroundColor DarkGray
                    $nextUpdate += 5
                }
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq 'Escape' -or ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))) {
                        throw [OperationCanceledException]::new('Cancelled.')
                    }
                    $keys.Enqueue($key)
                }
            }
            if (-not $First.Error) {
                try { Complete-AudioChild $child $Choice }
                catch { $First.Error = $_.Exception.Message }
            }
        }
    } finally {
        if ($child) { Stop-AudioChild $child.Process }
    }
    $choices = if ($Type -eq 'video') { @('extract', 'aac', 'mp3', 'ac3', 'flac', 'wav', 'opus') }
               else { @('aac', 'mp3', 'ac3', 'flac', 'wav', 'opus') }
    while ($true) {
        Print-IntroScreen $First.Info $Type ([IO.Path]::GetFileName($First.Path)) $Choice
        Write-Host ""
        if ($Count -gt 1) {
            $label = if ($Jobs) { "$Jobs" } else { "Auto (max $([Math]::Min($Count, (Get-AudioSsdLimit))), 1/HDD, 1 shared for unknown)" }
            Write-Host "$Count files, same format for all.  J  Parallel jobs: $label" -ForegroundColor Cyan
        }
        Write-Host "0  Default format    Enter  Start    Esc  Cancel" -ForegroundColor Gray
        $key = if ($keys.Count) { $keys.Dequeue() } else { [Console]::ReadKey($true) }
        if ($key.Key -eq 'Enter') { return @{ Format = $Choice; Jobs = $Jobs } }
        if ($key.Key -eq 'Escape' -or ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))) {
            throw [OperationCanceledException]::new('Cancelled.')
        }
        if ($key.Key -eq 'J' -and $Count -gt 1) {
            Write-Host "0  Auto    1  Serial    2-8  Parallel    Esc  Back" -ForegroundColor Yellow
            $selection = if ($keys.Count) { $keys.Dequeue() } else { [Console]::ReadKey($true) }
            if ($selection.KeyChar -match '^[0-8]$') { $Jobs = [int][string]$selection.KeyChar }
        } elseif ($key.KeyChar -match '^[0-6]$' -and [int][string]$key.KeyChar -lt $choices.Count) {
            $Choice = $choices[[int][string]$key.KeyChar]
        }
    }
}

$exitCode = 1
$items = @()
$canRead = -not [Console]::IsInputRedirected
$previousCtrlC = $null
try {
    if (-not $InputFile) { throw 'No input path received.' }
    if (-not $Batch -and -not $canRead) { throw 'Use -Batch for redirected input.' }
    if ($canRead) {
        $previousCtrlC = [Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput = $true
    }
    $tools = @{ Probe = (Resolve-AudioTool ffprobe) }
    if ($Batch) { $tools.Encoder = Resolve-AudioTool ffmpeg }
    $items = @(Get-AudioBatchInputs $InputFile ($videoExtensions + $audioExtensions))
    $valid = @(foreach ($item in $items) { if (-not $item.Error) { $item } })
    if ($valid.Count) {
        $first = $valid[0]
        $inputType = if ([IO.Path]::GetExtension($first.Path) -in $videoExtensions) { 'video' } else { 'audio' }
        if (-not $Format) { $Format = if ($inputType -eq 'video') { 'extract' } else { 'aac' } }
        if (-not $Batch) {
            $settings = Read-AudioSettings $first $inputType $valid.Count $Format $Jobs $tools
            $Format = $settings.Format
            $Jobs = $settings.Jobs
            [void][IO.Directory]::CreateDirectory($QueueDirectory)
            @{ Format = $Format } | ConvertTo-Json | Set-Content -LiteralPath $batchSettingsFile -Encoding utf8
        } elseif (-not $PSBoundParameters.ContainsKey('Format') -and [IO.File]::Exists($batchSettingsFile)) {
            $Format = (Get-Content -LiteralPath $batchSettingsFile -Raw | ConvertFrom-Json).Format
        }

        $limit = Get-AudioBatchLimit $valid $Jobs
        Write-Host "$($valid.Count) file(s), format $Format, up to $limit at once." -ForegroundColor Cyan
        if ($canRead) { Write-Host 'Esc  Stop and keep completed files' -ForegroundColor Yellow }
        $pending = @($valid | Where-Object { -not $_.Info -and -not $_.Error })
        Invoke-AudioBatchPhase $pending Probe $tools $Format $limit
        Set-AudioBatchOutputs $valid $Format
        $ready = @($valid | Where-Object { -not $_.Error })
        Invoke-AudioBatchPhase $ready Encode $tools $Format $limit
    }
    $exitCode = if ($items.Count -and -not ($items | Where-Object { -not $_.Success })) { 0 } else { 1 }
} catch [OperationCanceledException] {
    $exitCode = 130
    Write-Host $_.Exception.Message -ForegroundColor Yellow
} catch {
    Write-Host "Audio processing stopped. $($_.Exception.Message)" -ForegroundColor Red
} finally {
    if ($null -ne $previousCtrlC) { [Console]::TreatControlCAsInput = $previousCtrlC }
    $retry = @(foreach ($item in $items) {
        if (-not $item.Success) {
            if ($item.Error) { Write-Host "$($item.Path) — $($item.Error)" -ForegroundColor Red }
            $item.Path
        }
    })
    $completed = $items.Count - $retry.Count
    if ($null -ne $RunState) {
        $RunState.Completed = $completed
        $RunState.Retry = $retry
        $RunState.ExitCode = $exitCode
    }
    Write-Host "$completed saved, $($retry.Count) incomplete." -ForegroundColor Cyan
}
if (-not $Batch -and -not $NoPause -and $canRead -and $exitCode -ne 130) {
    Write-Host 'Press any key to exit...' -ForegroundColor DarkGray
    [void][Console]::ReadKey($true)
}
exit $exitCode
