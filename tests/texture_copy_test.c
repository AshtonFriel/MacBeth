// Check the complete compressed layout rather than assuming height == stored rows.
#include "FNVGuestMemory.h"
#ifndef FNV_D3D_SOURCE
#define FNV_D3D_SOURCE "../upstream/recomp/host/d3d9.c"
#endif
#include FNV_D3D_SOURCE
#include <assert.h>
uint8_t *MEM;HostImport host_imports[MAX_IMPORTS];int host_import_count;
void rt_trap(CPU *c,int n,uint32_t a){(void)c;fprintf(stderr,"trap %d at %#x\n",n,a);abort();}
static uint32_t stack;
static uint32_t invoke(ShimFn fn,uint32_t *args,unsigned count){CPU c={0};SETREG(&c,R_ESP,stack);P32(stack,0xe68d00);for(unsigned i=0;i<count;i++)P32(stack+4+4*i,args[i]);fn(&c);assert(REG(&c,R_ESP)==stack+4+4*count);return REG(&c,R_EAX);}
static void decode_bc1_block_rgba(const uint8_t blk[8], int dxt1_alpha, uint8_t out[16][4]) {
    uint16_t c0 = (uint16_t)(blk[0] | ((uint16_t)blk[1] << 8));
    uint16_t c1 = (uint16_t)(blk[2] | ((uint16_t)blk[3] << 8));
    int p[4][4];
    unpack_rgb565(c0, &p[0][0], &p[0][1], &p[0][2]); p[0][3] = 255;
    unpack_rgb565(c1, &p[1][0], &p[1][1], &p[1][2]); p[1][3] = 255;
    if (!dxt1_alpha || c0 > c1) {
        for (int c = 0; c < 3; c++) {
            p[2][c] = (2 * p[0][c] + p[1][c]) / 3;
            p[3][c] = (p[0][c] + 2 * p[1][c]) / 3;
        }
        p[2][3] = p[3][3] = 255;
    } else {
        for (int c = 0; c < 3; c++) {
            p[2][c] = (p[0][c] + p[1][c]) / 2;
            p[3][c] = 0;
        }
        p[2][3] = 255; p[3][3] = 0;
    }
    uint32_t bits = (uint32_t)blk[4] | ((uint32_t)blk[5] << 8) | ((uint32_t)blk[6] << 16) | ((uint32_t)blk[7] << 24);
    for (int i = 0; i < 16; i++) {
        uint32_t k = (bits >> (2 * i)) & 3u;
        for (int c = 0; c < 4; c++) out[i][c] = (uint8_t)p[k][c];
    }
}

static void decode_bc3_alpha_rgba(const uint8_t blk[8], uint8_t out[16][4]) {
    uint8_t a0 = blk[0], a1 = blk[1];
    int pal[8];
    pal[0] = a0; pal[1] = a1;
    if (a0 > a1) {
        for (int k = 1; k <= 6; k++) pal[k + 1] = ((7 - k) * a0 + k * a1) / 7;
    } else {
        for (int k = 1; k <= 4; k++) pal[k + 1] = ((5 - k) * a0 + k * a1) / 5;
        pal[6] = 0; pal[7] = 255;
    }
    uint64_t bits = 0;
    for (int i = 0; i < 6; i++) bits |= ((uint64_t)blk[2 + i]) << (8 * i);
    for (int i = 0; i < 16; i++) out[i][3] = (uint8_t)pal[(bits >> (3 * i)) & 7u];
}

