#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <math.h>
#include <float.h>

#ifdef __cplusplus
extern "C" {
#endif

extern uint8_t* g_mem_base;

typedef uint16_t u16_u __attribute__((aligned(1)));
typedef uint32_t u32_u __attribute__((aligned(1)));
typedef uint64_t u64_u __attribute__((aligned(1)));
typedef float    f32_u __attribute__((aligned(1)));
typedef double   f64_u __attribute__((aligned(1)));

#define MEM_PTR(addr)  (g_mem_base + (uint64_t)(uint32_t)(addr))
#define MEM8(addr)     (*(uint8_t*)MEM_PTR(addr))
#define MEM16(addr)    (*(u16_u*)MEM_PTR(addr))
#define MEM32(addr)    (*(u32_u*)MEM_PTR(addr))
#define MEM64(addr)    (*(u64_u*)MEM_PTR(addr))
#define MEMF32(addr)   (*(f32_u*)MEM_PTR(addr))
#define MEMF64(addr)   (*(f64_u*)MEM_PTR(addr))

typedef union {
    float    f[4];
    double   d[2];
    uint32_t u32[4];
    int32_t  i32[4];
    uint64_t u64[2];
    int64_t  i64[2];
    uint16_t u16[8];
    int16_t  i16[8];
    uint8_t  u8[16];
    int8_t   i8[16];
} XmmReg;

typedef struct CpuCtx {
    uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi;
    uint8_t cf, zf, sf, of, pf, af, df;
    uint32_t fs_base;

    // x87 FPU
    double fpu_st[8];
    uint8_t fpu_top;
    uint16_t fpu_cw;
    uint16_t fpu_sw;

    // SSE / SSE2
    XmmReg xmm[8];
    uint32_t mxcsr;

    // MMX
    uint64_t mm[8];

    // Debug / diagnostics
    uint32_t last_va;
} CpuCtx;

typedef void (*RecompFn)(CpuCtx* ctx);

void recomp_icall(CpuCtx* ctx, uint32_t target_va);
void recomp_thunk(CpuCtx* ctx, uint32_t thunk_id);
void recomp_unhandled(CpuCtx* ctx, uint32_t va, const char* msg);
void recomp_cpuid(CpuCtx* ctx);
uint64_t recomp_rdtsc(void);

static inline void cpu_ctx_init(CpuCtx* ctx, uint32_t stack_top, uint32_t fs_base) {
    memset(ctx, 0, sizeof(*ctx));
    ctx->esp = stack_top;
    ctx->fs_base = fs_base;
    ctx->fpu_cw = 0x027Fu;
    ctx->mxcsr = 0x1F80u;
}

// 16-bit & 8-bit register helpers
static inline uint16_t r16_get(uint32_t r) { return (uint16_t)(r & 0xFFFFu); }
static inline void r16_set(uint32_t* r, uint16_t v) { *r = (*r & 0xFFFF0000u) | (uint32_t)v; }
static inline uint8_t r8l_get(uint32_t r) { return (uint8_t)(r & 0xFFu); }
static inline void r8l_set(uint32_t* r, uint8_t v) { *r = (*r & 0xFFFFFF00u) | (uint32_t)v; }
static inline uint8_t r8h_get(uint32_t r) { return (uint8_t)((r >> 8) & 0xFFu); }
static inline void r8h_set(uint32_t* r, uint8_t v) { *r = (*r & 0xFFFF00FFu) | ((uint32_t)v << 8); }

static inline XmmReg mem_read_xmm(uint32_t addr) {
    XmmReg r;
    memcpy(&r, MEM_PTR(addr), 16);
    return r;
}
static inline void mem_write_xmm(uint32_t addr, XmmReg v) {
    memcpy(MEM_PTR(addr), &v, 16);
}

static inline void push32(CpuCtx* ctx, uint32_t v) { ctx->esp -= 4; MEM32(ctx->esp) = v; }
static inline uint32_t pop32(CpuCtx* ctx) { uint32_t v = MEM32(ctx->esp); ctx->esp += 4; return v; }
static inline void push16(CpuCtx* ctx, uint16_t v) { ctx->esp -= 2; MEM16(ctx->esp) = v; }
static inline uint16_t pop16(CpuCtx* ctx) { uint16_t v = MEM16(ctx->esp); ctx->esp += 2; return v; }

// Parity (1 if even number of 1-bits in low byte)
static inline uint8_t calc_pf(uint8_t v) {
    v ^= v >> 4;
    v ^= v >> 2;
    v ^= v >> 1;
    return (uint8_t)((~v) & 1u);
}

// EFLAGS pack/unpack
static inline uint32_t get_eflags(const CpuCtx* ctx) {
    return 0x00000202u
        | ((uint32_t)(ctx->cf & 1) << 0)
        | ((uint32_t)(ctx->pf & 1) << 2)
        | ((uint32_t)(ctx->af & 1) << 4)
        | ((uint32_t)(ctx->zf & 1) << 6)
        | ((uint32_t)(ctx->sf & 1) << 7)
        | ((uint32_t)(ctx->df & 1) << 10)
        | ((uint32_t)(ctx->of & 1) << 11);
}

static inline void set_eflags(CpuCtx* ctx, uint32_t f) {
    ctx->cf = (uint8_t)((f >> 0) & 1);
    ctx->pf = (uint8_t)((f >> 2) & 1);
    ctx->af = (uint8_t)((f >> 4) & 1);
    ctx->zf = (uint8_t)((f >> 6) & 1);
    ctx->sf = (uint8_t)((f >> 7) & 1);
    ctx->df = (uint8_t)((f >> 10) & 1);
    ctx->of = (uint8_t)((f >> 11) & 1);
}

static inline void op_lahf(CpuCtx* ctx) {
    uint8_t ah = (uint8_t)(0x02u
        | ((ctx->cf & 1) << 0)
        | ((ctx->pf & 1) << 2)
        | ((ctx->af & 1) << 4)
        | ((ctx->zf & 1) << 6)
        | ((ctx->sf & 1) << 7));
    r8h_set(&ctx->eax, ah);
}

static inline void op_sahf(CpuCtx* ctx) {
    uint8_t ah = r8h_get(ctx->eax);
    ctx->cf = (ah >> 0) & 1;
    ctx->pf = (ah >> 2) & 1;
    ctx->af = (ah >> 4) & 1;
    ctx->zf = (ah >> 6) & 1;
    ctx->sf = (ah >> 7) & 1;
}

// Condition code checks
#define CC_O(c)   ((c)->of)
#define CC_NO(c)  (!(c)->of)
#define CC_B(c)   ((c)->cf)
#define CC_AE(c)  (!(c)->cf)
#define CC_E(c)   ((c)->zf)
#define CC_NE(c)  (!(c)->zf)
#define CC_BE(c)  ((c)->cf || (c)->zf)
#define CC_A(c)   (!(c)->cf && !(c)->zf)
#define CC_S(c)   ((c)->sf)
#define CC_NS(c)  (!(c)->sf)
#define CC_P(c)   ((c)->pf)
#define CC_NP(c)  (!(c)->pf)
#define CC_L(c)   ((c)->sf != (c)->of)
#define CC_GE(c)  ((c)->sf == (c)->of)
#define CC_LE(c)  ((c)->zf || ((c)->sf != (c)->of))
#define CC_G(c)   (!(c)->zf && ((c)->sf == (c)->of))

// ALU helpers (8, 16, 32-bit)
static inline uint8_t op_add8(CpuCtx* c, uint8_t a, uint8_t b) {
    uint16_t r = (uint16_t)a + (uint16_t)b; uint8_t res = (uint8_t)r;
    c->cf = (r >> 8) & 1; c->zf = (res == 0); c->sf = (res >> 7) & 1;
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 7) & 1); c->pf = calc_pf(res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint16_t op_add16(CpuCtx* c, uint16_t a, uint16_t b) {
    uint32_t r = (uint32_t)a + (uint32_t)b; uint16_t res = (uint16_t)r;
    c->cf = (r >> 16) & 1; c->zf = (res == 0); c->sf = (res >> 15) & 1;
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 15) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint32_t op_add32(CpuCtx* c, uint32_t a, uint32_t b) {
    uint64_t r = (uint64_t)a + (uint64_t)b; uint32_t res = (uint32_t)r;
    c->cf = (uint8_t)((r >> 32) & 1); c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1);
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = (uint8_t)(((a ^ b ^ res) >> 4) & 1);
    return res;
}

