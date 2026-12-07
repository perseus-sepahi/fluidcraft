/*
    FluidCraft Metal bridge: preconditioned conjugate gradients on the Apple GPU in 32-bit.

    Whole iterations, including the multigrid V-cycle, are encoded into one command buffer: the
    scalars of the method (dot products, alpha, beta) live in a GPU buffer, so the CPU never waits
    for the GPU inside an iteration. The CPU checks convergence every few iterations.

    Copyright (C) 2026 Perseus Sepahi. GNU GPL v3 or later.
*/
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "FCMetal.h"
#include <vector>
#include <string>
#include <cstring>
#include <algorithm>
#include <cfenv>

static const char* kSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

kernel void spmv(device const int* rp [[buffer(0)]], device const int* ci [[buffer(1)]], device const float* v [[buffer(2)]],
                 device const float* d [[buffer(3)]], device const float* x [[buffer(4)]], device float* y [[buffer(5)]],
                 constant uint& n [[buffer(6)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    float s = d[i] * x[i];
    for (int k = rp[i]; k < rp[i + 1]; ++k) s += v[k] * x[ci[k]];
    y[i] = s;
}

// r = b - A x
kernel void residual(device const int* rp [[buffer(0)]], device const int* ci [[buffer(1)]], device const float* v [[buffer(2)]],
                     device const float* d [[buffer(3)]], device const float* x [[buffer(4)]], device float* r [[buffer(5)]],
                     constant uint& n [[buffer(6)]], device const float* b [[buffer(7)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    float s = d[i] * x[i];
    for (int k = rp[i]; k < rp[i + 1]; ++k) s += v[k] * x[ci[k]];
    r[i] = b[i] - s;
}

// one weighted Jacobi sweep: xo = x + w (b - A x) / d
kernel void jacobi(device const int* rp [[buffer(0)]], device const int* ci [[buffer(1)]], device const float* v [[buffer(2)]],
                   device const float* d [[buffer(3)]], device const float* x [[buffer(4)]], device float* xo [[buffer(5)]],
                   constant uint& n [[buffer(6)]], device const float* b [[buffer(7)]], constant float& w [[buffer(8)]],
                   uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    float s = d[i] * x[i];
    for (int k = rp[i]; k < rp[i + 1]; ++k) s += v[k] * x[ci[k]];
    xo[i] = x[i] + w * (b[i] - s) / d[i];
}

// the first sweep from x = 0: xo = w b / d
kernel void jacobi0(device const float* d [[buffer(3)]], device float* xo [[buffer(5)]], constant uint& n [[buffer(6)]],
                    device const float* b [[buffer(7)]], constant float& w [[buffer(8)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    xo[i] = w * b[i] / d[i];
}

// coarse right-hand side: the sum of the residuals of a coarse cell's fine cells
kernel void restrict_sum(device const int* cp [[buffer(0)]], device const int* ch [[buffer(1)]], device const float* r [[buffer(2)]],
                         device float* bc [[buffer(3)]], constant uint& nc [[buffer(4)]], uint I [[thread_position_in_grid]]) {
    if (I >= nc) return;
    float s = 0;
    for (int k = cp[I]; k < cp[I + 1]; ++k) s += r[ch[k]];
    bc[I] = s;
}

// fine correction: each fine cell takes its coarse cell's correction
kernel void prolong(device const int* parent [[buffer(0)]], device const float* xc [[buffer(1)]], device float* x [[buffer(2)]],
                    constant uint& n [[buffer(3)]], constant float& c [[buffer(4)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    x[i] += c * xc[parent[i]];
}

kernel void copyv(device const float* a [[buffer(0)]], device float* b [[buffer(1)]], constant uint& n [[buffer(2)]],
                  uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    b[i] = a[i];
}

kernel void zerov(device float* a [[buffer(0)]], constant uint& n [[buffer(1)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    a[i] = 0;
}

// partial sums of a*b (mode 0) or |a| (mode 1), one per threadgroup, grid-stride
kernel void reduce_partial(device const float* a [[buffer(0)]], device const float* b [[buffer(1)]], device float* partial [[buffer(2)]],
                           constant uint& n [[buffer(3)]], constant uint& mode [[buffer(4)]],
                           uint gid [[thread_position_in_grid]], uint tid [[thread_position_in_threadgroup]],
                           uint tg [[threadgroup_position_in_grid]], uint gsize [[threads_per_grid]]) {
    threadgroup float sh[256];
    float s = 0;
    for (uint i = gid; i < n; i += gsize) s += mode == 0 ? a[i] * b[i] : fabs(a[i]);
    sh[tid] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint w = 128; w > 0; w >>= 1) {
        if (tid < w) sh[tid] += sh[tid + w];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) partial[tg] = sh[0];
}

kernel void reduce_final(device const float* partial [[buffer(0)]], constant uint& np [[buffer(1)]], device float* S [[buffer(2)]],
                         constant uint& slot [[buffer(3)]], uint tid [[thread_position_in_threadgroup]]) {
    threadgroup float sh[256];
    float s = 0;
    for (uint i = tid; i < np; i += 256) s += partial[i];
    sh[tid] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint w = 128; w > 0; w >>= 1) {
        if (tid < w) sh[tid] += sh[tid + w];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) S[slot] = sh[0];
}

// S: 0 rz, 1 rz of the previous iteration, 2 pAp, 5 sum|r|, 6 sum|b|
kernel void cg_p(device const float* z [[buffer(0)]], device float* p [[buffer(1)]], device const float* S [[buffer(2)]],
                 constant uint& n [[buffer(3)]], constant uint& first [[buffer(4)]], uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    float beta = (first != 0 || S[1] == 0) ? 0.0f : S[0] / S[1];
    p[i] = z[i] + beta * p[i];
}

kernel void cg_xr(device const float* p [[buffer(0)]], device const float* Ap [[buffer(1)]], device float* x [[buffer(2)]],
                  device float* r [[buffer(3)]], device const float* S [[buffer(4)]], constant uint& n [[buffer(5)]],
                  uint i [[thread_position_in_grid]]) {
    if (i >= n) return;
    float alpha = S[2] == 0 ? 0.0f : S[0] / S[2];
    x[i] += alpha * p[i];
    r[i] -= alpha * Ap[i];
}

kernel void cg_shift(device float* S [[buffer(0)]], device float* hist [[buffer(1)]], constant uint& k [[buffer(2)]],
                     uint i [[thread_position_in_grid]]) {
    if (i != 0) return;
    S[1] = S[0];
    hist[k] = S[5];
}
)METAL";

namespace {

// OpenFOAM traps floating-point exceptions (FOAM_SIGFPE); Apple's GPU driver does arithmetic that
// would trip them (on Apple silicon a trap arrives as SIGILL). Traps are off inside every call
// into Metal and OpenFOAM's settings are restored on the way out.
struct FPGuard {
    std::fenv_t saved;
    FPGuard() { std::fegetenv(&saved); std::fesetenv(FE_DFL_ENV); }
    ~FPGuard() { std::feclearexcept(FE_ALL_EXCEPT); std::fesetenv(&saved); }
};

struct Ctx {
    id<MTLDevice> dev = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLComputePipelineState> spmv, residual, jacobi, jacobi0, restrictSum, prolong, copyv, zerov, reducePartial, reduceFinal, cgP, cgXR, cgShift;
    std::string error;
};

Ctx* context() {
    static Ctx* c = nullptr;
    static bool tried = false;
    if (tried) return c;
    tried = true;
    Ctx* x = new Ctx();
    @autoreleasepool {
        x->dev = MTLCreateSystemDefaultDevice();
        if (!x->dev) { x->error = "no Metal GPU"; c = x; return c; }
        NSError* e = nil;
        MTLCompileOptions* opt = [MTLCompileOptions new];
        id<MTLLibrary> lib = [x->dev newLibraryWithSource:[NSString stringWithUTF8String:kSource] options:opt error:&e];
        if (!lib) { x->error = std::string("Metal compile: ") + (e ? e.localizedDescription.UTF8String : "?"); x->dev = nil; c = x; return c; }
        auto make = [&](const char* name) -> id<MTLComputePipelineState> {
            id<MTLFunction> f = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
            NSError* pe = nil;
            id<MTLComputePipelineState> p = f ? [x->dev newComputePipelineStateWithFunction:f error:&pe] : nil;
            if (!p && x->error.empty()) x->error = std::string("pipeline ") + name;
            return p;
        };
        x->spmv = make("spmv"); x->residual = make("residual"); x->jacobi = make("jacobi"); x->jacobi0 = make("jacobi0");
        x->restrictSum = make("restrict_sum"); x->prolong = make("prolong"); x->copyv = make("copyv"); x->zerov = make("zerov");
        x->reducePartial = make("reduce_partial"); x->reduceFinal = make("reduce_final");
        x->cgP = make("cg_p"); x->cgXR = make("cg_xr"); x->cgShift = make("cg_shift");
        x->queue = [x->dev newCommandQueue];
        if (!x->error.empty()) x->dev = nil;
    }
    c = x;
    return c;
}

void setErr(char* err, int n, const std::string& s) {
    if (err && n > 0) { std::strncpy(err, s.c_str(), n - 1); err[n - 1] = 0; }
}

}  // namespace

struct Level {
    uint32_t n = 0, nnz = 0;
    id<MTLBuffer> rp, ci, v, d;            // matrix
    id<MTLBuffer> b, x, t, r;              // V-cycle work
    id<MTLBuffer> parent;                  // this level -> next level (not on the coarsest)
    id<MTLBuffer> childPtr, child;         // previous level's cells of each cell (levels > 0)
};

struct FCMetalHierarchy {
    std::vector<Level> L;
    id<MTLBuffer> rB, xB, rCG, zCG, pCG, ApCG, S, partial, hist;
    uint32_t nPartials = 1;
};

extern "C" int fcm_available(char* err, int errLen) {
    FPGuard fp;
    Ctx* c = context();
    if (!c->dev) { setErr(err, errLen, c->error); return 0; }
    return 1;
}

extern "C" FCMetalHierarchy* fcm_hierarchy_create(int nLevels, const int* nCells, const int* const* rowPtr, const int* const* cols,
                                                  const int* const* parent, char* err, int errLen) {
    FPGuard fp;
    Ctx* c = context();
    if (!c->dev) { setErr(err, errLen, c->error); return nullptr; }
    @autoreleasepool {
        auto h = new FCMetalHierarchy();
        auto buf = [&](size_t bytes, const void* src) -> id<MTLBuffer> {
            bytes = std::max<size_t>(bytes, 16);
            return src ? [c->dev newBufferWithBytes:src length:bytes options:MTLResourceStorageModeShared]
                       : [c->dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        };
        h->L.resize(nLevels);
        for (int l = 0; l < nLevels; ++l) {
            Level& v = h->L[l];
            v.n = nCells[l];
            v.nnz = rowPtr[l][v.n];
            v.rp = buf(sizeof(int) * (v.n + 1), rowPtr[l]);
            v.ci = buf(sizeof(int) * v.nnz, cols[l]);
            v.v = buf(sizeof(float) * v.nnz, nullptr);
            v.d = buf(sizeof(float) * v.n, nullptr);
            v.b = buf(sizeof(float) * v.n, nullptr);
            v.x = buf(sizeof(float) * v.n, nullptr);
            v.t = buf(sizeof(float) * v.n, nullptr);
            v.r = buf(sizeof(float) * v.n, nullptr);
            if (l + 1 < nLevels) v.parent = buf(sizeof(int) * v.n, parent[l]);
            if (!v.rp || !v.ci || !v.v || !v.d) { setErr(err, errLen, "out of GPU memory"); delete h; return nullptr; }
        }
        // restriction lists: the fine cells of each coarse cell
        for (int l = 1; l < nLevels; ++l) {
            const int nf = nCells[l - 1], nc = nCells[l];
            std::vector<int> cp(nc + 1, 0), ch(nf);
            for (int i = 0; i < nf; ++i) {
                int p = parent[l - 1][i];
                if (p < 0 || p >= nc) { setErr(err, errLen, "bad restriction addressing"); delete h; return nullptr; }
                cp[p + 1]++;
            }
            for (int I = 0; I < nc; ++I) cp[I + 1] += cp[I];
            std::vector<int> fill(cp.begin(), cp.end() - 1);
            for (int i = 0; i < nf; ++i) ch[fill[parent[l - 1][i]]++] = i;
            h->L[l].childPtr = buf(sizeof(int) * (nc + 1), cp.data());
            h->L[l].child = buf(sizeof(int) * nf, ch.data());
        }
        const uint32_t n0 = nCells[0];
        h->rB = buf(sizeof(float) * n0, nullptr); h->xB = buf(sizeof(float) * n0, nullptr);
        h->rCG = buf(sizeof(float) * n0, nullptr); h->zCG = buf(sizeof(float) * n0, nullptr);
        h->pCG = buf(sizeof(float) * n0, nullptr); h->ApCG = buf(sizeof(float) * n0, nullptr);
        h->nPartials = std::min<uint32_t>(1024, std::max<uint32_t>(1, (n0 + 255) / 256));
        h->partial = buf(sizeof(float) * h->nPartials, nullptr);
        h->S = buf(sizeof(float) * 16, nullptr);
        h->hist = buf(sizeof(float) * 4096, nullptr);
        return h;
    }
}

extern "C" void fcm_hierarchy_free(FCMetalHierarchy* h) { delete h; }
extern "C" float* fcm_diag(FCMetalHierarchy* h, int l) { return static_cast<float*>(h->L[l].d.contents); }
extern "C" float* fcm_offdiag(FCMetalHierarchy* h, int l) { return static_cast<float*>(h->L[l].v.contents); }

namespace {

struct Encoder {
    Ctx* c;
    FCMetalHierarchy* h;
    id<MTLComputeCommandEncoder> e;
    int sweeps = 2;
    float omega = 0.8f;
    float correction = 1.0f;

    void dispatch(id<MTLComputePipelineState> p, uint32_t n) {
        [e setComputePipelineState:p];
        NSUInteger w = std::min<NSUInteger>(256, p.maxTotalThreadsPerThreadgroup);
        [e dispatchThreads:MTLSizeMake(std::max<uint32_t>(n, 1), 1, 1) threadsPerThreadgroup:MTLSizeMake(w, 1, 1)];
    }
    void bindMatrix(const Level& v) {
        [e setBuffer:v.rp offset:0 atIndex:0]; [e setBuffer:v.ci offset:0 atIndex:1];
        [e setBuffer:v.v offset:0 atIndex:2]; [e setBuffer:v.d offset:0 atIndex:3];
        [e setBytes:&v.n length:4 atIndex:6];
    }
    // out = w b / d
    void jacobiZero(const Level& v, id<MTLBuffer> b, id<MTLBuffer> out, float w) {
        bindMatrix(v);
        [e setBuffer:out offset:0 atIndex:5]; [e setBuffer:b offset:0 atIndex:7]; [e setBytes:&w length:4 atIndex:8];
        dispatch(c->jacobi0, v.n);
    }
    void jacobiSweep(const Level& v, id<MTLBuffer> b, id<MTLBuffer> x, id<MTLBuffer> out) {
        bindMatrix(v);
        [e setBuffer:x offset:0 atIndex:4]; [e setBuffer:out offset:0 atIndex:5]; [e setBuffer:b offset:0 atIndex:7];
        [e setBytes:&omega length:4 atIndex:8];
        dispatch(c->jacobi, v.n);
    }
    void residualOf(const Level& v, id<MTLBuffer> b, id<MTLBuffer> x, id<MTLBuffer> r) {
        bindMatrix(v);
        [e setBuffer:x offset:0 atIndex:4]; [e setBuffer:r offset:0 atIndex:5]; [e setBuffer:b offset:0 atIndex:7];
        dispatch(c->residual, v.n);
    }
    void copy(id<MTLBuffer> a, id<MTLBuffer> b, uint32_t n) {
        [e setBuffer:a offset:0 atIndex:0]; [e setBuffer:b offset:0 atIndex:1]; [e setBytes:&n length:4 atIndex:2];
        dispatch(c->copyv, n);
    }
    // Smooth A x = b with `count` sweeps; the result ends in `x` (t is scratch). From zero if fromZero.
    void smooth(const Level& v, id<MTLBuffer> b, id<MTLBuffer> x, id<MTLBuffer> t, int count, bool fromZero) {
        id<MTLBuffer> cur = x, other = t;
        int k = 0;
        if (fromZero) { jacobiZero(v, b, cur, omega); k = 1; }
        for (; k < count; ++k) { jacobiSweep(v, b, cur, other); std::swap(cur, other); }
        if (cur != x) copy(cur, x, v.n);
    }
    // V-cycle on level l: x_l ≈ A_l^-1 b_l
    void vcycle(int l, id<MTLBuffer> b, id<MTLBuffer> x) {
        Level& v = h->L[l];
        const int last = int(h->L.size()) - 1;
        if (l == last) {
            int coarse = std::min<int>(40, std::max<int>(4, 2 * int(v.n)));
            smooth(v, b, x, v.t, coarse, true);
            return;
        }
        smooth(v, b, x, v.t, sweeps, true);
        residualOf(v, b, x, v.r);
        Level& c1 = h->L[l + 1];
        [e setBuffer:c1.childPtr offset:0 atIndex:0]; [e setBuffer:c1.child offset:0 atIndex:1];
        [e setBuffer:v.r offset:0 atIndex:2]; [e setBuffer:c1.b offset:0 atIndex:3]; [e setBytes:&c1.n length:4 atIndex:4];
        dispatch(c->restrictSum, c1.n);
        vcycle(l + 1, c1.b, c1.x);
        [e setBuffer:v.parent offset:0 atIndex:0]; [e setBuffer:c1.x offset:0 atIndex:1]; [e setBuffer:x offset:0 atIndex:2];
        [e setBytes:&v.n length:4 atIndex:3]; [e setBytes:&correction length:4 atIndex:4];
        dispatch(c->prolong, v.n);
        smooth(v, b, x, v.t, sweeps, false);
    }
    void reduce(id<MTLBuffer> a, id<MTLBuffer> b, uint32_t n, uint32_t mode, uint32_t slot) {
        [e setComputePipelineState:c->reducePartial];
        [e setBuffer:a offset:0 atIndex:0]; [e setBuffer:(b ? b : a) offset:0 atIndex:1]; [e setBuffer:h->partial offset:0 atIndex:2];
        [e setBytes:&n length:4 atIndex:3]; [e setBytes:&mode length:4 atIndex:4];
        [e dispatchThreadgroups:MTLSizeMake(h->nPartials, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [e setComputePipelineState:c->reduceFinal];
        [e setBuffer:h->partial offset:0 atIndex:0]; [e setBytes:&h->nPartials length:4 atIndex:1];
        [e setBuffer:h->S offset:0 atIndex:2]; [e setBytes:&slot length:4 atIndex:3];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    }
};

}  // namespace

extern "C" int fcm_solve(FCMetalHierarchy* h, const float* b, float* x, float relTol, int maxIter, int precond, int sweeps,
                         float omega, float correction, int guess, int* iterations, float* relResidual, char* err, int errLen) {
    FPGuard fp;
    Ctx* c = context();
    if (!c->dev || !h || h->L.empty()) { setErr(err, errLen, c->error.empty() ? "no hierarchy" : c->error); return 1; }
    @autoreleasepool {
        const Level& L0 = h->L[0];
        const uint32_t n = L0.n;
        std::memcpy(h->rCG.contents, b, sizeof(float) * n);
        std::memset(h->xB.contents, 0, sizeof(float) * n);
        maxIter = std::max(1, std::min(maxIter, 4000));
        float* S = static_cast<float*>(h->S.contents);
        float* hist = static_cast<float*>(h->hist.contents);
        // first check where the previous solve converged, then every few iterations
        int done = 0, block = guess > 1 ? guess - 1 : 4;
        const int step = std::max(2, std::min(8, guess / 4));
        float l1b = 0;
        bool converged = false;
        while (done < maxIter && !converged) {
            int k = std::min(block, maxIter - done);
            id<MTLCommandBuffer> cb = [c->queue commandBuffer];
            Encoder enc{c, h, [cb computeCommandEncoder], std::max(1, sweeps), omega, correction};
            if (done == 0) enc.reduce(h->rCG, nil, n, 1, 6);
            for (int it = 0; it < k; ++it) {
                // z = M^-1 r
                if (precond == 1 && h->L.size() > 1) enc.vcycle(0, h->rCG, h->zCG);
                else enc.jacobiZero(L0, h->rCG, h->zCG, 1.0f);
                enc.reduce(h->rCG, h->zCG, n, 0, 0);
                uint32_t first = (done + it == 0) ? 1 : 0;
                [enc.e setBuffer:h->zCG offset:0 atIndex:0]; [enc.e setBuffer:h->pCG offset:0 atIndex:1];
                [enc.e setBuffer:h->S offset:0 atIndex:2]; [enc.e setBytes:&n length:4 atIndex:3]; [enc.e setBytes:&first length:4 atIndex:4];
                enc.dispatch(c->cgP, n);
                enc.bindMatrix(L0);
                [enc.e setBuffer:h->pCG offset:0 atIndex:4]; [enc.e setBuffer:h->ApCG offset:0 atIndex:5];
                enc.dispatch(c->spmv, n);
                enc.reduce(h->pCG, h->ApCG, n, 0, 2);
                [enc.e setBuffer:h->pCG offset:0 atIndex:0]; [enc.e setBuffer:h->ApCG offset:0 atIndex:1];
                [enc.e setBuffer:h->xB offset:0 atIndex:2]; [enc.e setBuffer:h->rCG offset:0 atIndex:3];
                [enc.e setBuffer:h->S offset:0 atIndex:4]; [enc.e setBytes:&n length:4 atIndex:5];
                enc.dispatch(c->cgXR, n);
                enc.reduce(h->rCG, nil, n, 1, 5);
                uint32_t slot = uint32_t(done + it);
                [enc.e setBuffer:h->S offset:0 atIndex:0]; [enc.e setBuffer:h->hist offset:0 atIndex:1]; [enc.e setBytes:&slot length:4 atIndex:2];
                enc.dispatch(c->cgShift, 1);
            }
            [enc.e endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status == MTLCommandBufferStatusError) { setErr(err, errLen, "GPU command buffer failed"); return 2; }
            l1b = S[6];
            for (int it = 0; it < k; ++it) {
                float rel = l1b > 0 ? hist[done + it] / l1b : 0;
                if (!(rel == rel)) { setErr(err, errLen, "the GPU solve diverged (NaN)"); return 3; }
                if (rel <= relTol) { converged = true; *iterations = done + it + 1; *relResidual = rel; break; }
            }
            done += k;
            if (!converged) { *iterations = done; *relResidual = l1b > 0 ? hist[done - 1] / l1b : 0; }
            if (getenv("FCMETAL_DEBUG")) fprintf(stderr, "fcm: block %d iterations, GPU %.2f ms\n", k, (cb.GPUEndTime - cb.GPUStartTime) * 1e3);
            block = guess > 1 ? step : std::min(block * 2, 32);
        }
        std::memcpy(x, h->xB.contents, sizeof(float) * n);
    }
    return 0;
}