static void test_compress_dxt(uint32_t format) {
    static const uint32_t sizes[][2] = {{16, 16}, {4, 4}, {2, 2}, {1, 1}};
    static const uint32_t sfmts[] = {21, 32, 20};
    int kind = dxt_kind(format);
    assert(kind == 1 || kind == 3 || kind == 5);
    for (size_t si = 0; si < sizeof sizes / sizeof *sizes; si++) {
        uint32_t w = sizes[si][0], h = sizes[si][1];
        for (size_t fi = 0; fi < sizeof sfmts / sizeof *sfmts; fi++) {
            uint32_t sfmt = sfmts[fi];
            uint32_t spitch, sbytes, dpitch, dbytes;
            level_layout(sfmt, w, h, &spitch, &sbytes);
            level_layout(format, w, h, &dpitch, &dbytes);
            uint32_t src = new_surface(0, w, h, sfmt, 0, 1, 0, 0, 0, 0);
            uint32_t dst = new_surface(0, w, h, format, 0, 2, 0, 0, 0, 0);
            uint32_t pd = surf_pin(dst);
            memset(MEM + pd, 0, dbytes);
            surf_unpin(dst);
            uint32_t guard = gmalloc(256);
            memset(MEM + guard, 0xc7, 256);

            uint8_t *ref_rgba = calloc((size_t)w * h * 4, 1);
            uint32_t ps = surf_pin(src);
            uint32_t bpp = (uint32_t)d3d_fmt_bpp(sfmt);
            uint32_t max_d = (w > 1 || h > 1) ? ((w - 1) * 2u + (h - 1) * 3u) : 1u;
            for (uint32_t y = 0; y < h; y++) {
                for (uint32_t x = 0; x < w; x++) {
                    uint32_t num = x * 2u + y * 3u;
                    uint8_t r = (uint8_t)(150u + (num * 90u) / max_d);
                    uint8_t g = (uint8_t)(90u + (num * 70u) / max_d);
                    uint8_t b = (uint8_t)(55u + (num * 60u) / max_d);
                    uint8_t a = (sfmt == 20) ? 255 : (kind == 1 ? ((x == 0 && y == 0 && w >= 4) ? 0 : 255) : (uint8_t)(40u + (num * 200u) / max_d));
                    uint8_t *rp = ref_rgba + ((size_t)y * w + x) * 4;
                    rp[0] = r; rp[1] = g; rp[2] = b; rp[3] = a;
                    uint8_t *sp = MEM + ps + (size_t)y * spitch + (size_t)x * bpp;
                    if (sfmt == 21) { sp[0] = b; sp[1] = g; sp[2] = r; sp[3] = a; }
                    else if (sfmt == 32) { sp[0] = r; sp[1] = g; sp[2] = b; sp[3] = a; }
                    else { sp[0] = b; sp[1] = g; sp[2] = r; }
                }
            }
            surf_unpin(src);

            assert(d3d9_load_surface_from_surface(dst, 0, src, 0, 1, 0x480199u) == 1);
            for (unsigned i = 0; i < 256; i++) assert(MEM[guard + i] == 0xc7);

            pd = surf_pin(dst);
            uint32_t bx_n = (w + 3) / 4, by_n = (h + 3) / 4;
            uint32_t bsz = (kind == 1) ? 8u : 16u;
            for (uint32_t by = 0; by < by_n; by++) {
                for (uint32_t bx = 0; bx < bx_n; bx++) {
                    const uint8_t *blk = MEM + pd + (size_t)by * dpitch + (size_t)bx * bsz;
                    uint8_t dec[16][4];
                    if (kind == 1) {
                        decode_bc1_block_rgba(blk, 1, dec);
                    } else if (kind == 3) {
                        decode_bc1_block_rgba(blk + 8, 0, dec);
                        uint64_t ab = 0;
                        for (int i = 0; i < 8; i++) ab |= ((uint64_t)blk[i]) << (8 * i);
                        for (int i = 0; i < 16; i++) dec[i][3] = (uint8_t)((((ab >> (4 * i)) & 0xfu) * 255u + 7u) / 15u);
                    } else {
                        decode_bc1_block_rgba(blk + 8, 0, dec);
                        decode_bc3_alpha_rgba(blk, dec);
                    }
                    int dxt1_3color = (kind == 1 && sfmt != 20 && w >= 4);
                    int rtol = dxt1_3color ? 22 : 16, gtol = dxt1_3color ? 20 : 12, btol = dxt1_3color ? 22 : 16;
                    for (uint32_t y = 0; y < 4 && by * 4 + y < h; y++) {
                        for (uint32_t x = 0; x < 4 && bx * 4 + x < w; x++) {
                            const uint8_t *rp = ref_rgba + ((size_t)(by * 4 + y) * w + (bx * 4 + x)) * 4;
                            const uint8_t *dp = dec[y * 4 + x];
                            if (kind == 1 && rp[3] < 128) {
                                assert(dp[3] == 0);
                            } else {
                                assert(abs((int)dp[0] - (int)rp[0]) <= rtol);
                                assert(abs((int)dp[1] - (int)rp[1]) <= gtol);
                                assert(abs((int)dp[2] - (int)rp[2]) <= btol);
                                assert(abs((int)dp[3] - (int)rp[3]) <= 16);
                            }
                        }
                    }
                }
            }
            surf_unpin(dst);
            free(ref_rgba);
        }
    }
    printf("PASS: compress-dxt fmt=%#x across sizes and source formats\n", format);
}

