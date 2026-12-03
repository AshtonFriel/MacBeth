// Scene camera provider for libmtld3d's temporal upscaler (MetalFX Temporal).
//
// The camera is the game's NiCamera at DAT_011f9684 (the one the image-space effects read too). Its
// layout comes from fnv-mac game.c (rt_game_view_proj / rt_game_camera):
//   +0x68  NiMatrix3 rotate (row-major): columns dir, up, right
//   +0x8c  translate
//   +0x9c  m_aafWorldToCam, world to clip (16 floats)
//   +0xdc  NiFrustum l, r, t, b, n, f; the orthographic byte at +0xf4
// Fallout 3, Oblivion and Skyrim have no camera source yet and report none.
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include "scene_camera.h"
#include "host.h"

// Render size of the scene, set by the renderer; reported back to libmtld3d.
static uint32_t g_scene_w, g_scene_h;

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

#if !defined(FNV_GAME_FALLOUT3) && !defined(FNV_GAME_OBLIVION) && !defined(FNV_GAME_SKYRIM)

int macbeth_scene_camera_supported(void) { return 1; }

#define FNV_SCENE_CAMERA_PTR 0x011f9684u

// Guest pointers outside this range are not objects (null, or the top of the 4 GiB space).
static int guest_ptr_ok(uint32_t a) { return a >= 0x10000u && a < 0xFFF00000u; }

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

// Fill the view-projection matrix when the camera has finite values.
static void read_view_proj(uint32_t cam, Mtld3dSceneCamera *out) {
    float m[16];
    for (int i = 0; i < 16; i++) m[i] = guest_f32(cam + 0x9c + 4u * (uint32_t)i);
    if (!all_finite(m, 16)) return;
    memcpy(out->view_proj, m, sizeof m);
    out->has_vp = 1;
}

// Fill the frame (basis, position) and frustum when they are finite and the frustum is valid.
static void read_camera_frame(uint32_t cam, Mtld3dSceneCamera *out) {
    float basis[9], pos_f[3], frustum[6];
    for (uint32_t i = 0; i < 3; i++) {
        // Column i of the rotate: dir (offsets 0,3,6), up (1,4,7), right (2,5,8).
        for (uint32_t row = 0; row < 3; row++)
            basis[3 * i + row] = guest_f32(cam + 0x68u + 4u * (3u * row + i));
        pos_f[i] = guest_f32(cam + 0x8cu + 4u * i);
    }
    for (uint32_t i = 0; i < 6; i++) frustum[i] = guest_f32(cam + 0xdcu + 4u * i);

    if (!all_finite(basis, 9) || !all_finite(pos_f, 3) || !all_finite(frustum, 6)) return;
    if (!(frustum[4] > 0.0f && frustum[5] > frustum[4])) return;   // near > 0, far > near

    memcpy(out->cam, basis, sizeof basis);
    memcpy(out->cam + 9, frustum, sizeof frustum);
    for (int i = 0; i < 3; i++) out->pos[i] = (double)pos_f[i];
    out->has_cam = 1;
}

int macbeth_scene_camera_query(Mtld3dSceneCamera *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    out->scene_w = __atomic_load_n(&g_scene_w, __ATOMIC_RELAXED);
    out->scene_h = __atomic_load_n(&g_scene_h, __ATOMIC_RELAXED);
    if (!MEM) return 0;

    uint32_t cam = G32(FNV_SCENE_CAMERA_PTR);
    // The read spans up to +0xf5 from the camera; keep the whole struct inside guest memory.
    if (!guest_ptr_ok(cam) || cam > 0xFFF00000u - 0x200u) return 0;
    if (guest_u8(cam + 0xdc + 0x18)) return 0;   // orthographic: no perspective view-projection

    read_view_proj(cam, out);
    read_camera_frame(cam, out);
    return out->has_vp || out->has_cam;
}

#else

int macbeth_scene_camera_supported(void) { return 0; }

int macbeth_scene_camera_query(Mtld3dSceneCamera *out) {
    if (!out) return 0;
    memset(out, 0, sizeof *out);
    return 0;
}

#endif
