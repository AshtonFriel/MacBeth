"""Phase 2A FOMOD installer: ModuleConfig.xml parsing, dependency evaluation and materialization.

Compiles macos/FNVFomodInstaller.m together with tests/fomod_parser_test.m and runs the
synthetic-package suite. No game data and no display are required: the wizard UI is never
instantiated, only the headless evaluation and copy engine.
"""
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'

with tempfile.TemporaryDirectory(prefix='fnv-fomod-parser-') as temp:
    work = Path(temp)
    binary = work / 'fomod-parser-test'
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
            str(macos / 'FNVFomodInstaller.m'),
            str(root / 'tests/fomod_parser_test.m'),
            '-o', str(binary),
        ],
        check=True,
    )
    result = subprocess.run([str(binary)], text=True, capture_output=True)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'fomod parser tests failed (exit {result.returncode})')
