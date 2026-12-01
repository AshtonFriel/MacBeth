// DirectSound PCM buffers mixed into native float stereo with DSFX (ParamEq, Distortion)
// and DS3D spatial attenuation/panning. All decoding remains on game workers.
#include "FNVNativeMedia.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define MAX_VOICES 4096
#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

typedef struct {
    float b0, b1, b2, a1, a2;
    float z1[2], z2[2];
    int valid;
} Biquad;

typedef struct {
    int enabled;
    float center_hz, bw_semitones, gain_db;
    double coeff_rate;
    Biquad bq;
} FxParamEq;

typedef struct {
    int enabled;
    float gain_db, edge_pct, post_center_hz, post_bw_hz, pre_lp_hz;
    float post_gain, drive, norm;
    double coeff_rate;
    Biquad pre_lp;
    Biquad post_bp;
} FxDistortion;

typedef struct {
    uint8_t *data;
    uint32_t bytes, refs;
    unsigned channels, rate, bits, format, alignment;
} PCM;

typedef struct {
    PCM *pcm;
    double frame;
    unsigned frequency;
    float left, right;
    int volume, pan, playing, loop;
    // DS3D spatialization
    int is_3d;
    uint32_t mode_3d; // 0=NORMAL, 1=HEADRELATIVE, 2=DISABLE
    float pos[3];
    float min_dist, max_dist;
    float spatial_l, spatial_r;
    // DSFX per-voice DSP
    FxParamEq fx_eq;
    FxDistortion fx_dist;
} Voice;

static Voice *voices[MAX_VOICES];
static pthread_mutex_t audio_lock = PTHREAD_MUTEX_INITIALIZER;
static float master_gain = 1.0f;

static struct {
    float pos[3];
    float front[3];
    float top[3];
    float rolloff;
} g_listener = {
    {0.0f, 0.0f, 0.0f},
    {0.0f, 0.0f, 1.0f},
    {0.0f, 1.0f, 0.0f},
    1.0f,
};

static float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static float gain(int db) {
    return db <= -10000 ? 0.0f : powf(10.0f, fminf(0.0f, (float)db) / 2000.0f);
}

static void gains(Voice *v) {
    v->left = gain(v->volume) * gain(v->pan > 0 ? -v->pan : 0);
    v->right = gain(v->volume) * gain(v->pan < 0 ? v->pan : 0);
}

static void update_3d_locked(Voice *v) {
    if (!v->is_3d || v->mode_3d == 2u) {
        v->spatial_l = 1.0f;
        v->spatial_r = 1.0f;
        return;
    }
    float rx, ry, rz;
    if (v->mode_3d == 1u) { // DS3DMODE_HEADRELATIVE
        rx = v->pos[0]; ry = v->pos[1]; rz = v->pos[2];
    } else {
        rx = v->pos[0] - g_listener.pos[0];
        ry = v->pos[1] - g_listener.pos[1];
        rz = v->pos[2] - g_listener.pos[2];
    }
    float dist = sqrtf(rx * rx + ry * ry + rz * rz);
    float min_d = v->min_dist > 0.001f ? v->min_dist : 1.0f;
    float max_d = v->max_dist > min_d ? v->max_dist : 1e9f;
    float rolloff = g_listener.rolloff >= 0.0f ? g_listener.rolloff : 1.0f;

    float att = 1.0f;
    if (dist >= max_d) {
        att = 0.0f;
    } else if (dist > min_d && rolloff > 0.0f) {
        float eff = min_d + (dist - min_d) * rolloff;
        att = min_d / eff;
    }
    att = clampf(att, 0.0f, 1.0f);

    // DirectSound3D left-handed basis: right = cross(top, front)
    float fx = g_listener.front[0], fy = g_listener.front[1], fz = g_listener.front[2];
    float tx = g_listener.top[0],   ty = g_listener.top[1],   tz = g_listener.top[2];
    float ux = ty * fz - tz * fy;
    float uy = tz * fx - tx * fz;
    float uz = tx * fy - ty * fx;
    float ulen = sqrtf(ux * ux + uy * uy + uz * uz);
    float pan = 0.0f;
    if (dist > 1e-4f && ulen > 1e-4f) {
        pan = (rx * ux + ry * uy + rz * uz) / (dist * ulen);
        pan = clampf(pan, -1.0f, 1.0f);
    }
    // Equal-power stereo pan normalized so center (pan=0) has 1.0 gain in both ears
    float pl = sqrtf(clampf(1.0f - pan, 0.0f, 2.0f));
    float pr = sqrtf(clampf(1.0f + pan, 0.0f, 2.0f));
    // Soften extreme panning slightly so nearby off-axis voices remain natural on headphones
    pl = 0.25f + 0.75f * pl;
    pr = 0.25f + 0.75f * pr;
    v->spatial_l = att * fminf(pl, 1.25f);
    v->spatial_r = att * fminf(pr, 1.25f);
}

