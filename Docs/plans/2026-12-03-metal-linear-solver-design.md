# Metal GPU linear solver for OpenFOAM — design

## Intent

Make OpenFOAM runs started from FluidCraft faster on the Mac's GPU, the way GPU linear-solver
plug-ins (OGL/Ginkgo, PETSc4FOAM, AmgX) do on Linux and Windows. OpenFOAM keeps doing everything
else (assembling the equations, turbulence, I/O); the plug-in takes over the pressure solve.

The owner chose this over a full GPU port (like SPUMA) as the first step, knowing the measured
ceiling on an M3 Pro (1 December 2026, 394k-cell pipe, 6 cores): the pressure solve is 14.5 % of a
steady run and 52 % of a transient run, so even an infinitely fast solve gives at most ~1.17× steady
and ~2× transient, and a realistic 2× faster solve ~1.08× and ~1.35×. Max and Ultra chips have
3–5× the GPU memory bandwidth of the M3 Pro, so the gain there should be larger.

## Goals

1. **A drop-in OpenFOAM linear solver** that runs on the Apple GPU through Metal, selected in
   `fvSolution` like any other (`solver metalAMGPCG;`) and loaded with `libs (metalSolvers);`.
2. **Same answers.** Converges to the tolerance and relTol OpenFOAM asks for, measured with
   OpenFOAM's own residual normalisation, so logs, FluidCraft's residual plots and results match a
   CPU run within the run-to-run variation of parallel runs.
3. **Serial and parallel runs** on one Mac (MPI ranks), without the user changing anything.
4. **No compiling by hand.** FluidCraft builds the plug-in for the installed OpenFOAM version from
   source it ships, and selects it from the OpenFOAM page.
5. **Measured before it is on by default** (go/no-go below).

## Non-goals (v1)

- A full GPU port (assembly, turbulence, other equations on the GPU).
- NVIDIA or AMD GPUs, Linux or Windows.
- Asymmetric matrices (U, k, ω, T): they stay on OpenFOAM's CPU solvers. Pressure is where the
  time is.
- Coupled interfaces other than processor boundaries (cyclic, cyclicAMI, mapped): those matrices
  fall back to the CPU solver.

## Anti-goals

- Changing results beyond the solver tolerance.
- Making any default run slower.
- A case that cannot run when the plug-in is missing or fails: it must fall back to the CPU solver.

## Constraints

- **Apple GPUs have no 64-bit floating point.** The GPU works in 32-bit; accuracy comes from
  mixed-precision iterative refinement: the residual b − Ax is computed in 64-bit on the CPU (or in
  float-float on the GPU, which was measured at 2·10⁻¹⁴ accuracy), the GPU solves the correction
  equation in 32-bit to a loose tolerance, and the loop repeats until OpenFOAM's tolerance is met.
- **Unified memory.** CPU and GPU share memory (no PCIe copies) but also share its bandwidth
  (~150 GB/s on an M3 Pro). Synchronous CPU↔GPU round trips per iteration were measured to lose
  most of the GPU's advantage, so whole iterations run on the GPU in one command buffer.
- **OpenFOAM's default pressure solver is GAMG**, which is fast on CPUs. A GPU solver only helps if
  it beats GAMG, so it needs an AMG-type preconditioner, not just Jacobi.
- **OpenFOAM plug-ins are binary-specific** to the OpenFOAM version and build: the plug-in is built on
  the user's Mac with OpenFOAM's `wmake`, inside the OpenFOAM environment FluidCraft already
  activates (`FoamEnvironment`), into `FOAM_USER_LIBBIN`.
- OpenFOAM's solver interface: `lduMatrix::solver` (diag, upper, lower, LDU addressing, interface
  coefficients), returning `solverPerformance`.

## Approaches considered

