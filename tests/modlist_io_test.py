"""Phase 3B: portable .macbethlist.json IO, FOMOD choice replay and external modlist inspection.

Compiles macos/FNVModlistIO.m + macos/FNVFomodInstaller.m + macos/FNVNexusClient.m together with
tests/modlist_io_test.m and runs the synthetic suite. 100% offline: fixtures live in a scratch
directory, .wabbajack packages are packed with /usr/bin/bsdtar, and no HTTP request is made.
"""
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'

with tempfile.TemporaryDirectory(prefix='fnv-modlist-io-') as temp:
    work = Path(temp)
    binary = work / 'modlist-io-test'
    subprocess.run(
        [
            'xcrun', 'clang',
            '-fobjc-arc',
            '-O1',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-I', str(macos),
            '-framework', 'AppKit',
            '-framework', 'Foundation',
            str(macos / 'FNVModlistIO.m'),
            str(macos / 'FNVFomodInstaller.m'),
            str(macos / 'FNVNexusClient.m'),
            str(root / 'tests/modlist_io_test.m'),
            '-o', str(binary),
        ],
        check=True,
    )
    result = subprocess.run([str(binary)], text=True, capture_output=True)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'modlist io tests failed (exit {result.returncode})')
