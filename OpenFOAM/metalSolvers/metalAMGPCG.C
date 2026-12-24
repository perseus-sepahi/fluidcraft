/*---------------------------------------------------------------------------*\
    metalAMGPCG — see metalAMGPCG.H.

    Serial and parallel runs share one path: every rank sends its part of the matrix (with the
    couplings across processor and cyclic boundaries) to the master rank, which holds the global
    system and its multigrid hierarchy on the GPU. The 64-bit residual and the convergence test
    stay distributed (OpenFOAM's own Amul and reductions); only the right-hand side goes to the
    master and the correction comes back.

    Part of FluidCraft. Copyright (C) 2026 Perseus Sepahi. GNU GPL v3 or later.
\*---------------------------------------------------------------------------*/

#include "metalAMGPCG.H"
#include "addToRunTimeSelectionTable.H"
#include "globalIndex.H"
#include "processorLduInterface.H"
#include "cyclicLduInterface.H"
#include "PstreamReduceOps.H"
#include "FCMetal.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <map>
#include <memory>
#include <set>
#include <tuple>
#include <vector>

namespace Foam
{
    defineTypeNameAndDebug(metalAMGPCG, 0);

    lduMatrix::solver::addsymMatrixConstructorToTable<metalAMGPCG>
        addmetalAMGPCGSymMatrixConstructorToTable_;

    // Asymmetric matrices are accepted only to hand them to GAMG (solve() checks), so a case that
    // names this solver for one runs instead of stopping at "Unknown asymmetric matrix solver".
    lduMatrix::solver::addasymMatrixConstructorToTable<metalAMGPCG>
        addmetalAMGPCGAsymMatrixConstructorToTable_;
}

