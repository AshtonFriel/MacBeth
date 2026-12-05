#!/usr/bin/env python3
"""Suppress noisy steamcmd/gogdl output and render a clean progress bar (CLI + GUI)."""
import argparse
import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import termios
import time

ANSI_RE = re.compile(r'\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07')

STEAM_UPDATE_RE = re.compile(
    r'Update state\s*\([^)]+\)\s*([^,]+),\s*progress:\s*([0-9]+(?:\.[0-9]+)?)\s*\((\d+)\s*/\s*(\d+)\)',
    re.IGNORECASE,
)
GOG_PROGRESS_RE = re.compile(
    r'Progress:\s*([0-9]+(?:\.[0-9]+)?)(?:\s+(\d+)\s*/\s*(\d+))?',
    re.IGNORECASE,
)
GOG_BYTES_RE = re.compile(
    r'([0-9]+(?:\.[0-9]+)?\s*[KMG]i?B)\s*/\s*([0-9]+(?:\.[0-9]+)?\s*[KMG]i?B)',
    re.IGNORECASE,
)
PCT_FALLBACK_RE = re.compile(r'(?:^|\s|\()([0-9]{1,3}(?:\.[0-9]+)?)%')

STEAM_PHASE_LABELS = {
    'downloading': 'Downloading',
    'validating': 'Validating',
    'verifying update': 'Verifying',
    'preallocating': 'Preallocating',
    'reconfiguring': 'Preparing',
    'committing': 'Finalizing',
    'staging': 'Staging',
}


def hsize(num_bytes):
    b = float(num_bytes or 0)
    for unit in ('B', 'KB', 'MB', 'GB'):
        if b < 1024.0 or unit == 'GB':
            return f'{int(b)} {unit}' if unit == 'B' else f'{b:.1f} {unit}'
        b /= 1024.0
    return f'{b:.1f} GB'


