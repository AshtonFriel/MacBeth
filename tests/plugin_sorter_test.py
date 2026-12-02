"""Phase 2B load-order sorter: TES4/MAST topological sort + native LOOT v0.26 masterlist parser.

Compiles macos/FNVPluginSorter.m together with tests/plugin_sorter_test.m and runs the
synthetic suite. 100% offline: no masterlist is downloaded, all fixtures are generated in a
scratch directory and the HTTPS updater is only checked for its URL shapes.
"""
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'

with tempfile.TemporaryDirectory(prefix='fnv-plugin-sorter-') as temp:
    work = Path(temp)
    binary = work / 'plugin-sorter-test'
    subprocess.run(
        [
            'xcrun', 'clang',
            '-fobjc-arc',
            '-O1',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-I', str(macos),
            '-framework', 'Foundation',
            str(macos / 'FNVPluginSorter.m'),
            str(root / 'tests/plugin_sorter_test.m'),
            '-o', str(binary),
        ],
        check=True,
    )
    result = subprocess.run([str(binary)], text=True, capture_output=True)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'plugin sorter tests failed (exit {result.returncode})')
