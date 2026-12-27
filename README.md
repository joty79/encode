<p align="center">
  <img src="https://img.shields.io/badge/Platform-Windows-0078D4?style=for-the-badge&logo=windows&logoColor=white" alt="Platform">
  <img src="https://img.shields.io/badge/Language-PowerShell-5391FE?style=for-the-badge&logo=powershell&logoColor=white" alt="Language">
  <img src="https://img.shields.io/badge/Status-Legacy%20Scripts-orange?style=for-the-badge" alt="Status">
</p>

<h1 align="center">Encode Scripts</h1>

<p align="center">
  <b>Συλλογή παλιών Windows / PowerShell helper scripts για media encoding, audio replacement, subtitle extraction και context-menu workflows.</b><br>
  <sub>PowerShell scripts + .reg integrations για γρήγορες τοπικές media εργασίες.</sub>
</p>

## What's Inside

| Area | Path | Περιγραφή |
|------|------|-----------|
| Video | `Video/` | Video encode/remux/merge scripts, damaged-video repair notes, queue runners και context-menu `.reg` files. |
| Audio | `audio/` | Audio extraction, audio replacement σε MP4, queue tools και context-menu integration. |
| Subtitles | `subtitle/` | Subtitle extraction/conversion helpers για MKV/SRT workflows. |
| Icons | `icons/` | Icon extraction και `.ico` conversion helpers. |
| No Audio | `no_audio/` | Helper για μετακίνηση media χωρίς audio track. |
| Shared | `lib/` | Το `MediaStorage.ps1` αναγνωρίζει τους φυσικούς δίσκους για Inspector, Audio και Remux. |

## Requirements

| Requirement | Details |
|-------------|---------|
| OS | Windows 10/11 |
| Shell | PowerShell 7 recommended |
| Tools | Τα media scripts μπορεί να απαιτούν local tools όπως `ffmpeg`/`ffprobe`, ανάλογα με το script. |
| Interlaced video | Το legacy QTGMC path απαιτεί σωστά registered AviSynth+ και τα preserved x64 QTGMC plugins. Δες `docs/AviSynth-QTGMC-Recovery.md`. |
| Registry | Τα `.reg` files αλλάζουν Windows Explorer context menus και θέλουν προσεκτικό review πριν από import. |
| Subtitle conversion | Τα subtitle helpers χρησιμοποιούν MKVToolNix και το ξεχωριστό official Subtitle Edit `seconv` CLI. Δες `subtitle/README.md`. |

## Usage

Τα scripts είναι legacy και αρκετά από αυτά έχουν δικό τους `.reg` companion για Explorer context menus.

### Ταυτόχρονη επεξεργασία με PowerShell 7

| Εργαλείο | Αυτόματη επιλογή | Χειροκίνητη επιλογή |
|---|---|---|
| Media Inspector | Σε SSD έως 8 αναγνώσεις, ή έως 12 στο CLI με τουλάχιστον 16 διαθέσιμα CPU threads. Έως 2 ανά φυσικό HDD και 4 συνολικά για άγνωστους δίσκους και network. Η επιλογή του χρήστη παίρνει προτεραιότητα. | `-Jobs 1` έως `-Jobs 12` |
| Check Audio | Έως 12 σε SSD, 3 σε HDD, 4 αλλού. Ο αριθμός περιορίζεται στο πλήθος των αρχείων. | `-Jobs 1` έως `-Jobs 32` |
| Audio encode και audio queue | Σε SSD ένα αρχείο ανά δύο διαθέσιμα CPU threads, έως 8. Ένα αρχείο ανά φυσικό HDD και ένα συνολικά για άγνωστους δίσκους και network. | Πλήκτρο J ή `-Jobs 1` έως `-Jobs 8` |
| Εικόνες και VTT | Έως 4 ανεξάρτητες μετατροπές. Στις εικόνες επιτρέπονται έως 2 ταυτόχρονα animations. | `-Jobs 1` έως `-Jobs 8` |
| Video encode και video queue | Ένα αρχείο, NVDEC σε συμβατά αρχεία και CPU decode στα υπόλοιπα. Αυτόματη επιλογή NVENC ή x264. | Πλήκτρο + και μετά 2 για πλάτος, 5 για decoder, 6 για δεύτερο NVENC job, 7 για CPU ή CUDA resize. |
| TS folder remux | Δύο αρχεία όταν οι διαδρομές πηγής, εξόδου και προσωρινών αρχείων βρίσκονται σε NVMe. Με διαγραφή πηγής πάντα ένα αρχείο. | `-RemuxWorkers 1` ή `-RemuxWorkers 2` |

