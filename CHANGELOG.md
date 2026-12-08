# Changelog

One entry per version. Minor (0.x.0) for new features, patch (0.x.y) for fixes.

## 0.21.0 — 2026-12-08

- Removed the "Meeting detected… Record this meeting?" alert and the Settings option behind it. Recording is only started by pressing Record; KatchApp no longer watches the microphone or brings itself to the front when a call starts. The meeting app is still detected when you press Record (platform tag, "only the meeting app" capture).
- Settings: "Open KatchApp at login" moves to a "Startup" section. The meeting-apps list still shows every app currently playing audio so you can mark one as a meeting app.

## 0.20.1 — 2026-12-08

- Fix: 0.20.0 crashed at launch (a duplicated Spanish translation key aborts the L10n table). `scripts/build-app.sh` now fails the build when the table has duplicate keys.

## 0.20.0 — 2026-12-08

- Meeting actions menu (the ⋯ next to Copy transcript): new "Regenerate transcript…". It transcribes the meeting audio again with the model and language currently chosen in Settings and replaces the transcript, with a progress overlay. The previous transcript is kept in the meeting folder as `transcript.backup-<date>.json/.md`; if it fails, the current one is not touched. Disabled without audio, while recording or while models load.
- Same engine as `--retranscribe` (0.19.0). Parakeet cannot be forced to a language, so to fix Spanish written as English choose Nemotron and Spanish first.

## 0.19.0 — 2026-12-08

- `KatchApp --retranscribe <session folder> [backup tag]`: transcribes the audio of an existing session again with the current speech model and replaces its transcript in place. The previous `transcript.json` / `transcript.md` are kept as `transcript.<tag>.json/.md`; `audio.wav`, title, project, platform and questions are untouched, and speaker names/contacts are kept unless the speaker count changed. The model and language come from the usual `KATCHAPP_ASR` and `KATCHAPP_NEMOTRON_PROMPT` variables (for a Spanish meeting: `KATCHAPP_ASR=nemotronStreaming KATCHAPP_NEMOTRON_PROMPT=es-ES`).
- Motivation: a 29-minute Spanish call recorded with Parakeet v3 had 26 of 89 segments written as English. Re-running it with Nemotron forced to Spanish gave 0 English segments and ~15 % more words. Names of products come out spelled the Spanish way ("curso" for Cursor).
- Import and re-transcription share the same feed loop.

## 0.18.0 — 2026-11-25

- Settings > Speech recognition: new "Transcription language" (Auto-detect, Spanish, English, Portuguese, French, German, Italian). It tells Nemotron which language to expect, applied from the next recording, no model reload. On a 29-minute Spanish meeting it removed all 10 segments that Parakeet v3 had written as English (0 vs 10), with almost the same amount of text. The cost: words from another language are spelled the Spanish way ("CAF Investors" came out "Caffein Bestos").
- Parakeet has no way to be forced (its `language:` hint only separates scripts, not Spanish from English), so the setting only affects Nemotron. Default stays Auto-detect.

## 0.17.2 — 2026-11-25

- FluidAudio 0.17.4 → 0.18.3. The package now ships diarization as an opt-in trait, so `Package.swift` enables `Diarizer` explicitly (nothing else). Checked on a 29-minute Spanish meeting: same 5 speakers, 96 % word-level agreement with 0.17.4, ~6 % more recognised words.

## 0.17.1 — 2026-11-25

- Summaries with Ollama no longer fail with a generic "could not connect to the server" when Ollama is not running: KatchApp starts it (Ollama.app, or `ollama serve` as a fallback) and waits for it, both at launch and right before generating a summary. Only for localhost URLs.
- If Ollama still cannot be started, the error says so ("Ollama is not running and could not be started…"); for a remote URL it says the server is not reachable at that address.

## 0.17.0 — 2026-11-17

- Questions checklist in "New meeting", below the speakers: write what you want answered before or during the recording (one per line; a pasted list splits itself) and check each one as it gets answered. The check stores the recording time. The draft survives relaunches and starts the next meeting clean once saved.
- The summary gets a "Questions" section: for each question, whether it was answered, partly or not, and what was said. The model judges from the transcript; your check is only a hint, and the summary flags the ones you marked that were not fully answered. Also in the Markdown export, and the chat can correct them.
- Older sessions and summaries without questions load unchanged.

## 0.16.1 — 2026-11-11

- If the speech models fail to load while you are recording, Stop now keeps the audio as a session without transcript instead of waiting forever.
- Stopping a recording releases the device-change listeners outside their own queue (avoids a possible hang).
- System-audio capture also follows the main default output device, not only the "sound effects" one, when headphones connect.
- Summary chat: leaves untouched fields exactly as they were, Edit/Regenerate are disabled while a chat turn is running, and the saved conversation loads without publishing from a view update.