static inline uint8_t op_adc8(CpuCtx* c, uint8_t a, uint8_t b) {
    uint16_t ci = c->cf & 1; uint16_t r = (uint16_t)a + (uint16_t)b + ci; uint8_t res = (uint8_t)r;
    c->cf = (r >> 8) & 1; c->zf = (res == 0); c->sf = (res >> 7) & 1;
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 7) & 1); c->pf = calc_pf(res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint16_t op_adc16(CpuCtx* c, uint16_t a, uint16_t b) {
    uint32_t ci = c->cf & 1; uint32_t r = (uint32_t)a + (uint32_t)b + ci; uint16_t res = (uint16_t)r;
    c->cf = (r >> 16) & 1; c->zf = (res == 0); c->sf = (res >> 15) & 1;
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 15) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint32_t op_adc32(CpuCtx* c, uint32_t a, uint32_t b) {
    uint64_t ci = c->cf & 1; uint64_t r = (uint64_t)a + (uint64_t)b + ci; uint32_t res = (uint32_t)r;
    c->cf = (uint8_t)((r >> 32) & 1); c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1);
    c->of = (uint8_t)((((~(a ^ b)) & (a ^ res)) >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = (uint8_t)(((a ^ b ^ res) >> 4) & 1);
    return res;
}

static inline uint8_t op_sub8(CpuCtx* c, uint8_t a, uint8_t b) {
    uint8_t res = (uint8_t)(a - b);
    c->cf = (a < b); c->zf = (res == 0); c->sf = (res >> 7) & 1;
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 7) & 1); c->pf = calc_pf(res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint16_t op_sub16(CpuCtx* c, uint16_t a, uint16_t b) {
    uint16_t res = (uint16_t)(a - b);
    c->cf = (a < b); c->zf = (res == 0); c->sf = (res >> 15) & 1;
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 15) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint32_t op_sub32(CpuCtx* c, uint32_t a, uint32_t b) {
    uint32_t res = a - b;
    c->cf = (a < b); c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1);
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = (uint8_t)(((a ^ b ^ res) >> 4) & 1);
    return res;
}

static inline uint8_t op_sbb8(CpuCtx* c, uint8_t a, uint8_t b) {
    uint16_t ci = c->cf & 1; uint16_t r = (uint16_t)a - (uint16_t)b - ci; uint8_t res = (uint8_t)r;
    c->cf = ((uint16_t)a < (uint16_t)b + ci); c->zf = (res == 0); c->sf = (res >> 7) & 1;
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 7) & 1); c->pf = calc_pf(res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint16_t op_sbb16(CpuCtx* c, uint16_t a, uint16_t b) {
    uint32_t ci = c->cf & 1; uint32_t r = (uint32_t)a - (uint32_t)b - ci; uint16_t res = (uint16_t)r;
    c->cf = ((uint32_t)a < (uint32_t)b + ci); c->zf = (res == 0); c->sf = (res >> 15) & 1;
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 15) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = ((a ^ b ^ res) >> 4) & 1;
    return res;
}
static inline uint32_t op_sbb32(CpuCtx* c, uint32_t a, uint32_t b) {
    uint64_t ci = c->cf & 1; uint64_t r = (uint64_t)a - (uint64_t)b - ci; uint32_t res = (uint32_t)r;
    c->cf = ((uint64_t)a < (uint64_t)b + ci); c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1);
    c->of = (uint8_t)((((a ^ b) & (a ^ res)) >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    c->af = (uint8_t)(((a ^ b ^ res) >> 4) & 1);
    return res;
}

// INC / DEC preserve CF!
static inline uint8_t op_inc8(CpuCtx* c, uint8_t a) {
    uint8_t res = (uint8_t)(a + 1);
    c->zf = (res == 0); c->sf = (res >> 7) & 1; c->of = (a == 0x7Fu); c->pf = calc_pf(res);
    c->af = ((a & 0xFu) == 0xFu);
    return res;
}
static inline uint16_t op_inc16(CpuCtx* c, uint16_t a) {
    uint16_t res = (uint16_t)(a + 1);
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->of = (a == 0x7FFFu); c->pf = calc_pf((uint8_t)res);
    c->af = ((a & 0xFu) == 0xFu);
    return res;
}
static inline uint32_t op_inc32(CpuCtx* c, uint32_t a) {
    uint32_t res = a + 1;
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->of = (a == 0x7FFFFFFFu); c->pf = calc_pf((uint8_t)res);
    c->af = ((a & 0xFu) == 0xFu);
    return res;
}
static inline uint8_t op_dec8(CpuCtx* c, uint8_t a) {
    uint8_t res = (uint8_t)(a - 1);
    c->zf = (res == 0); c->sf = (res >> 7) & 1; c->of = (a == 0x80u); c->pf = calc_pf(res);
    c->af = ((a & 0xFu) == 0u);
    return res;
}
static inline uint16_t op_dec16(CpuCtx* c, uint16_t a) {
    uint16_t res = (uint16_t)(a - 1);
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->of = (a == 0x8000u); c->pf = calc_pf((uint8_t)res);
    c->af = ((a & 0xFu) == 0u);
    return res;
}
static inline uint32_t op_dec32(CpuCtx* c, uint32_t a) {
    uint32_t res = a - 1;
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->of = (a == 0x80000000u); c->pf = calc_pf((uint8_t)res);
    c->af = ((a & 0xFu) == 0u);
    return res;
}

static inline uint8_t op_neg8(CpuCtx* c, uint8_t a) { return op_sub8(c, 0, a); }
static inline uint16_t op_neg16(CpuCtx* c, uint16_t a) { return op_sub16(c, 0, a); }
static inline uint32_t op_neg32(CpuCtx* c, uint32_t a) { return op_sub32(c, 0, a); }

static inline uint8_t op_logic8(CpuCtx* c, uint8_t res) {
    c->cf = 0; c->of = 0; c->af = 0; c->zf = (res == 0); c->sf = (res >> 7) & 1; c->pf = calc_pf(res);
    return res;
}
static inline uint16_t op_logic16(CpuCtx* c, uint16_t res) {
    c->cf = 0; c->of = 0; c->af = 0; c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    return res;
}
static inline uint32_t op_logic32(CpuCtx* c, uint32_t res) {
    c->cf = 0; c->of = 0; c->af = 0; c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    return res;
}

// Shifts & Rotates
static inline uint8_t op_shl8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t res = (cnt >= 8) ? 0 : (uint8_t)(a << cnt);
    c->cf = (cnt <= 8) ? ((a >> (8 - cnt)) & 1) : 0;
    c->zf = (res == 0); c->sf = (res >> 7) & 1; c->pf = calc_pf(res);
    if (cnt == 1) c->of = ((res >> 7) & 1) ^ c->cf;
    return res;
}
static inline uint16_t op_shl16(CpuCtx* c, uint16_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint16_t res = (cnt >= 16) ? 0 : (uint16_t)(a << cnt);
    c->cf = (cnt <= 16) ? ((a >> (16 - cnt)) & 1) : 0;
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = ((res >> 15) & 1) ^ c->cf;
    return res;
}
static inline uint32_t op_shl32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = a << cnt;
    c->cf = (uint8_t)((a >> (32 - cnt)) & 1);
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = ((res >> 31) & 1) ^ c->cf;
    return res;
}

