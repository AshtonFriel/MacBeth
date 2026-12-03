// Scene camera provider for libmtld3d's temporal upscaler (MetalFX Temporal) and
// Apple Frame Gen (MetalFX Camera mode).
//
// Supported games (all 4 Bethesda Gamebryo / Creation Engine 32-bit titles):
//   - Fallout: New Vegas (1.4.0.525):  *(NiCamera**)0x011f9684
//   - Fallout 3 (1.7.0.4 & 1.7.0.3):   (*(BSSceneGraph**)sg_slot)->camera (+0xAC),
//                                      fast-path 0x01318E64 on 1.7.0.4 + RTTI .data discovery
//   - Oblivion (1.2.0416):             (*(SceneGraph**)0x00B333CC)->camera (+0xDC) + RTTI fallback
//   - Skyrim LE (1.9.32.0.8):          (*(PlayerCamera**)0x012E7288)->cameraNode (+0x1C)->children[i]
//                                      matching NiCamera RTTI vtable + RTTI fallback
//
// In all four engines NiCamera inherits NiAVObject (world transform rotate 3x3 + translate 3f),
// followed by worldToCam 4x4 (row-major, D3D depth range) and NiFrustum (l, r, t, b, n, f, ortho).
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/mach_vm.h>
#endif
#include "com.h"
#include "scene_camera.h"

static uint32_t g_scene_w;
static uint32_t g_scene_h;

void macbeth_scene_camera_set_scene_size(uint32_t w, uint32_t h) {
    __atomic_store_n(&g_scene_w, w, __ATOMIC_RELAXED);
    __atomic_store_n(&g_scene_h, h, __ATOMIC_RELAXED);
}

// Per-frame camera FIFO handing world-camera snapshots from the guest render thread (Present)
// to the Metal presenter thread (FNVPostProcess / FNVAppleFG) without racing frame N+1.
#define CAM_PRESENT_RING 8
static pthread_mutex_t g_cam_q_mu = PTHREAD_MUTEX_INITIALIZER;
static Mtld3dSceneCamera g_cam_q[CAM_PRESENT_RING];
static int g_cam_q_valid[CAM_PRESENT_RING];
static int g_cam_q_head, g_cam_q_tail, g_cam_q_count;
static Mtld3dSceneCamera g_world_cam_snap;
static int g_have_world_cam_snap;

void macbeth_scene_camera_note_clear(uint32_t clear_flags) {
    // D3DCLEAR_ZBUFFER (2) without D3DCLEAR_TARGET (1): first-person depth clear over the world.
    if ((clear_flags & 2u) == 0u || (clear_flags & 1u) != 0u) return;
    if (g_have_world_cam_snap) return;
    Mtld3dSceneCamera snap;
    if (macbeth_scene_camera_query(&snap) && snap.has_cam) {
        g_world_cam_snap = snap;
        g_have_world_cam_snap = 1;
    }
}

void macbeth_scene_camera_capture_present(void) {
    Mtld3dSceneCamera snap;
    int valid = 0;
    if (g_have_world_cam_snap) {
        snap = g_world_cam_snap;
        valid = snap.has_cam ? 1 : 0;
        g_have_world_cam_snap = 0;
    } else {
        valid = (macbeth_scene_camera_query(&snap) && snap.has_cam) ? 1 : 0;
    }
    pthread_mutex_lock(&g_cam_q_mu);
    if (g_cam_q_count == CAM_PRESENT_RING) {
        g_cam_q_head = (g_cam_q_head + 1) % CAM_PRESENT_RING;
        g_cam_q_count--;
    }
    g_cam_q[g_cam_q_tail] = snap;
    g_cam_q_valid[g_cam_q_tail] = valid;
    g_cam_q_tail = (g_cam_q_tail + 1) % CAM_PRESENT_RING;
    g_cam_q_count++;
    pthread_mutex_unlock(&g_cam_q_mu);
}

int macbeth_scene_camera_consume_present(Mtld3dSceneCamera *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    int valid = 0;
    pthread_mutex_lock(&g_cam_q_mu);
    // If occluded presents were skipped, drop stale entries so camera stays locked to the latest pair.
    while (g_cam_q_count > 2) {
        g_cam_q_head = (g_cam_q_head + 1) % CAM_PRESENT_RING;
        g_cam_q_count--;
    }
    if (g_cam_q_count > 0) {
        *out = g_cam_q[g_cam_q_head];
        valid = g_cam_q_valid[g_cam_q_head];
        g_cam_q_head = (g_cam_q_head + 1) % CAM_PRESENT_RING;
        g_cam_q_count--;
    }
    pthread_mutex_unlock(&g_cam_q_mu);
    return valid && out->has_cam;
}

