"""Unit tests for the Fallout 3 / FNV Tick Fix & High FPS Physics Fix discovery and frame math.

Links tests/tickfix_discover_test.c against the REAL discovery / update code in
upstream/recomp/rt_dispatch.c (compiled with -DRT_TICKFIX_TEST_EXPORT), so the PE scanners under
test are the production ones.
"""
import subprocess
import tempfile
from pathlib import Path

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

root = Path(__file__).resolve().parents[1]
recomp = root / 'upstream/recomp'
host = recomp / 'host'
macos = root / 'macos'

with tempfile.TemporaryDirectory(prefix='fnv-tickfix-') as temp:
    binary = Path(temp) / 'tickfix_discover_test'
    subprocess.run(
        [
            *COMPILER,
            *PLATFORM_FLAGS,
            '-std=gnu11',
            '-O1',
            '-Wall',
            '-Wextra',
            '-DRT_TICKFIX_TEST_EXPORT',
            '-I', str(macos),
            '-I', str(recomp),
            '-I', str(host),
            str(root / 'tests/tickfix_discover_test.c'),
            str(recomp / 'rt_dispatch.c'),
            *LIBRARIES,
            '-o', str(binary),
        ],
        check=True,
    )
    res = subprocess.run([str(binary)], check=True, text=True, capture_output=True)
    print(res.stdout.strip())
    print(res.stderr.strip(), flush=True)
    assert 'PASS: Pattern A (GetInt indirection)' in res.stdout
    assert 'PASS: Pattern B (inlined MOVSS' in res.stdout
    assert 'PASS: Method B recovers both Setting VAs' in res.stdout
    assert 'PASS: fClamp is the exact frame delta at 60-400 FPS' in res.stdout
    assert 'PASS: rt_tickfix_update writes fClamp' in res.stdout
    assert 'PASS: Fallout 3 / FNV Tick Fix discovery + frame math' in res.stdout
    if 'SKIP: FalloutNV.exe' not in res.stdout:
        assert 'PASS: real FalloutNV.exe: timer=0x11f6394 fMaxTime=0x1267b38' in res.stdout
    if 'SKIP: Fallout3.exe' not in res.stdout:
        assert 'PASS: real Fallout3.exe: timer=0x123db70 fMaxTime=0x1117a6c' in res.stdout
    print('PASS: tickfix discovery + update math verified against the real runtime code', flush=True)