Σε μικτές παρτίδες το Auto κρατά χωριστά όρια ανά δίσκο με κοινό ανώτατο
όριο 8 για Audio και Inspector ή 12 για Inspector CLI με 16+ threads.
Το `-Jobs` υπερισχύει των αυτόματων ορίων ανά δίσκο. Κράτησε το `lib`
δίπλα στους φακέλους των εφαρμογών για την αναγνώριση των δίσκων.

Στο **Remux to MP4** μπορείς να πατήσεις Q όσο το ffprobe διαβάζει το αρχείο.
Πάτησε P όταν ετοιμαστεί το πλάνο για Playback ή Enter μόλις το Avidemux
εγκρίνει το Verified remux. Με Esc σταματάς την αντιγραφή ή τον έλεγχο του
Playback. Πριν αποθηκεύσει το MP4, το Playback ελέγχει παράλληλα τα tracks,
τους codecs και τη διάρκεια με ffprobe και διαβάζει όλο το αρχείο με FFmpeg.
Με `-SerialProbe` η αρχική ανάγνωση τελειώνει πριν ανοίξει το μενού και οι
δύο τελικοί έλεγχοι εκτελούνται σειριακά. Με `-PlanOnly` βλέπεις μόνο το πλάνο,
ακόμα κι αν δώσεις και `-Yes`.

Το **Video Queue** κρατά τις ενδείξεις των τοπικών διαδρομών στη μνήμη μέχρι
να πατήσεις R ή να κλείσεις το μενού. Με Enter ελέγχει ξανά όλη την ουρά πριν
ξεκινήσει το encoding, μαζί με δικτυακούς και αφαιρούμενους δίσκους.

Το **Audio Encode** θυμάται τις επιλογές που πληκτρολογείς όσο διαβάζει το
πρώτο audio track. Το Esc ακυρώνει την ανάγνωση. Η μετατροπή χρησιμοποιεί
το συγκεκριμένο track ακόμη κι αν άλλο έχει οριστεί ως default. Στο Opus
το FFmpeg επιλέγει συμβατό sample rate.
Όταν τα αρχεία είναι περισσότερα από τις διαθέσιμες θέσεις για παράλληλη
μετατροπή, ξεκινούν πρώτα όσα έχουν μεγαλύτερη διάρκεια. Η σειρά διατηρείται
στο Extract, στις σειριακές αναγνώσεις ανά δίσκο και στη λίστα για retry.

Το **Check Audio** αναζητά τα αρχεία στο παρασκήνιο και επιλέγει πόσα θα
ελέγχει ταυτόχρονα. Με Q κλείνεις την οθόνη ακόμη και πριν εμφανιστεί η λίστα.
Το πρόγραμμα ελέγχει την ταυτότητα του αρχείου από την ανάλυση μέχρι τη
μετακίνηση. Αν στο μεταξύ το αρχείο άλλαξε, πάτησε R στη λίστα για νέο έλεγχο.
Αν το filesystem δεν υποστηρίζει τον έλεγχο ή το αρχείο είναι link,
η μετακίνηση ακυρώνεται.
Κράτησε το `AudioCheckIdentity.cs` μέσα στο `no_audio/lib` για αυτή τη λειτουργία.

Όταν ανοίγεις ένα αρχείο στο MediaInfo, το ffprobe ξεκινά όσο ετοιμάζεται η
πρώτη οθόνη. Τα στοιχεία εμφανίζονται μόλις ολοκληρωθεί η ανάγνωση.

Στον Inspector η αναζήτηση σε φακέλους δείχνει πόσα αρχεία βρέθηκαν. Με Q την
ακυρώνεις. Η αναζήτηση παραλείπει junctions και συμβολικούς συνδέσμους προς
υποφακέλους. Η λίστα ταξινομείται πριν ξεκινήσει η ανάγνωση των metadata.
Τα στοιχεία του επιλεγμένου αρχείου εμφανίζονται μόλις είναι διαθέσιμα.
Οι άλλες γραμμές ανανεώνονται μαζί ανά 150 ms.