int macbeth_scene_camera_supported(void) { return 1; }

// Guest pointers outside this range are not objects (null, or the top of the 4 GiB space).
static int guest_ptr_ok(uint32_t a) { return a >= 0x10000u && a < 0xFFF00000u; }

#if defined(FNV_GAME_FALLOUT3) || defined(FNV_GAME_OBLIVION) || defined(FNV_GAME_SKYRIM)
static uint16_t guest_u16(uint32_t a) {
    uint16_t v;
    memcpy(&v, MEM + a, sizeof v);
    return v;
}

// Fault-safe guest memory probe for speculative RTTI / .data singleton discovery.
// MacBeth maps uncommitted pages inside the 4 GiB guest space as PROT_NONE, so
// dereferencing an unverified candidate pointer would SIGSEGV.
static int safe_guest_read(uint32_t addr, void *dst, size_t len) {
    if (!MEM || !dst || len == 0 || (uint64_t)addr + (uint64_t)len > 0x100000000ull) return 0;
#if defined(__APPLE__)
    mach_vm_size_t out_sz = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        (mach_vm_address_t)(uintptr_t)(MEM + addr),
        (mach_vm_size_t)len,
        (mach_vm_address_t)(uintptr_t)dst,
        &out_sz);
    return kr == KERN_SUCCESS && out_sz == (mach_vm_size_t)len;
#else
    memcpy(dst, MEM + addr, len);
    return 1;
#endif
}

static int safe_guest_u32(uint32_t addr, uint32_t *out) {
    return safe_guest_read(addr, out, sizeof *out);
}

#if defined(FNV_GAME_SKYRIM)
static int safe_guest_u16(uint32_t addr, uint16_t *out) {
    return safe_guest_read(addr, out, sizeof *out);
}
#endif
#endif

static float guest_f32(uint32_t a) {
    uint32_t bits = G32(a);
    float f;
    memcpy(&f, &bits, sizeof f);
    return f;
}

static uint8_t guest_u8(uint32_t a) { return MEM[a]; }

static int all_finite(const float *v, int n) {
    for (int i = 0; i < n; i++)
        if (!isfinite(v[i])) return 0;
    return 1;
}

// Per-game NiCamera struct field offsets (verified from NVSE / OpenNV / xOBSE / SKSE).
typedef struct {
    uint32_t rot_off;     // NiAVObject world rotate (3x3 float, col0=dir, col1=up, col2=right)
    uint32_t pos_off;     // NiAVObject world translate (3 floats)
    uint32_t vp_off;      // NiCamera m_aafWorldToCam (4x4 float, row-major)
    uint32_t frustum_off; // NiCamera m_frustum (l, r, t, b, n, f)
    uint32_t ortho_off;   // NiFrustum::m_bOrtho (frustum_off + 0x18)
} NiCameraLayout;

static void read_view_proj(uint32_t cam, const NiCameraLayout *lay, Mtld3dSceneCamera *out) {
    float m[16];
    for (int i = 0; i < 16; i++) m[i] = guest_f32(cam + lay->vp_off + 4u * (uint32_t)i);
    if (!all_finite(m, 16)) return;
    memcpy(out->view_proj, m, sizeof m);
    out->has_vp = 1;
}

static void read_camera_frame(uint32_t cam, const NiCameraLayout *lay, Mtld3dSceneCamera *out) {
    float basis[9], pos_f[3], frustum[6];
    for (uint32_t i = 0; i < 3; i++) {
        // Column i of the rotate: dir (offsets 0,3,6), up (1,4,7), right (2,5,8).
        for (uint32_t row = 0; row < 3; row++)
            basis[3 * i + row] = guest_f32(cam + lay->rot_off + 4u * (3u * row + i));
        pos_f[i] = guest_f32(cam + lay->pos_off + 4u * i);
    }
    for (uint32_t i = 0; i < 6; i++) frustum[i] = guest_f32(cam + lay->frustum_off + 4u * i);

    if (!all_finite(basis, 9) || !all_finite(pos_f, 3) || !all_finite(frustum, 6)) return;
    if (!(frustum[4] > 0.0f && frustum[5] > frustum[4])) return;   // near > 0, far > near
    if (!(frustum[1] > frustum[0] && frustum[2] > frustum[3])) return; // r > l, t > b
    float d2 = basis[0] * basis[0] + basis[1] * basis[1] + basis[2] * basis[2];
    if (!(d2 > 0.5f && d2 < 2.0f)) return; // reject zeroed / corrupt rotation matrices

    memcpy(out->cam, basis, sizeof basis);
    memcpy(out->cam + 9, frustum, sizeof frustum);
    for (int i = 0; i < 3; i++) out->pos[i] = (double)pos_f[i];
    out->has_cam = 1;
}