static inline uint8_t op_shr8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t res = (cnt >= 8) ? 0 : (uint8_t)(a >> cnt);
    c->cf = (cnt <= 8) ? ((a >> (cnt - 1)) & 1) : 0;
    c->zf = (res == 0); c->sf = (res >> 7) & 1; c->pf = calc_pf(res);
    if (cnt == 1) c->of = (a >> 7) & 1;
    return res;
}
static inline uint16_t op_shr16(CpuCtx* c, uint16_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint16_t res = (cnt >= 16) ? 0 : (uint16_t)(a >> cnt);
    c->cf = (cnt <= 16) ? ((a >> (cnt - 1)) & 1) : 0;
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = (a >> 15) & 1;
    return res;
}
static inline uint32_t op_shr32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = a >> cnt;
    c->cf = (uint8_t)((a >> (cnt - 1)) & 1);
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = (uint8_t)((a >> 31) & 1);
    return res;
}

static inline uint8_t op_sar8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    int8_t sa = (int8_t)a;
    uint8_t res = (cnt >= 8) ? (uint8_t)(sa >> 7) : (uint8_t)(sa >> cnt);
    c->cf = (cnt >= 8) ? ((a >> 7) & 1) : ((a >> (cnt - 1)) & 1);
    c->zf = (res == 0); c->sf = (res >> 7) & 1; c->pf = calc_pf(res);
    if (cnt == 1) c->of = 0;
    return res;
}
static inline uint16_t op_sar16(CpuCtx* c, uint16_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    int16_t sa = (int16_t)a;
    uint16_t res = (cnt >= 16) ? (uint16_t)(sa >> 15) : (uint16_t)(sa >> cnt);
    c->cf = (cnt >= 16) ? ((a >> 15) & 1) : ((a >> (cnt - 1)) & 1);
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = 0;
    return res;
}
static inline uint32_t op_sar32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    int32_t sa = (int32_t)a;
    uint32_t res = (uint32_t)(sa >> cnt);
    c->cf = (uint8_t)((a >> (cnt - 1)) & 1);
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = 0;
    return res;
}

