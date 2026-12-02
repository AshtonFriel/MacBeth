"""Stage 1 of the native mod manager: the Data/ VFS overlay and virtual plugin timestamps.

Compiles the real shims_files.c against a scratch fixture tree (no game inputs) and runs every
overlay scenario through the Win32 file shims.
"""
import shutil
import subprocess
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

root = Path(__file__).resolve().parents[1]
host = root / 'upstream/recomp/host'

with tempfile.TemporaryDirectory(prefix='fnv-vfs-overlay-') as temp:
    work = Path(temp)
    fixture = work / 'fixture'
    fixture.mkdir()
    binary = work / 'vfs-overlay-test'
    subprocess.run(
        [
            *COMPILER,
            *PLATFORM_FLAGS,
            '-std=gnu11',
            '-O1',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-I', str(host),
            '-I', str(root / 'upstream/recomp'),
            str(root / 'tests/vfs_overlay_test.c'),
            str(host / 'shims_files.c'),
            *LIBRARIES,
            '-o', str(binary),
        ],
        check=True,
    )
    result = subprocess.run([str(binary), str(fixture)], text=True, capture_output=True)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'vfs overlay tests failed (exit {result.returncode})')
    shutil.rmtree(fixture, ignore_errors=True)