namespace
{

using Foam::label;

// A CSR matrix pattern with one diagonal per row kept apart.
struct Level
{
    int n = 0;
    std::vector<int> rowPtr, col;
    // to the next level: parent cell, and for every entry its coarse entry (>= 0) or -1 - coarse
    // cell when it falls inside a coarse cell (it then adds to that cell's diagonal)
    std::vector<int> parent, entryMap;
    std::vector<double> diag, val;      // values of the current solve
};

// Everything that depends only on the mesh (and on the decomposition).
struct Plan
{
    // all ranks
    std::uint64_t signature = 0;        // of this rank's matrix pattern when the plan was made
    int nProcs = 1;
    std::vector<int> procOffset;        // global number of each rank's first cell
    label nLocal = 0, nFaces = 0, nIface = 0;
    // master only
    std::vector<Level> L;
    FCMetalHierarchy* gpu = nullptr;
    std::vector<std::vector<int>> upPos, loPos, ifPos;  // per rank: CSR position of each value
    ~Plan() { if (gpu) fcm_hierarchy_free(gpu); }
};

// One plan per mesh. It is rebuilt, by every rank together, when any rank's matrix pattern has
// changed (adaptive refinement, other topology changes), so a changed mesh never reuses an old
// plan and old plans do not pile up.
std::map<const void*, std::unique_ptr<Plan>> plans;
std::set<std::string> reported;
std::map<std::string, int> lastIterations;
std::map<std::string, Foam::scalar> passCap;   // per field: the loosest tolerance a GPU pass may stop at

// A fingerprint of this rank's matrix pattern: sizes, the face addressing and the cells next to
// coupled boundaries, as position-weighted sums in two lanes (cheap next to a solve).
std::uint64_t patternSignature
(
    const label n,
    const Foam::labelUList& lo,
    const Foam::labelUList& up,
    const Foam::lduInterfaceFieldPtrsList& interfaces
)
{
    std::uint64_t a = std::uint64_t(n) + 1, b = std::uint64_t(lo.size()) + 1;
    for (label f = 0; f < lo.size(); ++f)
    {
        a += std::uint64_t(lo[f] + 1)*std::uint64_t(2*f + 1);
        b += std::uint64_t(up[f] + 1)*std::uint64_t(2*f + 3);
    }
    forAll(interfaces, i)
    {
        if (!interfaces.set(i)) continue;
        const Foam::labelUList& fc = interfaces[i].interface().faceCells();
        b += std::uint64_t(i + 1)*0x9E3779B97F4A7C15ULL + std::uint64_t(fc.size());
        forAll(fc, k) a += std::uint64_t(fc[k] + 1)*std::uint64_t(2*k + 5)*std::uint64_t(i + 2);
    }
    return a ^ (b*0xC2B2AE3D27D4EB4FULL);
}

// Pairwise aggregation: each cell joins its most strongly coupled free neighbour; a cell whose
// neighbours are all taken joins the aggregate it is most strongly coupled to.
void aggregate(Level& f, Level& c)
{
    std::vector<int> agg(f.n, -1);
    int nc = 0;
    for (int i = 0; i < f.n; ++i)
    {
        if (agg[i] >= 0) continue;
        int best = -1; double bw = 0;
        for (int k = f.rowPtr[i]; k < f.rowPtr[i + 1]; ++k)
        {
            const int j = f.col[k];
            if (agg[j] < 0 && std::abs(f.val[k]) > bw) { bw = std::abs(f.val[k]); best = j; }
        }
        if (best >= 0) { agg[i] = agg[best] = nc++; continue; }
        int join = -1; double jw = 0;
        for (int k = f.rowPtr[i]; k < f.rowPtr[i + 1]; ++k)
        {
            if (std::abs(f.val[k]) > jw) { jw = std::abs(f.val[k]); join = f.col[k]; }
        }
        agg[i] = (join >= 0 && agg[join] >= 0) ? agg[join] : nc++;
    }
    f.parent = agg;
    c.n = nc;
    // coarse pattern: the distinct coarse neighbours of each coarse cell
    std::vector<std::vector<int>> children(nc);
    for (int i = 0; i < f.n; ++i) children[agg[i]].push_back(i);
    c.rowPtr.assign(nc + 1, 0);
    c.col.clear();
    f.entryMap.assign(f.col.size(), 0);
    std::vector<int> where(nc, -1);
    for (int I = 0; I < nc; ++I)
    {
        const int start = int(c.col.size());
        for (int i : children[I])
        {
            for (int k = f.rowPtr[i]; k < f.rowPtr[i + 1]; ++k)
            {
                const int J = agg[f.col[k]];
                if (J == I) { f.entryMap[k] = -1 - I; continue; }
                if (where[J] < start) { where[J] = int(c.col.size()); c.col.push_back(J); }
                f.entryMap[k] = where[J];
            }
        }
        c.rowPtr[I + 1] = int(c.col.size());
    }
    c.diag.assign(nc, 0);
    c.val.assign(c.col.size(), 0);
}

// Coarse values: diagonal sums plus the couplings that fall inside a coarse cell.
void restrictValues(const Level& f, Level& c)
{
    std::fill(c.diag.begin(), c.diag.end(), 0.0);
    std::fill(c.val.begin(), c.val.end(), 0.0);
    for (int i = 0; i < f.n; ++i)
    {
        c.diag[f.parent[i]] += f.diag[i];
        for (int k = f.rowPtr[i]; k < f.rowPtr[i + 1]; ++k)
        {
            const int m = f.entryMap[k];
            if (m >= 0) c.val[m] += f.val[k];
            else c.diag[-1 - m] += f.val[k];
        }
    }
}

} // namespace


Foam::metalAMGPCG::metalAMGPCG
(
    const word& fieldName,
    const lduMatrix& matrix,
#ifdef FCMETAL_FLAT_INTERFACE_COEFFS
    const scalarField& interfaceBouCoeffsData,
    const scalarField& interfaceIntCoeffsData,
    const labelUList& coeffsOffsets,
#else
    const FieldField<Field, scalar>& interfaceBouCoeffs,
    const FieldField<Field, scalar>& interfaceIntCoeffs,
#endif
    const lduInterfaceFieldPtrsList& interfaces,
    const dictionary& solverControls
)
:
    lduMatrix::solver
    (
        fieldName,
        matrix,
    #ifdef FCMETAL_FLAT_INTERFACE_COEFFS
        interfaceBouCoeffsData,
        interfaceIntCoeffsData,
        coeffsOffsets,
    #else
        interfaceBouCoeffs,
        interfaceIntCoeffs,
    #endif
        interfaces,
        solverControls
    )
{}


void Foam::metalAMGPCG::multiply
(
    scalarField& result,
    const scalarField& psi,
    const direction cmpt
) const
{
#ifdef FCMETAL_FLAT_INTERFACE_COEFFS
    matrix_.Amul(result, psi, interfaceBouCoeffsData_, coeffsOffsets_, interfaces_, cmpt);
#else
    matrix_.Amul(result, psi, interfaceBouCoeffs_, interfaces_, cmpt);
#endif
}


