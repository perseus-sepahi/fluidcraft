/*
    FluidCraft Metal bridge: a 32-bit conjugate-gradient solver on the Apple GPU, preconditioned
    by an algebraic multigrid V-cycle (or Jacobi), for symmetric matrices. Plain C interface so
    that the OpenFOAM plug-in (C++) can use it without Objective-C.

    Copyright (C) 2026 Perseus Sepahi. GNU GPL v3 or later.
*/
#ifndef FCMetal_H
#define FCMetal_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FCMetalHierarchy FCMetalHierarchy;

/* 1 when a Metal GPU is available and the kernels compiled; otherwise 0 and a reason in err. */
int fcm_available(char* err, int errLen);

/*
    A matrix hierarchy. Level 0 is the system itself, level l+1 groups the cells of level l
    (parent[l][i] = coarse cell of fine cell i, for l < nLevels-1). Each level is stored as its
    diagonal plus the off-diagonal entries in CSR order (rowPtr has nCells+1 entries).
*/
FCMetalHierarchy* fcm_hierarchy_create(int nLevels, const int* nCells,
                                       const int* const* rowPtr, const int* const* cols,
                                       const int* const* parent, char* err, int errLen);
void fcm_hierarchy_free(FCMetalHierarchy* h);

/* Where to write the values of a level (shared memory, nCells and nnz floats). */
float* fcm_diag(FCMetalHierarchy* h, int level);
float* fcm_offdiag(FCMetalHierarchy* h, int level);

/*
    Solve A x = b on level 0 from x = 0 until sum|r| <= relTol * sum|b| or maxIter iterations.
    precond: 0 Jacobi, 1 multigrid V-cycle. sweeps: smoothing sweeps before and after the
    coarse correction; omega: Jacobi weight; correction: factor on the coarse-grid correction
    (over-correction helps pairwise agglomeration; below 2 keeps the V-cycle positive definite).
    guess: expected iterations (convergence is first checked there, then every few). 0 on success.
*/
int fcm_solve(FCMetalHierarchy* h, const float* b, float* x, float relTol, int maxIter,
              int precond, int sweeps, float omega, float correction, int guess,
              int* iterations, float* relResidual, char* err, int errLen);

#ifdef __cplusplus
}
#endif

#endif