static inline float bq_process(Biquad *bq, float x, int ch) {
    if (!bq->valid) return x;
    float y = bq->b0 * x + bq->z1[ch];
    bq->z1[ch] = bq->b1 * x - bq->a1 * y + bq->z2[ch];
    bq->z2[ch] = bq->b2 * x - bq->a2 * y;
    return isfinite(y) ? y : 0.0f;
}

static void bq_peaking(Biquad *bq, double fs, float fc, float bw_oct, float gain_db) {
    fc = clampf(fc, 20.0f, (float)(fs * 0.45));
    bw_oct = clampf(bw_oct, 0.05f, 4.0f);
    gain_db = clampf(gain_db, -15.0f, 15.0f);
    double A = pow(10.0, (double)gain_db / 40.0);
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw * sinh((log(2.0) * 0.5) * (double)bw_oct * (w0 / (sw > 1e-6 ? sw : 1e-6)));
    double a0 = 1.0 + alpha / A;
    bq->b0 = (float)((1.0 + alpha * A) / a0);
    bq->b1 = (float)((-2.0 * cw) / a0);
    bq->b2 = (float)((1.0 - alpha * A) / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha / A) / a0);
    bq->valid = 1;
}

static void bq_lowpass(Biquad *bq, double fs, float fc) {
    fc = clampf(fc, 60.0f, (float)(fs * 0.45));
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw / (2.0 * 0.70710678);
    double a0 = 1.0 + alpha;
    bq->b0 = (float)(((1.0 - cw) * 0.5) / a0);
    bq->b1 = (float)((1.0 - cw) / a0);
    bq->b2 = (float)(((1.0 - cw) * 0.5) / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha) / a0);
    bq->valid = 1;
}

static void bq_bandpass(Biquad *bq, double fs, float fc, float bw_hz) {
    fc = clampf(fc, 80.0f, (float)(fs * 0.45));
    bw_hz = clampf(bw_hz, 40.0f, (float)(fs * 0.45));
    double Q = clampf(fc / bw_hz, 0.25f, 16.0f);
    double w0 = 2.0 * M_PI * (double)fc / fs;
    double sw = sin(w0), cw = cos(w0);
    double alpha = sw / (2.0 * Q);
    double a0 = 1.0 + alpha;
    bq->b0 = (float)(alpha / a0);
    bq->b1 = 0.0f;
    bq->b2 = (float)(-alpha / a0);
    bq->a1 = (float)((-2.0 * cw) / a0);
    bq->a2 = (float)((1.0 - alpha) / a0);
    bq->valid = 1;
}

static void ensure_fx_coeffs(Voice *v, double rate) {
    if (v->fx_eq.enabled && v->fx_eq.coeff_rate != rate) {
        bq_peaking(&v->fx_eq.bq, rate, v->fx_eq.center_hz, v->fx_eq.bw_semitones / 12.0f, v->fx_eq.gain_db);
        v->fx_eq.coeff_rate = rate;
    }
    if (v->fx_dist.enabled && v->fx_dist.coeff_rate != rate) {
        bq_lowpass(&v->fx_dist.pre_lp, rate, v->fx_dist.pre_lp_hz);
        bq_bandpass(&v->fx_dist.post_bp, rate, v->fx_dist.post_center_hz, v->fx_dist.post_bw_hz);
        // DirectSound DSFXDistortion drives the signal hard into saturation (default fGain = -18 dB
        // compensates for this internal boost), then shapes harmonics around PostEQCenterFrequency.
        float edge = clampf(v->fx_dist.edge_pct / 100.0f, 0.0f, 1.0f);
        v->fx_dist.drive = 5.0f + edge * 25.0f;
        v->fx_dist.norm = 1.0f;
        v->fx_dist.post_gain = powf(10.0f, clampf(v->fx_dist.gain_db, -60.0f, 0.0f) / 20.0f);
        v->fx_dist.coeff_rate = rate;
    }
}

