# Voice capture: EVISTR recorder → Obsidian notes

Plugging in the EVISTR USB recorder does **nothing but notify**: "EVISTR
connected — N new recording(s)", with an **Open** button. Open (or *Voice
Capture* in the launcher, or `voice-capture` in a terminal) starts the TUI,
where you preview recordings and choose which to transcribe.

Transcription runs in the `voice-capture-worker` user unit, not in the app, so
closing the app never stops a job. Each recording goes: whisper (GPU, CPU
fallback) → glossary/alias correction → LiteLLM triage (`general` role) → a note
in `~/Documents/notes/Alpha/01_inbox/<YYYY-MM-DD-HHmmss>.md`, with the audio
as an `.m4a` in `99_attachments/`.

Config: `features/voice-capture.nix`. Engine: `features/voice-capture/process.py`.
App: `features/voice-capture/app.py`.

## Keys

Moving around is vim-style; the arrow keys, PgUp/PgDn and Home/End work too.

| Key | Does |
|---|---|
| `j` `k` | Down / up one row |
| `gg` `G` | First / last row |
| `ctrl+d` `ctrl+u` | Half a page down / up |
| `ctrl+f` `ctrl+b` | A page down / up |
| `1`–`5` | Sort by recorded / length / size / where / status; the same key again reverses. Clicking a header does the same. ▼/▲ marks the sort column |
| `space` | Select / unselect the row (moves down) |
| `t` | Transcribe the selected rows (or the cursor row). Over 20 min asks first |
| `R` | Same as `t`, for retrying a held or failed recording |
| `x` | Discard: delete from the recorder (and held/failed), never transcribe. Asks first |
| `p` | Play / pause the cursor row (mpv) |
| `[` `]` | Seek −10 s / +10 s |
| `s` | Stop playback |
| `o` | Open the recording's note in Obsidian |
| `c` | Cancel the running job: its recording moves to `held/`, the queue carries on |
| `d` | Remove the cursor row from the queue (not the running one) |
| `w` | Start the worker (if something is queued but it isn't running) |
| `F` | Free the GPU: unload the local LLM so whisper can use it |
| `l` | Worker log (`journalctl --user -u voice-capture-worker`); `j` `k` `gg` `G` `ctrl+d` `ctrl+u` scroll it, `esc` closes |
| `q` | Quit (jobs keep running) |

## Statuses

| Status | Meaning |
|---|---|
| `new` | On the recorder, not handled yet |
| `copying…` / `queued` | Being copied into / waiting in the job queue |
| `▶ <stage> NN%` | Running: settle, transcode, transcribe (gpu/cpu), correct, triage, write |
| `filed` | Note written. Removed from the recorder on the next cleanup |
| `discarded` | You discarded it. Removed from the recorder on the next cleanup |
| `· anchor` | The newest file. It stays on the recorder even when handled: the EVISTR is slow to start recording into an empty folder |
| `held` | Set aside before transcribing: over 20 min, or cancelled with `c` |
| `failed` | The copy never finished (size kept changing) |
| `⚠ long` | Over `MAX_DURATION_SEC` (20 min), usually a recorder left running |

Cleanup of the recorder (filed + discarded off, newest kept) happens when the
app first sees the recorder and after every worker run while it's connected.

## Folders

Everything lives in `/var/lib/voice-capture/` (owned by michael):

| Path | What |
|---|---|
| `inbox/` | The job queue. A file here gets transcribed on the next worker run |
| `held/` | Set aside; shown in the app, retry with `t`/`R` or discard with `x` |
| `failed/` | Copies that never settled |
| `work/<base>/` | Scratch for the running job; removed on success |
| `state/processed` | Ledger of filed basenames (never re-transcribed) |
| `state/discarded` | Ledger of discarded basenames |
| `state/status.json` | The running job's stage and progress (what the app shows) |
| `glossary.txt` `aliases.txt` `projects.txt` | Editable correction and triage lists, seeded from the repo once |
| `models/` | The whisper model (`large-v3-turbo`, fetched on first run) |

## Common jobs

**Re-transcribe a recording that was already filed.** Remove its basename from
`state/processed`, put the WAV in `held/`, then press `R` on it in the app.

**Transcribe an audio file that didn't come from the recorder.** Name it
`YYYY-MM-DD-HHmmss.<ext>` (the time it was recorded, so `created` is right)
and drop it in `inbox/`, then press `w` in the app (or run
`systemctl --user start --no-block voice-capture-worker`).

**Look at what went wrong.** `l` in the app, or
`journalctl --user -u voice-capture-worker -e`. A GPU failure line names the
real error (usually `cudaMalloc failed: out of memory`).

## The GPU

`llama-server` keeps the local model in VRAM (~20 GB of 24 GB), which leaves too
little for whisper, so whisper falls back to the CPU. It's slower (roughly
1.5 minutes for a 3-minute note), but nothing is lost. The app's GPU line says when that
will happen, and `F` unloads the model. A local-LLM request in progress fails,
and the model reloads by itself on its next request (about 10–20 s).

## The recorder's clock

Notes are dated by the recorder's file names, i.e. its own clock. It does not
switch for daylight saving, so after the November change it runs an hour
ahead (and an hour behind after the March change if it was set in winter).
Set its clock again after each change, using the recorder's own time-setting
method.

## Adding another recorder

Add an entry to `recorders` in `features/voice-capture.nix` (name, partition
UUID from `lsblk -o NAME,UUID`, mount point, recording folder), plus a
matching `fileSystems` automount and a udev rule for its USB IDs. The app's
recorder picker lists every entry.
