// DirectSound8 PCM storage/cursors with native audio output. Guest callbacks never run on the audio thread.
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <pthread.h>
#include "com.h"
#include "FNVNativeMedia.h"

static uint32_t vt_ds, vt_buf, vt_3dbuf, vt_listener, vt_fx_eq, vt_fx_dist;

// buffer instance data (after the 12-byte COM header)
enum { B_SIZE = 0, B_DATA = 4, B_BPS = 8, B_FLAGS = 12, B_PLAYING = 16, B_LOOP = 20, B_T0LO = 24, B_T0HI = 28,
       B_POS = 32, B_FMT = 36 /* 20-byte WAVEFORMATEX copy */, B_VOICE=56,B_VOLUME=60,B_PAN=64,B_FREQUENCY=68,
       B_SPATIAL=72,B_LISTENER=76,B_GROUPS=80,B_FX_MASK=84,B_MIN_DIST=88,B_MAX_DIST=92,B_3D_MODE=96,
       B_3D_POS_X=100,B_3D_POS_Y=104,B_3D_POS_Z=108,B_END=112 };

static float u32_as_f32(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }
static uint32_t f32_as_u32(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int ds_trace_voice(void) { static int on = -1; if (on < 0) on = getenv("FNV_TRACE_VOICE") != NULL; return on; }
static int ds_trace_fx(void) { static int on = -1; if (on < 0) on = getenv("FNV_TRACE_AUDIO_FX") != NULL; return on; }
static uint64_t ds_trace_ms(void) { static uint64_t t0; uint64_t t = now_ns(); if (!t0) t0 = t; return (t - t0) / 1000000ull; }
static void ds_fmt_guid(uint32_t ptr, char out[48]) {
    if (!ptr) { snprintf(out, 48, "<null>"); return; }
    uint32_t d1 = G32(ptr);
    uint16_t d2 = (uint16_t)LD(MEM + ptr + 4, 2);
    uint16_t d3 = (uint16_t)LD(MEM + ptr + 6, 2);
    const uint8_t *b = MEM + ptr + 8;
    snprintf(out, 48, "%08x-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             d1, d2, d3, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]);
}
static const char *ds_fx_name(uint32_t ptr) {
    if (!ptr) return "null";
    uint32_t d1 = G32(ptr);
    switch (d1) {
    case 0x120ced89u: return "PARAMEQ";
    case 0xef114c90u: return "DISTORTION";
    case 0xef011f79u: return "COMPRESSOR";
    case 0xef3e932cu: return "ECHO";
    case 0xefca3d92u: return "FLANGER";
    case 0xefe6629cu: return "CHORUS";
    case 0xdafd8210u: return "GARGLE";
    case 0xef985e71u: return "I3DL2REVERB";
    case 0x87fc0268u: return "WAVES_REVERB";
    case 0x31efac30u: return "IKsPropertySet";
    default: return "unknown";
    }
}

static uint32_t play_cursor(uint32_t b) {
    uint32_t d = COM_DATA(b), size = G32(d + B_SIZE);
    uint32_t voice=G32(d+B_VOICE);
    if(voice){int was=G32(d+B_PLAYING),playing,loop;uint32_t cursor=fnv_audio_voice_cursor(voice,&playing,&loop);if(was&&!playing&&ds_trace_voice())fprintf(stderr,"[voice +%llums] ds_ended buf=%#x voice=%u size=%u\n",(unsigned long long)ds_trace_ms(),b,voice,size);P32(d+B_PLAYING,playing);P32(d+B_LOOP,loop);return cursor;}
    if (!size) return 0;
    if (!G32(d + B_PLAYING)) return G32(d + B_POS) % size;
    uint64_t t0 = ((uint64_t)G32(d + B_T0HI) << 32) | G32(d + B_T0LO);
    uint64_t bytes = (now_ns() - t0) * G32(d + B_BPS) / 1000000000ull + G32(d + B_POS);
    if (!G32(d + B_LOOP) && bytes >= size) { P32(d + B_PLAYING, 0); P32(d + B_POS, 0); return 0; }
    return (uint32_t)(bytes % size);
}

#define DS_IID(first) {first,0xfa,0x9a,0x27,0x81,0x49,0xce,0x11,0xa5,0x21,0,0x20,0xaf,0x0b,0xe5,0x60}
static const uint8_t IID_3DBUFFER[16]=DS_IID(0x86),IID_3DLISTENER[16]=DS_IID(0x84),IID_BUFFER[16]=DS_IID(0x85),IID_DS[16]=DS_IID(0x83);
static const uint8_t IID_BUFFER8[16]={0x49,0xa4,0x25,0x68,0x24,0x75,0x82,0x4d,0x92,0x0f,0x50,0xe3,0x6a,0xb3,0xab,0x1e};
static const uint8_t IID_DS8[16]={0x93,0x7e,0x0a,0xc5,0x95,0xf3,0x34,0x48,0x9e,0xf6,0x7f,0xa9,0x9d,0xe5,0x09,0x66};
static const uint8_t IID_UNKNOWN[16]={0,0,0,0,0,0,0,0,0xc0,0,0,0,0,0,0,0x46};
static int iid_is(uint32_t iid,const uint8_t *expected){return iid&&!memcmp(MEM+iid,expected,16);}
static pthread_mutex_t sound_lifetime_lock=PTHREAD_MUTEX_INITIALIZER;
// Each interface has its own externally visible count. The shared backing owner
// survives until every interface count is zero, independently of duplicate PCM owners.
static uint32_t buffer_owner(uint32_t o){return G32(o)==vt_buf?o:G32(COM_DATA(o));}
static uint32_t interface_addref_locked(uint32_t o){
    uint32_t b=buffer_owner(o),r=G32(o+4);
    if(!r)P32(COM_DATA(b)+B_GROUPS,G32(COM_DATA(b)+B_GROUPS)+1);
    P32(o+4,r+1);return r+1;
}
static void buffer_destroy_locked(uint32_t b,uint32_t caller){
    uint32_t d=COM_DATA(b),spatial=G32(d+B_SPATIAL),listener=G32(d+B_LISTENER),voice=G32(d+B_VOICE),data=G32(d+B_DATA);
    static unsigned reported;
    if(reported++<16)fprintf(stderr,"[audio-lifetime] destroy owner=%#x spatial=%#x listener=%#x voice=%u caller=%#x\n",b,spatial,listener,voice,caller);
    if(fnv_audio_voice_destroy(voice)&&data)gfree(data);
    if(spatial)gfree(spatial);if(listener)gfree(listener);gfree(b);
}
static uint32_t interface_release_locked(uint32_t o,uint32_t caller){
    uint32_t r=G32(o+4);if(!r)return 0;
    uint32_t b=buffer_owner(o);P32(o+4,--r);
    if(!r){uint32_t d=COM_DATA(b),groups=G32(d+B_GROUPS);P32(d+B_GROUPS,--groups);if(!groups)buffer_destroy_locked(b,caller);}
    return r;
}
static void Sound_AddRef(CPU *c){pthread_mutex_lock(&sound_lifetime_lock);uint32_t r=interface_addref_locked(COM_THIS(c));pthread_mutex_unlock(&sound_lifetime_lock);RET(c,r,1);}
static void Sound_Release(CPU *c){pthread_mutex_lock(&sound_lifetime_lock);uint32_t r=interface_release_locked(COM_THIS(c),G32(REG(c,R_ESP)));pthread_mutex_unlock(&sound_lifetime_lock);RET(c,r,1);}
static uint32_t buffer_query_locked(uint32_t b,uint32_t iid,uint32_t out,uint32_t caller){
    P32(out,0);uint32_t o=0,d=COM_DATA(b),flags=G32(d+B_FLAGS);
    if(iid_is(iid,IID_UNKNOWN)||iid_is(iid,IID_BUFFER)||iid_is(iid,IID_BUFFER8))o=b;
    else if((iid_is(iid,IID_3DBUFFER)&&!(flags&1)&&(flags&0x10)) || (iid_is(iid,IID_3DLISTENER)&&(flags&1))){
        int listener=iid_is(iid,IID_3DLISTENER);uint32_t field=listener?B_LISTENER:B_SPATIAL;
        o=G32(d+field);
        if(!o){o=com_new(listener?vt_listener:vt_3dbuf,4);P32(o+4,0);P32(COM_DATA(o),b);P32(d+field,o);}
    }
    if(!o){static unsigned rejected;if(rejected++<16)fprintf(stderr,"[audio-qi] unsupported iid=%08x-%08x-%08x-%08x owner=%#x caller=%#x\n",G32(iid),G32(iid+4),G32(iid+8),G32(iid+12),b,caller);return 0x80004002u;}
    interface_addref_locked(o);P32(out,o);return 0;
}
static void Buf_QueryInterface(CPU *c){
    pthread_mutex_lock(&sound_lifetime_lock);uint32_t hr=buffer_query_locked(COM_THIS(c),ARG(c,1),ARG(c,2),G32(REG(c,R_ESP)));pthread_mutex_unlock(&sound_lifetime_lock);RET(c,hr,3);
}
static void Buf_GetCaps(CPU *c) { uint32_t p = ARG(c, 1), d = COM_DATA(COM_THIS(c)); P32(p + 4, G32(d + B_FLAGS)); P32(p + 8, G32(d + B_SIZE)); P32(p + 12, 0); P32(p + 16, 0); RET(c, 0, 2); }
static void Buf_GetCurrentPosition(CPU *c) {
    uint32_t pc = play_cursor(COM_THIS(c)), size = G32(COM_DATA(COM_THIS(c)) + B_SIZE);
    if (ARG(c, 1)) P32(ARG(c, 1), pc);
    if (ARG(c, 2)) P32(ARG(c, 2), size ? (pc + G32(COM_DATA(COM_THIS(c)) + B_BPS) / 50) % size : 0);  // write cursor ~20 ms ahead
    RET(c, 0, 3);
}
static void Buf_GetFormat(CPU *c) {
    uint32_t d = COM_DATA(COM_THIS(c)), out = ARG(c, 1), n = ARG(c, 2);
    if (out) memcpy(MEM + out, MEM + d + B_FMT, n < 18 ? n : 18);
    if (ARG(c, 3)) P32(ARG(c, 3), 18);
    RET(c, 0, 4);
}
static void Buf_GetStatus(CPU *c) { play_cursor(COM_THIS(c)); uint32_t d = COM_DATA(COM_THIS(c)); P32(ARG(c, 1), G32(d + B_PLAYING) ? (1 | (G32(d + B_LOOP) ? 4 : 0)) : 0); RET(c, 0, 2); }
static void Buf_Lock(CPU *c) {
    uint32_t d = COM_DATA(COM_THIS(c)), size = G32(d + B_SIZE), data = G32(d + B_DATA);
    uint32_t off = ARG(c, 1), n = ARG(c, 2), flags = ARG(c, 7);
    if (flags & 2) n = size;                       // DSBLOCK_ENTIREBUFFER
    if (flags & 1) off = play_cursor(COM_THIS(c)); // DSBLOCK_FROMWRITECURSOR (approximately)
    if (!size) { RET(c, 0x80070057u, 8); return; }
    off %= size; if (n > size) n = size;
    uint32_t first = off + n <= size ? n : size - off;
    P32(ARG(c, 3), data + off); P32(ARG(c, 4), first);
    if (ARG(c, 5)) P32(ARG(c, 5), first < n ? data : 0);
    if (ARG(c, 6)) P32(ARG(c, 6), n - first);
    RET(c, 0, 8);
}
static void Buf_Play(CPU *c) {
    uint32_t b = COM_THIS(c), d = COM_DATA(b); uint64_t t = now_ns();
    uint32_t cur = play_cursor(b);
    uint32_t voice=G32(d+B_VOICE);
    if(ds_trace_voice()&&voice)fprintf(stderr,"[voice +%llums] ds_play buf=%#x voice=%u loop=%u size=%u pos=%u was=%u\n",(unsigned long long)ds_trace_ms(),b,voice,ARG(c,3)&1,G32(d+B_SIZE),cur,G32(d+B_PLAYING));
    if(voice){if(!G32(d+B_PLAYING))fnv_audio_voice_write(voice,0,MEM+G32(d+B_DATA),G32(d+B_SIZE));fnv_audio_voice_play(voice,ARG(c,3)&1);}
    if (!G32(d + B_PLAYING)) { P32(d + B_T0LO, (uint32_t)t); P32(d + B_T0HI, (uint32_t)(t >> 32)); }
    P32(d + B_PLAYING, 1); P32(d + B_LOOP, ARG(c, 3) & 1);
    RET(c, 0, 4);
}
static void Buf_Stop(CPU *c) { uint32_t b = COM_THIS(c), d = COM_DATA(b); uint32_t cur = play_cursor(b); if(ds_trace_voice()&&G32(d+B_VOICE))fprintf(stderr,"[voice +%llums] ds_stop buf=%#x voice=%u pos=%u was=%u\n",(unsigned long long)ds_trace_ms(),b,G32(d+B_VOICE),cur,G32(d+B_PLAYING)); P32(d + B_POS, cur);fnv_audio_voice_stop(G32(d+B_VOICE)); P32(d + B_PLAYING, 0); RET(c, 0, 1); }
static void Buf_SetCurrentPosition(CPU *c) {
    uint32_t d = COM_DATA(COM_THIS(c)); uint64_t t = now_ns();
    P32(d + B_POS, ARG(c, 1)); P32(d + B_T0LO, (uint32_t)t); P32(d + B_T0HI, (uint32_t)(t >> 32));
    fnv_audio_voice_seek(G32(d+B_VOICE),ARG(c,1));
    RET(c, 0, 2);
}
static void Buf_SetFormat(CPU *c) { uint32_t d = COM_DATA(COM_THIS(c));if(G32(d+B_VOICE)){RET(c,0x80070057u,2);return;}memcpy(MEM + d + B_FMT, MEM + ARG(c, 1), 18);P32(d+B_BPS,G32(ARG(c,1)+8));P32(d+B_FREQUENCY,G32(ARG(c,1)+4));RET(c,0,2); }
static void Buf_GetVolume(CPU *c){P32(ARG(c,1),G32(COM_DATA(COM_THIS(c))+B_VOLUME));RET(c,0,2);}
static void Buf_GetPan(CPU *c){P32(ARG(c,1),G32(COM_DATA(COM_THIS(c))+B_PAN));RET(c,0,2);}
static void Buf_GetFrequency(CPU *c) {uint32_t d=COM_DATA(COM_THIS(c));P32(ARG(c,1),G32(d+B_FREQUENCY));RET(c,0,2);}
static void Buf_SetVolume(CPU *c){uint32_t d=COM_DATA(COM_THIS(c));int value=(int32_t)ARG(c,1);P32(d+B_VOLUME,value);if(G32(d+B_FLAGS)&1)fnv_audio_master_volume(value);else fnv_audio_voice_volume(G32(d+B_VOICE),value);RET(c,0,2);}
static void Buf_SetPan(CPU *c){uint32_t d=COM_DATA(COM_THIS(c));int value=(int32_t)ARG(c,1);P32(d+B_PAN,value);fnv_audio_voice_pan(G32(d+B_VOICE),value);RET(c,0,2);}
static void Buf_SetFrequency(CPU *c){uint32_t d=COM_DATA(COM_THIS(c)),hz=ARG(c,1);if(!hz)hz=G32(d+B_FMT+4);P32(d+B_FREQUENCY,hz);fnv_audio_voice_frequency(G32(d+B_VOICE),hz);RET(c,0,2);}
static void Buf_Unlock(CPU *c){
    uint32_t d=COM_DATA(COM_THIS(c)),voice=G32(d+B_VOICE),base=G32(d+B_DATA),size=G32(d+B_SIZE);
    for(int i=0;i<2;i++){uint32_t p=ARG(c,1+2*i),n=ARG(c,2+2*i);if(p>=base&&p-base<size&&n<=size-(p-base))fnv_audio_voice_write(voice,p-base,MEM+p,n);}
    RET(c,0,5);
}
static void Buf_Release(CPU *c){
    Sound_Release(c);
}
COM_STUB_OK(Buf_Restore, 0)
COM_STUB_OK(Buf_Initialize, 2)

// ---- DirectSoundFX (ParamEq + Distortion) -----------------------------------------------------
enum { FX_BUF = 0, FX_P0 = 4, FX_P1 = 8, FX_P2 = 12, FX_P3 = 16, FX_P4 = 20, FX_END = 24 };

static void FX_QI(CPU *c) {
    uint32_t o = COM_THIS(c), iid = ARG(c, 1), out = ARG(c, 2);
    uint32_t vt = G32(o), d1 = iid ? G32(iid) : 0;
    int match = iid_is(iid, IID_UNKNOWN)
             || (vt == vt_fx_eq && d1 == 0xc03ca9feu)
             || (vt == vt_fx_dist && d1 == 0x8ecf4326u);
    if (match) {
        P32(o + 4, G32(o + 4) + 1);
        if (out) P32(out, o);
        RET(c, 0, 3);
    } else {
        if (out) P32(out, 0);
        RET(c, 0x80004002u, 3);
    }
}
static void FX_Release(CPU *c) {
    uint32_t o = COM_THIS(c), r = G32(o + 4);
    if (r) { P32(o + 4, --r); }
    if (!r) {
        uint32_t b = G32(COM_DATA(o) + FX_BUF);
        gfree(o);
        if (b) {
            pthread_mutex_lock(&sound_lifetime_lock);
            interface_release_locked(b, G32(REG(c, R_ESP)));
            pthread_mutex_unlock(&sound_lifetime_lock);
        }
    }
    RET(c, r, 1);
}
static void FX_Eq_SetAll(CPU *c) {
    uint32_t o = COM_THIS(c), p = ARG(c, 1);
    if (!p) { RET(c, 0x80070057u, 2); return; }
    uint32_t fd = COM_DATA(o), b = G32(fd + FX_BUF), voice = b ? G32(COM_DATA(b) + B_VOICE) : 0;
    float center = u32_as_f32(G32(p + 0));
    float bw     = u32_as_f32(G32(p + 4));
    float gain   = u32_as_f32(G32(p + 8));
    P32(fd + FX_P0, G32(p + 0));
    P32(fd + FX_P1, G32(p + 4));
    P32(fd + FX_P2, G32(p + 8));
    if (voice) fnv_audio_voice_fx_parameq(voice, center, bw, gain);
    if (ds_trace_fx()) {
        fprintf(stderr, "[audio-fx +%llums] ParamEq::SetAll buf=%#x voice=%u center=%.1fHz bw=%.2fst gain=%.2fdB\n",
                (unsigned long long)ds_trace_ms(), b, voice, center, bw, gain);
    }
    RET(c, 0, 2);
}
static void FX_Eq_GetAll(CPU *c) {
    uint32_t o = COM_THIS(c), p = ARG(c, 1), fd = COM_DATA(o);
    if (!p) { RET(c, 0x80070057u, 2); return; }
    memcpy(MEM + p, MEM + fd + FX_P0, 12);
    RET(c, 0, 2);
}
static void FX_Dist_SetAll(CPU *c) {
    uint32_t o = COM_THIS(c), p = ARG(c, 1);
    if (!p) { RET(c, 0x80070057u, 2); return; }
    uint32_t fd = COM_DATA(o), b = G32(fd + FX_BUF), voice = b ? G32(COM_DATA(b) + B_VOICE) : 0;
    float gain        = u32_as_f32(G32(p + 0));
    float edge        = u32_as_f32(G32(p + 4));
    float post_center = u32_as_f32(G32(p + 8));
    float post_bw     = u32_as_f32(G32(p + 12));
    float pre_lp      = u32_as_f32(G32(p + 16));
    memcpy(MEM + fd + FX_P0, MEM + p, 20);
    if (voice) fnv_audio_voice_fx_distortion(voice, gain, edge, post_center, post_bw, pre_lp);
    if (ds_trace_fx()) {
        fprintf(stderr, "[audio-fx +%llums] Distortion::SetAll buf=%#x voice=%u gain=%.2fdB edge=%.1f%% postEq=%.1fHz bw=%.1fHz preLP=%.1fHz\n",
                (unsigned long long)ds_trace_ms(), b, voice, gain, edge, post_center, post_bw, pre_lp);
    }
    RET(c, 0, 2);
}
static void FX_Dist_GetAll(CPU *c) {
    uint32_t o = COM_THIS(c), p = ARG(c, 1), fd = COM_DATA(o);
    if (!p) { RET(c, 0x80070057u, 2); return; }
    memcpy(MEM + p, MEM + fd + FX_P0, 20);
    RET(c, 0, 2);
}
static const ComMethod fx_eq_methods[] = {
    {"QueryInterface", FX_QI, 2}, {"AddRef", com_AddRef, 0}, {"Release", FX_Release, 0},
    {"SetAllParameters", FX_Eq_SetAll, 1}, {"GetAllParameters", FX_Eq_GetAll, 1},
};
static const ComMethod fx_dist_methods[] = {
    {"QueryInterface", FX_QI, 2}, {"AddRef", com_AddRef, 0}, {"Release", FX_Release, 0},
    {"SetAllParameters", FX_Dist_SetAll, 1}, {"GetAllParameters", FX_Dist_GetAll, 1},
};

static void Buf_SetFX(CPU *c) {
    uint32_t b = COM_THIS(c), d = COM_DATA(b), voice = G32(d + B_VOICE);
    uint32_t count = ARG(c, 1), descs = ARG(c, 2), results = ARG(c, 3);
    if (ds_trace_fx()) {
        uint32_t caller = G32(REG(c, R_ESP));
        fprintf(stderr, "[audio-fx +%llums] SetFX buf=%#x voice=%u count=%u caller=%#x\n",
                (unsigned long long)ds_trace_ms(), b, voice, count, caller);
        for (uint32_t i = 0; descs && i < count && i < 16; i++) {
            uint32_t desc = descs + i * 32u;
            char g[48];
            ds_fmt_guid(desc + 8, g);
            fprintf(stderr, "[audio-fx]   [%u] flags=%#x guid=%s (%s)\n",
                    i, G32(desc + 4), g, ds_fx_name(desc + 8));
        }
    }
    if (voice) fnv_audio_voice_fx_clear(voice);
    uint32_t mask = 0;
    int any_failed = 0;
    for (uint32_t i = 0; i < count && i < 64; i++) {
        uint32_t d1 = descs ? G32(descs + i * 32u + 8) : 0;
        uint32_t res = 3 /* DSFXR_FAILED */;
        if (d1 == 0x120ced89u /* PARAMEQ */) {
            mask |= 1u;
            res = 2 /* DSFXR_LOCSOFTWARE */;
        } else if (d1 == 0xef114c90u /* DISTORTION */) {
            mask |= 2u;
            res = 2 /* DSFXR_LOCSOFTWARE */;
        } else {
            any_failed = 1;
        }
        if (results) P32(results + 4 * i, res);
    }
    P32(d + B_FX_MASK, mask);
    RET(c, any_failed ? 0x80004005u /* DSERR_GENERIC */ : 0, 4);
}
static void Buf_AcquireResources(CPU *c) {
    uint32_t count = ARG(c, 2), results = ARG(c, 3);
    if (results && count && count < 64) {
        for (uint32_t i = 0; i < count; i++) P32(results + 4 * i, 2 /* DSFXR_LOCSOFTWARE */);
    }
    RET(c, 0, 4);
}
static void Buf_GetObjectInPath(CPU *c) {
    uint32_t b = COM_THIS(c), d = COM_DATA(b), voice = G32(d + B_VOICE);
    uint32_t obj_guid = ARG(c, 1), idx = ARG(c, 2), iface_guid = ARG(c, 3), ppobj = ARG(c, 4);
    if (ds_trace_fx()) {
        char go[48], gi[48];
        ds_fmt_guid(obj_guid, go);
        ds_fmt_guid(iface_guid, gi);
        fprintf(stderr, "[audio-fx +%llums] GetObjectInPath buf=%#x voice=%u idx=%u obj=%s (%s) iface=%s caller=%#x\n",
                (unsigned long long)ds_trace_ms(), b, voice, idx, go, ds_fx_name(obj_guid), gi, G32(REG(c, R_ESP)));
    }
    if (ppobj) P32(ppobj, 0);
    uint32_t mask = G32(d + B_FX_MASK);
    uint32_t obj_d1 = obj_guid ? G32(obj_guid) : 0;
    uint32_t iface_d1 = iface_guid ? G32(iface_guid) : 0;
    uint32_t fx = 0;
    if ((mask & 1u) && (obj_d1 == 0x120ced89u || iface_d1 == 0xc03ca9feu)) {
        fx = com_new(vt_fx_eq, FX_END);
        uint32_t fd = COM_DATA(fx);
        P32(fd + FX_BUF, b);
        P32(fd + FX_P0, f32_as_u32(8000.0f));
        P32(fd + FX_P1, f32_as_u32(12.0f));
        P32(fd + FX_P2, f32_as_u32(0.0f));
    } else if ((mask & 2u) && (obj_d1 == 0xef114c90u || iface_d1 == 0x8ecf4326u)) {
        fx = com_new(vt_fx_dist, FX_END);
        uint32_t fd = COM_DATA(fx);
        P32(fd + FX_BUF, b);
        P32(fd + FX_P0, f32_as_u32(-18.0f));
        P32(fd + FX_P1, f32_as_u32(15.0f));
        P32(fd + FX_P2, f32_as_u32(2400.0f));
        P32(fd + FX_P3, f32_as_u32(2400.0f));
        P32(fd + FX_P4, f32_as_u32(8000.0f));
    }
    if (fx) {
        pthread_mutex_lock(&sound_lifetime_lock);
        interface_addref_locked(b);
        pthread_mutex_unlock(&sound_lifetime_lock);
        if (ppobj) P32(ppobj, fx);
        RET(c, 0, 5);
        return;
    }
    RET(c, 0x88781161u /* DSERR_OBJECTNOTFOUND */, 5);
}

static const ComMethod buf_methods[] = {
    {"QueryInterface", Buf_QueryInterface, 2}, {"AddRef", Sound_AddRef, 0}, {"Release", Buf_Release, 0},
    {"GetCaps", Buf_GetCaps, 1}, {"GetCurrentPosition", Buf_GetCurrentPosition, 2}, {"GetFormat", Buf_GetFormat, 3},
    {"GetVolume", Buf_GetVolume, 1}, {"GetPan", Buf_GetPan, 1}, {"GetFrequency", Buf_GetFrequency, 1},
    {"GetStatus", Buf_GetStatus, 1}, {"Initialize", Buf_Initialize, 2}, {"Lock", Buf_Lock, 7},
    {"Play", Buf_Play, 3}, {"SetCurrentPosition", Buf_SetCurrentPosition, 1}, {"SetFormat", Buf_SetFormat, 1},
    {"SetVolume", Buf_SetVolume, 1}, {"SetPan", Buf_SetPan, 1}, {"SetFrequency", Buf_SetFrequency, 1}, {"Stop", Buf_Stop, 0},
    {"Unlock", Buf_Unlock, 4}, {"Restore", Buf_Restore, 0}, {"SetFX", Buf_SetFX, 3},
    {"AcquireResources", Buf_AcquireResources, 3}, {"GetObjectInPath", Buf_GetObjectInPath, 4},
};

// ---- IDirectSound3DBuffer / IDirectSound3DListener --------------------------------------------
static float g_lis_pos[3] = {0.0f, 0.0f, 0.0f};
static float g_lis_front[3] = {0.0f, 0.0f, 1.0f};
static float g_lis_top[3] = {0.0f, 1.0f, 0.0f};
static float g_lis_rolloff = 1.0f;

static void S3D_QI(CPU *c){
    pthread_mutex_lock(&sound_lifetime_lock);uint32_t hr=buffer_query_locked(buffer_owner(COM_THIS(c)),ARG(c,1),ARG(c,2),G32(REG(c,R_ESP)));pthread_mutex_unlock(&sound_lifetime_lock);RET(c,hr,3);
}
static void S3D_Release(CPU *c){Sound_Release(c);}
#define S3(n, k) static void n(CPU *c) { RET(c, 0, (k) + 1); }
S3(S3_1, 1) S3(S3_2, 2) S3(S3_3, 3) S3(S3_4, 4)
static void S3_GetZero(CPU *c) { if (ARG(c, 1)) memset(MEM + ARG(c, 1), 0, 4); RET(c, 0, 2); }

static void B3D_SetPosition(CPU *c) {
    uint32_t b = buffer_owner(COM_THIS(c)), d = COM_DATA(b), voice = G32(d + B_VOICE);
    float x = u32_as_f32(ARG(c, 1)), y = u32_as_f32(ARG(c, 2)), z = u32_as_f32(ARG(c, 3));
    P32(d + B_3D_POS_X, ARG(c, 1)); P32(d + B_3D_POS_Y, ARG(c, 2)); P32(d + B_3D_POS_Z, ARG(c, 3));
    if (voice) fnv_audio_voice_set_3d_pos(voice, x, y, z);
    RET(c, 0, 5);
}
static void B3D_GetPosition(CPU *c) {
    uint32_t p = ARG(c, 1), d = COM_DATA(buffer_owner(COM_THIS(c)));
    if (p) { P32(p, G32(d + B_3D_POS_X)); P32(p + 4, G32(d + B_3D_POS_Y)); P32(p + 8, G32(d + B_3D_POS_Z)); }
    RET(c, 0, 2);
}
static void B3D_SetMinDistance(CPU *c) {
    uint32_t b = buffer_owner(COM_THIS(c)), d = COM_DATA(b), voice = G32(d + B_VOICE);
    float mn = u32_as_f32(ARG(c, 1)), mx = u32_as_f32(G32(d + B_MAX_DIST));
    P32(d + B_MIN_DIST, ARG(c, 1));
    if (voice) fnv_audio_voice_set_3d_distances(voice, mn, mx);
    RET(c, 0, 3);
}
static void B3D_GetMinDistance(CPU *c) {
    uint32_t p = ARG(c, 1), d = COM_DATA(buffer_owner(COM_THIS(c)));
    if (p) P32(p, G32(d + B_MIN_DIST));
    RET(c, 0, 2);
}
static void B3D_SetMaxDistance(CPU *c) {
    uint32_t b = buffer_owner(COM_THIS(c)), d = COM_DATA(b), voice = G32(d + B_VOICE);
    float mn = u32_as_f32(G32(d + B_MIN_DIST)), mx = u32_as_f32(ARG(c, 1));
    P32(d + B_MAX_DIST, ARG(c, 1));
    if (voice) fnv_audio_voice_set_3d_distances(voice, mn, mx);
    RET(c, 0, 3);
}
static void B3D_GetMaxDistance(CPU *c) {
    uint32_t p = ARG(c, 1), d = COM_DATA(buffer_owner(COM_THIS(c)));
    if (p) P32(p, G32(d + B_MAX_DIST));
    RET(c, 0, 2);
}
static void B3D_SetMode(CPU *c) {
    uint32_t b = buffer_owner(COM_THIS(c)), d = COM_DATA(b), voice = G32(d + B_VOICE);
    uint32_t mode = ARG(c, 1);
    P32(d + B_3D_MODE, mode);
    if (voice) fnv_audio_voice_set_3d_mode(voice, mode);
    RET(c, 0, 3);
}
static void B3D_GetMode(CPU *c) {
    uint32_t p = ARG(c, 1), d = COM_DATA(buffer_owner(COM_THIS(c)));
    if (p) P32(p, G32(d + B_3D_MODE));
    RET(c, 0, 2);
}
static void B3D_SetAllParameters(CPU *c) {
    uint32_t p = ARG(c, 1);
    uint32_t b = buffer_owner(COM_THIS(c)), d = COM_DATA(b), voice = G32(d + B_VOICE);
    if (p) {
        uint32_t ux = G32(p + 4), uy = G32(p + 8), uz = G32(p + 12);
        uint32_t umn = G32(p + 52), umx = G32(p + 56), mode = G32(p + 60);
        P32(d + B_3D_POS_X, ux); P32(d + B_3D_POS_Y, uy); P32(d + B_3D_POS_Z, uz);
        P32(d + B_MIN_DIST, umn); P32(d + B_MAX_DIST, umx); P32(d + B_3D_MODE, mode);
        if (voice) {
            fnv_audio_voice_set_3d_pos(voice, u32_as_f32(ux), u32_as_f32(uy), u32_as_f32(uz));
            fnv_audio_voice_set_3d_distances(voice, u32_as_f32(umn), u32_as_f32(umx));
            fnv_audio_voice_set_3d_mode(voice, mode);
        }
    }
    RET(c, 0, 3);
}
static void B3D_GetAllParameters(CPU *c) {
    uint32_t p = ARG(c, 1), d = COM_DATA(buffer_owner(COM_THIS(c)));
    if (p) {
        memset(MEM + p + 4, 0, 60);
        P32(p, 64);
        P32(p + 4, G32(d + B_3D_POS_X)); P32(p + 8, G32(d + B_3D_POS_Y)); P32(p + 12, G32(d + B_3D_POS_Z));
        P32(p + 52, G32(d + B_MIN_DIST)); P32(p + 56, G32(d + B_MAX_DIST)); P32(p + 60, G32(d + B_3D_MODE));
    }
    RET(c, 0, 2);
}

static void Lis_SetPosition(CPU *c) {
    g_lis_pos[0] = u32_as_f32(ARG(c, 1));
    g_lis_pos[1] = u32_as_f32(ARG(c, 2));
    g_lis_pos[2] = u32_as_f32(ARG(c, 3));
    fnv_audio_listener_set_pos(g_lis_pos[0], g_lis_pos[1], g_lis_pos[2]);
    RET(c, 0, 5);
}
static void Lis_GetPosition(CPU *c) {
    uint32_t p = ARG(c, 1);
    if (p) { P32(p, f32_as_u32(g_lis_pos[0])); P32(p + 4, f32_as_u32(g_lis_pos[1])); P32(p + 8, f32_as_u32(g_lis_pos[2])); }
    RET(c, 0, 2);
}
static void Lis_SetOrientation(CPU *c) {
    g_lis_front[0] = u32_as_f32(ARG(c, 1));
    g_lis_front[1] = u32_as_f32(ARG(c, 2));
    g_lis_front[2] = u32_as_f32(ARG(c, 3));
    g_lis_top[0]   = u32_as_f32(ARG(c, 4));
    g_lis_top[1]   = u32_as_f32(ARG(c, 5));
    g_lis_top[2]   = u32_as_f32(ARG(c, 6));
    fnv_audio_listener_set_orientation(g_lis_front[0], g_lis_front[1], g_lis_front[2],
                                       g_lis_top[0], g_lis_top[1], g_lis_top[2]);
    RET(c, 0, 8);
}
static void Lis_GetOrientation(CPU *c) {
    uint32_t pf = ARG(c, 1), pt = ARG(c, 2);
    if (pf) { P32(pf, f32_as_u32(g_lis_front[0])); P32(pf + 4, f32_as_u32(g_lis_front[1])); P32(pf + 8, f32_as_u32(g_lis_front[2])); }
    if (pt) { P32(pt, f32_as_u32(g_lis_top[0])); P32(pt + 4, f32_as_u32(g_lis_top[1])); P32(pt + 8, f32_as_u32(g_lis_top[2])); }
    RET(c, 0, 3);
}
static void Lis_SetRolloffFactor(CPU *c) {
    g_lis_rolloff = u32_as_f32(ARG(c, 1));
    fnv_audio_listener_set_rolloff(g_lis_rolloff);
    RET(c, 0, 3);
}
static void Lis_GetRolloffFactor(CPU *c) {
    uint32_t p = ARG(c, 1);
    if (p) P32(p, f32_as_u32(g_lis_rolloff));
    RET(c, 0, 2);
}
static void Lis_SetAllParameters(CPU *c) {
    uint32_t p = ARG(c, 1);
    if (p) {
        g_lis_pos[0]   = u32_as_f32(G32(p + 4));  g_lis_pos[1]   = u32_as_f32(G32(p + 8));  g_lis_pos[2]   = u32_as_f32(G32(p + 12));
        g_lis_front[0] = u32_as_f32(G32(p + 28)); g_lis_front[1] = u32_as_f32(G32(p + 32)); g_lis_front[2] = u32_as_f32(G32(p + 36));
        g_lis_top[0]   = u32_as_f32(G32(p + 40)); g_lis_top[1]   = u32_as_f32(G32(p + 44)); g_lis_top[2]   = u32_as_f32(G32(p + 48));
        g_lis_rolloff  = u32_as_f32(G32(p + 56));
        fnv_audio_listener_set_pos(g_lis_pos[0], g_lis_pos[1], g_lis_pos[2]);
        fnv_audio_listener_set_orientation(g_lis_front[0], g_lis_front[1], g_lis_front[2],
                                           g_lis_top[0], g_lis_top[1], g_lis_top[2]);
        fnv_audio_listener_set_rolloff(g_lis_rolloff);
    }
    RET(c, 0, 3);
}
static void Lis_GetAllParameters(CPU *c) {
    uint32_t p = ARG(c, 1);
    if (p) {
        memset(MEM + p + 4, 0, 60);
        P32(p, 64);
        P32(p + 4, f32_as_u32(g_lis_pos[0])); P32(p + 8, f32_as_u32(g_lis_pos[1])); P32(p + 12, f32_as_u32(g_lis_pos[2]));
        P32(p + 28, f32_as_u32(g_lis_front[0])); P32(p + 32, f32_as_u32(g_lis_front[1])); P32(p + 36, f32_as_u32(g_lis_front[2]));
        P32(p + 40, f32_as_u32(g_lis_top[0])); P32(p + 44, f32_as_u32(g_lis_top[1])); P32(p + 48, f32_as_u32(g_lis_top[2]));
        P32(p + 52, f32_as_u32(1.0f));
        P32(p + 56, f32_as_u32(g_lis_rolloff));
    }
    RET(c, 0, 2);
}
static void Lis_CommitDeferredSettings(CPU *c) {
    fnv_audio_listener_commit();
    RET(c, 0, 1);
}

static const ComMethod buf3d_methods[] = {
    {"QueryInterface", S3D_QI, 2}, {"AddRef", Sound_AddRef, 0}, {"Release", S3D_Release, 0},
    {"GetAllParameters", B3D_GetAllParameters, 1}, {"GetConeAngles", S3_2, 2}, {"GetConeOrientation", S3_1, 1},
    {"GetConeOutsideVolume", S3_GetZero, 1}, {"GetMaxDistance", B3D_GetMaxDistance, 1}, {"GetMinDistance", B3D_GetMinDistance, 1},
    {"GetMode", B3D_GetMode, 1}, {"GetPosition", B3D_GetPosition, 1}, {"GetVelocity", S3_1, 1}, {"SetAllParameters", B3D_SetAllParameters, 2},
    {"SetConeAngles", S3_3, 3}, {"SetConeOrientation", S3_4, 4}, {"SetConeOutsideVolume", S3_2, 2},
    {"SetMaxDistance", B3D_SetMaxDistance, 2}, {"SetMinDistance", B3D_SetMinDistance, 2}, {"SetMode", B3D_SetMode, 2}, {"SetPosition", B3D_SetPosition, 4},
    {"SetVelocity", S3_4, 4},
};
static const ComMethod listener_methods[] = {
    {"QueryInterface", S3D_QI, 2}, {"AddRef", Sound_AddRef, 0}, {"Release", S3D_Release, 0},
    {"GetAllParameters", Lis_GetAllParameters, 1}, {"GetDistanceFactor", S3_GetZero, 1}, {"GetDopplerFactor", S3_GetZero, 1},
    {"GetOrientation", Lis_GetOrientation, 2}, {"GetPosition", Lis_GetPosition, 1}, {"GetRolloffFactor", Lis_GetRolloffFactor, 1},
    {"GetVelocity", S3_1, 1}, {"SetAllParameters", Lis_SetAllParameters, 2}, {"SetDistanceFactor", S3_2, 2},
    {"SetDopplerFactor", S3_2, 2}, {"SetOrientation", Lis_SetOrientation, 7}, {"SetPosition", Lis_SetPosition, 4},
    {"SetRolloffFactor", Lis_SetRolloffFactor, 2}, {"SetVelocity", S3_4, 4}, {"CommitDeferredSettings", Lis_CommitDeferredSettings, 0},
};

// ---- IDirectSound8 ----------------------------------------------------------------------------
static void DS_CreateSoundBuffer(CPU *c) {
    uint32_t desc = ARG(c, 1), flags = G32(desc + 4), size = G32(desc + 8), wfx = G32(desc + 16);
    if(!(flags&1)&&(!size||!wfx)){P32(ARG(c,2),0);RET(c,0x80070057u,4);return;}
    uint32_t b = com_new(vt_buf, B_END);
    uint32_t d = COM_DATA(b);
    P32(d+B_GROUPS,1);
    P32(d+B_MIN_DIST,f32_as_u32(1.0f));P32(d+B_MAX_DIST,f32_as_u32(1e9f));
    P32(d + B_SIZE, size); P32(d + B_DATA, size ? gmalloc(size) : 0); P32(d + B_FLAGS, flags);
    if (wfx) { memcpy(MEM + d + B_FMT, MEM + wfx, 18); P32(d + B_BPS, G32(wfx + 8)); }
    else { P32(d + B_BPS, 44100 * 4); }
    if(size&&wfx){
        unsigned format=(unsigned)LD(MEM+wfx,2),channels=(unsigned)LD(MEM+wfx+2,2),rate=G32(wfx+4),bits=(unsigned)LD(MEM+wfx+14,2);
        uint32_t voice=fnv_audio_voice_create(size,channels,rate,bits,format);
        if(!voice){fprintf(stderr,"[audio] unsupported buffer format=%u channels=%u rate=%u bits=%u bytes=%u caller=%#x\n",format,channels,rate,bits,size,G32(REG(c,R_ESP)));gfree(G32(d+B_DATA));gfree(b);P32(ARG(c,2),0);RET(c,0x80070057u,4);return;}
        P32(d+B_VOICE,voice);P32(d+B_FREQUENCY,rate);
        if(flags&0x10u)fnv_audio_voice_set_3d_enable(voice,1);
        if(format==1&&bits==8)memset(MEM+G32(d+B_DATA),128,size);
        if(ds_trace_fx()&&(flags&(0x10u|0x200u)))fprintf(stderr,"[audio-fx +%llums] CreateSoundBuffer buf=%#x voice=%u %uch %uHz %ubit bytes=%u flags=%#x (3D=%u FX=%u) caller=%#x\n",(unsigned long long)ds_trace_ms(),b,voice,channels,rate,bits,size,flags,(flags&0x10u)?1u:0u,(flags&0x200u)?1u:0u,G32(REG(c,R_ESP)));
        if(ds_trace_voice())fprintf(stderr,"[voice +%llums] ds_create buf=%#x voice=%u %uch %uHz %ubit bytes=%u flags=%#x\n",(unsigned long long)ds_trace_ms(),b,voice,channels,rate,bits,size,flags);
        else { static unsigned reported;if(reported++<16)fprintf(stderr,"[audio] PCM buffer voice=%u %uch %uHz %ubit bytes=%u\n",voice,channels,rate,bits,size); }
    }
    P32(ARG(c, 2), b);
    RET(c, 0, 4);
}
static void DS_GetCaps(CPU *c) {
    uint32_t p = ARG(c, 1), n = p ? G32(p) : 0;
    // Oblivion's second GetCaps call leaves dwSize uninitialised in some builds; trusting a
    // garbage size here memset all of guest memory (including its IDirectSound8 pointer) to zero.
    if (n > 128) n = 96;                    // DSCAPS / DSCAPS2
    if (n > 4) memset(MEM + p + 4, 0, n - 4);
    if (p) P32(p, n < 4 ? 96 : n);
    RET(c, 0, 2);
}
static void DS_GetSpeakerConfig(CPU *c) { P32(ARG(c, 1), 4 /* stereo */); RET(c, 0, 2); }
static void DS_Duplicate(CPU *c) {
    uint32_t src = ARG(c, 1), b = com_new(vt_buf, B_END);
    memcpy(MEM + COM_DATA(b), MEM + COM_DATA(src), B_END);
    P32(COM_DATA(b)+B_SPATIAL,0);P32(COM_DATA(b)+B_LISTENER,0);P32(COM_DATA(b)+B_GROUPS,1);P32(COM_DATA(b)+B_FX_MASK,0);
    uint32_t old_voice=G32(COM_DATA(src)+B_VOICE),voice=fnv_audio_voice_duplicate(old_voice);
    if(old_voice&&!voice){gfree(b);P32(ARG(c,2),0);RET(c,0x8007000eu,3);return;}
    P32(COM_DATA(b)+B_VOICE,voice);
    P32(COM_DATA(b) + B_PLAYING, 0); P32(COM_DATA(b) + B_POS, 0);
    P32(ARG(c, 2), b); RET(c, 0, 3);
}
static void DS_QI(CPU *c) {uint32_t iid=ARG(c,1),o=COM_THIS(c);if(iid_is(iid,IID_DS)||iid_is(iid,IID_DS8)||iid_is(iid,IID_UNKNOWN)){P32(o+4,G32(o+4)+1);P32(ARG(c,2),o);RET(c,0,3);}else{P32(ARG(c,2),0);RET(c,0x80004002u,3);}}
COM_STUB_OK(DS_SetCooperativeLevel, 2)
COM_STUB_OK(DS_Compact, 0)
COM_STUB_OK(DS_SetSpeakerConfig, 1)
COM_STUB_OK(DS_Initialize, 1)
COM_STUB_OK(DS_VerifyCertification, 1)

static const ComMethod ds_methods[] = {
    {"QueryInterface", DS_QI, 2}, {"AddRef", com_AddRef, 0}, {"Release", com_Release, 0},
    {"CreateSoundBuffer", DS_CreateSoundBuffer, 3}, {"GetCaps", DS_GetCaps, 1},
    {"DuplicateSoundBuffer", DS_Duplicate, 2}, {"SetCooperativeLevel", DS_SetCooperativeLevel, 2},
    {"Compact", DS_Compact, 0}, {"GetSpeakerConfig", DS_GetSpeakerConfig, 1},
    {"SetSpeakerConfig", DS_SetSpeakerConfig, 1}, {"Initialize", DS_Initialize, 1},
    {"VerifyCertification", DS_VerifyCertification, 1},
};

static void DirectSoundCreate8_(CPU *c) {
    if (!vt_ds) {
        vt_ds = com_vtable("IDirectSound8", ds_methods, (int)(sizeof ds_methods / sizeof *ds_methods));
        vt_buf = com_vtable("IDirectSoundBuffer8", buf_methods, (int)(sizeof buf_methods / sizeof *buf_methods));
        vt_3dbuf = com_vtable("IDirectSound3DBuffer", buf3d_methods, (int)(sizeof buf3d_methods / sizeof *buf3d_methods));
        vt_listener = com_vtable("IDirectSound3DListener", listener_methods, (int)(sizeof listener_methods / sizeof *listener_methods));
        vt_fx_eq = com_vtable("IDirectSoundFXParamEq", fx_eq_methods, (int)(sizeof fx_eq_methods / sizeof *fx_eq_methods));
        vt_fx_dist = com_vtable("IDirectSoundFXDistortion", fx_dist_methods, (int)(sizeof fx_dist_methods / sizeof *fx_dist_methods));
    }
    P32(ARG(c, 1), com_new(vt_ds, 0));
    fprintf(stderr, "[dsound] DirectSoundCreate8 -> native PCM device, output_ready=%d\n",fnv_audio_start());
    RET(c, 0, 3);
}

const ShimTable dsound_shims = { (const Shim[]){ {"dsound#11", DirectSoundCreate8_}, {"DirectSoundCreate8", DirectSoundCreate8_} }, 2 };