Foam::solverPerformance Foam::metalAMGPCG::fallback
(
    scalarField& psi,
    const scalarField& source,
    const direction cmpt,
    const std::string& why,
    const scalar relTol
) const
{
    if (reported.insert(fieldName_ + why).second)
    {
        Info<< "metalAMGPCG: " << why.c_str() << "; solving " << fieldName_
            << " with GAMG instead" << endl;
    }
    dictionary d(controlDict_);
    d.set("solver", word("GAMG"));
    if (!d.found("smoother")) d.set("smoother", word("GaussSeidel"));
    if (relTol >= 0) d.set("relTol", relTol);
    autoPtr<lduMatrix::solver> s = lduMatrix::solver::New
    (
        fieldName_, matrix_,
    #ifdef FCMETAL_FLAT_INTERFACE_COEFFS
        interfaceBouCoeffsData_, interfaceIntCoeffsData_, coeffsOffsets_,
    #else
        interfaceBouCoeffs_, interfaceIntCoeffs_,
    #endif
        interfaces_, d
    );
    return s->solve(psi, source, cmpt);
}


Foam::solverPerformance Foam::metalAMGPCG::solve
(
    scalarField& psi,
    const scalarField& source,
    const direction cmpt
) const
{
    const label comm = matrix().mesh().comm();
    const bool master = UPstream::master(comm);
    const int tag = UPstream::msgType() + 31;
    const auto ct = UPstream::commsTypes::scheduled;

    // --- what this solver supports, decided by all ranks together
    bool ok = matrix_.symmetric();
    forAll(interfaces_, i)
    {
        if (!interfaces_.set(i)) continue;
        const lduInterface& iface = interfaces_[i].interface();
        if (!isA<processorLduInterface>(iface) && !isA<cyclicLduInterface>(iface)) ok = false;
    }
    reduce(ok, andOp<bool>(), UPstream::msgType(), comm);
    if (!ok)
    {
        return fallback(psi, source, cmpt, "only symmetric matrices with processor or cyclic couplings are supported");
    }
    char err[256] = {0};
    bool gpuOk = master ? fcm_available(err, sizeof(err)) != 0 : true;
    reduce(gpuOk, andOp<bool>(), UPstream::msgType(), comm);
    if (!gpuOk)
    {
        return fallback(psi, source, cmpt, std::string("no GPU: ") + err);
    }

    solverPerformance perf(typeName, fieldName_);
    const label n = psi.size();
    scalarField wA(n), pA(n);
    multiply(wA, psi, cmpt);
    scalarField rA(source - wA);
    matrix().setResidualField(rA, fieldName_, true);
    const scalar normFactor = this->normFactor(psi, source, wA, pA);
    perf.initialResidual() = gSumMag(rA, comm)/normFactor;
    perf.finalResidual() = perf.initialResidual();

    if (minIter_ > 0 || !perf.checkConvergence(tolerance_, relTol_, log_))
    {
        using clk = std::chrono::steady_clock;
        auto ms = [](clk::time_point a, clk::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
        const auto t0 = clk::now();
        double tGPU = 0, tComm = 0, tCPU = 0;

        const labelUList& lo = matrix_.lduAddr().lowerAddr();
        const labelUList& up = matrix_.lduAddr().upperAddr();
        const void* const key = &matrix_.mesh();
        auto& slot = plans[key];
        const std::uint64_t signature = patternSignature(n, lo, up, interfaces_);
        bool fresh = !slot || slot->signature != signature;
        reduce(fresh, orOp<bool>(), UPstream::msgType(), comm);

        // --- the plan: global numbering, coupling columns, and (master) the global pattern
        if (fresh)
        {
            slot.reset();       // the old plan's GPU buffers go first
            auto P = std::make_unique<Plan>();
            P->signature = signature;
            P->nLocal = n; P->nFaces = lo.size();
            const globalIndex gi(n, comm);
            P->nProcs = UPstream::nProcs(comm);
            for (int p = 0; p < P->nProcs; ++p) P->procOffset.push_back(int(gi.localStart(p)));
            P->procOffset.push_back(int(gi.totalSize()));
            // global column of every coupled face: processor neighbours by exchange, cyclic locally
            std::vector<int> ifRow, ifCol;
            {
                // every receive posted first, then the sends, each with its own request
                std::vector<std::vector<int>> mine(interfaces_.size()), theirs(interfaces_.size());
                DynamicList<UPstream::Request> reqs;
                forAll(interfaces_, i)
                {
                    if (!interfaces_.set(i)) continue;
                    const lduInterface& iface = interfaces_[i].interface();
                    if (const auto* pi = isA<processorLduInterface>(iface))
                    {
                        const labelUList& fc = iface.faceCells();
                        mine[i].resize(fc.size());
                        forAll(fc, k) mine[i][k] = int(gi.toGlobal(fc[k]));
                        theirs[i].assign(fc.size(), -1);
                        if (fc.size())
                        {
                            reqs.emplace_back();
                            UIPstream::read(reqs.back(), pi->neighbProcNo(), theirs[i].data(), theirs[i].size(), pi->tag(), comm);
                        }
                    }
                }
                forAll(interfaces_, i)
                {
                    if (!interfaces_.set(i) || mine[i].empty()) continue;
                    const auto* pi = isA<processorLduInterface>(interfaces_[i].interface());
                    reqs.emplace_back();
                    UOPstream::write(reqs.back(), pi->neighbProcNo(), mine[i].data(), mine[i].size(), pi->tag(), comm);
                }
                UPstream::waitRequests(reqs);
                forAll(interfaces_, i)
                {
                    if (!interfaces_.set(i)) continue;
                    const lduInterface& iface = interfaces_[i].interface();
                    const labelUList& fc = iface.faceCells();
                    if (isA<processorLduInterface>(iface))
                    {
                        if (debug)
                        {
                            Pout<< "metalAMGPCG: interface " << i << " faces " << fc.size() << " neighbour ids "
                                << (theirs[i].size() ? theirs[i][0] : -1) << ".." << (theirs[i].size() ? *std::max_element(theirs[i].begin(), theirs[i].end()) : -1) << endl;
                        }
                        forAll(fc, k) { ifRow.push_back(int(gi.toGlobal(fc[k]))); ifCol.push_back(int(theirs[i][k])); }
                    }
                    else
                    {
                        const label nbr = refCast<const cyclicLduInterface>(iface).neighbPatchID();
                        const labelUList& nfc = matrix_.mesh().interfaces()[nbr].faceCells();
                        forAll(fc, k) { ifRow.push_back(int(gi.toGlobal(fc[k]))); ifCol.push_back(int(gi.toGlobal(nfc[k]))); }
                    }
                }
            }
            P->nIface = label(ifRow.size());

            // the master gathers every rank's pattern and builds the global CSR
            if (master)
            {
                const int N = P->procOffset.back();
                std::vector<std::vector<int>> rLo(P->nProcs), rUp(P->nProcs), rIr(P->nProcs), rIc(P->nProcs);
                for (int p = 0; p < P->nProcs; ++p)
                {
                    if (p == 0)
                    {
                        rLo[0].assign(lo.begin(), lo.end()); rUp[0].assign(up.begin(), up.end());
                        rIr[0] = ifRow; rIc[0] = ifCol;
                        continue;
                    }
                    int sizes[2];
                    UIPstream::read(ct, p, sizes, 2, tag, comm);
                    rLo[p].resize(sizes[0]); rUp[p].resize(sizes[0]); rIr[p].resize(sizes[1]); rIc[p].resize(sizes[1]);
                    if (sizes[0]) { UIPstream::read(ct, p, rLo[p].data(), sizes[0], tag, comm); UIPstream::read(ct, p, rUp[p].data(), sizes[0], tag, comm); }
                    if (sizes[1]) { UIPstream::read(ct, p, rIr[p].data(), sizes[1], tag, comm); UIPstream::read(ct, p, rIc[p].data(), sizes[1], tag, comm); }
                }
                Level L0;
                L0.n = N;
                std::vector<int> cnt(N + 1, 0);
                for (int p = 0; p < P->nProcs; ++p)
                {
                    const int o = P->procOffset[p];
                    for (size_t f = 0; f < rLo[p].size(); ++f) { cnt[o + rLo[p][f] + 1]++; cnt[o + rUp[p][f] + 1]++; }
                    for (size_t k = 0; k < rIr[p].size(); ++k) cnt[rIr[p][k] + 1]++;
                }
                for (int i = 0; i < N; ++i) cnt[i + 1] += cnt[i];
                std::vector<int> fill(cnt.begin(), cnt.end() - 1);
                L0.col.resize(cnt[N]);
                P->upPos.resize(P->nProcs); P->loPos.resize(P->nProcs); P->ifPos.resize(P->nProcs);
                for (int p = 0; p < P->nProcs; ++p)
                {
                    const int o = P->procOffset[p];
                    P->upPos[p].resize(rLo[p].size()); P->loPos[p].resize(rLo[p].size()); P->ifPos[p].resize(rIr[p].size());
                    for (size_t f = 0; f < rLo[p].size(); ++f)
                    {
                        const int a = o + rLo[p][f], b = o + rUp[p][f];
                        const int pu = fill[a]++; L0.col[pu] = b; P->upPos[p][f] = pu;
                        const int pl = fill[b]++; L0.col[pl] = a; P->loPos[p][f] = pl;
                    }
                    for (size_t k = 0; k < rIr[p].size(); ++k)
                    {
                        const int q = fill[rIr[p][k]]++; L0.col[q] = rIc[p][k]; P->ifPos[p][k] = q;
                    }
                }
                L0.rowPtr = std::move(cnt);
                for (size_t k = 0; k < L0.col.size(); ++k)
                {
                    if (L0.col[k] < 0 || L0.col[k] >= N)
                    {
                        FatalErrorInFunction << "metalAMGPCG: column " << L0.col[k] << " outside 0.." << N
                            << " at entry " << label(k) << abort(FatalError);
                    }
                }
                L0.diag.assign(N, 0);
                L0.val.assign(L0.col.size(), 0);
                P->L.push_back(std::move(L0));
            }
            else
            {
                int sizes[2] = {int(lo.size()), int(ifRow.size())};
                std::vector<int> vlo(lo.begin(), lo.end()), vup(up.begin(), up.end());
                UOPstream::write(ct, UPstream::masterNo(), sizes, 2, tag, comm);
                if (sizes[0]) { UOPstream::write(ct, UPstream::masterNo(), vlo.data(), sizes[0], tag, comm); UOPstream::write(ct, UPstream::masterNo(), vup.data(), sizes[0], tag, comm); }
                if (sizes[1]) { UOPstream::write(ct, UPstream::masterNo(), ifRow.data(), sizes[1], tag, comm); UOPstream::write(ct, UPstream::masterNo(), ifCol.data(), sizes[1], tag, comm); }
            }
            slot = std::move(P);
        }
        Plan& P = *slot;

        // --- this solve's values: every rank's diag, upper and coupling coefficients to the master
        {
            const auto c0 = clk::now();
            std::vector<double> d(matrix_.diag().begin(), matrix_.diag().end());
            std::vector<double> u(matrix_.upper().begin(), matrix_.upper().end());
            std::vector<double> c;
            c.reserve(P.nIface);
            forAll(interfaces_, i)
            {
                if (!interfaces_.set(i)) continue;
                // OpenFOAM's interface update subtracts coeff * neighbour value: the matrix entry is -coeff
                for (const scalar v : boundaryCoeffs(i)) c.push_back(-v);
            }
            if (master)
            {
                Level& L0 = P.L[0];
                for (int p = 0; p < P.nProcs; ++p)
                {
                    const int o = P.procOffset[p], np = P.procOffset[p + 1] - o;
                    std::vector<double> rd, ru, rc;
                    const std::vector<double>* pd = &d; const std::vector<double>* pu = &u; const std::vector<double>* pc = &c;
                    if (p > 0)
                    {
                        rd.resize(np); ru.resize(P.upPos[p].size()); rc.resize(P.ifPos[p].size());
                        if (np) UIPstream::read(ct, p, rd.data(), np, tag, comm);
                        if (!ru.empty()) UIPstream::read(ct, p, ru.data(), ru.size(), tag, comm);
                        if (!rc.empty()) UIPstream::read(ct, p, rc.data(), rc.size(), tag, comm);
                        pd = &rd; pu = &ru; pc = &rc;
                    }
                    for (int i = 0; i < np; ++i) L0.diag[o + i] = (*pd)[i];
                    for (size_t f = 0; f < pu->size(); ++f) { L0.val[P.upPos[p][f]] = (*pu)[f]; L0.val[P.loPos[p][f]] = (*pu)[f]; }
                    for (size_t k = 0; k < pc->size(); ++k) L0.val[P.ifPos[p][k]] = (*pc)[k];
                }
            }
            else
            {
                if (!d.empty()) UOPstream::write(ct, UPstream::masterNo(), d.data(), d.size(), tag, comm);
                if (!u.empty()) UOPstream::write(ct, UPstream::masterNo(), u.data(), u.size(), tag, comm);
                if (!c.empty()) UOPstream::write(ct, UPstream::masterNo(), c.data(), c.size(), tag, comm);
            }
            tComm += ms(c0, clk::now());
        }

        // --- master: the hierarchy (built from the first values) and every level's values
        int setupFailed = 0;
        if (master)
        {
            if (fresh)
            {
                const int maxLevels = int(controlDict_.getOrDefault<label>("gpuMaxLevels", 30));
                const int coarsest = int(controlDict_.getOrDefault<label>("nCellsInCoarsestLevel", 10));
                while (int(P.L.size()) < maxLevels && P.L.back().n > coarsest)
                {
                    Level c;
                    aggregate(P.L.back(), c);
                    restrictValues(P.L.back(), c);
                    if (c.n >= P.L.back().n * 0.9) { P.L.back().parent.clear(); P.L.back().entryMap.clear(); break; }
                    P.L.push_back(std::move(c));
                }
                P.L.back().parent.clear();
                const int nL = int(P.L.size());
                std::vector<int> nc(nL);
                std::vector<const int*> rp(nL), cp(nL), pp(nL);
                for (int l = 0; l < nL; ++l)
                {
                    nc[l] = P.L[l].n; rp[l] = P.L[l].rowPtr.data(); cp[l] = P.L[l].col.data();
                    pp[l] = (l + 1 < nL) ? P.L[l].parent.data() : nullptr;
                }
                P.gpu = fcm_hierarchy_create(nL, nc.data(), rp.data(), cp.data(), pp.data(), err, sizeof(err));
                if (!P.gpu) setupFailed = 1;
                if (debug && P.gpu)
                {
                    Info<< "metalAMGPCG: " << nL << " levels, cells";
                    for (const Level& l : P.L) Info<< ' ' << l.n;
                    Info<< endl;
                }
            }
            if (P.gpu)
            {
                for (size_t l = 0; l < P.L.size(); ++l)
                {
                    if (l > 0) restrictValues(P.L[l - 1], P.L[l]);
                    float* d = fcm_diag(P.gpu, int(l));
                    float* v = fcm_offdiag(P.gpu, int(l));
                    const Level& L = P.L[l];
                    for (int i = 0; i < L.n; ++i) d[i] = float(L.diag[i]);
                    for (size_t k = 0; k < L.val.size(); ++k) v[k] = float(L.val[k]);
                }
            }
        }
        reduce(setupFailed, maxOp<int>(), UPstream::msgType(), comm);
        if (setupFailed)
        {
            plans.erase(key);
            return fallback(psi, source, cmpt, std::string("GPU setup failed: ") + err);
        }
        const auto t1 = clk::now();

        // --- 64-bit correction loop around the 32-bit GPU solve
        const word pc = controlDict_.getOrDefault<word>("gpuPreconditioner", "amg");
        const int precond = (pc == "jacobi") ? 0 : 1;
        const int sweeps = int(controlDict_.getOrDefault<label>("gpuSweeps", 2));
        const float omega = float(controlDict_.getOrDefault<scalar>("gpuOmega", 0.8));
        const float correction = float(controlDict_.getOrDefault<scalar>("gpuCorrection", 1.5));
        int& guess = lastIterations[fieldName_ + "@" + std::to_string(n)];
        const int N = P.procOffset.back();
        std::vector<float> b(master ? N : n), x(master ? N : n), mineF(n);
        int outer = 0;
        bool stalled = false;
        // A pass may stop once it has met what OpenFOAM asks for. A pass asked for only the last
        // few percent of a final corrector can end at 32-bit round-off and leave the 64-bit residual
        // where it was (measured: GAMG then had to finish 30 of 80 solves on 18 ranks). The first
        // time that happens to a field, its passes ask for at least a tenfold reduction from then
        // on and the pass is repeated; a pass that still makes no progress goes to GAMG.
        scalar& cap = passCap.try_emplace(fieldName_ + "@" + std::to_string(n), scalar(0.5)).first->second;
        do
        {
            const scalar r = max(perf.finalResidual(), VSMALL);
            const scalar want = max(tolerance_/r, relTol_*perf.initialResidual()/r);
            const float inner = float(min(max(want, scalar(1e-4)), cap));
            const int budget = max(1, maxIter_ - perf.nIterations());
            const auto g0 = clk::now();
            forAll(rA, i) mineF[i] = float(rA[i]);
            int it = 0, failed = 0;
            float rel = 1;
            if (master)
            {
                std::copy(mineF.begin(), mineF.end(), b.begin());
                for (int p = 1; p < P.nProcs; ++p)
                {
                    const int o = P.procOffset[p], np = P.procOffset[p + 1] - o;
                    if (np) UIPstream::read(ct, p, b.data() + o, np, tag, comm);
                }
                const auto s0 = clk::now();
                if (fcm_solve(P.gpu, b.data(), x.data(), inner, budget, precond, sweeps, omega, correction,
                              outer == 0 ? guess : 0, &it, &rel, err, sizeof(err)) != 0) failed = 1;
                tGPU += ms(s0, clk::now());
                for (int p = 1; p < P.nProcs; ++p)
                {
                    const int o = P.procOffset[p], np = P.procOffset[p + 1] - o;
                    if (np) UOPstream::write(ct, p, x.data() + o, np, tag, comm);
                }
            }
            else
            {
                if (n) UOPstream::write(ct, UPstream::masterNo(), mineF.data(), n, tag, comm);
                if (n) UIPstream::read(ct, UPstream::masterNo(), x.data(), n, tag, comm);
            }
            Pstream::broadcast(it, comm);
            Pstream::broadcast(failed, comm);
            if (failed)
            {
                plans.erase(key);
                return fallback(psi, source, cmpt, std::string("GPU solve failed: ") + err);
            }
            const auto g1 = clk::now();
            tComm += ms(g0, g1);
            forAll(psi, i) psi[i] += x[i];
            perf.nIterations() += it;
            if (outer == 0) guess = it;
            const scalar before = perf.finalResidual();
            multiply(wA, psi, cmpt);
            rA = source - wA;
            perf.finalResidual() = gSumMag(rA, comm)/normFactor;
            tCPU += ms(g1, clk::now());
            if (debug)
            {
                Info<< "metalAMGPCG: outer " << outer << " inner " << it << " rel " << rel
                    << " residual " << perf.finalResidual() << endl;
            }
            if (++outer > 50) { stalled = true; break; }
            if (perf.finalResidual() > 0.99*before)     // no progress
            {
                if (cap > 0.1) { cap = 0.1; continue; }
                stalled = true;
                break;
            }
        } while
        (
            (perf.nIterations() < maxIter_ && !perf.checkConvergence(tolerance_, relTol_, log_))
         || perf.nIterations() < minIter_
        );
        if (debug)
        {
            Info<< "metalAMGPCG timing [ms]: values " << ms(t0, t1) << ", GPU " << tGPU
                << ", communication " << tComm - tGPU << ", CPU correction " << tCPU
                << ", outer " << outer << endl;
        }

        // The 32-bit solve stopped converging, or used up maxIter (a stalled one does both): GAMG
        // finishes from here, to the relTol of the whole solve and within its own maxIter, and the
        // performance keeps this solve's initial residual, as OpenFOAM reports it.
        if (!perf.checkConvergence(tolerance_, relTol_, log_))
        {
            const scalar rel =
            (
                relTol_ > 0
              ? min(scalar(1), relTol_*perf.initialResidual()/max(perf.finalResidual(), VSMALL))
              : scalar(0)
            );
            const solverPerformance g = fallback
            (
                psi, source, cmpt,
                stalled ? "the GPU solve stopped converging" : "the GPU solve did not converge within maxIter",
                rel
            );
            perf.finalResidual() = g.finalResidual();
            perf.nIterations() += g.nIterations();
            perf.checkConvergence(tolerance_, relTol_, log_);
            return perf;
        }
    }

    matrix().setResidualField(rA, fieldName_, false);
    return perf;
}