static uint32_t add(Voice *v) {
    for (uint32_t i = 1; i < MAX_VOICES; i++)
        if (!voices[i]) { voices[i] = v; return i; }
    return 0;
}

static Voice *get(uint32_t id) { return id < MAX_VOICES ? voices[id] : NULL; }

uint32_t fnv_audio_voice_create(uint32_t bytes, unsigned channels, unsigned rate, unsigned bits, unsigned format) {
    if (!bytes || bytes > 64u * 1024 * 1024 || channels < 1 || channels > 2 || rate < 100 || rate > 200000 ||
        !((format == 1 && (bits == 8 || bits == 16 || bits == 24 || bits == 32)) || (format == 3 && bits == 32)))
        return 0;
    PCM *p = calloc(1, sizeof *p);
    Voice *v = calloc(1, sizeof *v);
    if (!p || !v) { free(p); free(v); return 0; }
    p->data = calloc(1, bytes);
    if (!p->data) { free(p); free(v); return 0; }
    p->bytes = bytes; p->refs = 1; p->channels = channels; p->rate = rate; p->bits = bits; p->format = format;
    p->alignment = channels * (bits / 8);
    if (format == 1 && bits == 8) memset(p->data, 128, bytes);
    v->pcm = p;
    v->frequency = rate;
    v->min_dist = 1.0f;
    v->max_dist = 1e9f;
    v->spatial_l = 1.0f;
    v->spatial_r = 1.0f;
    gains(v);
    pthread_mutex_lock(&audio_lock);
    uint32_t id = add(v);
    pthread_mutex_unlock(&audio_lock);
    if (!id) { free(p->data); free(p); free(v); }
    return id;
}

uint32_t fnv_audio_voice_duplicate(uint32_t id) {
    uint32_t copy = 0;
    pthread_mutex_lock(&audio_lock);
    Voice *old = get(id);
    if (old) {
        Voice *v = malloc(sizeof *v);
        if (v) {
            *v = *old;
            v->frame = 0;
            v->playing = 0;
            memset(&v->fx_eq, 0, sizeof v->fx_eq);
            memset(&v->fx_dist, 0, sizeof v->fx_dist);
            copy = add(v);
            if (copy) v->pcm->refs++;
            else free(v);
        }
    }
    pthread_mutex_unlock(&audio_lock);
    return copy;
}

int fnv_audio_voice_destroy(uint32_t id) {
    int last = 0;
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        voices[id] = NULL;
        if (!--v->pcm->refs) { free(v->pcm->data); free(v->pcm); last = 1; }
        free(v);
    }
    pthread_mutex_unlock(&audio_lock);
    return last;
}

void fnv_audio_voice_write(uint32_t id, uint32_t offset, const void *data, uint32_t bytes) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v && offset < v->pcm->bytes) {
        if (bytes > v->pcm->bytes - offset) bytes = v->pcm->bytes - offset;
        memcpy(v->pcm->data + offset, data, bytes);
    }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_play(uint32_t id, int loop) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) { v->playing = 1; v->loop = !!loop; }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_stop(uint32_t id) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) v->playing = 0;
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_seek(uint32_t id, uint32_t offset) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) v->frame = (offset % v->pcm->bytes) / v->pcm->alignment;
    pthread_mutex_unlock(&audio_lock);
}

uint32_t fnv_audio_voice_cursor(uint32_t id, int *playing, int *loop) {
    uint32_t cursor = 0;
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        cursor = (uint32_t)v->frame * v->pcm->alignment;
        if (playing) *playing = v->playing;
        if (loop) *loop = v->loop;
    } else {
        if (playing) *playing = 0;
        if (loop) *loop = 0;
    }
    pthread_mutex_unlock(&audio_lock);
    return cursor;
}

