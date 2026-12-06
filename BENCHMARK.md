# Benchmarks

notepad.md v2.0.4 compared with notepad.md v2.0.0 (the first version with the CodeMirror editor) and Notepad++ 8.9.9.1, on the same PC, with the same files, on 30 November 2026.

**In short:** Notepad++ is smaller, starts about twice as fast and uses about a third of the memory. That is the cost of notepad.md being built on a web view (WebView2), which also gives it its Markdown preview, spell check, themes and Translate. Once a file is open, notepad.md keeps typing at about one screen frame per key even in a 10 MB file, where Notepad++ takes about 190 ms per key with its default settings. v2.0.4 is as fast as v2.0.0 and uses less memory with big files.

## The test PC and files

- Windows 11 Enterprise (build 26200), Intel Core Ultra 5 238V (8 cores), 32 GB RAM, SSD, 1920 × 1080 screen at 60 Hz.
- WebView2 Runtime 158 (part of Windows; notepad.md uses it to draw its window).
- Every app ran with default settings, in a throwaway profile (notepad.md) or its own instance with no session (Notepad++, `-multiInst -nosession`), so nothing from earlier use was restored.
- Files: two generated application logs in the usual format (time stamp, level, thread, message; UTF-8, Windows line endings), **1 MB** (9,363 lines) and **10 MB** (93,623 lines). Each test used a fresh copy.

## Download and disk size

| | notepad.md v2.0.0 | notepad.md v2.0.4 | Notepad++ 8.9.9.1 |
|---|---|---|---|
| Program | 4.6 MB, one file | 4.7 MB, one file | 8.2 MB (`notepad++.exe`) |
| Installed | nothing to install (portable) | nothing to install (portable) | 29.3 MB in 137 files |
| Also needs | WebView2 Runtime (comes with Windows 10/11) | WebView2 Runtime | — |

## Start-up

From launching the program until its window shows the file (or an empty tab). Median of 4 to 7 runs after a warm-up run, so the files are already in the disk cache.

| | notepad.md v2.0.0 | notepad.md v2.0.4 | Notepad++ |
|---|---|---|---|
| Empty | 985 ms | 1,013 ms | 482 ms |
| Open the 1 MB log | 1,123 ms | 1,071 ms | 571 ms |
| Open the 10 MB log | 1,459 ms | 1,438 ms | 563 ms |

Opening a file in notepad.md when it is already running (File > Open, timed inside the app until the text is drawn):

| | notepad.md v2.0.0 | notepad.md v2.0.4 |
|---|---|---|
| 1 MB log | 55–66 ms | 57–88 ms |
| 10 MB log | 342–369 ms | 348–385 ms |

## Memory

**Private working set** (the memory a program uses for itself, not shared with other programs), in MB, added up over all of the app's processes: for notepad.md that includes its WebView2 processes (browser, renderer, GPU and utility). Average of 2 runs.

| | notepad.md v2.0.0 | notepad.md v2.0.4 | Notepad++ |
|---|---|---|---|
| Empty, 45 s after starting | 148 MB | 154 MB | 46 MB |
| 1 MB log, 45 s after opening | 159 MB | 162 MB | 50 MB |
| 10 MB log, 10 s after opening | 529 MB | 529 MB | 71 MB |
| 10 MB log, 45 s after opening | 227 MB | 201 MB | 71 MB |

notepad.md needs most memory in the first seconds after opening a big file, while it colours the text and builds the preview, and then gives most of it back. Notepad++ keeps the file in memory once and changes little after that.

Measured during the v2.0.1 memory work (27 November 2026, v2.0.0 against v2.0.1 on the same PC; v2.0.4 has the same memory code), with several large files:

| | v2.0.0 | v2.0.1 and later |
|---|---|---|
| Highest memory while switching between four big tabs 20 times | 1,289 MB | 379 MB |
| Text kept for closed tabs (to reopen them) after opening and closing large files ten times | 129 MB | 0 MB (saved files reopen from disk) |
| Memory the colouring worker holds on to after a job | 28.5 MB | 1.0 MB |

## Editing speed

Time from a key press until the change is on screen, median of 12 key presses, with word wrap on (the default in both apps).

| | notepad.md v2.0.0 | notepad.md v2.0.4 | Notepad++ |
|---|---|---|---|
| 1 MB log, type at the start | 18 ms | 15 ms | 41 ms |
| 1 MB log, type in the middle | 15 ms | 17 ms | 38 ms |
| 1 MB log, Backspace in the middle | 16 ms | 14 ms | 18 ms |
| 10 MB log, type at the start | 18 ms | 17 ms | 189 ms |
| 10 MB log, type in the middle | 16 ms | 17 ms | 188 ms |
| 10 MB log, type at the end | 15 ms | 15 ms | 9 ms |
| 10 MB log, Backspace in the middle | 11 ms | 11 ms | 8 ms |

