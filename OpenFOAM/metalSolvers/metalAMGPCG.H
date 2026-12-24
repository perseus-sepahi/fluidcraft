/*---------------------------------------------------------------------------*\
    metalAMGPCG: a symmetric lduMatrix solver that runs on the Apple GPU (Metal).

    Mixed precision: the residual of the 64-bit system is computed by OpenFOAM on
    the CPU; the GPU solves for the correction in 32-bit with conjugate gradients
    preconditioned by a multigrid V-cycle (pairwise aggregation on the strongest
    couplings); the loop repeats until OpenFOAM's tolerance or relTol is met.
    Anything it does not support (asymmetric matrices, coupled boundaries other
    than processor and cyclic ones, no GPU), and a GPU solve that fails or stops
    converging, is solved by OpenFOAM's GAMG instead.

    Usage (system/fvSolution and controlDict):
        p { solver metalAMGPCG; tolerance 1e-6; relTol 0.01; }
        libs (metalSolvers);
    Optional: gpuPreconditioner amg|jacobi (amg); gpuSweeps 2; gpuOmega 0.8; gpuCorrection 1.5.

    Part of FluidCraft. Copyright (C) 2026 Perseus Sepahi. GNU GPL v3 or later.
    Not approved or endorsed by OpenCFD Limited, producer of OpenFOAM.
\*---------------------------------------------------------------------------*/

#ifndef Foam_metalAMGPCG_H
#define Foam_metalAMGPCG_H

#include "lduMatrix.H"
#include <string>

// The coefficients of the coupled boundaries, as OpenFOAM hands them to a linear solver: one field
// per interface up to v2606; since v2612 one field for all interfaces, with each interface's
// offset into it. (wmake defines OPENFOAM as the version number.)
#if defined(OPENFOAM) && OPENFOAM >= 2612
    #define FCMETAL_FLAT_INTERFACE_COEFFS 1
#endif

namespace Foam
{

class metalAMGPCG
:
    public lduMatrix::solver
{
    //- Solve with OpenFOAM's GAMG (with the same controls), logging why once.
    //  relTol >= 0 replaces the relative tolerance (GAMG finishing a stalled solve).
    solverPerformance fallback
    (
        scalarField& psi,
        const scalarField& source,
        const direction cmpt,
        const std::string& why,
        const scalar relTol = -1
    ) const;

    //- result = A psi, with the coupled boundaries (OpenFOAM's Amul).
    void multiply(scalarField& result, const scalarField& psi, const direction cmpt) const;

    //- The boundary coefficients of interface i.
    #ifdef FCMETAL_FLAT_INTERFACE_COEFFS
    SubField<scalar> boundaryCoeffs(const label i) const { return interfaceBouCoeffs(i); }
    #else
    const scalarField& boundaryCoeffs(const label i) const { return interfaceBouCoeffs_[i]; }
    #endif

public:

    TypeName("metalAMGPCG");

    metalAMGPCG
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
    );

    virtual ~metalAMGPCG() = default;

    virtual solverPerformance solve
    (
        scalarField& psi,
        const scalarField& source,
        const direction cmpt = 0
    ) const;
};

} // End namespace Foam

#endif
