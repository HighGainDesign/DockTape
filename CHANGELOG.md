# DockTape changelog

## 1.4.1

- Switching between connected recorders now keeps the main window at the size you chose, including while the next recorder connects.

## 1.4.0

- See every attached HiDock in the sidebar and select which one to use. Unplugging the active recorder switches to another that is already connected.
- Imports track the source recorder. Two recorders can reuse the same filename and keep separate copies in your library. Recordings imported before 1.4 have no recorder ID and may be imported once more.
- Run `hidock devices` to list connected recorders. When several are attached, use `--device ID` to direct a command to one of them.

## 1.3.5

- Check the configured summary server before summarizing, show connection problems and retry from the app.
- Choose on-device transcription or send recordings to a custom speech server, OpenAI, OpenRouter, or Deepgram. Speaker labeling depends on the selected model and the timestamps it returns.

## 1.3.0

- Opt-in shared libraries for iCloud Drive and custom folders such as Dropbox, with reviewable competing edits and recovery for interrupted file operations.
- Speaker names, action checkboxes and templates retain independent edits across Macs; readable transcript and summary exports follow the selected content.
- More responsive library loading with cancellation and retry while unrelated recordings remain available.
- Recording selection and unsaved speaker names survive remote renames and moves.
- Recognize an additional HiDock P1 Mini USB identity that earlier versions skipped.

Known limitations: two-Mac Dropbox sync, cold-file loading, provider-created conflict versions, offline reconnection, some interrupted-operation scenarios and VoiceOver flows need further real-world verification. Recording-list durations remain estimates. Changing storage locations leaves existing files in place.

## 1.2.0

- iCloud Drive storage by default, with local and custom-folder options and synced AI/device preferences.
- Merge recordings and export transcripts as Markdown, plain text, subtitles, or JSON formats.
- Easier AI summaries: transcribe first when needed, or automatically summarize after transcription.
- Smarter imports skip identical recordings and repair changed or corrupted audio in place.
- UX improvements: new cassette icon, clearer progress indicators, improved search and layouts, and removal of the unused menu-bar icon.
- Stability fixes for iCloud loading, playback, file management, device operations, and cancellation.

Known limitations: simultaneous edits across Macs can still cause iCloud conflicts, and recording-list durations remain estimates.