void fnv_audio_voice_volume(uint32_t id, int db) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) { v->volume = db; gains(v); }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_pan(uint32_t id, int db) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) { v->pan = db; gains(v); }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_frequency(uint32_t id, unsigned hz) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) v->frequency = hz ? hz : v->pcm->rate;
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_master_volume(int db) {
    pthread_mutex_lock(&audio_lock);
    master_gain = gain(db);
    pthread_mutex_unlock(&audio_lock);
}

// ---- DSFX setters ------------------------------------------------------------------------------
void fnv_audio_voice_fx_clear(uint32_t id) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        memset(&v->fx_eq, 0, sizeof v->fx_eq);
        memset(&v->fx_dist, 0, sizeof v->fx_dist);
    }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_fx_parameq(uint32_t id, float center_hz, float bandwidth_semitones, float gain_db) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        v->fx_eq.enabled = 1;
        v->fx_eq.center_hz = center_hz;
        v->fx_eq.bw_semitones = bandwidth_semitones;
        v->fx_eq.gain_db = gain_db;
        v->fx_eq.coeff_rate = 0.0;
    }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_fx_distortion(uint32_t id, float gain_db, float edge_pct,
                                   float post_eq_center_hz, float post_eq_bw_hz, float pre_lowpass_hz) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        v->fx_dist.enabled = 1;
        v->fx_dist.gain_db = gain_db;
        v->fx_dist.edge_pct = edge_pct;
        v->fx_dist.post_center_hz = post_eq_center_hz;
        v->fx_dist.post_bw_hz = post_eq_bw_hz;
        v->fx_dist.pre_lp_hz = pre_lowpass_hz;
        v->fx_dist.coeff_rate = 0.0;
    }
    pthread_mutex_unlock(&audio_lock);
}