Με `-Jobs 1` οι μετατροπές γίνονται σειριακά. Στο video το NVDEC υποστηρίζει
συμβατά progressive H.264, HEVC, VP9 και AV1 8-bit 4:2:0 με NVENC. Οι φάκελοι
περιλαμβάνουν πλέον και WebM. Rotation, 10-bit, HDR με PQ/HLG, DVD και CPU filters
χρησιμοποιούν τη διαδρομή CPU. Με `-Decode CPU` επιλέγεις CPU decode για όλη την
παρτίδα, διατηρώντας το NVENC. Με `-Jobs 2` το επόμενο συμβατό NVENC job ξεκινά
μόλις ελευθερωθεί μία από τις δύο θέσεις. Υποστηρίζεται και CUDA resize.
Τα CPU filters, οι επαναλήψεις με CPU resize, το x264 και το QTGMC εκτελούνται
σειριακά. Το QTGMC χρησιμοποιεί `Prefetch(14, 10)`.

Στο **Encode Video** ο έλεγχος του NVENC εκτελείται παράλληλα με την
ανάγνωση των metadata. Με αποθηκευμένη επιλογή x264 το `-Batch` παραλείπει
τον έλεγχο NVENC. Σε σύντομα clips (έως 60 s) με δύο παράλληλα NVENC jobs
ή με x264, το Encode σε PowerShell 7 μπορεί να διαβάσει από πριν τα metadata
του επόμενου τοπικού αρχείου.
Όσο περιμένει, κρατά το αρχείο ανοιχτό μόνο για ανάγνωση έως 3 s. Αν λήξει
αυτό το όριο, διαβάζει ξανά τα metadata όταν έρθει η σειρά του αρχείου.
Με `-SerialProbe` οι έλεγχοι γίνονται σειριακά και απενεργοποιείται η πρόωρη
ανάγνωση. Η επιλογή `-Jobs` παραμένει ανεξάρτητη.

- Σε MPG, MPEG και VOB το FFmpeg αναλύει αυτόματα έως 300 καρέ με `idet`
  για να επιλέξει αν χρειάζεται QTGMC και με ποια σειρά πεδίων.
- Στα υπόλοιπα αρχεία η ένδειξη `Interlaced` προέρχεται από τα metadata.
  Το `Unknown (not scanned)` σημαίνει ότι λείπει η πληροφορία.
  Πάτησε **I** στο αρχικό μενού για ανάλυση έως 300 καρέ του πρώτου
  αρχείου που εμφανίζεται. Η ένδειξη είναι ενημερωτική. Η ανάλυση δεν
  ενεργοποιεί QTGMC και δεν ξεκινά μετατροπή.

Εκτός QTGMC, το Encode χρησιμοποιεί τη χρονική βάση του αρχικού αρχείου
(`-enc_time_base demux`, FFmpeg 6.1 ή νεότερο) για να διατηρεί τους χρόνους
εμφάνισης των καρέ ακόμη και σε video με μεταβλητό frame rate (VFR).
Αν το αρχικό video είχε ήχο, το Encode απορρίπτει το MP4
όταν λείπει το audio track ή είναι κενό.
Στα interlaced MPG, MPEG και VOB το QTGMC υποστηρίζει ελληνικές διαδρομές.
Το video καθορίζει τη διάρκεια του MP4. Όταν είναι γνωστοί οι χρόνοι έναρξης,
το Encode διατηρεί τη χρονική διαφορά του ήχου από την εικόνα. Αν ο ήχος τελειώνει
νωρίτερα, συμπληρώνεται σιωπή. Αν διαρκεί περισσότερο, κόβεται στο τέλος του video.
Πριν αποθηκεύσει το MP4, το Encode ελέγχει ότι περιέχει όσα frames έδωσε το QTGMC.

