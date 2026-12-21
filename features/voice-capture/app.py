#!/usr/bin/env python3
"""voice-capture: pick a recorder, preview recordings, choose which to
transcribe, and watch/manage the transcription jobs.

The app never transcribes itself. Queuing copies a recording into the worker's
inbox (the job queue) and starts the voice-capture-worker user unit, so jobs
keep running after the app is closed. Progress comes from state/status.json,
which process.py (the worker) keeps current. All paths and ledgers come from
process.py, so both sides agree on state.
"""

import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.request
import wave
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

from rich.text import Text
from textual import work
from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical
from textual.screen import ModalScreen
from textual.widgets.data_table import ColumnKey
from textual.widgets import (
    Button, DataTable, Footer, Header, Log, ProgressBar, Select, Static,
)

import process as vc

WORKER_UNIT = "voice-capture-worker.service"
LLAMA_URL = os.environ.get("LLAMA_URL", "http://127.0.0.1:8080")
AUDIO_EXTS = {".wav", ".m4a", ".mp3", ".flac", ".ogg", ".opus"}


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
def fmt_dur(sec) -> str:
    if sec is None:
        return "?"
    sec = int(round(sec))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def fmt_size(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1024
    return f"{n} B"


def fmt_recorded(base: str) -> str:
    m = vc.FILENAME_RE.match(base)
    if not m:
        return base
    y, mo, d, h, mi, _ = m.groups()
    return f"{y}-{mo}-{d} {h}:{mi}"


def systemctl_user(*args) -> subprocess.CompletedProcess:
    return subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True)


def worker_state() -> str:
    return systemctl_user("is-active", WORKER_UNIT).stdout.strip() or "unknown"


def start_worker() -> None:
    # --no-block: a oneshot's start otherwise waits for the whole queue.
    systemctl_user("start", "--no-block", WORKER_UNIT)


_dur_cache: dict = {}


def duration_of(path: Path, size: int):
    """WAV header first (instant, even over USB), ffprobe as the fallback."""
    key = (str(path), size)
    if key not in _dur_cache:
        dur = None
        try:
            with wave.open(str(path), "rb") as w:
                dur = w.getnframes() / float(w.getframerate())
        except (wave.Error, EOFError, OSError):
            dur = vc.probe_duration(path) or None
        _dur_cache[key] = dur
    return _dur_cache[key]


def local_audio(folder: Path) -> dict:
    """basename -> path for audio files in one of the capture folders."""
    out = {}
    try:
        for p in sorted(folder.iterdir()):
            if p.is_file() and not p.name.startswith(".") and p.suffix.lower() in AUDIO_EXTS:
                # Prefer the original WAV if a derived copy shares the name.
                if p.stem not in out or p.suffix.lower() == ".wav":
                    out[p.stem] = p
    except FileNotFoundError:
        pass
    return out


def gpu_loaded_models():
    """Models llama-server holds in VRAM, or None if it isn't reachable."""
    try:
        with urllib.request.urlopen(f"{LLAMA_URL}/models", timeout=1) as r:
            data = json.load(r)
        return [m["id"] for m in data.get("data", [])
                if (m.get("status") or {}).get("value") == "loaded"]
    except Exception:  # noqa: BLE001 - status line only
        return None