// ---- DS3D setters ------------------------------------------------------------------------------
void fnv_audio_voice_set_3d_enable(uint32_t id, int is_3d) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) { v->is_3d = !!is_3d; update_3d_locked(v); }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_set_3d_pos(uint32_t id, float x, float y, float z) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v && isfinite(x) && isfinite(y) && isfinite(z)) {
        v->pos[0] = x; v->pos[1] = y; v->pos[2] = z;
        update_3d_locked(v);
    }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_set_3d_distances(uint32_t id, float min_dist, float max_dist) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) {
        if (isfinite(min_dist) && min_dist > 0.0f) v->min_dist = min_dist;
        if (isfinite(max_dist) && max_dist > 0.0f) v->max_dist = max_dist;
        update_3d_locked(v);
    }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_voice_set_3d_mode(uint32_t id, uint32_t mode) {
    pthread_mutex_lock(&audio_lock);
    Voice *v = get(id);
    if (v) { v->mode_3d = mode; update_3d_locked(v); }
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_listener_set_pos(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return;
    pthread_mutex_lock(&audio_lock);
    g_listener.pos[0] = x; g_listener.pos[1] = y; g_listener.pos[2] = z;
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_listener_set_orientation(float fx, float fy, float fz, float tx, float ty, float tz) {
    if (!isfinite(fx) || !isfinite(fy) || !isfinite(fz) || !isfinite(tx) || !isfinite(ty) || !isfinite(tz)) return;
    pthread_mutex_lock(&audio_lock);
    g_listener.front[0] = fx; g_listener.front[1] = fy; g_listener.front[2] = fz;
    g_listener.top[0]   = tx; g_listener.top[1]   = ty; g_listener.top[2]   = tz;
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_listener_set_rolloff(float rolloff) {
    if (!isfinite(rolloff) || rolloff < 0.0f) return;
    pthread_mutex_lock(&audio_lock);
    g_listener.rolloff = rolloff;
    pthread_mutex_unlock(&audio_lock);
}

void fnv_audio_listener_commit(void) {
    pthread_mutex_lock(&audio_lock);
    for (unsigned id = 1; id < MAX_VOICES; id++) {
        Voice *v = voices[id];
        if (v && v->is_3d) update_3d_locked(v);
    }
    pthread_mutex_unlock(&audio_lock);
}

static float sample(const PCM *p, uint32_t frame, unsigned channel) {
    const uint8_t *s = p->data + (size_t)frame * p->alignment + (channel < p->channels ? channel : 0) * (p->bits / 8);
    if (p->format == 3) { float f; memcpy(&f, s, 4); return isfinite(f) ? f : 0.0f; }
    if (p->bits == 8) return ((int)*s - 128) / 128.0f;
    if (p->bits == 16) { int16_t v; memcpy(&v, s, 2); return v / 32768.0f; }
    if (p->bits == 24) { int32_t v = (int32_t)((uint32_t)s[0] << 8 | (uint32_t)s[1] << 16 | (uint32_t)s[2] << 24); return v / 2147483648.0f; }
    int32_t v; memcpy(&v, s, 4); return v / 2147483648.0f;
}

void fnv_audio_mix(float *left, float *right, unsigned frames, double rate) {
    memset(left, 0, frames * sizeof *left);
    memset(right, 0, frames * sizeof *right);
    if (rate <= 0 || pthread_mutex_trylock(&audio_lock)) return; // audio thread never waits for guest writes
    for (unsigned id = 1; id < MAX_VOICES; id++) {
        Voice *v = voices[id];
        if (!v || !v->playing) continue;
        PCM *p = v->pcm;
        uint32_t total = p->bytes / p->alignment;
        if (!total) { v->playing = 0; continue; }
        double step = v->frequency / rate;
        int has_fx = v->fx_eq.enabled || v->fx_dist.enabled;
        if (has_fx) ensure_fx_coeffs(v, rate);
        float gl = v->left * v->spatial_l * master_gain;
        float gr = v->right * v->spatial_r * master_gain;
        for (unsigned i = 0; i < frames; i++) {
            if (v->frame >= total) {
                if (v->loop) v->frame = fmod(v->frame, total);
                else { v->playing = 0; v->frame = 0; break; }
            }
            uint32_t a = (uint32_t)v->frame, b = a + 1 < total ? a + 1 : v->loop ? 0 : a;
            float fraction = (float)(v->frame - a);
            float l = sample(p, a, 0), r = sample(p, a, p->channels == 1 ? 0 : 1);
            l += (sample(p, b, 0) - l) * fraction;
            r += (sample(p, b, p->channels == 1 ? 0 : 1) - r) * fraction;
            if (has_fx) {
                if (v->fx_eq.enabled) {
                    l = bq_process(&v->fx_eq.bq, l, 0);
                    r = (p->channels == 1) ? l : bq_process(&v->fx_eq.bq, r, 1);
                }
                if (v->fx_dist.enabled) {
                    float dl = bq_process(&v->fx_dist.pre_lp, l, 0);
                    dl = tanhf(dl * v->fx_dist.drive);
                    dl = (0.85f * dl + 1.25f * bq_process(&v->fx_dist.post_bp, dl, 0)) * v->fx_dist.post_gain;
                    l = dl;
                    if (p->channels == 1) {
                        r = dl;
                    } else {
                        float dr = bq_process(&v->fx_dist.pre_lp, r, 1);
                        dr = tanhf(dr * v->fx_dist.drive);
                        dr = (0.85f * dr + 1.25f * bq_process(&v->fx_dist.post_bp, dr, 1)) * v->fx_dist.post_gain;
                        r = dr;
                    }
                }
            }
            left[i] += l * gl;
            right[i] += r * gr;
            v->frame += step;
        }
        if (v->frame >= total) {
            if (v->loop) v->frame = fmod(v->frame, total);
            else { v->playing = 0; v->frame = 0; }
        }
    }
    float mg = master_gain;
    pthread_mutex_unlock(&audio_lock);
#ifdef FNV_GAME_SKYRIM
    xa2_audio_mix(left, right, frames, rate, mg);
#else
    (void)mg;
#endif
    for (unsigned i = 0; i < frames; i++) {
        left[i] = fmaxf(-1.0f, fminf(1.0f, left[i]));
        right[i] = fmaxf(-1.0f, fminf(1.0f, right[i]));
    }
}
