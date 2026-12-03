// Metal source for the live preview, compiled when the solver is created.
//
// Lattice Boltzmann, regularized BGK collision with a Smagorinsky eddy viscosity. Arithmetic is
// single precision; populations are stored either as 32-bit floats or, with FP16 = 1, as 16-bit
// halves (half the memory traffic, and the step is limited by memory bandwidth). Either way the
// stored value is the population minus its lattice weight (f - w, zero for fluid at rest), so the
// small departures from rest that carry the flow keep all the precision; in 16-bit storage it is
// also scaled by 2^15 to use the exponent range of a half (the "FP16S" format of Lehmann, 2022).
// Opposite and mirrored directions have the same weight, so W[q] shifts every load of direction q.
// D2Q9 for 2D cases, D3Q19 for 3D. Populations are stored structure-of-arrays (f[q * n + node])
// in two buffers that swap every step ("pull" streaming: each fluid node gathers from its
// neighbours, then collides). Boundary handling happens while pulling: when the neighbour a
// population comes from is not fluid, the node's flag says what to use instead.
//
// Velocity and density ("macro") are written on the last step of a batch, for drawing and reading
// back, and every step at nodes next to an outlet, whose rule uses the node's previous velocity.
//
// Flags: 0 fluid, 1 wall (half-way bounce-back, moving-wall term), 2 inlet (equilibrium at the
// imposed velocity and the node's own density), 3 outlet (equilibrium at density 1 and the
// node's own velocity), 4 slip (specular reflection about the boundary's normal axis), 5 inert.