class DownloadProgressUI:
    """TTY-aware progress bar matching quick-install.sh and tools/build.py."""

    SPIN = ('⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏')
    BAR_WIDTH = 24

    def __init__(self, label):
        self.label = label
        self.gui = os.environ.get('MACBETH_GUI') == '1'
        self.fancy = (not self.gui) and sys.stdout.isatty() and os.environ.get('TERM', 'dumb') != 'dumb'
        self.spin_idx = 0
        self.active = False
        self.paused_for_prompt = False
        self.pct = -1.0
        self.phase = label
        self.detail = ''
        self._last_gui_emit = (None, None, 0.0)

        if self.fancy:
            term = os.environ.get('TERM', '')
            use_256 = '256color' in term or os.environ.get('COLORTERM') in ('truecolor', '24bit')
            if use_256:
                self.gold = '\033[38;5;220m'
                self.green = '\033[38;5;84m'
                self.red = '\033[38;5;203m'
                self.cyan = '\033[38;5;51m'
            else:
                self.gold = '\033[93m'
                self.green = '\033[92m'
                self.red = '\033[91m'
                self.cyan = '\033[96m'
            self.dim = '\033[2m'
            self.reset = '\033[0m'
        else:
            self.gold = self.green = self.red = self.cyan = self.dim = self.reset = ''

    def start(self, initial_phase=None):
        if initial_phase:
            self.phase = initial_phase
        if self.fancy:
            self.active = True
            sys.stdout.write('\033[?25l')
            self.tick()
        elif self.gui:
            self._emit_gui(-1, self.phase, force=True)

    def pause_for_prompt(self, prompt_text):
        if self.fancy:
            if self.active and not self.paused_for_prompt:
                sys.stdout.write('\r\033[K\033[?25h')
                sys.stdout.flush()
            self.paused_for_prompt = True
            sys.stdout.write(f'  {self.cyan}?{self.reset} {prompt_text}')
            sys.stdout.flush()
        elif not self.gui:
            sys.stdout.write(prompt_text)
            sys.stdout.flush()

    def resume_after_prompt(self):
        if self.fancy and self.paused_for_prompt:
            self.paused_for_prompt = False
            sys.stdout.write('\n\033[?25l')
            self.tick()

    def update(self, pct, phase=None, detail=None):
        if pct is not None:
            self.pct = max(0.0, min(100.0, float(pct)))
        if phase:
            self.phase = phase
        if detail is not None:
            self.detail = detail
        if self.gui:
            msg = self.phase if not self.detail else f'{self.phase} ({self.detail})'
            self._emit_gui(int(round(self.pct)) if self.pct >= 0 else -1, msg)
        elif self.fancy and not self.paused_for_prompt:
            self.tick()

    def _emit_gui(self, pct_int, msg, force=False):
        now = time.monotonic()
        last_pct, last_msg, last_t = self._last_gui_emit
        if force or pct_int != last_pct or (msg != last_msg and now - last_t >= 0.35):
            self._last_gui_emit = (pct_int, msg, now)
            print(f'@@DL_PROGRESS {pct_int} {msg}', flush=True)

    def tick(self):
        if not self.fancy or self.paused_for_prompt:
            return
        self.spin_idx = (self.spin_idx + 1) % len(self.SPIN)
        glyph = f'{self.cyan}{self.SPIN[self.spin_idx]}{self.reset}'
        self._draw(glyph)

    def _draw(self, glyph, end=''):
        cols = shutil.get_terminal_size((80, 24)).columns
        max_len = max(cols - 1, 24)
        if self.pct < 0:
            text = f'{self.phase}' + (f'  {self.detail}' if self.detail else '')
            if len(text) > max_len - 5:
                text = text[: max_len - 6] + '…'
            sys.stdout.write(f'\r  {glyph} {text}\033[K{end}')
            sys.stdout.flush()
            return

        pct_i = int(round(self.pct))
        prefix = f'{self.phase}'
        detail = self.detail
        prefix_len = 2 + 1 + 1 + len(prefix) + 1
        pct_len = 5  # " 100%"
        bar_width = self.BAR_WIDTH
        avail = max_len - prefix_len - pct_len
        if detail and avail >= bar_width + 2 + len(detail):
            detail_part = f'  {self.dim}{detail}{self.reset}'
        elif detail and avail >= 10 + 2 + len(detail):
            bar_width = max(6, avail - 2 - len(detail))
            detail_part = f'  {self.dim}{detail}{self.reset}'
        else:
            detail_part = ''
            bar_width = max(6, min(self.BAR_WIDTH, avail))

        filled = (pct_i * bar_width) // 100
        bar = ('█' * filled) + ('░' * (bar_width - filled))
        sys.stdout.write(
            f'\r  {glyph} {prefix} {self.gold}{bar}{self.reset} {pct_i:3d}%{detail_part}\033[K{end}'
        )
        sys.stdout.flush()

    def finish(self, ok):
        if self.fancy:
            if self.paused_for_prompt:
                sys.stdout.write('\n')
                self.paused_for_prompt = False
            if ok:
                self.pct = 100.0
                self.phase = self.label
                self._draw(f'{self.green}✔{self.reset}', end='\n')
            else:
                sys.stdout.write(f'\r  {self.red}✘{self.reset} {self.label} failed\033[K\n')
            sys.stdout.write('\033[?25h')
            sys.stdout.flush()
            self.active = False
        elif self.gui and ok:
            self._emit_gui(100, self.label, force=True)

    def restore_cursor(self):
        if self.fancy and self.active:
            sys.stdout.write('\033[?25h')
            sys.stdout.flush()
            self.active = False