# ---------------------------------------------------------------------------
# Audio preview (mpv, driven over its JSON IPC socket)
# ---------------------------------------------------------------------------
class Player:
    def __init__(self):
        self.proc = None
        self.base = None
        self.sock = Path(tempfile.gettempdir()) / f"voice-capture-mpv-{os.getpid()}.sock"

    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def play(self, path: Path, base: str) -> None:
        self.stop()
        self.proc = subprocess.Popen(
            ["mpv", "--no-video", "--no-terminal", f"--input-ipc-server={self.sock}", str(path)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.base = base

    def cmd(self, *args):
        if not self.alive():
            return None
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.settimeout(0.5)
                s.connect(str(self.sock))
                s.sendall((json.dumps({"command": list(args), "request_id": 7}) + "\n").encode())
                buf = b""
                while True:
                    chunk = s.recv(4096)
                    if not chunk:
                        return None
                    buf += chunk
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        msg = json.loads(line)
                        if msg.get("request_id") == 7:  # skip mpv's async events
                            return msg.get("data")
        except (OSError, ValueError):
            return None

    def position(self):
        """(position, duration, paused) or None when nothing is playing."""
        if not self.alive():
            return None
        return (self.cmd("get_property", "time-pos"),
                self.cmd("get_property", "duration"),
                self.cmd("get_property", "pause"))

    def stop(self) -> None:
        if self.alive():
            self.proc.terminate()
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.proc = None
        self.base = None
        self.sock.unlink(missing_ok=True)


# ---------------------------------------------------------------------------
# Data model
# ---------------------------------------------------------------------------
@dataclass
class Rec:
    base: str
    device: Path | None = None    # on the recorder
    local: Path | None = None     # in inbox/ held/ or failed/
    local_kind: str | None = None  # queued | held | failed
    size: int = 0
    duration: float | None = None
    status: str = "new"

    @property
    def source(self) -> Path | None:
        return self.local or self.device


# ---------------------------------------------------------------------------
# Vim motions
# ---------------------------------------------------------------------------
class GPrefix:
    """`gg` for widgets: the first g arms, a second within a second jumps."""
    _g_at = 0.0

    def action_g_prefix(self) -> None:
        now = time.monotonic()
        if now - self._g_at < 1.0:
            self._g_at = 0.0
            self.action_vim_top()
        else:
            self._g_at = now


class VimTable(GPrefix, DataTable):
    """DataTable with j/k, gg/G, ctrl+d/u (half page), ctrl+f/b (page)."""
    BINDINGS = [
        Binding("j", "cursor_down", show=False),
        Binding("k", "cursor_up", show=False),
        Binding("g", "g_prefix", show=False),
        Binding("G", "scroll_bottom", show=False),
        Binding("ctrl+d", "half_page(1)", show=False),
        Binding("ctrl+u", "half_page(-1)", show=False),
        Binding("ctrl+f", "page_down", show=False),
        Binding("ctrl+b", "page_up", show=False),
    ]

    def action_vim_top(self) -> None:
        self.action_scroll_top()

    def action_half_page(self, direction: int) -> None:
        if not self.row_count:
            return
        step = max(1, (self.scrollable_content_region.height - self.header_height) // 2)
        row = min(max(self.cursor_row + direction * step, 0), self.row_count - 1)
        self.move_cursor(row=row)


class VimLog(GPrefix, Log):
    """Log with j/k, gg/G, ctrl+d/u, ctrl+f/b scrolling."""
    BINDINGS = [
        Binding("j", "scroll_down", show=False),
        Binding("k", "scroll_up", show=False),
        Binding("g", "g_prefix", show=False),
        Binding("G", "scroll_end", show=False),
        Binding("ctrl+d", "half_page(1)", show=False),
        Binding("ctrl+u", "half_page(-1)", show=False),
        Binding("ctrl+f", "page_down", show=False),
        Binding("ctrl+b", "page_up", show=False),
    ]

    def action_vim_top(self) -> None:
        self.action_scroll_home()

    def action_half_page(self, direction: int) -> None:
        self.scroll_relative(y=direction * max(1, self.scrollable_content_region.height // 2),
                             animate=False)


# Sortable columns: key, header, sort key, and whether the first press sorts
# descending (newest / longest / biggest first). The selection column is not
# sortable.
COLUMNS = [
    ("recorded", "recorded", lambda r: r.base, True),
    ("length", "length", lambda r: r.duration or -1, True),
    ("size", "size", lambda r: r.size, True),
    ("where", "where", lambda r: (r.device is None, r.local is None), False),
    ("status", "status", lambda r: r.status, False),
]
SORT_KEYS = {key: (fn, desc) for key, _, fn, desc in COLUMNS}


# ---------------------------------------------------------------------------
# Modal screens
# ---------------------------------------------------------------------------
class Confirm(ModalScreen[bool]):
    BINDINGS = [("y", "yes", "Yes"), ("n", "no", "No"), ("escape", "no", "No")]

    def __init__(self, text: str):
        super().__init__()
        self.text = text

    def compose(self) -> ComposeResult:
        with Vertical(id="dialog"):
            yield Static(self.text, id="question")
            with Horizontal(id="buttons"):
                yield Button("Yes (y)", id="yes", variant="error")
                yield Button("No (n)", id="no", variant="primary")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        self.dismiss(event.button.id == "yes")

    def action_yes(self) -> None:
        self.dismiss(True)

    def action_no(self) -> None:
        self.dismiss(False)


class LogScreen(ModalScreen[None]):
    BINDINGS = [("escape", "close", "Close"), ("q", "close", "Close"), ("l", "close", "Close")]

    def compose(self) -> ComposeResult:
        with Vertical(id="logbox"):
            yield Static(f"journalctl --user -u {WORKER_UNIT}   (esc to close)", id="logtitle")
            yield VimLog(id="log", highlight=True)

    def on_mount(self) -> None:
        r = subprocess.run(
            ["journalctl", "--user", "-u", WORKER_UNIT, "-n", "300", "--no-pager", "-o", "short"],
            capture_output=True, text=True,
        )
        log = self.query_one(VimLog)
        log.write_lines((r.stdout or r.stderr or "(no log)").splitlines())
        log.focus()

    def action_close(self) -> None:
        self.dismiss(None)


# ---------------------------------------------------------------------------
# The app
# ---------------------------------------------------------------------------
class VoiceCapture(App):
    TITLE = "voice-capture"
    CSS = """
    #top { height: 3; }
    #recorder { width: 32; }
    #recinfo { padding: 1 1 0 1; }
    #gpu { padding: 0 1; color: $text-muted; }
    #recs { height: 1fr; }
    #jobs { height: auto; border: round $primary; border-title-color: $primary; padding: 0 1; }
    #bar { margin: 0 0; }
    #player { padding: 0 1; color: $accent; }
    Confirm, LogScreen { align: center middle; }
    #dialog { width: 72; height: auto; border: thick $warning; background: $surface; padding: 1 2; }
    #buttons { height: auto; align: right middle; margin-top: 1; }
    #buttons Button { margin-left: 2; }
    #logbox { width: 90%; height: 90%; border: round $primary; background: $surface; }
    #logtitle { padding: 0 1; color: $text-muted; }
    """
    BINDINGS = [
        Binding("space", "toggle_select", "Select"),
        Binding("t", "transcribe", "Transcribe"),
        Binding("x", "discard", "Discard"),
        Binding("p", "play", "Play/pause"),
        Binding("s", "stop_play", "Stop", show=False),
        Binding("left_square_bracket", "seek(-10)", "−10s", show=False),
        Binding("right_square_bracket", "seek(10)", "+10s", show=False),
        Binding("o", "open_note", "Open note"),
        Binding("R", "transcribe", "Retry", show=False),
        Binding("c", "cancel_job", "Cancel job"),
        Binding("d", "dequeue", "Dequeue", show=False),
        Binding("w", "start_worker", "Start worker", show=False),
        Binding("F", "free_gpu", "Free GPU", show=False),
        Binding("l", "show_log", "Log"),
        Binding("q", "quit", "Quit"),
        # Sort by a column (or click its header); the same key again reverses.
        Binding("1", "sort('recorded')", show=False),
        Binding("2", "sort('length')", show=False),
        Binding("3", "sort('size')", show=False),
        Binding("4", "sort('where')", show=False),
        Binding("5", "sort('status')", show=False),
    ]

    def __init__(self):
        super().__init__()
        self.recorders = vc.RECORDERS or [
            {"name": "EVISTR", "uuid": "0000-006F", "mount": "/mnt/evistr", "dir": "RECORD"}
        ]
        self.recorder = self.recorders[0]
        self.player = Player()
        self.selected: set = set()
        self.copying: set = set()
        self.rows: dict = {}
        self.snap: dict = {}
        self._sig = None
        self._cleaned = False  # once per recorder connection
        self._gpu = None
        self._gpu_at = 0.0
        self.sort_key, self.sort_desc = "recorded", True  # newest first

    # ----- layout -----
    def compose(self) -> ComposeResult:
        yield Header(show_clock=True)
        with Horizontal(id="top"):
            yield Select(((r["name"], i) for i, r in enumerate(self.recorders)),
                         value=0, allow_blank=False, id="recorder")
            yield Static("", id="recinfo")
        yield Static("", id="gpu")
        yield VimTable(id="recs", cursor_type="row", zebra_stripes=True)
        with Vertical(id="jobs"):
            yield Static("", id="jobline")
            yield ProgressBar(total=100, show_eta=False, id="bar")
            yield Static("", id="queue")
        yield Static("", id="player")
        yield Footer()

    def on_mount(self) -> None:
        table = self.query_one("#recs", DataTable)
        table.add_column(" ", key="sel")
        for key, label, _, _ in COLUMNS:
            table.add_column(f"{label}  ", key=key)  # room for the sort arrow
        self.render_headers()
        self.query_one("#jobs").border_title = "Jobs"
        table.focus()
        self.scan()
        self.set_interval(1.0, self.scan)

    def on_select_changed(self, event: Select.Changed) -> None:
        if event.select.id == "recorder" and isinstance(event.value, int):
            self.recorder = self.recorders[event.value]
            self._cleaned = False
            self.selected.clear()
            self.scan()

    # ----- scanning (thread) -----
    @work(thread=True, exclusive=True, group="scan")
    def scan(self) -> None:
        snap = self.collect()
        self.call_from_thread(self.apply, snap)

    def collect(self) -> dict:
        rec = self.recorder
        state = worker_state()
        running = state in ("active", "activating", "deactivating")
        present = vc.recorder_present(rec)
        rdir = vc.recorder_dir(rec)
        dev = vc.device_recordings(rdir) if present else []
        free = None
        if present:
            # Filed/discarded recordings come off once per connection (the
            # worker does the same after each run); the newest stays.
            if not self._cleaned and not running:
                for name in vc.clean_device(rdir):
                    self.call_from_thread(self.notify, f"removed {name} from {rec['name']} (already filed)")
                dev = vc.device_recordings(rdir)
            self._cleaned = True
            try:
                free = shutil.disk_usage(rec["mount"]).free
            except OSError:
                pass
        else:
            self._cleaned = False

        processed = vc.read_ledger(vc.PROCESSED)
        discarded = vc.read_ledger(vc.DISCARDED)
        status = vc.read_status() if running else {}
        locals_ = [("queued", local_audio(vc.INBOX)), ("held", local_audio(vc.HELD)),
                   ("failed", local_audio(vc.FAILED))]

        rows: dict = {}
        for p in dev:
            b = vc.to_base(p.name)
            rows[b] = Rec(b, device=p)
        for kind, files in locals_:
            for b, p in files.items():
                r = rows.setdefault(b, Rec(b))
                if r.local is None:
                    r.local, r.local_kind = p, kind
        newest = vc.to_base(dev[-1].name) if dev else None
        for r in rows.values():
            src = r.source
            try:
                r.size = src.stat().st_size
            except OSError:
                r.size = 0
            r.duration = duration_of(src, r.size) if r.size else None
            if r.base in self.copying:
                r.status = "copying…"
            elif running and status.get("base") == r.base:
                pct = status.get("percent")
                r.status = f"▶ {status.get('stage', '?')}" + (f" {pct}%" if pct is not None else "")
            elif r.local_kind:
                r.status = r.local_kind
            elif r.base in processed:
                r.status = "filed"
            elif r.base in discarded:
                r.status = "discarded"
            else:
                r.status = "new"
            if r.device is not None and r.base == newest and r.status in ("filed", "discarded"):
                r.status += " · anchor"
            if r.duration and r.duration > vc.MAX_DURATION_SEC and r.status in ("new", "held", "queued"):
                r.status += "  ⚠ long"

        now = time.time()
        if now - self._gpu_at > 5:
            self._gpu, self._gpu_at = gpu_loaded_models(), now

        recent = []
        try:
            recent = vc.PROCESSED.read_text().splitlines()[-3:]
        except FileNotFoundError:
            pass

        return {
            "present": present, "free": free, "rows": rows, "state": state,
            "running": running, "status": status, "gpu": self._gpu,
            "queue": sorted(local_audio(vc.INBOX)), "recent": recent,
            "player": self.player.position(),
        }

    # ----- rendering (UI thread) -----
    def apply(self, snap: dict) -> None:
        self.snap = snap
        self.rows = snap["rows"]
        rec = self.recorder
        if snap["present"]:
            n_new = sum(1 for r in self.rows.values() if r.device and r.status.startswith("new"))
            free = f" · {fmt_size(snap['free'])} free" if snap["free"] is not None else ""
            info = f"[b]{rec['name']}[/b] · connected · {n_new} new{free}"
        else:
            info = f"[b]{rec['name']}[/b] · [dim]not connected[/dim]"
        self.query_one("#recinfo", Static).update(info)

        gpu = snap["gpu"]
        if gpu is None:
            gtxt = "GPU: llama-server not reachable"
        elif gpu:
            gtxt = f"GPU: llama-server holds {', '.join(gpu)} → whisper will fall back to CPU  [dim](F frees it)[/dim]"
        else:
            gtxt = "GPU: free for whisper"
        self.query_one("#gpu", Static).update(gtxt)

        self.render_table()
        self.render_jobs(snap)
        self.render_player(snap["player"])

    def render_table(self) -> None:
        table = self.query_one("#recs", DataTable)
        # Newest first, then a stable sort by the chosen column, so ties stay
        # newest first.
        fn, _ = SORT_KEYS[self.sort_key]
        order = sorted(self.rows, reverse=True)
        order.sort(key=lambda b: fn(self.rows[b]), reverse=self.sort_desc)
        self.selected &= set(order)
        sig = tuple((b, self.rows[b].status, self.rows[b].size, b in self.selected,
                     self.rows[b].device is not None, self.rows[b].local_kind) for b in order)
        if sig == self._sig:
            return
        self._sig = sig
        keep = self.cursor_base()
        table.clear()
        for b in order:
            r = self.rows[b]
            where = "+".join(w for w, on in (("device", r.device), ("local", r.local)) if on)
            table.add_row("●" if b in self.selected else " ", fmt_recorded(b), fmt_dur(r.duration),
                          fmt_size(r.size) if r.size else "", where, r.status, key=b)
        if keep in self.rows:
            table.move_cursor(row=table.get_row_index(keep))

    def render_jobs(self, snap: dict) -> None:
        st, bar = snap["status"], self.query_one("#bar", ProgressBar)
        if snap["running"] and st:
            backend = f" ({st['backend']})" if st.get("backend") else ""
            elapsed = fmt_dur(time.time() - st.get("started", time.time()))
            line = (f"▶ [b]{st.get('base', '?')}[/b]  {st.get('stage', '?')}{backend}"
                    f"  · audio {fmt_dur(st.get('duration'))} · elapsed {elapsed}   [dim]c cancels[/dim]")
            if st.get("percent") is not None:
                bar.update(total=100, progress=st["percent"])
            else:
                bar.update(total=None)
            bar.display = True
        elif snap["running"]:
            line, bar.display = "▶ worker starting…", False
        else:
            line, bar.display = f"worker idle ({snap['state']})", False
        current = st.get("file") if snap["running"] else None
        waiting = [b for b in snap["queue"] if f"{b}" != Path(current or "").stem]
        if waiting and not snap["running"]:
            line += f"  — [b]{len(waiting)} queued but the worker is stopped (w starts it)[/b]"
        q = "Queue: " + (", ".join(waiting) if waiting else "empty")
        q += "\nRecently filed: " + (", ".join(reversed(snap["recent"])) or "none")
        self.query_one("#jobline", Static).update(line)
        self.query_one("#queue", Static).update(q)

    def render_player(self, pos) -> None:
        w = self.query_one("#player", Static)
        if not pos:
            w.update("")
            return
        t, d, paused = pos
        icon = "⏸" if paused else "▶"
        w.update(f"{icon} {self.player.base}  {fmt_dur(t)} / {fmt_dur(d)}   [dim]p pause · [ ] seek 10s · s stop[/dim]")

    def render_headers(self) -> None:
        """Mark the sort column with ▼ (descending) or ▲ (ascending). Every
        label is the same width either way: columns size once, at add_column."""
        table = self.query_one("#recs", DataTable)
        arrow = "▼" if self.sort_desc else "▲"
        for key, label, _, _ in COLUMNS:
            on = key == self.sort_key
            table.columns[ColumnKey(key)].label = Text(f"{label} {arrow}" if on else f"{label}  ",
                                                       style="bold" if on else "")
        table.refresh()

    # ----- selection helpers -----
    def cursor_base(self):
        table = self.query_one("#recs", DataTable)
        if not table.row_count:
            return None
        try:
            return table.coordinate_to_cell_key(table.cursor_coordinate).row_key.value
        except Exception:  # noqa: BLE001
            return None

    def targets(self) -> list:
        """Selected rows, or the cursor row when nothing is selected."""
        bases = sorted(self.selected) or ([self.cursor_base()] if self.cursor_base() else [])
        return [self.rows[b] for b in bases if b in self.rows]

    def rescan(self) -> None:
        self._sig = None
        self.scan()

    # ----- actions -----
    def action_sort(self, key: str) -> None:
        if key == self.sort_key:
            self.sort_desc = not self.sort_desc
        else:
            self.sort_key, self.sort_desc = key, SORT_KEYS[key][1]
        self.render_headers()
        self._sig = None
        self.render_table()

    def on_data_table_header_selected(self, event: DataTable.HeaderSelected) -> None:
        if event.column_key.value in SORT_KEYS:
            self.action_sort(event.column_key.value)

    def action_toggle_select(self) -> None:
        b = self.cursor_base()
        if not b:
            return
        self.selected ^= {b}
        self.rescan()
        table = self.query_one("#recs", DataTable)
        if table.cursor_row < table.row_count - 1:
            table.move_cursor(row=table.cursor_row + 1)

    def action_transcribe(self) -> None:
        todo, skipped = [], []
        for r in self.targets():
            st = r.status.split()[0]
            if st in ("new", "discarded", "held", "failed") and r.source is not None:
                todo.append(r)
            else:
                skipped.append(f"{r.base} ({r.status})")
        if skipped:
            self.notify("skipped: " + ", ".join(skipped), severity="warning")
        if not todo:
            return
        long_ = [r for r in todo if r.duration and r.duration > vc.MAX_DURATION_SEC]
        if long_:
            names = "\n".join(f"  {r.base}  {fmt_dur(r.duration)}" for r in long_)
            limit = fmt_dur(vc.MAX_DURATION_SEC)
            self.push_screen(
                Confirm(f"These are longer than {limit} — usually a recorder left running:\n\n{names}\n\n"
                        f"Transcribe them anyway? (CPU transcription can take ~30 min per hour of audio.)"),
                lambda ok: self.enqueue(todo if ok else [r for r in todo if r not in long_], force=ok),
            )
        else:
            self.enqueue(todo, force=False)

    @work(thread=True, group="enqueue")
    def enqueue(self, recs: list, force: bool) -> None:
        if not recs:
            return
        vc.INBOX.mkdir(parents=True, exist_ok=True)
        for r in recs:
            ext = r.source.suffix.lower() or ".wav"
            dst = vc.INBOX / f"{r.base}{ext}"
            if force and r.duration and r.duration > vc.MAX_DURATION_SEC:
                vc.force_marker(r.base).touch()
            try:
                if r.local is not None:      # held/ or failed/ -> inbox (same disk)
                    shutil.move(str(r.local), str(dst))
                else:                         # device -> inbox via a hidden .part
                    self.copying.add(r.base)
                    self.call_from_thread(self.rescan)
                    part = vc.INBOX / f".{r.base}{ext}.part"
                    shutil.copyfile(r.device, part)
                    os.replace(part, dst)
            except OSError as e:
                self.call_from_thread(self.notify, f"could not queue {r.base}: {e}", severity="error")
            finally:
                self.copying.discard(r.base)
            self.selected.discard(r.base)
            start_worker()  # start as soon as the first file lands
        self.call_from_thread(self.notify, f"queued {len(recs)} recording(s)")
        self.call_from_thread(self.rescan)

    def action_discard(self) -> None:
        recs = [r for r in self.targets()
                if r.status.split()[0] in ("new", "held", "failed")]
        if not recs:
            self.notify("nothing to discard (only new, held or failed recordings)", severity="warning")
            return
        names = "\n".join(f"  {r.base}  {fmt_dur(r.duration)}" for r in recs)
        self.push_screen(
            Confirm(f"Discard without transcribing?\n\n{names}\n\nThey are deleted from the recorder "
                    f"(the newest stays as the keep-warm anchor) and from held/ / failed/. "
                    f"This cannot be undone."),
            lambda ok: ok and self.do_discard(recs),
        )

    def do_discard(self, recs: list) -> None:
        for r in recs:
            vc.append_ledger(vc.DISCARDED, r.base)
            if r.local is not None and r.local_kind in ("held", "failed"):
                r.local.unlink(missing_ok=True)
            vc.force_marker(r.base).unlink(missing_ok=True)
            self.selected.discard(r.base)
            if self.player.base == r.base:
                self.player.stop()
        if vc.recorder_present(self.recorder):
            vc.clean_device(vc.recorder_dir(self.recorder))
        self.notify(f"discarded {len(recs)} recording(s)")
        self.rescan()

    def action_play(self) -> None:
        b = self.cursor_base()
        if b and self.player.alive() and self.player.base == b:
            self.player.cmd("cycle", "pause")
            return
        r = self.rows.get(b) if b else None
        if not r or r.source is None:
            return
        if not shutil.which("mpv"):
            self.notify("mpv not on PATH", severity="error")
            return
        self.player.play(r.source, b)

    def action_stop_play(self) -> None:
        self.player.stop()
        self.render_player(None)

    def action_seek(self, secs: int) -> None:
        self.player.cmd("seek", secs, "relative")

    def action_open_note(self) -> None:
        b = self.cursor_base()
        if not b:
            return
        note = vc.VAULT_INBOX / f"{b}.md"
        if not note.exists():
            self.notify(f"no note for {b} in {vc.VAULT_INBOX.name}/ (not filed yet, or moved)", severity="warning")
            return
        vault = vc.VAULT_INBOX.parent.name
        uri = f"obsidian://open?vault={quote(vault)}&file={quote(f'{vc.VAULT_INBOX.name}/{b}')}"
        subprocess.Popen(["xdg-open", uri], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def action_cancel_job(self) -> None:
        st = self.snap.get("status") or {}
        if not (self.snap.get("running") and st.get("file")):
            self.notify("no job running", severity="warning")
            return
        self.push_screen(
            Confirm(f"Cancel {st['base']} ({st.get('stage')})?\n\nThe recording moves to held/ so you can "
                    f"retry it (t) or discard it (x) later; the rest of the queue carries on."),
            lambda ok: ok and self.do_cancel(st["file"]),
        )

    @work(thread=True, group="cancel")
    def do_cancel(self, file: str) -> None:
        src = vc.INBOX / file
        vc.HELD.mkdir(parents=True, exist_ok=True)
        if src.exists():
            shutil.move(str(src), str(vc.HELD / file))  # first, so a restart can't pick it up
        systemctl_user("stop", WORKER_UNIT)
        if local_audio(vc.INBOX):
            start_worker()
        self.call_from_thread(self.notify, f"cancelled {Path(file).stem} → held/")
        self.call_from_thread(self.rescan)

    def action_dequeue(self) -> None:
        r = self.rows.get(self.cursor_base() or "")
        if not r or r.local_kind != "queued":
            self.notify("cursor is not on a queued recording", severity="warning")
            return
        st = self.snap.get("status") or {}
        if self.snap.get("running") and st.get("base") == r.base:
            self.notify("that one is running — use c to cancel it", severity="warning")
            return
        if r.device is not None:
            r.local.unlink(missing_ok=True)  # the recorder still has it: back to "new"
        else:
            vc.HELD.mkdir(parents=True, exist_ok=True)
            shutil.move(str(r.local), str(vc.HELD / r.local.name))
        vc.force_marker(r.base).unlink(missing_ok=True)
        self.notify(f"removed {r.base} from the queue")
        self.rescan()

    def action_start_worker(self) -> None:
        start_worker()
        self.notify("worker started")

    def action_free_gpu(self) -> None:
        loaded = self.snap.get("gpu") or []
        if not loaded:
            self.notify("llama-server holds no model", severity="information")
            return
        self.push_screen(
            Confirm(f"Unload {', '.join(loaded)} from llama-server?\n\nWhisper can then use the GPU. "
                    f"A local-LLM request in progress will fail; the model reloads on its next request."),
            lambda ok: ok and self.do_free_gpu(loaded),
        )

    @work(thread=True, group="gpu")
    def do_free_gpu(self, models: list) -> None:
        for m in models:
            req = urllib.request.Request(
                f"{LLAMA_URL}/models/unload", data=json.dumps({"model": m}).encode(),
                headers={"Content-Type": "application/json"}, method="POST",
            )
            try:
                urllib.request.urlopen(req, timeout=30).read()
                self.call_from_thread(self.notify, f"unloaded {m}")
            except Exception as e:  # noqa: BLE001
                self.call_from_thread(self.notify, f"unload {m} failed: {e}", severity="error")
        self._gpu_at = 0  # refresh the GPU line now

    def action_show_log(self) -> None:
        self.push_screen(LogScreen())

    def on_unmount(self) -> None:
        self.player.stop()


if __name__ == "__main__":
    VoiceCapture().run()