Στο Remux η επαλήθευση των αρχείων της εφαρμογής και του runtime χρησιμοποιεί
έως 4 workers όταν και οι δύο φάκελοι βρίσκονται σε NVMe. Το Repair αναλύει
μεγάλα timelines με το `Video/lib/MediaTimeline.cs` και χρησιμοποιεί PowerShell
αν το helper δεν φορτωθεί.

Το πλάτος είναι ανώτατο όριο σε ζυγό αριθμό pixels. Με `-ResizeWidth 0` διατηρείς
την αρχική ανάλυση. Η προεπιλογή για resize είναι CPU. Το CUDA Lanczos χρησιμοποιεί
NVDEC και FFmpeg με `scale_cuda` και `use_filters`. Αν αποτύχει το GPU encode,
το αρχείο ξαναδοκιμάζεται μία φορά με CPU decode και το αντίστοιχο CPU resize.
Το επόμενο συμβατό αρχείο ξεκινά πάλι με NVDEC. Το FFmpeg εκτελείται με `-xerror`
και στις δύο προσπάθειες. Σε σφάλμα αποκωδικοποίησης που επιμένει, το αρχείο
παραμένει στην ουρά και δεν δημοσιεύεται ελλιπές MP4.

Οι ουρές διατηρούν αποτυχίες και εκκρεμή αρχεία. Στο video έλεγξε πρώτα τον φάκελο
`encoded`. Αν υπάρχει ήδη ο προορισμός ή δύο διαφορετικά αρχεία παράγουν το ίδιο
MP4, η παρτίδα σταματά πριν από την πρώτη μετατροπή. Μετά από απότομο κλείσιμο του
τερματικού έλεγξε τυχόν ήδη ολοκληρωμένα outputs πριν ξανατρέξεις την ουρά.

```powershell
pwsh -File '.\Video\inspector\inspect.ps1' -NonInteractive -Jobs 12 'E:\Media'
pwsh -File '.\Video\video_encode.ps1' -TargetPath 'E:\Media' -Batch -Jobs 2
pwsh -File '.\Video\video_encode.ps1' -TargetPath 'E:\Media' -Batch -Decode CPU -Jobs 1
pwsh -File '.\Video\video_encode.ps1' -TargetPath 'E:\Media' -Batch -Decode NVDEC -ResizeWidth 1920 -ResizeEngine CUDA
```

Οι εντολές video είναι εναλλακτικές. Το Survey χρησιμοποιεί το ξεχωριστό
`SmartCutCases` και έχει δικά του όρια ανά φυσικό δίσκο.

### Έλεγχος εγκατάστασης

Πριν από εγκατάσταση σε νέο Windows environment, τρέξε το non-mutating preflight και συμβουλέψου το recovery plan:

```powershell
pwsh -File '.\tools\Test-EncodeEnvironment.ps1'
```

Το command επιστρέφει exit code `1` όταν λείπει required dependency, αλλά δεν εγκαθιστά και δεν αλλάζει τίποτα. Η ανακατασκευή του known-good AviSynth+/QTGMC environment βρίσκεται στο `docs/AviSynth-QTGMC-Recovery.md` και το συνολικό project plan στο `docs/Re-Onboarding-Plan.md`.

Για read-only σύγκριση όλων των repository context-menu definitions με το
πραγματικό HKLM/HKCU state:

```powershell
pwsh -File '.\tools\Test-EncodeContextMenus.ps1' -OutputDirectory '.\docs'
```

Το generated `docs\Context-Menu-Inventory.md` είναι η human-readable απογραφή
και το αντίστοιχο JSON κρατά το πλήρες machine-readable evidence. Το audit δεν
αλλάζει Registry keys και δεν υποκαθιστά το πραγματικό visual Explorer check.

Το οργανωμένο `Media Tools [PREVIEW]` menu ορίζεται declaratively στο
`config\MediaTools-Menu.json`. Το παρακάτω command επικυρώνει ότι καλύπτονται
όλα τα current direct actions με ακριβώς τα ίδια launcher commands, ελέγχει το
όριο παιδιών ανά επίπεδο και δημιουργεί idempotent install/remove `.reg`
artifacts χωρίς να τα κάνει import:

```powershell
pwsh -File '.\tools\New-MediaToolsMenu.ps1'
```

