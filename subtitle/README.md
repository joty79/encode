# Subtitle Workflow Recovery

## Current status — 2026-09-11

The subtitle dependencies and both saved helpers are restored and characterized on
the current Windows 11 installation. Their reviewed Explorer actions are installed
under the current user's `HKCU\Software\Classes` scope. Upgraded to Subtitle Edit 5.2.0.

## Dependencies

| Component | Installed state |
| --- | --- |
| Subtitle Edit GUI | v5.2.0 at `C:\Program Files\Subtitle Edit` |
| Subtitle Edit CLI | SeConv v5.2.0 at `C:\Program Files\Subtitle Edit CLI` |
| MKVToolNix | v101.0 at `C:\Program Files\MKVToolNix` |

Official SeConv recovery evidence:

- Release: `v5.2.0`, published 2026-09-10 by the official
  `SubtitleEdit/subtitleedit` GitHub project.
- Asset: `SeConv-Windows-x64.zip`, preserved locally as
  `D:\Programs\Video\SeConv-Windows-x64-5.2.0.zip`.
- Size: `42,713,078` bytes.
- Official GitHub asset SHA-256:
  `14C8B467815DD04847E0E7B1E633D222D9C14C6A307ACADC03E21112803780B7`.
- Installed `seconv.exe` SHA-256:
  `5AEA82D6E7F703DB720D6B82148F962D5474EF85FDEDC24C11209DC62E9AC309`.
- The ZIP contains the MIT license and five files; no installer or EULA was
  accepted by the agent.
- The binaries are not Authenticode-signed. Trust is anchored to the exact digest
  published by the official GitHub release API.
- Embedded file/product version is `5.2.0.0` / `5.2.0+d8e3b8b...`.
  `seconv --version` accurately prints `5.2.0`.

Official references:

- <https://github.com/SubtitleEdit/subtitleedit/releases/tag/v5.2.0>
- <https://github.com/SubtitleEdit/subtitleedit/blob/main/docs/reference/command-line.md>

## Saved workflows

### Convert a subtitle file to SRT

```powershell
pwsh -File '.\subtitle\Convert-ToSrt.ps1' -Path 'C:\Path\To\subtitle.vtt'
```

The script preserves the source, refuses an existing `.srt`, converts in a unique
temporary directory, validates the result with SeConv, and only then moves it next
to the source. `Convert-to-SRT.vbs` is the hidden Explorer runner and resolves the
PowerShell script relative to its own location.

For a folder, the script converts its top-level VTT files with up to four workers
in PowerShell 7. Use `-Jobs 1` for serial conversion or set a limit up to 8. Windows
PowerShell 5.1 runs serially. Each file has its own SeConv validation. The batch
returns a failure status if any conversion fails.

### Extract the only text subtitle from MKV

```powershell
pwsh -File '.\subtitle\Extract-MKV-Subtitle.ps1' -MkvFile 'C:\Path\To\video.mkv'
```

The helper uses `mkvmerge -J` to inspect the container, requires exactly one text
subtitle track, and lets SeConv perform a real conversion to SubRip. This fixes the
old behavior that could write ASS or binary subtitle bytes under a false `.srt`
extension. Multiple tracks are refused because the script cannot infer the desired
language. Image tracks such as PGS/VobSub are also refused: OCR requires an explicit
engine/language/database choice and belongs in Subtitle Edit GUI unless a dedicated
workflow is designed later.

Both scripts resolve standard installed paths and do not require MKVToolNix or
SeConv to be added to `PATH`.

## Verification

`tests\Test-SubtitleWorkflows.ps1` passes 28 assertions under PowerShell 7 and
Windows PowerShell 5.1. Coverage includes VTT conversion, SRT collision safety,
single SRT and ASS tracks inside MKV, proof that ASS is converted rather than
renamed, source preservation, and missing/invalid/no-subtitle/multiple-track
failures without partial output.

The two Registry files still contain checkout-specific absolute paths, but no
longer require machine-wide `HKCR` writes. Their exact installed values were read
back after import. Replace the absolute paths in the later installer/context-menu
redesign.