def sync_stdin_echo(stdin_fd, master_fd, orig_attrs):
    """Mirror the PTY slave's ECHO bit onto real stdin so passwords are never echoed."""
    if orig_attrs is None:
        return
    try:
        pty_lflag = termios.tcgetattr(master_fd)[3]
        want_echo = bool(pty_lflag & termios.ECHO)
        cur_attrs = termios.tcgetattr(stdin_fd)
        has_echo = bool(cur_attrs[3] & termios.ECHO)
        if want_echo != has_echo:
            if want_echo:
                cur_attrs[3] |= termios.ECHO
            else:
                cur_attrs[3] &= ~termios.ECHO
            termios.tcsetattr(stdin_fd, termios.TCSANOW, cur_attrs)
    except (OSError, termios.error):
        pass


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--mode', choices=['steam', 'gog'], required=True)
    p.add_argument('--label', required=True)
    p.add_argument('--log', required=True)
    p.add_argument('cmd', nargs=argparse.REMAINDER)
    args = p.parse_args()

    cmd = args.cmd
    if cmd and cmd[0] == '--':
        cmd = cmd[1:]
    if not cmd:
        sys.stderr.write('download_progress.py: missing command\n')
        return 2

    ui = DownloadProgressUI(args.label)
    initial = 'Connecting to Steam...' if args.mode == 'steam' else f'{args.label}...'
    ui.start(initial)

    master_fd, slave_fd = pty.openpty()
    proc = None
    stdin_fd = sys.stdin.fileno() if (args.mode == 'steam' and sys.stdin.isatty()) else None
    orig_stdin_attrs = None
    if stdin_fd is not None and not ui.gui:
        try:
            orig_stdin_attrs = termios.tcgetattr(stdin_fd)
        except (OSError, termios.error):
            orig_stdin_attrs = None
    elif args.mode == 'steam':
        # In GUI mode, MBTaskRunner attaches a PTY to our stdin so we still forward input.
        try:
            stdin_fd = sys.stdin.fileno()
        except Exception:
            stdin_fd = None

    def handle_signal(signum, _frame):
        if proc and proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    rc = 1
    buf = ''
    prompt_sent_marker = ''

    def handle_prompt_check(text):
        nonlocal prompt_sent_marker
        low = text.lower()
        if 'password:' in low and prompt_sent_marker != 'password':
            prompt_sent_marker = 'password'
            if ui.gui:
                print('@@PROMPT password SteamCMD is asking for your Steam password (or approve in Steam Mobile App):', flush=True)
            else:
                ui.pause_for_prompt('Steam password: ')
        elif ('steam guard' in low or 'two-factor' in low or 'auth code' in low) and (':' in text or 'enter' in low):
            if prompt_sent_marker != 'steamguard':
                prompt_sent_marker = 'steamguard'
                if ui.gui:
                    print('@@PROMPT steamguard SteamCMD is asking for your Steam Guard / 2FA code:', flush=True)
                else:
                    ui.pause_for_prompt('Steam Guard / 2FA code: ')
        elif ('waiting for confirmation' in low or 'confirm the login' in low or 'steam mobile app' in low):
            if prompt_sent_marker != 'mobile':
                prompt_sent_marker = 'mobile'
                if ui.gui:
                    print('@@PROMPT mobile Approve the login in your Steam Mobile App...', flush=True)
                ui.update(-1, phase='Waiting for Steam Mobile App confirmation...', detail='')

    def handle_line(line):
        nonlocal prompt_sent_marker
        s = line.strip()
        if not s:
            return
        if args.mode == 'steam':
            handle_prompt_check(s)
            m = STEAM_UPDATE_RE.search(s)
            if m:
                prompt_sent_marker = ''
                raw_state = m.group(1).strip().lower()
                pct = float(m.group(2))
                cur_b = int(m.group(3))
                tot_b = int(m.group(4))
                phase_word = STEAM_PHASE_LABELS.get(raw_state, raw_state.capitalize())
                phase = f'{phase_word} {args.label.replace("Downloading ", "", 1)}' if raw_state == 'downloading' else f'{phase_word}...'
                detail = f'{hsize(cur_b)} / {hsize(tot_b)}' if tot_b > 0 else ''
                ui.update(pct, phase=phase, detail=detail)
                return
            low = s.lower()
            if 'logged in ok' in low or 'logging in user' in low:
                prompt_sent_marker = ''
                ui.resume_after_prompt()
                ui.update(-1, phase='Authenticated with Steam, starting download...', detail='')
            elif 'waiting for user info' in low:
                ui.update(-1, phase='Fetching Steam app metadata...', detail='')
        else:
            m = GOG_PROGRESS_RE.search(s)
            if m:
                pct = float(m.group(1))
                detail = ''
                if m.group(2) and m.group(3):
                    cur_b, tot_b = int(m.group(2)), int(m.group(3))
                    if tot_b > 0:
                        detail = f'{hsize(cur_b)} / {hsize(tot_b)}'
                if not detail:
                    bm = GOG_BYTES_RE.search(s)
                    if bm:
                        detail = f'{bm.group(1)} / {bm.group(2)}'
                ui.update(pct, phase=args.label, detail=detail)
                return
            pm = PCT_FALLBACK_RE.search(s)
            if pm:
                pct = float(pm.group(1))
                if 0.0 <= pct <= 100.0:
                    bm = GOG_BYTES_RE.search(s)
                    detail = f'{bm.group(1)} / {bm.group(2)}' if bm else ''
                    ui.update(pct, phase=args.label, detail=detail)

    try:
        with open(args.log, 'w', encoding='utf-8', errors='replace') as logf:
            proc = subprocess.Popen(
                cmd,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                close_fds=True,
            )
            os.close(slave_fd)
            slave_fd = -1

            while True:
                if args.mode == 'steam' and stdin_fd is not None and not ui.gui:
                    sync_stdin_echo(stdin_fd, master_fd, orig_stdin_attrs)

                watch = [master_fd]
                if stdin_fd is not None:
                    watch.append(stdin_fd)
                try:
                    rlist, _, _ = select.select(watch, [], [], 0.12)
                except InterruptedError:
                    continue

                if stdin_fd is not None and stdin_fd in rlist:
                    try:
                        in_data = os.read(stdin_fd, 1024)
                    except OSError:
                        in_data = b''
                    if in_data:
                        try:
                            os.write(master_fd, in_data)
                        except OSError:
                            pass
                        if b'\n' in in_data or b'\r' in in_data:
                            ui.resume_after_prompt()
                    else:
                        stdin_fd = None

                if master_fd in rlist:
                    try:
                        chunk = os.read(master_fd, 4096)
                    except OSError:
                        chunk = b''
                    if not chunk:
                        break
                    text = ANSI_RE.sub('', chunk.decode('utf-8', errors='replace'))
                    text = text.replace('\r\n', '\n').replace('\r', '\n')
                    logf.write(text)
                    logf.flush()
                    buf += text

                    while '\n' in buf:
                        line, buf = buf.split('\n', 1)
                        handle_line(line)

                    if args.mode == 'steam' and buf.strip():
                        handle_prompt_check(buf)
                else:
                    if proc.poll() is not None:
                        break
                    ui.tick()

            if buf.strip():
                handle_line(buf)
            rc = proc.wait()
    finally:
        if slave_fd >= 0:
            try:
                os.close(slave_fd)
            except OSError:
                pass
        try:
            os.close(master_fd)
        except OSError:
            pass
        if orig_stdin_attrs is not None and sys.stdin.isatty():
            try:
                termios.tcsetattr(sys.stdin.fileno(), termios.TCSANOW, orig_stdin_attrs)
            except (OSError, termios.error):
                pass
        ui.restore_cursor()

    ui.finish(rc == 0)

    if rc != 0:
        try:
            with open(args.log, 'r', encoding='utf-8', errors='replace') as lf:
                lines = [ln.rstrip() for ln in lf.readlines() if ln.strip()]
            if lines:
                sys.stderr.write(f'  Last lines of {args.log}:\n')
                for ln in lines[-20:]:
                    sys.stderr.write(f'    {ln}\n')
        except OSError:
            pass

    return rc


if __name__ == '__main__':
    sys.exit(main())