Το generated coverage evidence βρίσκεται στο
`docs\Media-Tools-Menu-Coverage.json`. Registry import και Explorer acceptance
είναι ξεχωριστά βήματα.

Για σύντομη περιγραφή κάθε PowerShell script, classification, test evidence και
γνωστό regression risk, δες `docs/PowerShell-Tool-Guide.md`.

Για προβληματικά MP4, ξεκίνα από τον [οδηγό διάγνωσης/επισκευής](Video/Repair-Video.md).
Το νέο `Video\Repair-Video.ps1` αναλύει πρώτα και προσφέρει repair/report μέσα στο
πρόγραμμα, με έγχρωμο μενού και πρόοδο FFmpeg ανά στάδιο (ποσοστό, elapsed, ETA,
ταχύτητα). Ανοίγει από **Media Tools → Video → Diagnose / Repair MP4**.
Προς το παρόν υποστηρίζει δύο συγκεκριμένες κατηγορίες βλάβης και δεν περιέχει
ενσωματωμένο player. Το `-NoUI` κρατά απλή έξοδο με ενημερώσεις προόδου.

Για terminal χρήση, τρέξε πρώτα ένα script με `-?` ή άνοιξέ το για να ελέγξεις parameters και hardcoded paths.

Έλεγχοι σημείων κοπής, full decode και γρήγοροι έλεγχοι integrity γίνονται πλέον
στο Smart Cut Cases (`--deep`, `--timing full`) και στο Check Smart Cut του Avidemux.
Τα `Detect-BadCuts.ps1` και `Verify-VideoIntegrity.ps1` αποσύρθηκαν στις 2026-11-12
(υπάρχουν στο git history).

Παράδειγμα 1: Ανίχνευση damaged H.264 ranges και smart repair με re-encode μόνο στα affected patch windows:
```powershell
pwsh -File '.\Video\Repair-DamagedVideo.ps1' -Path 'C:\Path\To\damaged.mp4' -DetectOnly
pwsh -File '.\Video\Repair-DamagedVideo.ps1' -Path 'C:\Path\To\damaged.mp4' -OutputPath 'C:\Path\To\damaged_fixed.mp4'
```

Οι λεπτομέρειες του prototype και τα known limits βρίσκονται στο `Video\Damaged-Video-Repair.md`.
Αν το packet repair περάσει full decode αλλά παραμένουν timeline issues, το output
διατηρείται και επιστρέφεται `3`. Δεν θεωρείται ότι διορθώθηκαν freezes ή lip-sync.

Παράδειγμα 2: Ανάκτηση H.264 και experimental original AAC από ημιτελές
Microsoft-encoder MP4 που σταμάτησε μέσα στο `mdat` πριν γραφτεί το `moov`:
```powershell
pwsh -File '.\Video\Recover-IncompleteMp4.ps1' -Path 'D:\Path\To\unfinished.mp4'
pwsh -File '.\Video\Recover-IncompleteMp4.ps1' -Path 'D:\Path\To\unfinished.mp4' -VideoOnly
```

Το source διατηρείται πάντα και existing output δεν αντικαθίσταται. Το εργαλείο
είναι σκόπιμα narrow και δεν εφαρμόζεται σε arbitrary broken MP4. Δες
`Video\Incomplete-MP4-Recovery.md` για scope, audio limitations και το πραγματικό
`1x.mp4` acceptance test.

Το `Video\Recover-IncompleteMp4.reg` προσθέτει το machine-wide classic Explorer
action `Recover incomplete MP4` μόνο σε `.mp4` files. Χρειάζεται elevated import,
βρίσκεται κάτω από `Show more options` και κρατά το Windows Terminal ανοιχτό για
να μπορεί να ελεγχθεί το αποτέλεσμα. Το machine-wide scope είναι σκόπιμο: το
per-user verb έκανε enumerate αλλά δεν εμφανίστηκε στο πραγματικό Explorer menu
αυτού του Windows 11 host.

Παράδειγμα 3: Διάγνωση και no-reencode repair για MPEG-TS timestamp προβλήματα που χαλάνε seekbar ή Avidemux MP4 save:
```powershell
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\source.ts' -AnalyzeOnly
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\source.ts' -SkipInputAnalysis
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\source.ts' -SkipInputAnalysis -DeleteSource
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\Folder' -AnalyzeOnly -MoveProblemFiles
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\Folder' -AnalyzeOnly -ScanWorkers 2
pwsh -File '.\Video\Repair-TsTimestampRemux.ps1' -Path 'C:\Path\To\Folder' -SkipInputAnalysis
```