static inline uint8_t op_rol8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t r = cnt & 7;
    uint8_t res = r ? (uint8_t)((a << r) | (a >> (8 - r))) : a;
    c->cf = res & 1; if (cnt == 1) c->of = ((res >> 7) & 1) ^ c->cf;
    return res;
}
static inline uint16_t op_rol16(CpuCtx* c, uint16_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t r = cnt & 15;
    uint16_t res = r ? (uint16_t)((a << r) | (a >> (16 - r))) : a;
    c->cf = res & 1; if (cnt == 1) c->of = ((res >> 15) & 1) ^ c->cf;
    return res;
}
static inline uint32_t op_rol32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = (a << cnt) | (a >> (32 - cnt));
    c->cf = res & 1; if (cnt == 1) c->of = ((res >> 31) & 1) ^ c->cf;
    return res;
}

static inline uint8_t op_ror8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t r = cnt & 7;
    uint8_t res = r ? (uint8_t)((a >> r) | (a << (8 - r))) : a;
    c->cf = (res >> 7) & 1; if (cnt == 1) c->of = ((res >> 7) & 1) ^ ((res >> 6) & 1);
    return res;
}
static inline uint16_t op_ror16(CpuCtx* c, uint16_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint8_t r = cnt & 15;
    uint16_t res = r ? (uint16_t)((a >> r) | (a << (16 - r))) : a;
    c->cf = (res >> 15) & 1; if (cnt == 1) c->of = ((res >> 15) & 1) ^ ((res >> 14) & 1);
    return res;
}
static inline uint32_t op_ror32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = (a >> cnt) | (a << (32 - cnt));
    c->cf = (res >> 31) & 1; if (cnt == 1) c->of = ((res >> 31) & 1) ^ ((res >> 30) & 1);
    return res;
}

