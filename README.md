# DockTape

A native macOS app for managing recordings from your [HiDock](https://hidock.com) device.

Import recordings, turn conversations into searchable transcripts, and create summaries. Transcription and speaker identification run on your Mac by default. You can choose a speech server and configure a separate provider for summaries.

## Features

- Import HiDock recordings over USB and play them at adjustable speeds.
- Transcribe audio locally and identify different speakers.
- Create summaries with built-in or custom templates using Anthropic, OpenAI, OpenRouter, or local models.
- Organize recordings into folders, search your library, and merge recordings.
- Store your library in iCloud Drive, locally, or in a folder you choose.
- Export transcripts and summaries, including Markdown, plain text, and subtitles.

## Using two recorders

Connect both recorders and select either one under **Devices** in the sidebar. If they have the same model name, the USB location identifies each row. Unplug the selected recorder and DockTape connects to the next one automatically. An interrupted import can be retried when you reconnect its recorder.

Recordings with the same filename on different recorders are imported separately. DockTape uses the recorder’s reported serial number to recognize it on future connections. If a recorder supplies no usable serial number, reconnecting it can create another copy. Recordings imported before 1.4 also lack a recorder ID and can be imported once more.

In the CLI, run `hidock devices`, then use the current attachment ID with a command such as `hidock status --device ID`.

## Speech and summary settings

Transcription runs on this Mac by default. To use your own server, open **Settings → Speech**, choose **Custom OpenAI-compatible server**, and enter its API base URL (for example, `https://speech.example/v1`), model ID, and optional API key. DockTape shows the upload destination before you save. OpenAI, OpenRouter, and Deepgram also have presets. Configure speech separately on each Mac.

For speaker labels, choose **Speech provider** when the model supports diarization, **This Mac · Sortformer** to match speakers against a timed transcript locally, or **Off**. If your server only accepts plain transcription JSON, choose **JSON text only**. You can read and search the resulting transcript. Subtitle export and click-to-seek require timestamps.

**Settings → AI** configures summaries independently. DockTape checks the selected service before summarizing and offers a retry if the check fails. The check sends no audio or transcript.

## Download

[Download DockTape](https://github.com/HighGainDesign/DockTape/releases/latest) as a signed DMG. Open it and drag DockTape to Applications.

## Requirements

- macOS 14 (Sonoma) or later and an Apple Silicon Mac.
- A HiDock P1, P1 Mini, H1, or H1E connected over USB to import recordings. Hardware testing so far has been with the P1.

## Contributing

Bug reports, feature suggestions, and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for how to get involved.

## License

[MIT](LICENSE)
