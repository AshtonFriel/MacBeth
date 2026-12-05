"""Emitter: LOCKed read-modify-writes become compare-and-swap loops, read-only constant loads skip
the ordering fences, and indirect calls take the inline fast table.

The p-code below follows the shapes Ghidra's x86 SLEIGH produces (LOCK / UNLOCK CALLOTHER brackets,
one address temporary, flags around the store, CMPXCHG's conditional store). The generated C is
compiled against rt.h and run from several threads at once: a lost update means the read-modify-write
was not atomic.
"""
from pathlib import Path
import json
import struct
import subprocess
import sys
import tempfile
from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

ROOT = Path(__file__).resolve().parents[1]
EMIT = ROOT / "tools/translate/emit.py"

EAX, ECX, EDX, EBX, ESP = (["register", o, 4] for o in (0, 4, 8, 12, 16))
CF, PF, ZF, SF, OF = (["register", o, 1] for o in (512, 514, 518, 519, 523))
RA = ["register", 644, 4]
RAM = ["const", 417, 8]
USEROPS = ["LOCK", "UNLOCK"]


def c(v, n=4):
    return ["const", v, n]


def u(off, n=4):
    return ["unique", off, n]


def ret(a):
    return {"a": a, "len": 1, "m": "RET", "ops": [
        ["LOAD", RA, [RAM, ESP]],
        ["INT_ADD", ESP, [ESP, c(4)]],
        ["RETURN", None, [RA]],
    ]}


def fn(entry, name, insns):
    return {"entry": entry, "name": name, "insns": insns}


LOCK = ["CALLOTHER", None, [c(0)]]
UNLOCK = ["CALLOTHER", None, [c(1)]]

fns = [
    # LOCK ADD dword ptr [ECX], EAX
    fn(0x401000, "lock_add", [
        {"a": 0x401000, "len": 3, "m": "LOCK ADD dword ptr [ECX],EAX", "ops": [
            LOCK,
            ["COPY", u(0x100), [ECX]],
            ["LOAD", u(0x200), [RAM, u(0x100)]],
            ["INT_CARRY", CF, [u(0x200), EAX]],
            ["INT_SCARRY", OF, [u(0x200), EAX]],
            ["LOAD", u(0x300), [RAM, u(0x100)]],
            ["INT_ADD", u(0x400), [u(0x300), EAX]],
            ["STORE", None, [RAM, u(0x100), u(0x400)]],
            ["LOAD", u(0x500), [RAM, u(0x100)]],
            ["INT_SLESS", SF, [u(0x500), c(0)]],
            ["INT_EQUAL", ZF, [u(0x500), c(0)]],
            UNLOCK,
        ]},
        ret(0x401003),
    ]),
    # LOCK XADD dword ptr [ECX], EAX: EAX is read for the sum, then overwritten before the store
    fn(0x401100, "lock_xadd", [
        {"a": 0x401100, "len": 4, "m": "LOCK XADD dword ptr [ECX],EAX", "ops": [
            LOCK,
            ["COPY", u(0x100), [ECX]],
            ["LOAD", u(0x200), [RAM, u(0x100)]],
            ["INT_CARRY", CF, [u(0x200), EAX]],
            ["LOAD", u(0x300), [RAM, u(0x100)]],
            ["INT_ADD", u(0x400), [u(0x300), EAX]],
            ["LOAD", u(0x500), [RAM, u(0x100)]],
            ["COPY", EAX, [u(0x500)]],
            ["STORE", None, [RAM, u(0x100), u(0x400)]],
            ["INT_EQUAL", ZF, [u(0x400), c(0)]],
            UNLOCK,
        ]},
        ret(0x401104),
    ]),
    # LOCK CMPXCHG dword ptr [ECX], EDX; store only when equal
    fn(0x401200, "lock_cmpxchg", [
        {"a": 0x401200, "len": 4, "m": "LOCK CMPXCHG dword ptr [ECX],EDX", "ops": [
            LOCK,                                            # 0
            ["COPY", u(0x100), [ECX]],                       # 1
            ["LOAD", u(0x200), [RAM, u(0x100)]],             # 2
            ["INT_LESS", CF, [EAX, u(0x200)]],               # 3
            ["INT_SUB", u(0x300), [EAX, u(0x200)]],          # 4
            ["INT_EQUAL", ZF, [u(0x300), c(0)]],             # 5
            ["CBRANCH", None, [c(3), ZF]],                   # 6 -> 9
            ["COPY", EAX, [u(0x200)]],                       # 7
            ["BRANCH", None, [c(2)]],                        # 8 -> 10 (skips the store)
            ["STORE", None, [RAM, u(0x100), EDX]],           # 9
            UNLOCK,                                          # 10
        ]},
        ret(0x401204),
    ]),
    # XCHG dword ptr [ECX], EAX (locked on x86 without a prefix)
    fn(0x401300, "xchg", [
        {"a": 0x401300, "len": 2, "m": "XCHG dword ptr [ECX],EAX", "ops": [
            ["COPY", u(0x100), [ECX]],
            ["LOAD", u(0x200), [RAM, u(0x100)]],
            ["STORE", None, [RAM, u(0x100), EAX]],
            ["COPY", EAX, [u(0x200)]],
        ]},
        ret(0x401302),
    ]),
    # read-only and writable constant loads: MOV EAX,[0x402010] / MOV EDX,[0x403010]
    fn(0x401400, "const_loads", [
        {"a": 0x401400, "len": 5, "m": "MOV EAX,dword ptr [0x00402010]", "ops": [["LOAD", EAX, [RAM, c(0x402010)]]]},
        {"a": 0x401405, "len": 6, "m": "MOV EDX,dword ptr [0x00403010]", "ops": [["LOAD", EDX, [RAM, c(0x403010)]]]},
        ret(0x40140b),
    ]),
    # CALL EAX
    fn(0x401500, "call_eax", [
        {"a": 0x401500, "len": 2, "m": "CALL EAX", "ops": [
            ["INT_SUB", ESP, [ESP, c(4)]],
            ["STORE", None, [RAM, ESP, c(0x401502)]],
            ["CALLIND", None, [EAX]],
        ]},
        ret(0x401502),
    ]),
    # call targets: on the 16-byte grid, and off it
    fn(0x401600, "on_grid", [
        {"a": 0x401600, "len": 3, "m": "ADD EBX,0x1", "ops": [["INT_ADD", EBX, [EBX, c(1)]]]},
        ret(0x401603),
    ]),
    fn(0x401608, "off_grid", [
        {"a": 0x401608, "len": 3, "m": "ADD EBX,0x100", "ops": [["INT_ADD", EBX, [EBX, c(0x100)]]]},
        ret(0x40160b),
    ]),
]