| Approach | Trade-off | Decision |
|---|---|---|
| GPU CG with a Jacobi or polynomial preconditioner | Simple and fully parallel, but needs many more iterations than GAMG: likely slower than the CPU default. | Rejected as the main solver; kept as a fallback preconditioner for comparison. |
| **GPU CG preconditioned by an AMG V-cycle, reusing OpenFOAM's GAMG agglomeration** | OpenFOAM's agglomeration (built once on the CPU, cached while the mesh is unchanged) gives the restriction maps; coarse-level coefficients are recomputed on the GPU each solve by summing fine ones; smoothing with a parallel smoother (Chebyshev or weighted Jacobi). Proven coarsening, all cycle work on the GPU. | **Chosen** (owner chose the plug-in; the algorithm is Claude's call). |
| A GPU AMG written from scratch (own aggregation) | More control, more code, no benefit over OpenFOAM's agglomeration. | Rejected. |

## Design

**Plug-in** (`OpenFOAM/metalSolvers/` in the repository, shipped in the app's Resources):
- `metalAMGPCG` (C++, an `lduMatrix::solver` registered for symmetric matrices) plus a small
  Metal bridge (Objective-C++ or metal-cpp, builder's choice) and the Metal kernels.
- Per mesh (cached; rebuilt when the addressing changes): CSR structure from the LDU addressing,
  the agglomeration hierarchy from `GAMGAgglomeration`, GPU buffers.
- Per solve: copy diag/upper/lower/source/initial guess into shared buffers; on the GPU, recompute
  coarse coefficients, then run preconditioned CG in 32-bit; the outer refinement loop in 64-bit
  stops on OpenFOAM's tolerance, relTol or maxIter; copy the solution back; fill
  `solverPerformance` (initial and final residual in OpenFOAM's normalisation, iterations).
- **Parallel:** ranks send their local matrix (with processor-interface coefficients and global
  cell numbers) to the master rank, which assembles one global system (structure cached), solves it
  on the GPU and scatters the solution — the repartitioning idea of OGL. The other ranks wait.
- **Fallback:** if Metal is unavailable, the matrix is not symmetric, it has non-processor coupled
  interfaces, or the GPU solve fails to converge, the solve is handed to OpenFOAM's GAMG with the
  same controls and logged once.

**FluidCraft:**
- **Settings › Tools:** a "GPU solver plug-in" row (status per OpenFOAM version, Build/Rebuild),
  using the existing environment and process runner.
- **OpenFOAM page:** pressure solver choice "GPU (Metal)". When chosen and the plug-in is built,
  the case writer adds the `libs` entry and `solver metalAMGPCG;` for p, p_rgh and pcorr; when not
  built, it writes GAMG and says why.
- Console: `/openfoam/set pressureSolver gpu|gamg`, `/tools/build-gpu-solver`.

## Testing and go/no-go

Swift tests that run OpenFOAM (enabled when OpenFOAM is installed):
1. **Same answers:** cavity, cylinder (transient) and the 394k-cell pipe with GAMG and with
   `metalAMGPCG`: reports within 1·10⁻³ relative (steady) and the cylinder's Strouhal number and
   lift amplitude within run-to-run variation; residual histories in the same normalisation.
2. **Parallel:** the pipe on 6 ranks with the plug-in gives the serial plug-in's answer.
3. **Fallback:** a periodic case and a case with the plug-in missing both run, on GAMG.
4. **Timing:** wall time of the steady and the transient pipe, GAMG vs plug-in, 6 cores, printed.

**Go/no-go:** "GPU (Metal)" becomes the default only if the transient pipe is at least 1.1× faster
and nothing slows down. Otherwise it ships as an opt-in, marked experimental, with the measured
numbers in the technical reference; if it is slower everywhere, it is not shipped.

## Decisions

- Owner: build the linear-solver plug-in first; a full GPU port may follow later. Expected gain
  (~1.1–1.35× on an M3 Pro) accepted.
- Claude's calls (for review): AMG-preconditioned CG reusing OpenFOAM's agglomeration; 32-bit GPU
  work inside 64-bit iterative refinement; pressure only in v1; gather-to-master for parallel runs;
  build on the user's Mac from shipped source; fall back to GAMG on anything unsupported; the
  go/no-go rule above.

## First step (Claude's call)

Before anything else, prove the build route: compile a trivial `lduMatrix` solver with the installed
OpenFOAM's `wmake` into `FOAM_USER_LIBBIN`, load it from a case with `libs`, and run the cavity with
it. If the macOS OpenFOAM app cannot build user plug-ins that way, build the library with clang
directly against OpenFOAM's headers and libraries instead; if neither works, stop and report. The
plug-in is built for the installation a case runs with (FluidCraft can see more than one), and
rebuilt when that installation's version changes.

## Outcome (3 December 2026)

Built and measured. One change from the design: the multigrid hierarchy is FluidCraft's own
pairwise aggregation on the strongest couplings instead of OpenFOAM's GAMG agglomeration, because
in parallel runs OpenFOAM's agglomeration only covers each rank's cells while the GPU solves the
global system (serial runs measured the same: 9–11 iterations against 11). Go/no-go: the transient
pipe is 1.36× faster per time step on 6 ranks (pressure solve 1.86×), the steady pipe 0.96×; so
the default is **Automatic** (GPU for transient runs). Measurements and method are in
`Docs/Technical.md` (GPU section).

## Left to the builder

The Metal bridge technology, kernel design, smoother choice and its tuning, cycle parameters
(levels, sweeps, inner tolerance), buffer reuse, and the exact `wmake` invocation.