static inline uint32_t op_rcl32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = a;
    for (uint8_t i = 0; i < cnt; i++) {
        uint8_t msb = (res >> 31) & 1;
        res = (res << 1) | (c->cf & 1);
        c->cf = msb;
    }
    if (cnt == 1) c->of = ((res >> 31) & 1) ^ c->cf;
    return res;
}
static inline uint32_t op_rcr32(CpuCtx* c, uint32_t a, uint8_t cnt) {
    cnt &= 31; if (!cnt) return a;
    uint32_t res = a;
    for (uint8_t i = 0; i < cnt; i++) {
        uint8_t lsb = res & 1;
        res = (res >> 1) | ((uint32_t)(c->cf & 1) << 31);
        c->cf = lsb;
    }
    if (cnt == 1) c->of = ((res >> 31) & 1) ^ ((res >> 30) & 1);
    return res;
}
static inline uint8_t op_rcl8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt = (cnt & 31) % 9; if (!cnt) return a;
    uint8_t res = a;
    for (uint8_t i = 0; i < cnt; i++) { uint8_t msb = (res >> 7) & 1; res = (uint8_t)((res << 1) | (c->cf & 1)); c->cf = msb; }
    if (cnt == 1) c->of = ((res >> 7) & 1) ^ c->cf;
    return res;
}
static inline uint8_t op_rcr8(CpuCtx* c, uint8_t a, uint8_t cnt) {
    cnt = (cnt & 31) % 9; if (!cnt) return a;
    uint8_t res = a;
    for (uint8_t i = 0; i < cnt; i++) { uint8_t lsb = res & 1; res = (uint8_t)((res >> 1) | ((c->cf & 1) << 7)); c->cf = lsb; }
    if (cnt == 1) c->of = ((res >> 7) & 1) ^ ((res >> 6) & 1);
    return res;
}