def pe_image():
    """A PE32 header with .text and .rdata (read-only) and .data (writable) at ImageBase 0x400000."""
    pe = 0x40
    d = bytearray(0x400)
    d[0:2] = b"MZ"
    struct.pack_into("<I", d, 0x3C, pe)
    d[pe:pe + 4] = b"PE\0\0"
    struct.pack_into("<HH", d, pe + 4, 0x14C, 3)
    struct.pack_into("<H", d, pe + 20, 0xE0)
    struct.pack_into("<H", d, pe + 24, 0x10B)
    struct.pack_into("<I", d, pe + 24 + 28, 0x400000)
    for i, (name, va, chars) in enumerate([(b".text", 0x1000, 0x60000020),
                                           (b".rdata", 0x2000, 0x40000040),
                                           (b".data", 0x3000, 0xC0000040)]):
        sh = pe + 24 + 0xE0 + 40 * i
        d[sh:sh + len(name)] = name
        struct.pack_into("<IIII", d, sh + 8, 0x1000, va, 0x200, 0)
        struct.pack_into("<I", d, sh + 36, chars)
    return bytes(d)


HARNESS = r"""
#include "rt.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
uint8_t *MEM;
int64_t rt_budget;
GuestFn rt_fast_tab[(RT_FAST_HI - RT_FAST_LO) >> 4];
static pthread_mutex_t big = PTHREAD_MUTEX_INITIALIZER;
void rt_lock(void) { pthread_mutex_lock(&big); }
void rt_unlock(void) { pthread_mutex_unlock(&big); }
void rt_trap(CPU *c, int code, uint32_t a) { (void)c; fprintf(stderr, "trap %d at %#x\n", code, a); abort(); }
void rt_fallback(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
extern const uint32_t rt_fn_addr[]; extern const GuestFn rt_fn_ptr[]; extern const int rt_fn_count;
static int slow_calls;
void rt_call(CPU *c, uint32_t a) {
    slow_calls++;
    for (int i = 0; i < rt_fn_count; i++) if (rt_fn_addr[i] == a) { rt_fn_ptr[i](c); return; }
    rt_trap(c, TRAP_NOFN, a);
}
void g_401000(CPU *); void g_401100(CPU *); void g_401200(CPU *); void g_401300(CPU *);
void g_401400(CPU *); void g_401500(CPU *); void g_401600(CPU *); void g_401608(CPU *);
#define R32(c, o) (*(uint32_t *)((c)->r + (o)))
#define G32(a) (*(volatile uint32_t *)(MEM + (a)))
enum { THREADS = 8, ITERS = 200000, COUNTER = 0x500000, TICKETS = 0x500100, SPIN = 0x500200, GUARDED = 0x500300,
       XCHG_SLOT = 0x500400 };
static uint8_t seen[THREADS * ITERS];
static void call(CPU *c, GuestFn f, uint32_t stack) {   /* push a return address, run the guest function */
    R32(c, 16) = stack - 4; G32(stack - 4) = 0xdeadbeef; f(c);
}
static void *worker(void *arg) {
    int t = (int)(intptr_t)arg;
    CPU *c = calloc(1, sizeof *c);
    uint32_t stack = 0x600000 + 0x1000 * (uint32_t)t, mine = 0;
    for (int i = 0; i < ITERS; i++) {
        R32(c, 4) = COUNTER; R32(c, 0) = 1; call(c, g_401000, stack);           /* LOCK ADD */
        R32(c, 4) = TICKETS; R32(c, 0) = 1; call(c, g_401100, stack);           /* LOCK XADD */
        uint32_t ticket = R32(c, 0);
        if (ticket >= THREADS * ITERS || seen[ticket]++) { fprintf(stderr, "duplicate ticket %u\n", ticket); exit(1); }
        for (;;) {                                                              /* CMPXCHG spinlock */
            R32(c, 4) = SPIN; R32(c, 0) = 0; R32(c, 8) = (uint32_t)t + 1; call(c, g_401200, stack);
            if (c->r[518]) break;
        }
        G32(GUARDED) = G32(GUARDED) + 1;                                        /* plain RMW under the lock */
        R32(c, 4) = SPIN; R32(c, 0) = 0; call(c, g_401300, stack);              /* XCHG release */
        if (R32(c, 0) != (uint32_t)t + 1) { fprintf(stderr, "xchg returned %u\n", R32(c, 0)); exit(1); }
        R32(c, 4) = XCHG_SLOT; R32(c, 0) = mine; call(c, g_401300, stack);      /* XCHG token passing */
        mine = R32(c, 0);
    }
    __atomic_fetch_add((uint32_t *)(MEM + XCHG_SLOT + 4), mine, __ATOMIC_RELAXED);   /* tokens are conserved */
    free(c);
    return NULL;
}
int main(void) {
    MEM = mmap(NULL, (size_t)1 << 32, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (MEM == MAP_FAILED) { perror("mmap"); return 1; }
    for (int i = 0; i < rt_fn_count; i++) {
        uint32_t a = rt_fn_addr[i];
        if (!((a - RT_FAST_LO) & 15)) rt_fast_tab[(a - RT_FAST_LO) >> 4] = rt_fn_ptr[i];
    }
    CPU *c = calloc(1, sizeof *c);
    /* single-threaded semantics */
    G32(COUNTER) = 0xffffffffu; R32(c, 4) = COUNTER; R32(c, 0) = 1; call(c, g_401000, 0x700000);
    if (G32(COUNTER) != 0 || !c->r[512] || !c->r[518]) { fprintf(stderr, "LOCK ADD wrap/flags\n"); return 1; }
    G32(TICKETS) = 41; R32(c, 4) = TICKETS; R32(c, 0) = 1; call(c, g_401100, 0x700000);
    if (R32(c, 0) != 41 || G32(TICKETS) != 42) { fprintf(stderr, "XADD %u %u\n", R32(c, 0), G32(TICKETS)); return 1; }
    G32(SPIN) = 7; R32(c, 4) = SPIN; R32(c, 0) = 3; R32(c, 8) = 9; call(c, g_401200, 0x700000);
    if (c->r[518] || R32(c, 0) != 7 || G32(SPIN) != 7) { fprintf(stderr, "CMPXCHG fail path\n"); return 1; }
    R32(c, 0) = 7; call(c, g_401200, 0x700000);
    if (!c->r[518] || G32(SPIN) != 9) { fprintf(stderr, "CMPXCHG success path\n"); return 1; }
    G32(0x402010) = 0x1234; G32(0x403010) = 0x5678; call(c, g_401400, 0x700000);
    if (R32(c, 0) != 0x1234 || R32(c, 8) != 0x5678) { fprintf(stderr, "constant loads\n"); return 1; }
    R32(c, 12) = 0; R32(c, 0) = 0x401600; call(c, g_401500, 0x700000);
    R32(c, 0) = 0x401608; call(c, g_401500, 0x700000);
    if (R32(c, 12) != 0x101 || slow_calls != 1) { fprintf(stderr, "indirect calls ebx=%#x slow=%d\n", R32(c, 12), slow_calls); return 1; }
    /* concurrent */
    G32(COUNTER) = 0; G32(TICKETS) = 0; G32(SPIN) = 0; G32(GUARDED) = 0; G32(XCHG_SLOT) = 1;
    pthread_t th[THREADS];
    for (int t = 0; t < THREADS; t++) pthread_create(&th[t], NULL, worker, (void *)(intptr_t)t);
    for (int t = 0; t < THREADS; t++) pthread_join(th[t], NULL);
    uint32_t want = THREADS * ITERS;
    uint32_t tokens = G32(XCHG_SLOT) + G32(XCHG_SLOT + 4);
    printf("add=%u xadd=%u guarded=%u xchg-tokens=%u (want %u, %u)\n", G32(COUNTER), G32(TICKETS), G32(GUARDED), tokens, want, 1u);
    return !(G32(COUNTER) == want && G32(TICKETS) == want && G32(GUARDED) == want && tokens == 1);
}
"""