int main(int argc,char **argv){
    assert(argc==3);int surface=!strcmp(argv[1],"surface");uint32_t format=(uint32_t)strtoul(argv[2],NULL,0);
    MEM=fnv_reserve_guest();assert(MEM!=MAP_FAILED);make_vtables();stack=gmalloc(256);
    if(!strcmp(argv[1],"compress-dxt")){test_compress_dxt(format);return 0;}
    if(!strcmp(argv[1],"cube-chain")){
        uint32_t source=new_texture(0,K_CUBE,64,64,7,0,format,2),dest=new_texture(0,K_CUBE,16,16,5,0,format,0);
        for(unsigned f=0;f<6;f++)for(unsigned l=0;l<7;l++){
            uint32_t pitch,bytes,p=d3d9_texture_level_data(source,f,l,&pitch,&bytes);memset(MEM+p,0x20+f*8+l,bytes);
        }
        d3d9_texture_dirty(source);
        assert(invoke(Dev_UpdateTexture,(uint32_t[]){0,source,dest},3)==0);
        for(unsigned f=0;f<6;f++)for(unsigned l=0;l<5;l++){
            uint32_t pitch,bytes,p=d3d9_texture_level_data(dest,f,l,&pitch,&bytes);
            for(unsigned i=0;i<bytes;i++)assert(MEM[p+i]==0x20+f*8+l+2);
        }
        d3d9_texture_dirty(dest);printf("PASS: six cube faces / matching five-level bottom chain fmt=%#x\n",format);return 0;
    }
    if(!strcmp(argv[1],"rectangle")){
        uint32_t a=new_surface(0,64,64,format,0,2,0,0,0,0),b=new_surface(0,64,64,format,0,0,0,0,0,0);
        uint32_t pitch,bytes;level_layout(format,64,64,&pitch,&bytes);
        uint32_t pa=surf_pin(a),pb=surf_pin(b);memset(MEM+pa,0x5a,bytes);memset(MEM+pb,0xc7,bytes);
        uint32_t rect=gmalloc(16),point=gmalloc(8);P32(rect,4);P32(rect+4,4);P32(rect+8,16);P32(rect+12,16);P32(point,8);P32(point+4,8);
        assert(invoke(Dev_UpdateSurface,(uint32_t[]){0,a,rect,b,point},5)==0);
        uint32_t block=d3d_fmt_block(format),unit=block?block:d3d_fmt_bpp(format),firstrow=block?2:8,rows=block?3:12,start=(block?2:8)*unit,width=(block?3:12)*unit;
        for(unsigned i=0;i<bytes;i++){unsigned row=i/pitch,col=i%pitch;assert(MEM[pb+i]==(row>=firstrow&&row<firstrow+rows&&col>=start&&col<start+width?0x5a:0xc7));}
        P32(rect+8,1000);assert(invoke(Dev_UpdateSurface,(uint32_t[]){0,a,rect,b,point},5)==D3DERR_INVALIDCALL);
        if(block){P32(rect+8,16);P32(rect,3);assert(invoke(Dev_UpdateSurface,(uint32_t[]){0,a,rect,b,point},5)==D3DERR_INVALIDCALL);}
        printf("PASS: rectangle / untouched bytes / invalid bounds and block alignment fmt=%#x\n",format);return 0;
    }
    if(!strcmp(argv[1],"load-surface")){
        uint32_t a=new_surface(0,64,64,format,0,1,0,0,0,0),b=new_surface(0,64,64,format,0,2,0,0,0,0);
        uint32_t pitch,bytes;level_layout(format,64,64,&pitch,&bytes);
        uint32_t pa=surf_pin(a),pb=surf_pin(b);memset(MEM+pa,0x3c,bytes);memset(MEM+pb,0,bytes);
        surf_unpin(a);surf_unpin(b);
        assert(d3d9_load_surface_from_surface(b,0,a,0,1,0x480199u)==1);
        pb=surf_pin(b);
        for(unsigned i=0;i<bytes;i++)assert(MEM[pb+i]==0x3c);
        surf_unpin(b);
        uint32_t srect=gmalloc(16),drect=gmalloc(16);
        P32(srect,4);P32(srect+4,4);P32(srect+8,16);P32(srect+12,16);
        P32(drect,8);P32(drect+4,8);P32(drect+8,20);P32(drect+12,20);
        pa=surf_pin(a);pb=surf_pin(b);memset(MEM+pa,0x7e,bytes);memset(MEM+pb,0xc7,bytes);
        surf_unpin(a);surf_unpin(b);
        assert(d3d9_load_surface_from_surface(b,drect,a,srect,1,0x480199u)==1);
        pb=surf_pin(b);
        uint32_t block=d3d_fmt_block(format),unit=block?block:d3d_fmt_bpp(format),firstrow=block?2:8,rows=block?3:12,start=(block?2:8)*unit,width=(block?3:12)*unit;
        for(unsigned i=0;i<bytes;i++){unsigned row=i/pitch,col=i%pitch;assert(MEM[pb+i]==(row>=firstrow&&row<firstrow+rows&&col>=start&&col<start+width?0x7e:0xc7));}
        printf("PASS: load-surface full and sub-rect fmt=%#x\n",format);return 0;
    }
    uint32_t src=new_texture(0,K_TEX,64,64,1,0,format,1),dst=new_texture(0,K_TEX,64,64,1,0,format,1);
    uint32_t a=tex_surf(src,0,0),b=tex_surf(dst,0,0),pitch,size;
    level_layout(format,64,64,&pitch,&size);
    uint32_t pa=surf_pin(a),pb=surf_pin(b);memset(MEM+pa,0x5a,size);memset(MEM+pb,0,size);
    // Keep pointers pinned throughout the call. The canary is another legitimate live
    // allocation immediately following the destination's size-class storage.
    uint32_t guard=gmalloc(256);memset(MEM+guard,0xc7,256);
    printf("COPY %s fmt=%#x src=%#x dst=%#x bytes=%u guard=%#x\n",argv[1],format,pa,pb,size,guard);
    if(surface)assert(invoke(Dev_UpdateSurface,(uint32_t[]){0,a,0,b,0},5)==0);
    else assert(invoke(Dev_UpdateTexture,(uint32_t[]){0,src,dst},3)==0);
    int good=1;for(unsigned i=0;i<size;i++)if(MEM[pb+i]!=0x5a)good=0;
    for(unsigned i=0;i<256;i++)if(MEM[guard+i]!=0xc7){fprintf(stderr,"OVERWRITE: %s fmt=%#x writes beyond %u-byte layout into live allocation %#x\n",argv[1],format,size,guard);good=0;break;}
    printf("%s: %s fmt=%#x\n",good?"PASS":"FAIL",argv[1],format);return good?0:1;
}