Οι λεπτομέρειες του TS timestamp remux workflow βρίσκονται στο `Video\Ts-Timestamp-Remux.md`.

Το `Video\Repair-TsTimestampRemux.reg` προσθέτει δύο context-menu actions για `.ts` files: `Analyze TS timestamps` και `Fix TS -> MP4 (No re-encode)`. Τα folder actions εμφανίζονται μόνο με Shift: το `Analyze TS timestamps` μετακινεί problem `.ts` files στο `_TS_TIMESTAMP_PROBLEMS`, ενώ `Fix TS -> MP4 in folder (No re-encode)` επεξεργάζεται τα top-level `.ts` files του φακέλου. Το folder analyze χρησιμοποιεί έως 4 independent whole-file workers by default (`-ScanWorkers 1..4`), αλλά εμφανίζει deterministic filename order και απομονώνει τα per-file failures. Το fix γράφει τα MP4 στο `_TS_FIXED_MP4` με ίδιο basename και `.mp4` extension και κρατά το source `.ts` από προεπιλογή. Διαγραφή γίνεται μόνο με ρητό `-DeleteSource`, μετά από clean timestamp checks και clean FFmpeg verification· το `-NoVerify` δεν μπορεί να συνδυαστεί με διαγραφή. Το analyze flag-άρει backwards/duplicate timestamps, μεγάλα gaps και έντονο video cadence jitter που μπορεί να χαλάσει strict Avidemux direct MP4 save.

Ένα `.mp4` που στην πραγματικότητα είναι MPEG-TS το καλύπτει το **Media Tools → Video → Remux to MP4** (verified remux του Avidemux). Το παλιό `Repair-Mp4DisguisedTs.ps1` αποσύρθηκε στις 2026-11-12.

Το `Video\join-wmv-smart.ps1` χρησιμοποιεί ASFBin για confirmed `.wmv` groups και γράφει `<clicked-base>_joined.wmv`. Το Explorer entry περιορίζεται πλέον σε `.wmv`, αρνείται υπάρχον output και ελέγχει ASFBin/ffprobe result. Η επιλογή των related filenames εξακολουθεί να χρειάζεται ανθρώπινη επιβεβαίωση.

Για context-menu χρήση, έλεγξε πρώτα το αντίστοιχο `.reg` file και κάνε import μόνο όταν τα paths δείχνουν στο σωστό local checkout.

## Project Structure

```text
encode/
|-- Video/       # Video encoding, remuxing, merge, queue, inspector tools
|-- audio/       # Audio extraction/replacement and audio queue tools
|-- subtitle/    # Subtitle extraction/conversion helpers
|-- icons/       # Icon extraction/conversion helpers
|-- no_audio/    # No-audio media helper
|-- docs/        # Recovery evidence and re-onboarding plan
|-- tools/       # Non-mutating environment checks
|-- .gitignore   # Runtime/generated files ignored by Git
|-- CHANGELOG.md # Repo-level change history
|-- README.md    # Project overview
`-- PROJECT_RULES.md # Long-lived project notes and guardrails
```

## Notes

<details>
<summary><b>Γιατί αγνοούνται τα queue files;</b></summary>

Τα `queue/*.txt`, `queue/*.log` και `queue/*settings*.json` θεωρούνται runtime state. Δεν πρέπει να μπαίνουν στο initial repo history γιατί αλλάζουν ανά χρήση και μπορεί να περιέχουν τοπικά paths.

</details>

<details>
<summary><b>Τι πρέπει να προσέχουμε στα .reg files;</b></summary>

Τα `.reg` files μπορούν να αλλάξουν Explorer context menus. Πριν από import, χρειάζεται review των registry paths και των target script paths ώστε να μην δείχνουν σε λάθος repo ή παλιό absolute path.

</details>

---

<p align="center">
  <sub>Windows PowerShell media helpers · legacy repo onboarding · local context-menu automation</sub>
</p>