with tempfile.TemporaryDirectory(prefix="fnv-emit-lock-") as tmp:
    tmp = Path(tmp)
    jsonl = tmp / "test.jsonl"
    jsonl.write_text("\n".join(json.dumps(f) for f in fns) + "\n")
    (tmp / "test.jsonl.userops.json").write_text(json.dumps(USEROPS))
    exe = tmp / "test.exe"
    exe.write_bytes(pe_image())
    out = tmp / "out"
    subprocess.run([sys.executable, str(EMIT), str(jsonl), str(out), "--exe", str(exe)], check=True)

    report = json.loads((out / "emit_report.json").read_text())
    stats = report["stats"]
    assert report["skipped"] == 0, report
    assert stats.get("lock_atomic") == 4 and not stats.get("lock_fallback") and not stats.get("xchg_unchanged"), stats
    assert stats.get("readonly_loads") == 1, stats
    tu = "\n".join(p.read_text() for p in sorted(out.glob("tu_*.c")))
    assert "rt_lock()" not in tu and "rt_unlock()" not in tu, "LOCK bracket left in generated code"
    assert "LDV(GM(0x402010u),4)" in tu, "read-only constant load still fenced"
    assert "LDM((uint32_t)(((V)0x403010ULL)),4)" in tu, "writable constant load lost its ordering"
    assert "RT_CALLI(c,_t)" in tu and "rt_call(c,_t)" not in tu, "indirect call not on the fast path"

    harness = tmp / "harness.c"
    harness.write_text(HARNESS)
    binary = tmp / "harness"
    sources = [harness, *sorted(out.glob("tu_*.c")), out / "table.c", out / "stubs.c"]
    subprocess.run([*COMPILER, *PLATFORM_FLAGS, "-O2", "-I", str(ROOT / "upstream/recomp"),
                    *map(str, sources), *LIBRARIES, "-lpthread", "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

print("PASS: LOCK ADD/XADD/CMPXCHG and XCHG are atomic compare-and-swap loops; read-only loads are plain; "
      "indirect calls use the fast table", flush=True)