enum LiveKernels {
    static let source = """
#include <metal_stdlib>
using namespace metal;

#if FP16
typedef half store_t;
#define LOADF(b, k, w) (float((b)[k]) * 3.0517578125e-5f + (w))
#define STOREF(b, k, v, w) ((b)[k] = half(((v) - (w)) * 32768.0f))
#else
typedef float store_t;
#define LOADF(b, k, w) ((b)[k] + (w))
#define STOREF(b, k, v, w) ((b)[k] = (v) - (w))
#endif

struct Params {
    uint nx, ny, nz, n;
    float tau0;
    float cs2;
    float uScale;
    uint writeMacro;    // 1 on the last step of a batch: the macroscopic values are only needed then
};

struct RenderParams {
    uint nx, ny, nz, dims;
    uint normal, slice, field, nstops;
    float vmin, vmax, ox, oy;
    float scale; uint width, height, pad;
    float4 background;
    float4 solid;
};

constant int3 C3[19] = {
    int3(0,0,0), int3(1,0,0), int3(-1,0,0), int3(0,1,0), int3(0,-1,0), int3(0,0,1), int3(0,0,-1),
    int3(1,1,0), int3(-1,-1,0), int3(1,-1,0), int3(-1,1,0), int3(1,0,1), int3(-1,0,-1),
    int3(1,0,-1), int3(-1,0,1), int3(0,1,1), int3(0,-1,-1), int3(0,1,-1), int3(0,-1,1)
};
constant float W3[19] = {
    1.0f/3.0f, 1.0f/18.0f, 1.0f/18.0f, 1.0f/18.0f, 1.0f/18.0f, 1.0f/18.0f, 1.0f/18.0f,
    1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f,
    1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f
};
constant int O3[19] = { 0, 2, 1, 4, 3, 6, 5, 8, 7, 10, 9, 12, 11, 14, 13, 16, 15, 18, 17 };
// direction with the component along axis 0, 1 or 2 negated (specular reflection)
constant int R3[3][19] = {
    { 0, 2, 1, 3, 4, 5, 6, 10, 9, 8, 7, 14, 13, 12, 11, 15, 16, 17, 18 },
    { 0, 1, 2, 4, 3, 5, 6, 9, 10, 7, 8, 11, 12, 13, 14, 18, 17, 16, 15 },
    { 0, 1, 2, 3, 4, 6, 5, 7, 8, 9, 10, 13, 14, 11, 12, 17, 18, 15, 16 }
};

constant int2 C2[9] = { int2(0,0), int2(1,0), int2(-1,0), int2(0,1), int2(0,-1), int2(1,1), int2(-1,-1), int2(1,-1), int2(-1,1) };
constant float W2[9] = { 4.0f/9.0f, 1.0f/9.0f, 1.0f/9.0f, 1.0f/9.0f, 1.0f/9.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f, 1.0f/36.0f };
constant int O2[9] = { 0, 2, 1, 4, 3, 6, 5, 8, 7 };
constant int R2[2][9] = {
    { 0, 2, 1, 3, 4, 8, 7, 6, 5 },
    { 0, 1, 2, 4, 3, 7, 8, 5, 6 }
};

inline float feq(float w, float rho, float cu, float uu) {
    return w * rho * (1.0f + 3.0f * cu + 4.5f * cu * cu - 1.5f * uu);
}

inline float smagorinskyTau(float tau0, float cs2, float Q, float rho) {
    return 0.5f * (tau0 + sqrt(tau0 * tau0 + 18.0f * 1.41421356f * cs2 * Q / rho));
}

kernel void initialize(device store_t* fa [[buffer(0)]], device store_t* fb [[buffer(1)]],
                       device const uchar* flag [[buffer(2)]], device float4* macro [[buffer(3)]],
                       constant Params& P [[buffer(4)]], constant float4& u0 [[buffer(5)]],
                       constant uint& q9 [[buffer(6)]], uint i [[thread_position_in_grid]]) {
    if (i >= P.n) return;
    bool fluid = flag[i] == 0;
    float3 u = fluid ? u0.xyz : float3(0);
    float uu = dot(u, u);
    if (q9 == 1) {
        for (int q = 0; q < 9; ++q) {
            float v = feq(W2[q], 1.0f, dot(float2(C2[q]), u.xy), uu);
            STOREF(fa, q * P.n + i, v, W2[q]); STOREF(fb, q * P.n + i, v, W2[q]);
        }
    } else {
        for (int q = 0; q < 19; ++q) {
            float v = feq(W3[q], 1.0f, dot(float3(C3[q]), u), uu);
            STOREF(fa, q * P.n + i, v, W3[q]); STOREF(fb, q * P.n + i, v, W3[q]);
        }
    }
    macro[i] = fluid ? float4(u, 1.0f) : float4(0);
}

kernel void step2(device const store_t* fin [[buffer(0)]], device store_t* fout [[buffer(1)]],
                  device const uchar* flag [[buffer(2)]], device const float4* bvel [[buffer(3)]],
                  device const uchar* naxis [[buffer(4)]], device float4* macro [[buffer(5)]],
                  constant Params& P [[buffer(6)]], device const float* sponge [[buffer(7)]],
                  uint i [[thread_position_in_grid]]) {
    if (i >= P.n) return;
    if (flag[i] != 0) return;
    int x = int(i % P.nx), y = int(i / P.nx);
    float f[9];
    bool nearOutlet = false;
    for (int q = 0; q < 9; ++q) {
        int2 s = int2(x, y) - C2[q];
        uint j = uint(s.x) + P.nx * uint(s.y);
        uchar fj = flag[j];
        if (fj == 0) {
            f[q] = LOADF(fin, q * P.n + j, W2[q]);
        } else if (fj == 2) {
            float2 ub = bvel[j].xy * P.uScale;
            f[q] = feq(W2[q], 1.0f, dot(float2(C2[q]), ub), dot(ub, ub));
        } else if (fj == 3) {
            nearOutlet = true;
            float2 u = macro[i].xy, nrm = bvel[j].xy;   // the node's velocity last step
            float un = dot(u, nrm);
            if (un < 0.0f) u -= un * nrm;      // an outlet never draws flow back in
            f[q] = feq(W2[q], 1.0f, dot(float2(C2[q]), u), dot(u, u));
        } else if (fj == 4) {
            int r = R2[naxis[j]][q];
            f[q] = LOADF(fin, ((r == q) ? O2[q] : r) * P.n + i, W2[q]);
        } else {
            float2 uw = bvel[j].xy * P.uScale;
            f[q] = LOADF(fin, O2[q] * P.n + i, W2[q]) + 6.0f * W2[q] * dot(float2(C2[q]), uw);
        }
    }
    float rho = 0.0f; float2 u = float2(0);
    for (int q = 0; q < 9; ++q) { rho += f[q]; u += f[q] * float2(C2[q]); }
    u /= rho;
    float uu = dot(u, u);
    float fe[9];
    float pxx = 0, pyy = 0, pxy = 0;
    for (int q = 0; q < 9; ++q) {
        float2 c = float2(C2[q]);
        fe[q] = feq(W2[q], rho, dot(c, u), uu);
        float d = f[q] - fe[q];
        pxx += c.x * c.x * d; pyy += c.y * c.y * d; pxy += c.x * c.y * d;
    }
    float Q = sqrt(pxx * pxx + pyy * pyy + 2.0f * pxy * pxy);
    float om = 1.0f / smagorinskyTau(P.tau0 + sponge[i], P.cs2, Q, rho);
    // regularized BGK: keep only the stress part of the non-equilibrium populations
    for (int q = 0; q < 9; ++q) {
        float2 c = float2(C2[q]);
        float fneq = 4.5f * W2[q] * ((c.x * c.x - 1.0f/3.0f) * pxx + (c.y * c.y - 1.0f/3.0f) * pyy + 2.0f * c.x * c.y * pxy);
        STOREF(fout, q * P.n + i, fe[q] + (1.0f - om) * fneq, W2[q]);
    }
    if (P.writeMacro != 0 || nearOutlet) macro[i] = float4(u, 0.0f, rho);
}

kernel void step3(device const store_t* fin [[buffer(0)]], device store_t* fout [[buffer(1)]],
                  device const uchar* flag [[buffer(2)]], device const float4* bvel [[buffer(3)]],
                  device const uchar* naxis [[buffer(4)]], device float4* macro [[buffer(5)]],
                  constant Params& P [[buffer(6)]], device const float* sponge [[buffer(7)]],
                  uint i [[thread_position_in_grid]]) {
    if (i >= P.n) return;
    if (flag[i] != 0) return;
    int x = int(i % P.nx), y = int((i / P.nx) % P.ny), z = int(i / (P.nx * P.ny));
    float f[19];
    bool nearOutlet = false;
    for (int q = 0; q < 19; ++q) {
        int3 s = int3(x, y, z) - C3[q];
        uint j = uint(s.x) + P.nx * (uint(s.y) + P.ny * uint(s.z));
        uchar fj = flag[j];
        if (fj == 0) {
            f[q] = LOADF(fin, q * P.n + j, W3[q]);
        } else if (fj == 2) {
            float3 ub = bvel[j].xyz * P.uScale;
            f[q] = feq(W3[q], 1.0f, dot(float3(C3[q]), ub), dot(ub, ub));
        } else if (fj == 3) {
            nearOutlet = true;
            float3 u = macro[i].xyz, nrm = bvel[j].xyz;   // the node's velocity last step
            float un = dot(u, nrm);
            if (un < 0.0f) u -= un * nrm;      // an outlet never draws flow back in
            f[q] = feq(W3[q], 1.0f, dot(float3(C3[q]), u), dot(u, u));
        } else if (fj == 4) {
            int r = R3[naxis[j]][q];
            f[q] = LOADF(fin, ((r == q) ? O3[q] : r) * P.n + i, W3[q]);
        } else {
            float3 uw = bvel[j].xyz * P.uScale;
            f[q] = LOADF(fin, O3[q] * P.n + i, W3[q]) + 6.0f * W3[q] * dot(float3(C3[q]), uw);
        }
    }
    float rho = 0.0f; float3 u = float3(0);
    for (int q = 0; q < 19; ++q) { rho += f[q]; u += f[q] * float3(C3[q]); }
    u /= rho;
    float uu = dot(u, u);
    float fe[19];
    float pxx = 0, pyy = 0, pzz = 0, pxy = 0, pxz = 0, pyz = 0;
    for (int q = 0; q < 19; ++q) {
        float3 c = float3(C3[q]);
        fe[q] = feq(W3[q], rho, dot(c, u), uu);
        float d = f[q] - fe[q];
        pxx += c.x * c.x * d; pyy += c.y * c.y * d; pzz += c.z * c.z * d;
        pxy += c.x * c.y * d; pxz += c.x * c.z * d; pyz += c.y * c.z * d;
    }
    float Q = sqrt(pxx * pxx + pyy * pyy + pzz * pzz + 2.0f * (pxy * pxy + pxz * pxz + pyz * pyz));
    float om = 1.0f / smagorinskyTau(P.tau0 + sponge[i], P.cs2, Q, rho);
    // regularized BGK: keep only the stress part of the non-equilibrium populations
    for (int q = 0; q < 19; ++q) {
        float3 c = float3(C3[q]);
        float fneq = 4.5f * W3[q] * ((c.x * c.x - 1.0f/3.0f) * pxx + (c.y * c.y - 1.0f/3.0f) * pyy + (c.z * c.z - 1.0f/3.0f) * pzz
                                     + 2.0f * (c.x * c.y * pxy + c.x * c.z * pxz + c.y * c.z * pyz));
        STOREF(fout, q * P.n + i, fe[q] + (1.0f - om) * fneq, W3[q]);
    }
    if (P.writeMacro != 0 || nearOutlet) macro[i] = float4(u, rho);
}

// ---- drawing a slice

inline uint nodeIndex(constant RenderParams& R, int h, int v, uint hAxis, uint vAxis) {
    int c[3] = { 0, 0, 0 };
    c[hAxis] = h; c[vAxis] = v;
    if (R.dims == 3) c[R.normal] = int(R.slice);
    return uint(c[0]) + R.nx * (uint(c[1]) + R.ny * uint(c[2]));
}

inline float axisComponent(float4 m, uint axis) { return axis == 0 ? m.x : (axis == 1 ? m.y : m.z); }

inline float nodeValue(device const float4* macro, constant RenderParams& R, int h, int v,
                       uint hAxis, uint vAxis, int nh, int nv) {
    float4 m = macro[nodeIndex(R, h, v, hAxis, vAxis)];
    if (R.field == 0) return length(m.xyz);
    if (R.field == 2) return (m.w - 1.0f) / 3.0f;
    // vorticity normal to the slice: d(u_v)/dh - d(u_h)/dv, one-sided next to walls
    int h0 = max(h - 1, 0), h1 = min(h + 1, nh - 1), v0 = max(v - 1, 0), v1 = min(v + 1, nv - 1);
    float4 a = macro[nodeIndex(R, h0, v, hAxis, vAxis)], b = macro[nodeIndex(R, h1, v, hAxis, vAxis)];
    float4 c = macro[nodeIndex(R, h, v0, hAxis, vAxis)], d = macro[nodeIndex(R, h, v1, hAxis, vAxis)];
    if (a.w == 0.0f) { a = m; h0 = h; }
    if (b.w == 0.0f) { b = m; h1 = h; }
    if (c.w == 0.0f) { c = m; v0 = v; }
    if (d.w == 0.0f) { d = m; v1 = v; }
    float dvdh = (h1 > h0) ? (axisComponent(b, vAxis) - axisComponent(a, vAxis)) / float(h1 - h0) : 0.0f;
    float dudv = (v1 > v0) ? (axisComponent(d, hAxis) - axisComponent(c, hAxis)) / float(v1 - v0) : 0.0f;
    return dvdh - dudv;
}

kernel void renderSlice(device const float4* macro [[buffer(0)]], device const float4* stops [[buffer(1)]],
                        constant RenderParams& R [[buffer(2)]], texture2d<float, access::write> out [[texture(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= R.width || gid.y >= R.height) return;
    uint hAxis = 0, vAxis = 1;
    if (R.dims == 3) {
        if (R.normal == 0) { hAxis = 1; vAxis = 2; }
        else if (R.normal == 1) { hAxis = 0; vAxis = 2; }
    }
    uint dimsN[3] = { R.nx, R.ny, R.nz };
    int nh = int(dimsN[hAxis]), nv = int(dimsN[vAxis]);
    float lx = (float(gid.x) + 0.5f - R.ox) / R.scale;
    float ly = (float(R.height - gid.y) - 0.5f - R.oy) / R.scale;
    if (lx < 0.0f || ly < 0.0f || lx > float(nh - 1) || ly > float(nv - 1)) { out.write(R.background, gid); return; }
    int i0 = min(int(lx), nh - 2), j0 = min(int(ly), nv - 2);
    float fx = lx - float(i0), fy = ly - float(j0);
    int ni = int(round(lx)), nj = int(round(ly));
    if (macro[nodeIndex(R, ni, nj, hAxis, vAxis)].w == 0.0f) { out.write(R.solid, gid); return; }
    bool allFluid = macro[nodeIndex(R, i0, j0, hAxis, vAxis)].w != 0.0f && macro[nodeIndex(R, i0 + 1, j0, hAxis, vAxis)].w != 0.0f
                 && macro[nodeIndex(R, i0, j0 + 1, hAxis, vAxis)].w != 0.0f && macro[nodeIndex(R, i0 + 1, j0 + 1, hAxis, vAxis)].w != 0.0f;
    float val;
    if (allFluid) {
        float a = nodeValue(macro, R, i0, j0, hAxis, vAxis, nh, nv), b = nodeValue(macro, R, i0 + 1, j0, hAxis, vAxis, nh, nv);
        float c = nodeValue(macro, R, i0, j0 + 1, hAxis, vAxis, nh, nv), d = nodeValue(macro, R, i0 + 1, j0 + 1, hAxis, vAxis, nh, nv);
        val = mix(mix(a, b, fx), mix(c, d, fx), fy);
    } else {
        val = nodeValue(macro, R, ni, nj, hAxis, vAxis, nh, nv);
    }
    float t = clamp((val - R.vmin) / max(R.vmax - R.vmin, 1e-20f), 0.0f, 1.0f);
    float s = t * float(R.nstops - 1);
    uint k = min(uint(s), R.nstops - 2);
    float3 rgb = mix(stops[k].xyz, stops[k + 1].xyz, s - float(k));
    out.write(float4(rgb, 1.0f), gid);
}
"""
}