#if !defined(FNV_GAME_FALLOUT3) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_SKYRIM)

// ---- Fallout: New Vegas (1.4.0.525) -------------------------------------------------------------

#define FNV_SCENE_CAMERA_PTR 0x011f9684u

static const NiCameraLayout kCamLayout = { 0x68u, 0x8cu, 0x9cu, 0xdcu, 0xf4u };

static uint32_t resolve_scene_camera(void) {
    uint32_t cam = G32(FNV_SCENE_CAMERA_PTR);
    if (!guest_ptr_ok(cam) || cam > 0xFFF00000u - 0x200u) return 0;
    return cam;
}

#else

// ---- MSVC 32-bit RTTI vtable discovery for Fallout 3, Oblivion, and Skyrim LE ------------------

#define GAME_IMAGE_BASE 0x00400000u

typedef struct {
    uint32_t text_va, text_sz;
    uint32_t rdata_va, rdata_sz;
    uint32_t data_va, data_sz;
    int valid;
} GamePESections;

static int parse_pe_sections(uint32_t ib, GamePESections *s) {
    memset(s, 0, sizeof *s);
    if (!MEM || MEM[ib] != 'M' || MEM[ib + 1] != 'Z') return 0;
    uint32_t pe_off = G32(ib + 0x3cu);
    if (pe_off < 0x40u || pe_off > 0x4000u) return 0;
    uint32_t pe = ib + pe_off;
    if (MEM[pe] != 'P' || MEM[pe + 1] != 'E' || MEM[pe + 2] != 0 || MEM[pe + 3] != 0) return 0;
    uint16_t nsec = guest_u16(pe + 6u);
    uint16_t opt_sz = guest_u16(pe + 20u);
    if (nsec == 0 || nsec > 32) return 0;
    uint32_t sec = pe + 24u + (uint32_t)opt_sz;
    for (uint16_t i = 0; i < nsec; i++, sec += 40u) {
        char name[9];
        memcpy(name, MEM + sec, 8);
        name[8] = 0;
        uint32_t vsz = G32(sec + 8u);
        uint32_t va = ib + G32(sec + 12u);
        if (vsz == 0 || vsz > 0x08000000u || va < ib || va > 0x20000000u) continue;
        if (strcmp(name, ".text") == 0) { s->text_va = va; s->text_sz = vsz; }
        else if (strcmp(name, ".rdata") == 0) { s->rdata_va = va; s->rdata_sz = vsz; }
        else if (strcmp(name, ".data") == 0) { s->data_va = va; s->data_sz = vsz; }
    }
    s->valid = (s->text_sz > 0 && s->rdata_sz > 0 && s->data_sz > 0);
    return s->valid;
}

static uint32_t find_rtti_vtable(const GamePESections *s, const char *rtti_name) {
    size_t nlen = strlen(rtti_name);
    if (!s->valid || nlen == 0 || nlen > 64) return 0;
    // TypeDescriptor lives in .data: { void *pVFTable (+0), void *spare (+4), char name[] (+8) }.
    const uint8_t *dbase = MEM + s->data_va;
    uint32_t td_va = 0;
    for (uint32_t off = 8u; off + nlen < s->data_sz; off++) {
        if (dbase[off] == (uint8_t)rtti_name[0] && memcmp(dbase + off, rtti_name, nlen + 1) == 0) {
            td_va = s->data_va + off - 8u;
            break;
        }
    }
    if (!td_va) return 0;

    // Locate CompleteObjectLocator in .rdata with sig=0, offset=0, pTypeDescriptor=td_va (+12).
    for (uint32_t a = s->rdata_va + 12u; a + 4u <= s->rdata_va + s->rdata_sz; a += 4u) {
        if (G32(a) != td_va) continue;
        if (G32(a - 12u) != 0 || G32(a - 8u) != 0) continue;
        uint32_t col_va = a - 12u;
        // Locate vtable[-1] == col_va in .rdata with vtable[0] pointing inside .text.
        for (uint32_t b = s->rdata_va; b + 8u <= s->rdata_va + s->rdata_sz; b += 4u) {
            if (G32(b) != col_va) continue;
            uint32_t vt = b + 4u;
            uint32_t fn0 = G32(vt);
            if (fn0 >= s->text_va && fn0 < s->text_va + s->text_sz) {
                return vt;
            }
        }
    }
    return 0;
}

