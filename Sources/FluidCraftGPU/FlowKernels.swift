/// The Metal kernels of the GPU flow solver: the operators of `FlowCPU`, in 32-bit, each written
/// as a gather (a thread writes only its own cell or face), so no two threads write one value.
///
/// The same kernels run in two ways. In the full mode they act on the flow itself. In the
/// correction mode they act on a small correction e to a state the CPU holds in double: the
/// boundary values are zero, `srcU` and `srcC` carry the double-precision residuals of that state,
/// and (flag 8) the momentum kernel adds the change of the convected momentum that comes from
/// the change of the face fluxes, so that the iteration is SIMPLE itself written for e.
enum FlowKernels {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        uint nCells, nInternal, nFaces; int refCell;
        float nu, alphaU, alphaP, pTol2;
        uint flags, k, n, slot;
    };
    // flags: 1 linear-upwind, 2 write the residual, 4 SIMPLEC, 8 correction mode,
    // 16 non-orthogonal correction of the diffusion, 32 limited velocity gradient.
    // Boundary types: 0 inlet, 1 outlet, 2 slip, 4 wall; (type & 3) == 0 is a fixed velocity.
    struct FaceGeom { packed_float3 sf; float g; packed_float3 dP; float w; packed_float3 dN; float magSf; };
    struct Grad3 { packed_float3 x; packed_float3 y; packed_float3 z; };

    // Green–Gauss gradient of a cell scalar; boundary faces of type P.slot take `fixed`'s value
    // (1: the outlets' pressure; 0: the inlets' k or ω), the others the cell's.
    kernel void grad_p(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                       device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const float* vol [[buffer(5)]],
                       device const int* bcType [[buffer(6)]], device const float* bcP [[buffer(7)]],
                       device const float* p [[buffer(8)]], device packed_float3* gp [[buffer(9)]],
                       uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float pC = p[c];
        float3 g = float3(0.0f);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            int o = cn[e];
            float pf;
            if (o >= 0) { float wP = s > 0.0f ? fg[f].w : 1.0f - fg[f].w; pf = wP * pC + (1.0f - wP) * p[o]; }
            else { int b = f - int(P.nInternal); pf = bcType[b] == int(P.slot) ? bcP[b] : pC; }
            g += (s * pf) * float3(fg[f].sf);
        }
        gp[c] = g / vol[c];
    }

    // Green–Gauss gradient of the velocity. With flag 32 each row is scaled so that it predicts
    // no face value beyond the values around the cell (OpenFOAM's cellLimited); the factors go to
    // `lim`, or in the correction mode are taken from it (the limiter of the flow being corrected).
    kernel void grad_u(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                       device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const float* vol [[buffer(5)]],
                       device const int* bcType [[buffer(6)]], device const packed_float3* bcU [[buffer(7)]],
                       device const packed_float3* U [[buffer(8)]], device Grad3* gU [[buffer(9)]], device packed_float3* lim [[buffer(10)]],
                       uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float3 u = float3(U[c]);
        float3 gx = float3(0.0f), gy = float3(0.0f), gz = float3(0.0f);
        float3 hi = u, lo = u;
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            int o = cn[e];
            float3 sf = float3(fg[f].sf);
            float3 uf = u;
            if (o >= 0) {
                float wP = s > 0.0f ? fg[f].w : 1.0f - fg[f].w;
                float3 uo = float3(U[o]);
                uf = wP * u + (1.0f - wP) * uo;
                hi = max(hi, uo); lo = min(lo, uo);
            } else {
                int b = f - int(P.nInternal);
                if ((bcType[b] & 3) == 0) uf = float3(bcU[b]);
                else if (bcType[b] == 2) { float3 n = sf / fg[f].magSf; uf = u - dot(u, n) * n; }
                hi = max(hi, uf); lo = min(lo, uf);
            }
            float3 ss = s * sf;
            gx += uf.x * ss; gy += uf.y * ss; gz += uf.z * ss;
        }
        float v = 1.0f / vol[c];
        gx *= v; gy *= v; gz *= v;
        if ((P.flags & 32u) != 0u) {
            float3 l = float3(1.0f);
            if ((P.flags & 8u) != 0u) l = float3(lim[c]);
            else {
                float3 up = hi - u, dn = lo - u;
                for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
                    int f = cf[e];
                    float3 d = f < 0 ? float3(fg[~f].dN) : float3(fg[f].dP);
                    float3 ex = float3(dot(gx, d), dot(gy, d), dot(gz, d));
                    if (ex.x > up.x + 1e-30f) l.x = min(l.x, up.x / ex.x); else if (ex.x < dn.x - 1e-30f) l.x = min(l.x, dn.x / ex.x);
                    if (ex.y > up.y + 1e-30f) l.y = min(l.y, up.y / ex.y); else if (ex.y < dn.y - 1e-30f) l.y = min(l.y, dn.y / ex.y);
                    if (ex.z > up.z + 1e-30f) l.z = min(l.z, up.z / ex.z); else if (ex.z < dn.z - 1e-30f) l.z = min(l.z, dn.z / ex.z);
                }
                lim[c] = l;
            }
            gx *= l.x; gy *= l.y; gz *= l.z;
        }
        gU[c].x = gx; gU[c].y = gy; gU[c].z = gz;
    }

    kernel void momentum(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                         device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const float* vol [[buffer(5)]],
                         device const int* bcType [[buffer(6)]], device const packed_float3* bcU [[buffer(7)]],
                         device const packed_float3* Uin [[buffer(8)]], device const packed_float3* Uold [[buffer(9)]],
                         device const float* phi [[buffer(10)]], device const packed_float3* gp [[buffer(11)]],
                         device const Grad3* gU [[buffer(12)]], device const packed_float3* srcU [[buffer(13)]],
                         device packed_float3* Uout [[buffer(14)]], device float* aPout [[buffer(15)]], device float* rAU [[buffer(16)]],
                         device packed_float3* resU [[buffer(17)]],
                         device const float* dphi [[buffer(18)]], device const packed_float3* Ubase [[buffer(19)]],
                         device const Grad3* gUbase [[buffer(20)]],
                         device float* aNout [[buffer(21)]], device packed_float3* Eout [[buffer(22)]], device float* rAUc [[buffer(23)]],
                         device const float* nuEff [[buffer(24)]], device const float* nuEffB [[buffer(25)]],
                         device packed_float3* aD [[buffer(26)]],
                         uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        bool lu = (P.flags & 1u) != 0u, corr = (P.flags & 8u) != 0u;
        float3 u = float3(Uin[c]);
        float aP = 0.0f, sumN = 0.0f;
        float3 H = float3(0.0f), E = float3(0.0f), slip = float3(0.0f);
        Grad3 a = gU[c];
        float3 ax = float3(a.x), ay = float3(a.y), az = float3(a.z);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            int o = cn[e];
            FaceGeom G = fg[f];
            float3 sf = float3(G.sf);
            float F = s * phi[f];
            if (o >= 0) {
                float wP = s > 0.0f ? G.w : 1.0f - G.w, wN = 1.0f - wP;
                float nuf = wP * nuEff[c] + wN * nuEff[o];
                // convection in the bounded form Σ F (Uf − U): aP is the sum of the neighbours' coefficients
                float aN = nuf * G.g + max(-F, 0.0f);
                aNout[e] = aN;
                aP += aN; sumN += aN;
                H += aN * float3(Uin[o]);
                int up = F > 0.0f ? int(c) : o;
                float3 d = ((F > 0.0f) == (s > 0.0f)) ? float3(G.dP) : float3(G.dN);
                if (lu) {
                    Grad3 q = gU[up];
                    E -= F * float3(dot(float3(q.x), d), dot(float3(q.y), d), dot(float3(q.z), d));
                }
                if (corr) {
                    // the change of the flux carries the base flow's face value less its cell value
                    float3 ub = float3(Ubase[up]);
                    if (lu) { Grad3 q = gUbase[up]; ub += float3(dot(float3(q.x), d), dot(float3(q.y), d), dot(float3(q.z), d)); }
                    E -= (s * dphi[f]) * (ub - float3(Ubase[c]));
                }
                Grad3 n = gU[o];
                float3 fx = wP * ax + wN * float3(n.x), fy = wP * ay + wN * float3(n.y), fz = wP * az + wN * float3(n.z);
                float t = s * nuf;
                if ((P.flags & 16u) != 0u) {
                    float3 k = sf - G.g * (float3(G.dP) - float3(G.dN));
                    E += t * float3(dot(fx, k), dot(fy, k), dot(fz, k));
                }
                // ν dev2((∇U)ᵀ)·Sf: the transposed gradient less two thirds of its trace
                float tr = (2.0f / 3.0f) * (fx.x + fy.y + fz.z);
                E += t * (float3(fx.x * sf.x + fy.x * sf.y + fz.x * sf.z, fx.y * sf.x + fy.y * sf.y + fz.y * sf.z,
                                 fx.z * sf.x + fy.z * sf.y + fz.z * sf.z) - tr * sf);
            } else {
                aNout[e] = 0.0f;
                int b = f - int(P.nInternal);
                int t = bcType[b];
                float nub = nuEffB[b];
                if ((t & 3) == 0) {
                    float cN = nub * G.g + max(-F, 0.0f);
                    aP += cN;
                    E += cN * float3(bcU[b]);
                } else if (t == 1) {
                    aP += max(-F, 0.0f);
                } else {
                    // a slip plane damps the velocity normal to it: each component's own share goes
                    // on its diagonal (left explicit it lets a checkerboard grow)
                    float3 n = sf / G.magSf;
                    float dif = nub * G.g;
                    slip += dif * n * n;
                    E -= dif * n * (dot(u, n) - n * u);
                }
                float tr = (2.0f / 3.0f) * (ax.x + ay.y + az.z);
                E += nub * (float3(ax.x * sf.x + ay.x * sf.y + az.x * sf.z, ax.y * sf.x + ay.y * sf.y + az.y * sf.z,
                                   ax.z * sf.x + ay.z * sf.y + az.z * sf.z) - tr * sf);
            }
        }
        aP = max(aP, 1e-30f);
        float V = vol[c];
        E += float3(srcU[c]) - V * float3(gp[c]);
        Eout[c] = E;
        float3 r = H + E;
        float3 diag = float3(aP) + slip;
        aD[c] = diag;
        if ((P.flags & 2u) != 0u) resU[c] = r - diag * u;
        Uout[c] = P.alphaU * r / diag + (1.0f - P.alphaU) * float3(Uold[c]);
        aPout[c] = aP;
        rAU[c] = V * P.alphaU / aP;
        rAUc[c] = (P.flags & 4u) != 0u ? V / (aP / P.alphaU - sumN) : V * P.alphaU / aP;
    }

    // a further Jacobi sweep of the momentum equation built by `momentum`
    kernel void momentum_sweep(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cn [[buffer(2)]],
                               device const float* aN [[buffer(3)]], device const packed_float3* aD [[buffer(4)]],
                               device const packed_float3* E [[buffer(5)]], device const packed_float3* Uin [[buffer(6)]],
                               device const packed_float3* Uold [[buffer(7)]], device packed_float3* Uout [[buffer(8)]],
                               uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float3 H = float3(E[c]);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int o = cn[e];
            if (o >= 0) H += aN[e] * float3(Uin[o]);
        }
        Uout[c] = P.alphaU * H / float3(aD[c]) + (1.0f - P.alphaU) * float3(Uold[c]);
    }

    kernel void flux(constant Params& P [[buffer(0)]], device const int* owner [[buffer(1)]], device const int* neigh [[buffer(2)]],
                     device const FaceGeom* fg [[buffer(3)]], device const int* bcType [[buffer(4)]],
                     device const packed_float3* bcU [[buffer(5)]], device const float* bcP [[buffer(6)]],
                     device const packed_float3* U [[buffer(7)]], device const float* p [[buffer(8)]],
                     device const packed_float3* gp [[buffer(9)]], device const float* rAU [[buffer(10)]],
                     device float* phi [[buffer(11)]], device float* Dp [[buffer(12)]], device const float* phi0 [[buffer(13)]],
                     device const float* rAUc [[buffer(14)]],
                     uint f [[thread_position_in_grid]]) {
        if (f >= P.nFaces) return;
        // phi0: in the correction mode, the base state's own Rhie–Chow flux minus its coefficient flux
        FaceGeom G = fg[f];
        float3 sf = float3(G.sf);
        int o = owner[f];
        if (f < P.nInternal) {
            int n = neigh[f];
            float w = G.w, wN = 1.0f - G.w;
            float coef = (w * rAU[o] + wN * rAU[n]) * G.g;
            float3 uf = w * float3(U[o]) + wN * float3(U[n]);
            float3 gf = w * float3(gp[o]) + wN * float3(gp[n]);
            phi[f] = phi0[f] + dot(uf, sf) - coef * ((p[n] - p[o]) - dot(float3(G.dP) - float3(G.dN), gf));
            Dp[f] = (w * rAUc[o] + wN * rAUc[n]) * G.g;
        } else {
            int b = int(f) - int(P.nInternal);
            int t = bcType[b];
            if ((t & 3) == 0) { phi[f] = phi0[f] + dot(float3(bcU[b]), sf); Dp[f] = 0.0f; }
            else if (t == 1) {
                float coef = rAU[o] * G.g;
                phi[f] = phi0[f] + dot(float3(U[o]), sf) - coef * ((bcP[b] - p[o]) - dot(float3(G.dP), float3(gp[o])));
                Dp[f] = rAUc[o] * G.g;
            } else { phi[f] = phi0[f]; Dp[f] = 0.0f; }
        }
    }

    // b = srcC − (net flux out), the matrix diagonal and the part of it that couples to no other
    // cell, and the start of conjugate gradients from x = 0
    kernel void cg_start(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                         device const float* phi [[buffer(3)]], device const float* Dp [[buffer(4)]], device const float* srcC [[buffer(5)]],
                         device float* b [[buffer(6)]], device float* diag [[buffer(7)]], device float* x [[buffer(8)]],
                         device float* r [[buffer(9)]], device const int* cn [[buffer(10)]], device float* ext [[buffer(11)]],
                         uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float sum = 0.0f, dg = 0.0f, inner = 0.0f;
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            sum += s * phi[f]; dg += Dp[f];
            if (cn[e] >= 0) inner += Dp[f];
        }
        if (int(c) == P.refCell) dg *= 2.0f;
        dg = max(dg, 1e-30f);
        float rhs = srcC[c] - sum;
        b[c] = rhs; diag[c] = dg; ext[c] = dg - inner; x[c] = 0.0f; r[c] = rhs;
    }

    // q = A d on any level (P.n cells): diag·d − Σ coef·d(other)
    kernel void spmv(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                     device const int* cn [[buffer(3)]], device const float* Dp [[buffer(4)]], device const float* diag [[buffer(5)]],
                     device const float* d [[buffer(6)]], device float* q [[buffer(7)]],
                     uint c [[thread_position_in_grid]]) {
        if (c >= P.n) return;
        float s = diag[c] * d[c];
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int o = cn[e];
            if (o < 0) continue;
            int f = cf[e];
            s -= Dp[f < 0 ? ~f : f] * d[o];
        }
        q[c] = s;
    }

    // partial sums of a·b over pieces of 256
    kernel void sum_partial(constant Params& P [[buffer(0)]], device const float* a [[buffer(1)]], device const float* b [[buffer(2)]],
                            device float* partial [[buffer(3)]], uint j [[thread_position_in_grid]]) {
        uint begin = j * 256u;
        if (begin >= P.nCells) return;
        uint end = min(begin + 256u, P.nCells);
        float s = 0.0f;
        for (uint i = begin; i < end; i++) s += a[i] * b[i];
        partial[j] = s;
    }

    // S[slot] = the sum of the partial sums; with flag 512 also S[2] (the starting value)
    kernel void sum_final(constant Params& P [[buffer(0)]], device const float* partial [[buffer(1)]], device float* S [[buffer(2)]],
                          uint j [[thread_position_in_grid]]) {
        if (j != 0u) return;
        float s = 0.0f;
        for (uint i = 0u; i < P.n; i++) s += partial[i];
        S[P.slot] = s;
        if ((P.flags & 512u) != 0u) S[2] = s;
    }

    // S: 0 and 1 hold r·z of this and the next iteration (in turn), 2 its starting value, 3 d·q
    kernel void cg_xr(constant Params& P [[buffer(0)]], device const float* S [[buffer(1)]], device const float* d [[buffer(2)]],
                      device const float* q [[buffer(3)]], device float* x [[buffer(4)]], device float* r [[buffer(5)]],
                      uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float rz = S[P.slot], dq = S[3];
        float alpha = (dq > 0.0f && rz > P.pTol2 * S[2]) ? rz / dq : 0.0f;
        x[c] += alpha * d[c];
        r[c] -= alpha * q[c];
    }

    // d = z + β d (flag 1024: the first direction, d = z)
    kernel void cg_d(constant Params& P [[buffer(0)]], device const float* S [[buffer(1)]], device const float* z [[buffer(2)]],
                     device float* d [[buffer(3)]], uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        if ((P.flags & 1024u) != 0u) { d[c] = z[c]; return; }
        float rz = S[P.slot], rzNew = S[1u - P.slot];
        float beta = (rz > P.pTol2 * S[2] && rz > 0.0f) ? rzNew / rz : 0.0f;
        d[c] = z[c] + beta * d[c];
    }

    // Multigrid kernels. P.n: cells (or faces) of the level; P.nu: the Jacobi weight; P.alphaU:
    // the factor on the coarse correction.
    kernel void mg_coef(constant Params& P [[buffer(0)]], device const int* off [[buffer(1)]], device const int* child [[buffer(2)]],
                        device const float* fine [[buffer(3)]], device float* coarse [[buffer(4)]], uint F [[thread_position_in_grid]]) {
        if (F >= P.n) return;
        float s = 0.0f;
        for (int k = off[F]; k < off[F + 1]; k++) s += fine[child[k]];
        coarse[F] = s;
    }

    kernel void mg_diag(constant Params& P [[buffer(0)]], device const int* off [[buffer(1)]], device const int* child [[buffer(2)]],
                        device const float* extFine [[buffer(3)]], device const int* cfOff [[buffer(4)]], device const int* cf [[buffer(5)]],
                        device const float* coef [[buffer(6)]], device float* ext [[buffer(7)]], device float* diag [[buffer(8)]],
                        uint I [[thread_position_in_grid]]) {
        if (I >= P.n) return;
        float e = 0.0f;
        for (int k = off[I]; k < off[I + 1]; k++) e += extFine[child[k]];
        float d = e;
        for (int k = cfOff[I]; k < cfOff[I + 1]; k++) d += coef[cf[k]];
        ext[I] = e; diag[I] = max(d, 1e-30f);
    }

    kernel void mg_jacobi0(constant Params& P [[buffer(0)]], device const float* r [[buffer(1)]], device const float* diag [[buffer(2)]],
                           device float* x [[buffer(3)]], uint c [[thread_position_in_grid]]) {
        if (c >= P.n) return;
        x[c] = P.nu * r[c] / diag[c];
    }

    kernel void mg_jacobi(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                          device const int* cn [[buffer(3)]], device const float* coef [[buffer(4)]], device const float* diag [[buffer(5)]],
                          device const float* r [[buffer(6)]], device const float* x [[buffer(7)]], device float* xo [[buffer(8)]],
                          uint c [[thread_position_in_grid]]) {
        if (c >= P.n) return;
        float s = diag[c] * x[c];
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int o = cn[e];
            if (o < 0) continue;
            int f = cf[e];
            s -= coef[f < 0 ? ~f : f] * x[o];
        }
        xo[c] = x[c] + P.nu * (r[c] - s) / diag[c];
    }

    // the coarse right-hand side: the residual r − A x summed over each coarse cell's cells
    kernel void mg_restrict(constant Params& P [[buffer(0)]], device const int* off [[buffer(1)]], device const int* child [[buffer(2)]],
                            device const int* cfOff [[buffer(3)]], device const int* cf [[buffer(4)]], device const int* cn [[buffer(5)]],
                            device const float* coef [[buffer(6)]], device const float* diag [[buffer(7)]], device const float* r [[buffer(8)]],
                            device const float* x [[buffer(9)]], device float* rc [[buffer(10)]], uint I [[thread_position_in_grid]]) {
        if (I >= P.n) return;
        float sum = 0.0f;
        for (int k = off[I]; k < off[I + 1]; k++) {
            int c = child[k];
            float s = diag[c] * x[c];
            for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
                int o = cn[e];
                if (o < 0) continue;
                int f = cf[e];
                s -= coef[f < 0 ? ~f : f] * x[o];
            }
            sum += r[c] - s;
        }
        rc[I] = sum;
    }

    kernel void mg_prolong(constant Params& P [[buffer(0)]], device const int* parent [[buffer(1)]], device const float* xc [[buffer(2)]],
                           device float* x [[buffer(3)]], uint c [[thread_position_in_grid]]) {
        if (c >= P.n) return;
        x[c] += P.alphaU * xc[parent[c]];
    }

    kernel void correct_faces(constant Params& P [[buffer(0)]], device const int* owner [[buffer(1)]], device const int* neigh [[buffer(2)]],
                              device const int* bcType [[buffer(3)]], device const float* Dp [[buffer(4)]], device const float* pc [[buffer(5)]],
                              device float* phi [[buffer(6)]], uint f [[thread_position_in_grid]]) {
        if (f >= P.nFaces) return;
        if (f < P.nInternal) phi[f] -= Dp[f] * (pc[neigh[f]] - pc[owner[f]]);
        else if (bcType[int(f) - int(P.nInternal)] == 1) phi[f] += Dp[f] * pc[owner[f]];
    }

    kernel void correct_cells(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                              device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const float* vol [[buffer(5)]],
                              device const int* bcType [[buffer(6)]], device const float* pc [[buffer(7)]], device const float* rAU [[buffer(8)]],
                              device packed_float3* U [[buffer(9)]], device float* p [[buffer(10)]],
                              uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float pC = pc[c];
        float3 g = float3(0.0f);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            int o = cn[e];
            float pf;
            if (o >= 0) { float wP = s > 0.0f ? fg[f].w : 1.0f - fg[f].w; pf = wP * pC + (1.0f - wP) * pc[o]; }
            else { pf = bcType[f - int(P.nInternal)] == 1 ? 0.0f : pC; }
            g += (s * pf) * float3(fg[f].sf);
        }
        U[c] = float3(U[c]) - (rAU[c] / vol[c]) * g;
        p[c] += P.alphaP * pC;
    }
    // ---- k-ω SST (Menter 2003, as OpenFOAM's kOmegaSST) ----

    // νt = a1 k / max(a1 ω, b1 F2 S) and the cells' effective viscosity
    kernel void eddy_viscosity(constant Params& P [[buffer(0)]], device const float* k [[buffer(1)]], device const float* om [[buffer(2)]],
                               device const float* y [[buffer(3)]], device const float* S2 [[buffer(4)]], device float* nut [[buffer(5)]],
                               device float* nuEff [[buffer(6)]], uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float kk = k[c], ww = om[c], yy = y[c];
        float arg2 = min(max(2.0f * sqrt(kk) / (0.09f * ww * yy), 500.0f * P.nu / (yy * yy * ww)), 100.0f);
        float F2 = tanh(min(arg2 * arg2, 15.0f));     // tanh of a large number is NaN on the GPU
        float n = 0.31f * kk / max(0.31f * ww, F2 * sqrt(S2[c]));
        nut[c] = n;
        nuEff[c] = P.nu + n;
    }

    // the effective viscosity at the boundary faces; at walls from Spalding's law of the wall
    kernel void wall_viscosity(constant Params& P [[buffer(0)]], device const int* owner [[buffer(1)]], device const FaceGeom* fg [[buffer(2)]],
                               device const int* bcType [[buffer(3)]], device const packed_float3* bcU [[buffer(4)]],
                               device const packed_float3* U [[buffer(5)]], device const float* yFace [[buffer(6)]],
                               device const float* nuEff [[buffer(7)]], device float* nuEffB [[buffer(8)]],
                               uint b [[thread_position_in_grid]]) {
        if (b >= P.nFaces - P.nInternal) return;
        uint f = b + P.nInternal;
        int c = owner[f];
        if (bcType[b] != 4) { nuEffB[b] = nuEff[c]; return; }
        float up = length(float3(U[c]) - float3(bcU[b]));
        float magGradU = up * fg[f].g / fg[f].magSf, yy = yFace[b];
        float ut = sqrt(nuEffB[b] * magGradU);
        if (ut > 1e-18f) {
            int iter = 0; float err = 1.0f;
            do {
                float kUu = min(0.41f * up / ut, 50.0f);
                float fkUu = exp(kUu) - 1.0f - kUu * (1.0f + 0.5f * kUu);
                float fn = -ut * yy / P.nu + up / ut + (fkUu - kUu * kUu * kUu / 6.0f) / 9.8f;
                float df = yy / P.nu + up / (ut * ut) + kUu * fkUu / (9.8f * ut);
                float nw = ut + fn / df;
                err = fabs((ut - nw) / ut);
                ut = nw;
                iter++;
            } while (ut > 1e-18f && err > 0.01f && iter < 10);
            ut = max(0.0f, ut);
            nuEffB[b] = P.nu + max(0.0f, ut * ut / (magGradU + 1e-30f) - P.nu);
        } else nuEffB[b] = P.nu;
    }

    // everything the k and ω equations need from the present fields: S², the blending function
    // F1 and with it the diffusivities and coefficients, the production (from the wall function
    // in cells at a wall), the sources and sinks, and ω in the cells at a wall
    kernel void turbulence_sources(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                                   device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const float* vol [[buffer(5)]],
                                   device const int* bcType [[buffer(6)]], device const packed_float3* bcU [[buffer(7)]],
                                   device const float* phi [[buffer(8)]], device const packed_float3* U [[buffer(9)]],
                                   device const Grad3* gU [[buffer(10)]], device const float* k [[buffer(11)]], device const float* om [[buffer(12)]],
                                   device const float* y [[buffer(13)]], device const float* yFace [[buffer(14)]],
                                   device const float* wallWeight [[buffer(15)]], device const float* nut [[buffer(16)]],
                                   device const float* nuEffB [[buffer(17)]], device const packed_float3* gK [[buffer(18)]],
                                   device const packed_float3* gW [[buffer(19)]], device float* Dk [[buffer(20)]], device float* Dw [[buffer(21)]],
                                   device float* srcK [[buffer(22)]], device float* spK [[buffer(23)]], device float* srcW [[buffer(24)]],
                                   device float* spW [[buffer(25)]], device float* wOm [[buffer(26)]], device float* S2out [[buffer(27)]],
                                   uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        const float betaStar = 0.09f, a1 = 0.31f, c1 = 10.0f, aw2 = 0.856f, kappa = 0.41f, cmu25 = 0.5477225575f, beta1 = 0.075f;
        Grad3 g = gU[c];
        float3 gx = float3(g.x), gy = float3(g.y), gz = float3(g.z);
        float sxy = 0.5f * (gx.y + gy.x), sxz = 0.5f * (gx.z + gz.x), syz = 0.5f * (gy.z + gz.y);
        float s2 = 2.0f * (gx.x * gx.x + gy.y * gy.y + gz.z * gz.z + 2.0f * (sxy * sxy + sxz * sxz + syz * syz));
        float tr = gx.x + gy.y + gz.z;
        float GbyNu0 = s2 - (2.0f / 3.0f) * tr * tr;
        float V = vol[c], kk = k[c], ww = om[c], yy = y[c], rk = sqrt(kk);
        float net = 0.0f, G = nut[c] * GbyNu0, wallOmega = -1.0f, weight = wallWeight[c];
        if (weight > 0.0f) { G = 0.0f; wallOmega = 0.0f; }
        float3 u = float3(U[c]);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            net += s * phi[f];
            if (cn[e] < 0) {
                int b = f - int(P.nInternal);
                if (bcType[b] == 4) {
                    float yb = yFace[b];
                    float magGradU = length(u - float3(bcU[b])) * fg[f].g / fg[f].magSf;
                    G += weight * nuEffB[b] * magGradU * cmu25 * rk / (kappa * yb);
                    float vis = 6.0f * P.nu / (beta1 * yb * yb), lg = rk / (cmu25 * kappa * yb);
                    wallOmega += weight * sqrt(vis * vis + lg * lg);
                }
            }
        }
        float divU = net / V;
        float CD = 2.0f * aw2 * dot(float3(gK[c]), float3(gW[c])) / ww;
        float visc = 500.0f * P.nu / (yy * yy * ww);
        float arg1 = min(min(max(rk / (betaStar * ww * yy), visc), 4.0f * aw2 * kk / (max(CD, 1e-10f) * yy * yy)), 10.0f);
        float a2 = arg1 * arg1, F1 = tanh(min(a2 * a2, 15.0f));   // tanh of a large number is NaN on the GPU
        float arg2 = min(max(2.0f * rk / (betaStar * ww * yy), visc), 100.0f), F2 = tanh(min(arg2 * arg2, 15.0f));
        float gamma = F1 * (5.0f / 9.0f - 0.44f) + 0.44f, beta = F1 * (0.075f - 0.0828f) + 0.0828f;
        Dk[c] = (F1 * (0.85f - 1.0f) + 1.0f) * nut[c] + P.nu;
        Dw[c] = (F1 * (0.5f - aw2) + aw2) * nut[c] + P.nu;
        float src = gamma * min(GbyNu0, (c1 / a1) * betaStar * ww * max(a1 * ww, F2 * sqrt(s2))), sp = beta * ww;
        float t = (2.0f / 3.0f) * gamma * divU;
        if (t > 0.0f) sp += t; else src -= t * ww;
        t = (F1 - 1.0f) * CD / ww;
        if (t > 0.0f) sp += t; else src -= t * ww;
        srcW[c] = src * V; spW[c] = sp * V;
        src = min(G, c1 * betaStar * kk * ww); sp = betaStar * ww;
        t = (2.0f / 3.0f) * divU;
        if (t > 0.0f) sp += t; else src -= t * kk;
        srcK[c] = src * V; spK[c] = sp * V;
        wOm[c] = wallOmega;
        S2out[c] = s2;
    }

    // build the under-relaxed transport equation of k or ω (upwind, bounded form; diffusion with
    // its non-orthogonal part) and make its first Jacobi sweep; cells with held >= 0 keep that value
    kernel void scalar_setup(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cf [[buffer(2)]],
                             device const int* cn [[buffer(3)]], device const FaceGeom* fg [[buffer(4)]], device const int* bcType [[buffer(5)]],
                             device const float* phi [[buffer(6)]], device const float* psi [[buffer(7)]], device const float* Dc [[buffer(8)]],
                             device const packed_float3* gr [[buffer(9)]], device const float* src [[buffer(10)]], device const float* sp [[buffer(11)]],
                             device const float* bcVal [[buffer(12)]], device const float* held [[buffer(13)]], device float* out [[buffer(14)]],
                             device float* aNs [[buffer(15)]], device float* aPs [[buffer(16)]], device float* Es [[buffer(17)]],
                             device float* res [[buffer(18)]], device float* nrm [[buffer(19)]],
                             uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        float own = psi[c], aP = 0.0f, H = 0.0f, E = src[c];
        float3 gc = float3(gr[c]);
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int f = cf[e]; float s = 1.0f;
            if (f < 0) { f = ~f; s = -1.0f; }
            int o = cn[e];
            FaceGeom G = fg[f];
            float F = s * phi[f];
            if (o >= 0) {
                float wP = s > 0.0f ? G.w : 1.0f - G.w, wN = 1.0f - wP;
                float gam = wP * Dc[c] + wN * Dc[o];
                float a = gam * G.g + max(-F, 0.0f);
                aNs[e] = a; aP += a; H += a * psi[o];
                if ((P.flags & 16u) != 0u) {
                    float3 k = float3(G.sf) - G.g * (float3(G.dP) - float3(G.dN));
                    E += s * gam * dot(wP * gc + wN * float3(gr[o]), k);
                }
            } else {
                aNs[e] = 0.0f;
                int b = f - int(P.nInternal);
                if (bcType[b] == 0) { float cN = Dc[c] * G.g + max(-F, 0.0f); aP += cN; E += cN * bcVal[b]; }
                else if (bcType[b] == 1 && F < 0.0f) { aP -= F; E -= F * bcVal[b]; }
            }
        }
        aP = max(aP + sp[c], 1e-30f);
        aPs[c] = aP; Es[c] = E;
        bool fixedValue = held[c] >= 0.0f;
        if ((P.flags & 2u) != 0u) { res[c] = fixedValue ? 0.0f : H + E - aP * own; nrm[c] = aP * own; }
        out[c] = fixedValue ? held[c] : max((P.alphaU / aP) * (H + E) + (1.0f - P.alphaU) * own, 1e-15f);
    }

    kernel void scalar_sweep(constant Params& P [[buffer(0)]], device const int* cfOff [[buffer(1)]], device const int* cn [[buffer(2)]],
                             device const float* aNs [[buffer(3)]], device const float* aPs [[buffer(4)]], device const float* Es [[buffer(5)]],
                             device const float* held [[buffer(6)]], device const float* input [[buffer(7)]], device const float* old [[buffer(8)]],
                             device float* out [[buffer(9)]], uint c [[thread_position_in_grid]]) {
        if (c >= P.nCells) return;
        if (held[c] >= 0.0f) { out[c] = held[c]; return; }
        float H = Es[c];
        for (int e = cfOff[c]; e < cfOff[c + 1]; e++) {
            int o = cn[e];
            if (o >= 0) H += aNs[e] * input[o];
        }
        out[c] = max((P.alphaU / aPs[c]) * H + (1.0f - P.alphaU) * old[c], 1e-15f);
    }
    """
}