## 0.16.0 — 2026-11-11

- Summary tab: icons to copy the summary (Markdown), edit it by hand (summary text, decisions, action items with owner and due date, follow-ups) and open a chat to refine it.
- Chat with the model about a summary: tell it what to fix ("that owner is wrong", "we did not decide that") and it re-reads the transcript, answers, and rewrites the summary only when something has to change. The conversation is saved with the session (`summary-chat.json`).
- Version history: every regenerate, manual edit or chat change first keeps the previous summary in `summary-history/`; a clock icon restores any of them. Edited summaries are tagged "edited".
- `KatchApp --refine <folder> <message>` runs one chat turn headlessly.

## 0.15.0 — 2026-11-11

- You can start recording while the models are still loading. Audio is written to disk immediately and queued; transcription catches up as soon as the models are ready. (Cold starts take ~95 s: CoreML recompiles the models for the Neural Engine whenever macOS has dropped its compiled cache, which it does between sessions. A second launch right after takes <1 s.)
- Model loading logs per-step timings (VAD, ASR, diarizer, voice ID).
- Fixed the offline diarizer being loaded and compiled twice at launch (concurrent callers now share one load).

## 0.14.1 — 2026-11-11

- Recording survives audio-device changes: connecting or disconnecting Bluetooth headphones rebuilds the microphone capture and the system-audio tap on the new default devices (debounced, with retries) instead of going silent. Every rebuild is logged with the device name and sample rate.

## 0.14.0 — 2026-09-28

- "Download as Markdown…" in the session actions menu: saves one .md with the header, the summary (when there is one) and then the transcript.

## 0.13.4 — 2026-09-27

- Switching speech models: models already loaded in the session are kept in memory, so switching back is instant; the status says "Loading" instead of "Downloading" when the files are already on disk; the Models tab now detects the downloaded Nemotron variant.

## 0.13.3 — 2026-09-27

- Streaming model: word timestamps are shifted back by the RNN-T emission lag (~0.32 s, measured against Parakeet on the same audio), so short turns no longer drift onto the next speaker.

## 0.13.2 — 2026-09-27

- Model switcher at the bottom of the sidebar (current model, popover with the list, Active and Streaming tags). The "Import audio…" footer button is gone; drop a file or click the empty area instead.

## 0.13.1 — 2026-09-27

- Settings > Meetings no longer lists individual apps; the built-in list (Zoom, Teams, Meet in browsers, FaceTime, WhatsApp…) is applied silently.

## 0.13.0 — 2026-09-27