static GamePESections g_pe;
static int g_rtti_inited;
static uint32_t g_owner_vt;
static uint32_t g_nicam_vt;
static uint32_t g_singleton_slot;
static uint32_t g_scan_cooldown;

#if defined(FNV_GAME_FALLOUT3)

// ---- Fallout 3 (1.7.0.4 Steam & 1.7.0.3 GOG/Steam) ---------------------------------------------
// NiCamera layout matches FNV: rotate +0x68, pos +0x8C, worldToCam +0x9C, frustum +0xDC, ortho +0xF4.
// BSSceneGraph::spCamera is at +0xAC; singleton VA is 0x01318E64 on 1.7.0.4 (auto-discovered on 1.7.0.3).
static const NiCameraLayout kCamLayout = { 0x68u, 0x8cu, 0x9cu, 0xdcu, 0xf4u };
#define OWNER_RTTI_NAME ".?AVBSSceneGraph@@"
#define KNOWN_SINGLETON_VA 0x01318E64u
#define SCENE_GRAPH_CAM_OFF 0xACu

static uint32_t extract_cam_from_owner(uint32_t sg) {
    if (!guest_ptr_ok(sg) || (sg & 3u) != 0u || sg > 0xFFF00000u - 0x200u) return 0;
    uint32_t vt = 0, cam = 0, cam_vt = 0;
    if (!safe_guest_u32(sg, &vt)) return 0;
    if (g_owner_vt && vt != g_owner_vt) return 0;
    if (!safe_guest_u32(sg + SCENE_GRAPH_CAM_OFF, &cam)) return 0;
    if (!guest_ptr_ok(cam) || (cam & 3u) != 0u || cam > 0xFFF00000u - 0x200u) return 0;
    if (!safe_guest_u32(cam, &cam_vt)) return 0;
    if (g_nicam_vt && cam_vt != g_nicam_vt) return 0;
    return cam;
}

#elif defined(FNV_GAME_OBLIVION)

// ---- Oblivion (1.2.0416, xOBSE) ----------------------------------------------------------------
// NiAVObject: worldRotate +0x64, worldTranslate +0x88; NiCamera: worldToCam +0xAC, frustum +0xEC, ortho +0x104.
// SceneGraph **g_worldSceneGraph = 0x00B333CC; SceneGraph::camera = +0xDC.
static const NiCameraLayout kCamLayout = { 0x64u, 0x88u, 0xACu, 0xECu, 0x104u };
#define OWNER_RTTI_NAME ".?AVSceneGraph@@"
#define KNOWN_SINGLETON_VA 0x00B333CCu
#define SCENE_GRAPH_CAM_OFF 0xDCu

static uint32_t extract_cam_from_owner(uint32_t sg) {
    if (!guest_ptr_ok(sg) || (sg & 3u) != 0u || sg > 0xFFF00000u - 0x200u) return 0;
    uint32_t vt = 0, cam = 0, cam_vt = 0;
    if (!safe_guest_u32(sg, &vt)) return 0;
    if (g_owner_vt && vt != g_owner_vt) return 0;
    if (!safe_guest_u32(sg + SCENE_GRAPH_CAM_OFF, &cam)) return 0;
    if (!guest_ptr_ok(cam) || (cam & 3u) != 0u || cam > 0xFFF00000u - 0x200u) return 0;
    if (!safe_guest_u32(cam, &cam_vt)) return 0;
    if (g_nicam_vt && cam_vt != g_nicam_vt) return 0;
    return cam;
}

#elif defined(FNV_GAME_SKYRIM)

// ---- Skyrim LE (1.9.32.0.8, SKSE) --------------------------------------------------------------
// NiAVObject: m_worldTransform.rot +0x54, .pos +0x78; NiCamera: worldToCam +0xA8, frustum +0xE8, ortho +0x100.
// PlayerCamera **singleton = 0x012E7288; TESCamera::cameraNode = +0x1C;
// NiNode::m_children (NiTArray) at +0xA8: m_data at +0xAC, m_emptyRunStart (u16) at +0xB2.
static const NiCameraLayout kCamLayout = { 0x54u, 0x78u, 0xA8u, 0xE8u, 0x100u };
#define OWNER_RTTI_NAME ".?AVPlayerCamera@@"
#define KNOWN_SINGLETON_VA 0x012E7288u