static inline uint32_t op_shld32(CpuCtx* c, uint32_t dst, uint32_t src, uint8_t cnt) {
    cnt &= 31; if (!cnt) return dst;
    uint32_t res = (dst << cnt) | (src >> (32 - cnt));
    c->cf = (uint8_t)((dst >> (32 - cnt)) & 1);
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = ((res >> 31) & 1) ^ ((dst >> 31) & 1);
    return res;
}
static inline uint32_t op_shrd32(CpuCtx* c, uint32_t dst, uint32_t src, uint8_t cnt) {
    cnt &= 31; if (!cnt) return dst;
    uint32_t res = (dst >> cnt) | (src << (32 - cnt));
    c->cf = (uint8_t)((dst >> (cnt - 1)) & 1);
    c->zf = (res == 0); c->sf = (uint8_t)((res >> 31) & 1); c->pf = calc_pf((uint8_t)res);
    if (cnt == 1) c->of = ((res >> 31) & 1) ^ ((dst >> 31) & 1);
    return res;
}
static inline uint16_t op_shld16(CpuCtx* c, uint16_t dst, uint16_t src, uint8_t cnt) {
    cnt &= 31; if (!cnt) return dst;
    uint32_t combined = ((uint32_t)dst << 16) | (uint32_t)src;
    uint16_t res = (cnt <= 16) ? (uint16_t)(combined >> (16 - cnt)) : (uint16_t)(src << (cnt - 16));
    c->cf = (cnt <= 16) ? ((dst >> (16 - cnt)) & 1) : ((src >> (32 - cnt)) & 1);
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    return res;
}
static inline uint16_t op_shrd16(CpuCtx* c, uint16_t dst, uint16_t src, uint8_t cnt) {
    cnt &= 31; if (!cnt) return dst;
    uint32_t combined = ((uint32_t)src << 16) | (uint32_t)dst;
    uint16_t res = (cnt <= 16) ? (uint16_t)(combined >> cnt) : (uint16_t)(src >> (cnt - 16));
    c->cf = (cnt <= 16) ? ((dst >> (cnt - 1)) & 1) : ((src >> (cnt - 17)) & 1);
    c->zf = (res == 0); c->sf = (res >> 15) & 1; c->pf = calc_pf((uint8_t)res);
    return res;
}

// Multiply / Divide
static inline uint32_t op_imul32(CpuCtx* c, int32_t a, int32_t b) {
    int64_t r = (int64_t)a * (int64_t)b;
    int32_t res = (int32_t)r;
    c->cf = c->of = ((int64_t)res != r);
    return (uint32_t)res;
}
static inline uint16_t op_imul16(CpuCtx* c, int16_t a, int16_t b) {
    int32_t r = (int32_t)a * (int32_t)b;
    int16_t res = (int16_t)r;
    c->cf = c->of = ((int32_t)res != r);
    return (uint16_t)res;
}

// Bit scan
static inline uint32_t op_bsf32(CpuCtx* c, uint32_t dst, uint32_t src) {
    if (src == 0) { c->zf = 1; return dst; }
    c->zf = 0; return (uint32_t)__builtin_ctz(src);
}
static inline uint32_t op_bsr32(CpuCtx* c, uint32_t dst, uint32_t src) {
    if (src == 0) { c->zf = 1; return dst; }
    c->zf = 0; return (uint32_t)(31 - __builtin_clz(src));
}

// x87 FPU helpers
#define FPU_ST(c, i) ((c)->fpu_st[((c)->fpu_top + (uint8_t)(i)) & 7u])