- Settings > Models: choose the speech model. Nemotron 3.5 ASR Streaming is new: text shows up every second while people talk instead of after each pause (auto language detection, ~40 languages, offline refinement and voice recognition unchanged). Parakeet Ultra and Redux join Parakeet v3; switching downloads the model on first use and reloads live.
- Live view shows the streaming model's not-yet-confirmed words dimmed at the end of the transcript.
- The research notes left the repository (they were the author's working notes, not user docs).

## 0.12.0 — 2026-09-26

- Continuous speech is now cut at the last dip in voice activity instead of at an arbitrary instant, so a forced cut never splits a word. (Shorter segments were tried and degraded accuracy, so the 15 s maximum stays.)
- About lives inside the main window (sidebar footer row and the app menu); the separate About window is gone.
- Session detail: Summary tab first and opened by default when a summary exists; a "…" actions menu in the header (copy transcript, copy summary, open audio, show in Finder, delete) replaces the footer buttons; Regenerate is an icon that asks for confirmation; the speakers tip is gone; the title shows an edit background while focused and saves on blur.

## 0.11.1 — 2026-09-26

- The delete sheet offers "only the audio" (keeps transcript, summary and speakers; playback disappears for that meeting) or "everything". Both require typing DELETE.

## 0.11.0 — 2026-09-26

- Playback: saved sessions get a transport bar (play/pause, ±10 s, scrubber). The transcript follows the audio: the current line is highlighted, the current word is accented, upcoming words are dimmed. Double-click a line to play from there.
- Microphone mute: round mic button in the recording header; the space bar toggles it while recording (unless you are typing in a field).
- Pause / resume recording (button next to Stop, ⌘P). Capture keeps running but nothing is written or transcribed while paused; the timer stops.
- The "System audio" checkbox moved to Settings > Meetings > Capture. The header only shows the mute button and the level meters.

## 0.10.0 — 2026-09-26

- Import an audio file instead of recording: drop it on the empty live view, click the area, or use "Import audio…" in the footer. It runs the same pipeline (transcript, live speakers, offline refinement, voice suggestions) and ends in the same save sheet. `KatchApp --import <file>` does it headlessly.
- Echo ducking: while system audio clearly dominates, the microphone contributes only a whisper, so remote voices re-captured by the mic (no headphones) no longer show up as extra speakers.
- Fix: after saving, "New meeting" shows an empty view again instead of the previous transcript.

## 0.9.2 — 2026-09-26

- Theme toggle back in the window toolbar. New-project and show-hidden buttons live in the History header inside the sidebar, so nothing can overflow into a ">>" menu.

## 0.9.1 — 2026-09-26

- Removed the explanatory paragraph under "Press Record meeting to start".

## 0.9.0 — 2026-09-26

- Offline speaker refinement on Stop: a second diarization pass (Nemotron 3 offline preset) over the whole recording re-attributes every word while keeping live labels and names. Fixes first words sticking to the previous speaker. Toggle in Settings > Meetings; the model (~200 MB) downloads on first use.

## 0.8.0 — 2026-09-26

- Session detail shows the size on disk and has a permanent delete (audio, transcript, summary) that requires typing DELETE.

## 0.7.3 — 2026-09-26

- About: author links to x.com/juannito, bio and "buy me a coffee" note. README: install guide.

## 0.7.2 — 2026-09-26

- The theme button leaves the toolbar and floats at the top right of the content: no more ">>" overflow chevron while the sidebar animates.

## 0.7.1 — 2026-09-26

- Sidebar: the new-project and eye buttons are back in the toolbar; collapsing the panel leaves only the icon to reopen it. Tab shows or hides the panel (except while typing in a field).

## 0.7.0 — 2026-09-26

- Dark mode: sun/moon button in the header, System/Light/Dark in About, ⌥⌘D.
- About redesigned (window and Settings tab): language, theme, version, author, donate, source code, sessions and log folders with "Open", acknowledgments.
- Sidebar: new-project button moved to the History header; the eye button removed (hidden projects via the View menu, ⌥⌘H, or Settings).

## 0.6.0 — 2026-09-26

- The app is now **KatchApp** (formerly MeetAI). Bundle id `com.juannito.katchapp`, repo github.com/juannito/KatchApp. First launch migrates settings, keys and the `~/Documents/MeetAI` folder to `~/Documents/KatchApp`. macOS asks again for Microphone, System Audio Recording and Documents.

## 0.5.0 — 2026-09-26

- Platform tag: each meeting records the app it was held on (Zoom, Teams, Meet in Chrome/Safari, FaceTime, WhatsApp…), shown in History and the header.
- Per-app capture: by default only the meeting app's audio is recorded; "all system audio" option in Settings > Meetings.
- Meeting detection: when a meeting app starts using the microphone, KatchApp asks whether to record. "Open KatchApp at login" option.
- Editable meeting-app list (rename, mark unknown apps, unmark known ones).

## 0.4.1 — 2026-09-26

- Fix: overlapping sidebar rows (fixed heights for history, projects and contacts).

## 0.4.0 — 2026-09-26

- In-conversation search: opening a meeting with a search term highlights every match, shows "N of M matches" with arrows to jump between them (⌘G / ⇧⌘G) and starts at the newest one.

## 0.3.1 — 2026-09-26

- Search is case- and accent-insensitive and also covers the generated summary.

## 0.3.0 — 2026-09-26

- Sidebar redesign: projects are collapsible groups inside History (sessions without a project on top). Right-click a project to hide, unhide or show it in Finder. "+" button to create a project and an eye button to reveal hidden ones. The folder menu is gone.
- Sidebar search: filters meetings by title, project, speaker names and transcript text; also filters contacts.

## 0.2.0 — 2026-09-26

- Session history in the sidebar, save sheet with title, discard to Trash.
- Projects as folders, with filter and hidden projects (reset on every launch).
- Contacts with photo, voice fingerprint (CAM++), scored suggestions on save and **live** while recording, "This is me" contact.
- Create contacts from old sessions: the fingerprint is computed on demand from the audio.
- Meeting summaries with an LLM: Ollama (with model downloads from Settings), OpenAI-compatible and Anthropic; automatic on save or manual per session; editable instructions.
- Settings: language (English default, Spanish), sessions folder, projects, summary.
- About window with credits, MIT license, bio and Buy Me a Coffee.
- Fixes: clipped window, windowless launch caused by the Documents permission prompt, signing with a developer certificate and the microphone entitlement.

## 0.1.0 — 2026-09-26

- First version: microphone + system audio recording, live transcription (Parakeet TDT v3) and speaker separation (Nemotron 3 Diarization), all local. Markdown and JSON export.