static uint32_t extract_cam_from_owner(uint32_t pc) {
    if (!guest_ptr_ok(pc) || (pc & 3u) != 0u || pc > 0xFFF00000u - 0x200u) return 0;
    uint32_t vt = 0, node = 0, arr_data = 0;
    uint16_t count = 0;
    if (!safe_guest_u32(pc, &vt)) return 0;
    if (g_owner_vt && vt != g_owner_vt) return 0;
    if (!safe_guest_u32(pc + 0x1Cu, &node)) return 0;
    if (!guest_ptr_ok(node) || (node & 3u) != 0u || node > 0xFFF00000u - 0x200u) return 0;
    if (!safe_guest_u32(node + 0xACu, &arr_data) || !safe_guest_u16(node + 0xB2u, &count)) return 0;
    if (!guest_ptr_ok(arr_data) || (arr_data & 3u) != 0u || count == 0) return 0;
    if (count > 16u) count = 16u;
    for (uint16_t i = 0; i < count; i++) {
        uint32_t child = 0, child_vt = 0;
        if (!safe_guest_u32(arr_data + 4u * (uint32_t)i, &child)) continue;
        if (!guest_ptr_ok(child) || (child & 3u) != 0u || child > 0xFFF00000u - 0x200u) continue;
        if (!safe_guest_u32(child, &child_vt)) continue;
        if (!g_nicam_vt || child_vt == g_nicam_vt) return child;
    }
    return 0;
}

#endif

static void ensure_rtti_inited(void) {
    if (g_rtti_inited) return;
    g_rtti_inited = 1;
    if (parse_pe_sections(GAME_IMAGE_BASE, &g_pe)) {
        g_owner_vt = find_rtti_vtable(&g_pe, OWNER_RTTI_NAME);
        g_nicam_vt = find_rtti_vtable(&g_pe, ".?AVNiCamera@@");
        if (g_owner_vt || g_nicam_vt) {
            fprintf(stderr, "[scene-camera] RTTI discovered: owner_vt=%#x nicam_vt=%#x\n",
                    g_owner_vt, g_nicam_vt);
        }
    }
}

static uint32_t resolve_scene_camera(void) {
    ensure_rtti_inited();
    // 1. Cached or known-build fast path.
    if (g_singleton_slot) {
        uint32_t cam = extract_cam_from_owner(G32(g_singleton_slot));
        if (cam) return cam;
    }
    if (!g_singleton_slot) {
        uint32_t known_val = 0;
        uint32_t cam = safe_guest_u32(KNOWN_SINGLETON_VA, &known_val)
            ? extract_cam_from_owner(known_val)
            : 0;
        if (cam) {
            g_singleton_slot = KNOWN_SINGLETON_VA;
            fprintf(stderr, "[scene-camera] bound singleton at %#x (cam=%#x)\n",
                    g_singleton_slot, cam);
            return cam;
        }
    }
    // 2. Build-independent .data singleton discovery (e.g. Fallout 3 1.7.0.3 GOG/Steam or localized builds).
    if (!g_singleton_slot && g_pe.valid && g_owner_vt && g_nicam_vt) {
        if (g_scan_cooldown > 0) {
            g_scan_cooldown--;
            return 0;
        }
        g_scan_cooldown = 30;
        uint32_t end = g_pe.data_va + g_pe.data_sz;
        for (uint32_t a = g_pe.data_va; a + 4u <= end; a += 4u) {
            uint32_t cam = extract_cam_from_owner(G32(a));
            if (cam) {
                g_singleton_slot = a;
                fprintf(stderr, "[scene-camera] discovered singleton in .data at %#x (cam=%#x)\n",
                        g_singleton_slot, cam);
                return cam;
            }
        }
    }
    return 0;
}

#endif

int macbeth_scene_camera_query(Mtld3dSceneCamera *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    out->scene_w = __atomic_load_n(&g_scene_w, __ATOMIC_RELAXED);
    out->scene_h = __atomic_load_n(&g_scene_h, __ATOMIC_RELAXED);
    if (!MEM) return 0;

    uint32_t cam = resolve_scene_camera();
    if (!cam) return 0;
    if (guest_u8(cam + kCamLayout.ortho_off)) return 0; // orthographic: no perspective view-projection

    read_view_proj(cam, &kCamLayout, out);
    read_camera_frame(cam, &kCamLayout, out);
    return out->has_vp || out->has_cam;
}