static inline void fpu_push(CpuCtx* c, double v) {
    c->fpu_top = (uint8_t)((c->fpu_top - 1u) & 7u);
    c->fpu_st[c->fpu_top] = v;
}
static inline double fpu_load80(uint32_t addr) {
    uint64_t mant = MEM64(addr);
    uint16_t se = MEM16(addr + 8u);
    int sign = (se >> 15) & 1;
    int exp = (se & 0x7FFFu) - 16383;
    if ((se & 0x7FFFu) == 0) return sign ? -0.0 : 0.0;
    if ((se & 0x7FFFu) == 0x7FFFu) return (mant & 0x7FFFFFFFFFFFFFFFull) ? NAN : (sign ? -INFINITY : INFINITY);
    double v = ldexp((double)mant, exp - 63);
    return sign ? -v : v;
}
static inline double fpu_pop(CpuCtx* c) {
    double v = c->fpu_st[c->fpu_top];
    c->fpu_top = (uint8_t)((c->fpu_top + 1u) & 7u);
    return v;
}
static inline void fpu_set_sw_cc(CpuCtx* c, int c3, int c2, int c0) {
    c->fpu_sw = (uint16_t)((c->fpu_sw & ~0x4500u)
        | ((c3 & 1) << 14) | ((c2 & 1) << 10) | ((c0 & 1) << 8));
}
static inline void fpu_cmp(CpuCtx* c, double a, double b) {
    if (isnan(a) || isnan(b)) fpu_set_sw_cc(c, 1, 1, 1);
    else if (a > b)           fpu_set_sw_cc(c, 0, 0, 0);
    else if (a < b)           fpu_set_sw_cc(c, 0, 0, 1);
    else                      fpu_set_sw_cc(c, 1, 0, 0);
}
static inline void fpu_cmpi(CpuCtx* c, double a, double b) {
    c->of = 0; c->sf = 0; c->af = 0;
    if (isnan(a) || isnan(b)) { c->zf = 1; c->pf = 1; c->cf = 1; }
    else if (a > b)           { c->zf = 0; c->pf = 0; c->cf = 0; }
    else if (a < b)           { c->zf = 0; c->pf = 0; c->cf = 1; }
    else                      { c->zf = 1; c->pf = 0; c->cf = 0; }
}
static inline int64_t fpu_round_to_int(const CpuCtx* c, double v) {
    uint16_t rc = (c->fpu_cw >> 10) & 3u;
    switch (rc) {
        case 0: return (int64_t)nearbyint(v);
        case 1: return (int64_t)floor(v);
        case 2: return (int64_t)ceil(v);
        case 3: return (int64_t)trunc(v);
        default: return (int64_t)nearbyint(v);
    }
}
static inline double fpu_round_double(const CpuCtx* c, double v) {
    uint16_t rc = (c->fpu_cw >> 10) & 3u;
    switch (rc) {
        case 0: return nearbyint(v);
        case 1: return floor(v);
        case 2: return ceil(v);
        case 3: return trunc(v);
        default: return nearbyint(v);
    }
}
static inline int32_t sse_round_f32(const CpuCtx* c, float v) {
    uint32_t rc = (c->mxcsr >> 13) & 3u;
    switch (rc) {
        case 0: return (int32_t)nearbyintf(v);
        case 1: return (int32_t)floorf(v);
        case 2: return (int32_t)ceilf(v);
        case 3: return (int32_t)truncf(v);
        default: return (int32_t)nearbyintf(v);
    }
}
static inline int32_t sse_round_f64(const CpuCtx* c, double v) {
    uint32_t rc = (c->mxcsr >> 13) & 3u;
    switch (rc) {
        case 0: return (int32_t)nearbyint(v);
        case 1: return (int32_t)floor(v);
        case 2: return (int32_t)ceil(v);
        case 3: return (int32_t)trunc(v);
        default: return (int32_t)nearbyint(v);
    }
}

// SSE compare predicate helper
static inline uint32_t sse_cmp_f32(float a, float b, uint8_t pred) {
    bool res = false;
    switch (pred & 7) {
        case 0: res = (a == b); break;
        case 1: res = (a < b); break;
        case 2: res = (a <= b); break;
        case 3: res = (isnan(a) || isnan(b)); break;
        case 4: res = !(a == b); break;
        case 5: res = !(a < b); break;
        case 6: res = !(a <= b); break;
        case 7: res = !(isnan(a) || isnan(b)); break;
    }
    return res ? 0xFFFFFFFFu : 0u;
}
static inline uint64_t sse_cmp_f64(double a, double b, uint8_t pred) {
    bool res = false;
    switch (pred & 7) {
        case 0: res = (a == b); break;
        case 1: res = (a < b); break;
        case 2: res = (a <= b); break;
        case 3: res = (isnan(a) || isnan(b)); break;
        case 4: res = !(a == b); break;
        case 5: res = !(a < b); break;
        case 6: res = !(a <= b); break;
        case 7: res = !(isnan(a) || isnan(b)); break;
    }
    return res ? 0xFFFFFFFFFFFFFFFFull : 0ull;
}

static inline void sse_comiss(CpuCtx* c, float a, float b) {
    fpu_cmpi(c, (double)a, (double)b);
}
static inline void sse_comisd(CpuCtx* c, double a, double b) {
    fpu_cmpi(c, a, b);
}

#ifdef __cplusplus
}
#endif