With word wrap off, Notepad++ is about as slow in the middle of the 10 MB log (185 ms) and quick at the start (11 ms).

| 10 MB log | notepad.md v2.0.0 | notepad.md v2.0.4 | Notepad++ |
|---|---|---|---|
| Scrolling, time per frame | 16.6 ms | 16.7 ms | 16.8 ms |
| Go to line (25%, 50%, 90%) | 21, 17, 14 ms | 18, 14, 11 ms | 8, 16, 15 ms |
| Find all "ERROR" (20,000 matches) | 10 ms | 8 ms | not measured |
| Save | 239 ms | 206 ms | not measured |

A screen at 60 Hz shows a new picture every 16.7 ms, so about 16 ms is the fastest a change can appear, and scrolling in all three apps keeps up with the screen.

## Advanced Find and log analysis

Measured with `tests/bench-logs.ps1` on logs made by `tests/bench/gen-logs.js` (v2.1.3 and v2.1.4 run
one after the other on the same PC; first analysis is one run on a freshly started app, the other
operations are the median of 4 runs):

| Log (10 MB unless stated) | Operation | v2.1.3 | v2.1.4 |
|---|---|---:|---:|
| syslog | First analysis (open Advanced Find) | 415 ms | 437 ms |
| syslog, 100 MB | First analysis | 3.1 s | 3.2 s |
| JSON lines | First analysis | 448 ms | 407 ms |
| JSON lines | Filter / sort | 59–60 ms | 37–43 ms |
| A log read with your own layout | First analysis | 530–590 ms | 800–870 ms |
| Any of these | Filter, sort, reopen | about the same | about the same |

Since v2.1.4 your own layouts' patterns run in the background so a bad pattern can't freeze the
window. The price is that a log read with your own layout is read twice the first time Advanced Find
opens on it (about 0.3 s more at 10 MB). Everything after that is as fast as before.

### Opening Advanced Find: v2.1.5 and the next version

The next version reads the rows once, not twice, when Find opens with Advanced turned on (the first
read was always thrown away). Measured with `tests/bench-pack4.ps1 -NoTrace` on generated syslog-style
logs, v2.1.5 and the new build started fresh for every run, taking turns; median of 7 runs at 10 MB and
3 runs at the other sizes:

| Log | Layout | Rows first shown, v2.1.5 | next version | Finished, v2.1.5 | next version |
|---|---|---:|---:|---:|---:|
| 1 MB | built-in | 135 ms | 111 ms | 188 ms | 156 ms |
| 10 MB | built-in | 431 ms | 372 ms | 472 ms | 416 ms |
| 10 MB | your own layout | 403 ms | 357 ms | 934 ms | 897 ms |
| 25 MB | built-in | 883 ms | 752 ms | 927 ms | 806 ms |
| 50 MB | built-in | 1.81 s | 1.46 s | 1.85 s | 1.52 s |
| 50 MB | your own layout | 1.69 s | 1.52 s | 4.20 s | 3.95 s |

Closing and reopening Find, switching layouts, and memory use did not change beyond run-to-run noise.
A log read with your own layout still takes longer than a built-in one (about 0.5 s more at 10 MB):
the rows are shown once straight away and again when your layout's fields arrive from the background
worker. Your own patterns still run only in that worker, with the same time limits.

## How it was measured

- **Start-up:** the program was started with the file on its command line; the time is until a visible window of that program has the file's name (or "Untitled" / "new 1") in its title. Each window was closed 2 seconds later.
- **Memory:** Windows' own counters for each process (`GetProcessMemoryInfo`), read 10 and 45 seconds after the file was opened, with nothing else happening.
- **notepad.md editing:** keys are sent through WebView2's developer interface; the time runs from the key press until the browser has drawn the next frame after the change.
- **Notepad++ editing:** keys are sent to its editor as Windows messages, and the time runs until the editor has repainted. The two methods are close but not identical: notepad.md's time includes waiting for the next screen frame, Notepad++'s does not.
- **Notepad++** colours `.log` files with its default settings; notepad.md v2.0.0 and v2.0.4 colour them in the background after opening.
- Results vary by a few milliseconds from run to run, and by more on other PCs. Treat differences under about 10% as noise.
