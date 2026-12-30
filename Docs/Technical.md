# FluidCraft technical reference

This is the detailed reference: every module and setting, the validation results, building from
source, the command-line tool and the code layout. The [README](../README.md) is the short
introduction, and the [user guide](Guide/index.html) (Help › FluidCraft Guide in the app) explains
how to use it.

FluidCraft is the graphical interface; OpenFOAM is the solver. FluidCraft writes the setup as an
OpenFOAM case, runs it in an installed OpenFOAM and reads the results back into a Metal graphics
window. Since 1.4 a solver of FluidCraft's own on the GPU is a second choice for steady
incompressible cases (a preview; see "The GPU solver"). It adds only what OpenFOAM does not have: the setup pages and their mapping to OpenFOAM
dictionaries, application modules, CAD import and samples, standard initialization (values,
expressions, patches), in-app post-processing, Python post-processing scripts, physics-informed
neural networks and an AI assistant. FluidCraft had its own finite-volume solvers on the CPU until
November 2026; they are kept in the git history (tag `pre-openfoam-only-2026-11-24`).

## What is in it

**Modules** (the category buttons along the top of the window, each a dropdown, and the Module
selector)

| Category | Module | What you configure |
|---|---|---|
| Wind Energy | Wind Farm | rows × turbines, spacing (in D), rotor diameter, hub height, Ct, Cp, hub-height wind, terrain roughness z₀, domain margins, cells per diameter, turbulence model |
| Wind Energy | Wind-Turbine Rotor | radius, blade count, NACA aerofoil, design angle of attack, hub size, wind speed, tip-speed ratio, blade/far cell sizes, domain, turbulence model |
| Electronics Cooling | Air-Cooled Heat Sink | chip power and size, board size/thickness/material, heat-sink footprint, base, fin count/thickness/height, material, duct height, inlet speed and temperature, cell size |
| Electronics Cooling | Liquid Cold Plate | chip power, plate size, channel count/width/height, floor and lid, manifolds, plate material, coolant, inlet speed and temperature, cell size |
| General CFD & CAD | CAD Import & Analysis | your CAD file or one of nine samples, units, analysis type (external aerodynamics, internal flow, conjugate heat sink), flow direction and speed, fluid, solid, heat load, mesher, resolution, prism layers |
| General CFD & CAD | Tutorials & Validation | the textbook cases and the validation suite |
| General CFD & CAD | Custom Case | mesh generation or import, then the Setup and Solution pages |
| General CFD & CAD | Solver: OpenFOAM or GPU | what Calculate solves with: OpenFOAM, or FluidCraft's own solver on the GPU (preview) with its double-precision switch, tolerance and iteration limit |
| Pre & Post-Processing | Pre-Processing | mapFields from another case, setFields regions (box, sphere, cylinder) with field values, applyBoundaryLayer, full checkMesh |
| Pre & Post-Processing | Post-Processing | derived fields (vorticity, Q, λ₂, enstrophy, Courant, Péclet, Mach, wall shear, y⁺, wall heat flux, stream function, flow type, turbulence fields), line samples into the XY plot, iso-surfaces, streamlines, VTK and EnSight export, run after every solve or on demand |
| AI & Machine Learning | Physics-Informed Neural Network | mode (physics / hybrid / surrogate), layers, neurons, activation, Fourier features, Adam epochs, learning rate and decay, L-BFGS, batch sizes, loss weights, energy, device, seed, Python and PyTorch status with Install / Repair |
| AI & Machine Learning | AI Assistant | provider (Anthropic Claude, OpenAI-compatible, local Ollama), model, endpoint, effort, token limit, case summary on/off |

Each module appears once, in one category. Pre- and post-processing run OpenFOAM's own
utilities: `mapFields`, `setFields`, `applyBoundaryLayer`, `<solver> -postProcess`, `foamToVTK`
and `foamToEnsight`. FluidCraft writes their dictionaries and runs them as stages, so what you set
is exactly what OpenFOAM does.

Each case-building module makes the mesh and a complete OpenFOAM-ready setup (Build Case), or
builds and runs it (Build and Run); everything it sets stays editable on the Setup, Solution
and OpenFOAM pages. Module choices and parameters are saved with the case.

**Physics-informed neural networks**: the PINN module writes the open case as a training
problem (cell centres as collocation points; boundary faces with their conditions; optional
samples of the current OpenFOAM solution) plus a PyTorch script, and trains it with a Python
interpreter set in Settings › Machine Learning. Steady incompressible Navier–Stokes and
convection–diffusion of temperature are learned in non-dimensional form. Velocity, pressure,
no-slip and slip walls, outlets, fixed temperature, adiabatic, heat-flux and convection walls
all have loss terms. The prediction is loaded back as a solution, so contours, vectors,
pathlines, reports and XY plots work on it. Fluid regions only (no solid zones yet). "Set Up
PyTorch Environment…" creates `~/FluidCraft/pinn-env` with PyTorch and NumPy when you ask for it. From the command line: `fluidcraft-cli pinn cavity-re100 [--mode hybrid --solve] [--epochs N] [--device cpu|mps]`, or `fluidcraft-cli pinn case.fluidcraft`.

**AI assistant**: questions about the open case go to Claude (`claude-opus-5-5` by default,
Anthropic Messages API with adaptive thinking, selectable effort and server-side refusal
fallback), an OpenAI-compatible endpoint, or a local Ollama model. With "Send case summary" on,
each question carries the setup, boundary and cell-zone conditions, materials, mesh quality,
latest residuals, reports and recent warnings. API keys are kept in the macOS Keychain (or read
from `ANTHROPIC_API_KEY` / `OPENAI_API_KEY`), never in case files.

**Meshing**
- Structured block meshes (2D slabs and 3D, graded segments, rectangular obstacles, box-defined solid/porous cell zones, named patches) and a 2D cylinder O-grid, generated by OpenFOAM's **blockMesh**: FluidCraft cuts the axes into blocks wherever a segment, obstacle, zone box or patch rule changes and writes a `blockMeshDict` whose block gradings reproduce the specified spacing exactly (cell centres within 10⁻⁸); the O-grid is 8 curved blocks with `arc` edges.
- Gmsh workflow (uses `/Applications/Gmsh.app`): channel + cylinder, NACA 4-digit airfoil in a far field with boundary-layer quads, 3D pipe, and **CAD import** for external flow (body subtracted from a box) or internal flow, with inlet/outlet/far-field/wall named selections assigned automatically.
- **CAD formats**: exact B-rep geometry (STEP `.step/.stp`, IGES `.iges/.igs`, OpenCASCADE `.brep`, FreeCAD `.FCStd`, whose visible shapes are extracted from the document and combined) through Gmsh's OpenCASCADE kernel; triangulated surfaces (STL ASCII/binary with one region per `solid`, Wavefront OBJ with groups, PLY ASCII/binary, OFF, 3MF with one region per object, glTF 2.0 `.gltf/.glb` with node transforms and one region per mesh, AMF plain or zipped, VTK legacy polydata) read by FluidCraft, welded, cleaned and oriented. File units m/mm/cm/in/ft (3MF, AMF and glTF declare their own; large models are flagged as probably millimetres). Triangulated surfaces are split into smooth patches at a feature angle, reparametrized and remeshed by Gmsh; surfaces that must bound a volume are checked for open edges first.
- **SolidWorks and SolidCraft:**
  - SolidWorks: export STEP (AP214/AP242), IGES, STL or 3MF and open it directly. Native `.sldprt` and Parasolid files need a converter.
  - SolidCraft: its `.sc` designs open directly. FluidCraft runs SolidCraft's own `solidcraft-cli` to write exact STEP, the same bridge Draftwright uses. Its STEP, 3MF, STL and OBJ exports open too, and Rhino `.3dm` files go through SolidCraft when no other converter is set.
  - Units: the length unit a STEP file declares is used automatically. Files from the bare OpenCASCADE writer (Gmsh) are not trusted, because they always say millimetres.
- **Region to simulate** (CAD Import & Analysis, external flow and the conjugate duct):
  - Domain margins in body lengths: upstream, downstream, beside, below, above.
  - A body standing on the ground: the floor is a wall, optionally moving at the free-stream speed (rolling road), and it is left out of the body forces.
  - A refinement box with its own cell size: a Gmsh Box field, or the snappyHexMesh refinement box.
  - 3D CAD meshes are cleaned with Gmsh's Netgen optimiser.
- **Native CAD formats** (SolidWorks `.sldprt/.sldasm`, CATIA `.CATPart/.CATProduct`, Parasolid `.x_t/.x_b`, Creo/NX `.prt/.asm`, Inventor `.ipt/.iam`, Solid Edge `.par/.psm`, Rhino `.3dm`, ACIS `.sat/.sab`, JT, IFC): their kernels are proprietary and no open reader exists, so FluidCraft runs a converter you configure (Settings › Native CAD formats, `FLUIDCRAFT_CAD_CONVERTER`, or `--converter`), a command with `{input}` and `{output}` placeholders such as CAD Exchanger's `ExchangerConv -i {input} -e {output}`, and meshes the STEP it writes. The command is run directly without a shell, with the placeholders substituted per argument, so a file name can never act as a command. It is read only from preferences, the environment or the command line, and never from case files. Without a converter, FluidCraft explains how to export STEP instead.
- **Internal-flow openings** are found from the geometry: planar caps on the body's bounding box are grown across shared edges; caps at the two ends of the flow direction become `inlet`/`outlet` (`inlet2`… when there are several), and smaller caps on the other sides become extra outlets (`outlet_ymax`, `outlet_zmin`…), so elbows, tees and manifolds get every opening named without any setup. A rectangular duct's side walls are not mistaken for openings because they cover the whole face of the box. This works for STEP/IGES (a coarse probe triangulation finds the caps, then the exact CAD faces are selected), triangulated files and snappyHexMesh.
- **snappyHexMesh meshing of CAD** (needs OpenFOAM): background block sized from the body, `surfaceFeatureExtract`, surface and feature refinement levels, a refinement box around the body and its wake, prism layers (relative or absolute first-layer thickness), mesh-quality limits, `locationInMesh` found automatically with an inside/outside ray test, serial or `mpirun` parallel meshing with `reconstructParMesh`, `checkMesh`, then the polyMesh is imported with each STL solid/OBJ group as its own patch. STEP/IGES are tessellated with Gmsh first, at a size tied to the finest surface level.
- **3D prism boundary layers** on the Gmsh pipe and CAD meshes (and on any imported 3D mesh from the command line): first-layer height, growth rate and number of layers, with a y⁺ calculator that sizes the first layer. FluidCraft writes the Gmsh mesh as a polyMesh and runs **snappyHexMesh's layer addition only** (no castellation or snapping) on its wall patches; the layers slide along inlets, outlets and symmetry planes, and snappyHexMesh reports the thickness reached per patch.

  ![Prism layers in the turbulent pipe tutorial](prism-layers.png)
  *Cross-section of the turbulent pipe tutorial: 14 graded prism layers added by snappyHexMesh to the Gmsh tetrahedra (half the requested thickness reached, wall y⁺ ≈ 0.5).*
- **CAD Analysis** (Meshing › CAD Analysis, File › Import CAD for Analysis…, `fluidcraft-cli cad-analysis`): choose a CAD file and an analysis type: external aerodynamics (drag, lift), internal flow (pressure drop, flow split) or electronics cooling / heat sink (conjugate). FluidCraft sizes the enclosure and cells from the model, picks laminar or k-ω SST from the Reynolds number, sizes the first prism layer, meshes the model with Gmsh or snappyHexMesh, and sets up materials, boundary conditions, reference values and reports. For heat sinks, the solid and the surrounding air are meshed together with a conformal interface (OpenCASCADE BooleanFragments), and the heat load enters through the solid's lowest face.
- **CAD samples** (File › CAD Samples, `fluidcraft-cli samples`): eight parametric OpenCASCADE models saved as STEP, so each behaves exactly like a file from a CAD system:
  - a sphere
  - an Ahmed body with a 25° slant
  - a NACA 0012 wing at 4°
  - a 90° pipe elbow
  - a mixing tee
  - a 9-fin plate-fin heat sink
  - a twisted and tapered NACA 4412 wind-turbine blade, lofted through six sections
  - a three-blade rotor
- Importers: OpenFOAM's own converters do the work. ASCII Fluent `.msh`/`.cas` files go through `fluentMeshToFoam` (2D meshes extruded with `-2D`, cell zones kept; `fluent3DMeshToFoam` when a 3D mesh has shapes `fluentMeshToFoam` cannot build), and FluidCraft restores Fluent's boundary types (velocity-inlet, pressure-outlet, …) and solid zones from the file's zone sections. 3D Gmsh `.msh` 2.2/4.1 files, including the meshes FluidCraft's Gmsh templates and CAD analysis generate, go through `gmshToFoam`. FluidCraft's own readers remain only for what those converters cannot read: binary Fluent files, binary or 2D Gmsh files (extruded one cell thick), Gmsh files that reuse a physical tag in two dimensions (`gmshToFoam` would mix up their names), and any file when OpenFOAM is not installed. The app and `fluidcraft-cli mesh-info` say which converter read the file. OpenFOAM `polyMesh` (ASCII/binary/gzip) is read directly. Fluent HDF5 (`.cas.h5`) is not supported.
- Exporters: Fluent ASCII `.msh` (one contiguous cell section per zone with per-cell element types, so `fluentMeshToFoam` and Fluent read it), OpenFOAM case (mesh with cell zones, `0/`, `constant/`, `system/`, `Allrun`) for any of the applications below, ParaView `.vtu` (polyhedral cells), CSV.
- Mesh check: Fluent-style orthogonal quality, aspect ratio, non-orthogonality, volume statistics; zone renaming/retyping.

**Case setup** (Fluent vocabulary, written as OpenFOAM dictionaries)
- General: pressure-based or density-based (rhoCentralFoam), steady or transient, gravity, operating conditions.
- Models: laminar, k-ω SST, standard and realizable k-ε, Spalart–Allmaras (more on the OpenFOAM page); energy; passive (user-defined) scalars.
- Materials: constant, Boussinesq, incompressible-ideal-gas and ideal-gas density; constant, power-law and Sutherland viscosity; solids with isotropic or orthotropic conductivity; a material library.
- Cell zones: solid zones (conjugate heat transfer), porous zones (Darcy + inertial), MRF rotating zones, actuator disks, momentum and energy sources (constants or expressions).
- Boundary types: velocity inlet, mass-flow inlet, pressure inlet/outlet with backflow, outflow, wall (stationary/moving/rotating, no-slip/slip, temperature/heat-flux/convection, roughness), symmetry, pressure far field, atmospheric-boundary-layer inlets.
- Named expressions (`4*Umax*y*(H-y)/H^2`, functions of x, y, z, t) anywhere a value is entered.
- Initialization: *standard* (uniform values, expressions of x, y, z, or the values of a boundary zone, plus box/sphere/cylinder patches) is computed by FluidCraft and written as nonuniform `0/` fields, and can be inspected with Initialize before the run; *hybrid* runs OpenFOAM's `potentialFoam` as the first stage (incompressible cases with an inlet). Patches apply to both: potentialFoam computes the velocity from the boundary conditions alone, so with hybrid initialization the velocity patches are put on its result by a stage of their own (`setExprFields`), before the solver starts.
- Report definitions (surface averages, integrals, mass flow, volume statistics, forces, drag/lift/moment coefficients, heat transfer rate) become OpenFOAM function objects where OpenFOAM has one, and are evaluated by FluidCraft on the loaded results otherwise.

**OpenFOAM** (ESI OpenFOAM v2xxx; built on Chisel's OpenFOAM driver)
- Calculate writes the case, runs it stage by stage (`checkMesh`, `decomposePar`, optional `potentialFoam`, the solver under `mpirun -np N … -parallel`, `reconstructPar`, user stages), streams residuals into the Scaled Residuals plot and report definitions into Report Plots, and loads the latest time back into FluidCraft. Contours, vectors, pathlines, XY plots, reports, VTK export and `.fluidcraft` packages then work on the OpenFOAM solution. Stop terminates the run cleanly.
- Installations are found automatically: the openfoam.com `.app` (its disk image is mounted on demand), a source/Homebrew tree with `etc/bashrc`, or a bundle such as SimFlow's. Cases run in `~/FluidCraft/<title>` by default because OpenFOAM rejects paths with spaces; FluidCraft refuses to clean a non-empty folder that is not an OpenFOAM case.
- Applications: simpleFoam, pimpleFoam, pisoFoam, icoFoam, potentialFoam, buoyantBoussinesqSimpleFoam/PimpleFoam, buoyantSimpleFoam/PimpleFoam, rhoSimpleFoam, rhoPimpleFoam, rhoCentralFoam, chtMultiRegionSimpleFoam/chtMultiRegionFoam, chosen automatically from the setup (steady/transient, energy, Boussinesq/incompressible-ideal-gas/ideal-gas density, density-based, solid zones; LES/DES pick a transient solver) or set by hand.
- **Conjugate heat transfer**: a mesh with solid cell zones is split into one fluid region and one region per solid zone, with each fluid–solid or solid–solid face pair written as `mappedWall` patches and coupled by `turbulentTemperatureRadCoupledMixed`. Solids get `heSolidThermo` from their material, external thermal conditions and volumetric heat sources (constant or expression). The run uses `-allRegions`/`-region` utilities in serial or parallel, and the regions are mapped back onto the FluidCraft mesh, so the temperature field is continuous across fluid and solid for post-processing.
- **Multiple fluids, radiation, rough walls**: each fluid material in a conjugate case becomes its own region, so an air-cooled board and a water cold plate can share one case. Radiation uses fvDOM (discrete ordinates, transparent or participating gas) or P1, with wall emissivity; solid–fluid interfaces exchange radiative flux through `qr`, and the case switches to buoyantSimple/PimpleFoam. Orthotropic solids are written as `constAnIso`. Atmospheric-boundary-layer inlets become `atmBoundaryLayerInlet*`, rough terrain becomes `atmNutkWallFunction` with z₀, and actuator disks become `actuationDiskSource` (Froude, sampling the wind at an upstream point). MRF zones whose patches are not axisymmetric about the rotation axis are flagged.
- **Robust on tetrahedral CAD meshes**:
  - Scalars convected at second order get cell-limited gradients.
  - Meshes with tetrahedra use Green–Gauss gradients. OpenFOAM's least-squares gradient seeds a slow instability in near-wall tetrahedra with two boundary faces.
  - The non-orthogonal correction is limited from 60°, with an extra corrector.
  - Heat-transfer cases get a `limitTemperature` safety net.
- Turbulence: every model on the Models page plus RNG and Launder–Sharma k-ε, Wilcox k-ω, LES (Smagorinsky, WALE, k-equation, dynamic k-equation) and DES/DDES/IDDES (Spalart–Allmaras and k-ω SST), with Spalding, log-law or low-Re wall treatment and the LES filter width.
- Mapped from the FluidCraft setup: materials (constant, power-law, Sutherland viscosity; constant, Boussinesq, incompressible and ideal-gas density), every boundary type including expression profiles (written as nonuniform lists when they vary in space, and as OpenFOAM `exprFixedValue` conditions when they vary in time: velocity, pressure and temperature), moving/rotating/slip walls, temperature, heat-flux and convection walls, turbulence inlet specifications, pressure far field, gravity, porous zones (DarcyForchheimer), momentum and energy sources (fvOptions; expression sources become `exprField` sources evaluated by OpenFOAM at cell centres and time), MRF zones, passive scalars (scalarTransport), reports (forceCoeffs, forces, surfaceFieldValue, volFieldValue), y⁺, wall shear stress, probes, data sampling (fieldAverage), schemes and relaxation. Initial fields come from the Initialization page (standard initialization written as `0/` fields, or potentialFoam for hybrid), the current solution (so a run continues from loaded results), uniform values or potentialFoam; a run can also restart from the latest OpenFOAM time.
- Gravity and open boundaries. The buoyant solvers work with p_rgh = p − ρ g·(height above a reference), and FluidCraft writes for them what a still atmosphere outside needs:
  - The pressure given for a pressure outlet, a pressure inlet (total pressure) or a far field is the static pressure at the reference height, the middle of the mesh along gravity. To it FluidCraft adds the weight of the still fluid outside between that height and each face, written per face as the `p` of `prghPressure` or the `p0` of `prghTotalPressure` (OpenFOAM takes the weight of the fluid at the boundary off again). Openings at different heights with the same pressure therefore mean fluid at rest, and the pressure read back at an opening is the given pressure plus the outside fluid's weight above or below mid-height (about 12 Pa per metre in air).
  - The fluid outside an opening has the density of the case's fluid at the temperature given for that boundary, so fluid entering there is in balance with the pressure imposed there; openings with the same settings have the same outside density. With *Specified operating density* (General › Operating Conditions) that one density is used at every opening instead, which is Fluent's convention. Two openings at different temperatures without an operating density each face still fluid of their own temperature, with the given pressures holding at the same reference height.
  - The run starts with the fluid's weight carried: `0/p` is hydrostatic and `0/p_rgh` holds the pressure of the Initialization page (a loaded solution is written as it is, and its weight is taken off for `p_rgh`).
  - `constant/hRef` puts OpenFOAM's own reference height at the same mid-height (one height for all regions of a conjugate case). OpenFOAM's default is the coordinate origin, wherever the geometry happens to sit; the further that is from where the density changes, the more p_rgh has to move whenever the temperature does, and a steady run stalls. The reference does not change a converged answer.
  - Densities are worked out with OpenFOAM's gas constant (8314.4701 J/(kmol K), from the constants in its `etc/controlDict`), not today's 8314.4626: a difference in the seventh digit is enough to set still air drifting.
  - Without gravity, or in a solver without p_rgh, nothing of this is written and cases are as before.
- Also on the OpenFOAM page:
  - Run control: start from latest/start time, stop at end time / write now / next write, runTimeModifiable, compression, time precision.
  - A velocity limiter (`limitVelocity`).
  - More function objects: residuals (`solverInfo`), Courant and Mach numbers, pressure coefficient, wall heat flux, turbulence fields, λ₂, and cutting planes written as VTK surfaces.
  - `runTimeControl`, which stops a run when a chosen report settles.
  - **Case Files**: a preview of every generated dictionary and field file, any of which can be replaced by your own text. Replacements are written last and listed for approval when a case is opened from disk.
  - **Periodic patches** (Boundary Conditions › Periodic): any two patches become a `cyclicAMI` pair with a translation (from the patch centroids or given) or a rotation (axis, centre, angle), for matching or non-matching faces. `meanVelocityForce` drives a closed periodic flow.
  - **Baffles** (OpenFOAM page › Baffles and Periodic Flow): fans with a fan curve (Q, Δp), porous jumps (screens, filters, perforated plates: D, I, L) and zero-thickness walls. FluidCraft writes `createBafflesDict`, with the faces cut by a disk, plate or box, and runs OpenFOAM's `createBaffles` before the solve.
- OpenFOAM settings exposed in the app: installation and case directory, application, turbulence and wall treatment, endTime/deltaT overrides, adjustable time step (maxCo, maxDeltaT), write interval/format/precision/purgeWrite, every fvSchemes entry, linear solver/smoother/preconditioner/tolerances per equation group, SIMPLE/PIMPLE/PISO correctors, consistent, momentum predictor, outer-loop residual control, residualControl, relaxation factors, cores and decomposition method, function objects, raw boundary conditions for any field on any patch, text appended to any generated dictionary, extra files (e.g. `topoSetDict`) and custom stages (e.g. `topoSet`, `setFields`, `postProcess`). Every case also gets an `Allrun`/`Allclean` that runs from a terminal. Custom stages may only start OpenFOAM applications (programs in `FOAM_APPBIN`, `FOAM_SITE_APPBIN` or `FOAM_USER_APPBIN`), and their words are quoted, never interpreted by a shell. A case opened from disk that carries stages, raw function objects, dictionary text, raw boundary conditions or extra files lists them and asks for approval before FluidCraft first writes or runs it, because OpenFOAM features such as `systemCall`, `#codeStream` and coded boundary conditions can run programs.
- More OpenFOAM settings, each tested on OpenFOAM v2606 (`FoamSettingsMoreTests`):
  - **Turbulence:** k-ω SST-SAS, SST Langtry–Menter transition (ReThetat, γ), GEKO, the LRR and SSG Reynolds-stress models (R, ε), LES sigma and Deardorff differential stress, plus any model coefficient (`<model>Coeffs`, e.g. Cmu, betaStar, Cs).
  - **Boundary conditions per patch** (OpenFOAM page › Boundary Conditions):
    - Inlets: volumetric flow rate; synthetic LES inflow (turbulentDFSEMInlet, from the intensity, length scale and inflow height); a velocity profile from a CSV file of points (timeVaryingMappedFixedValue, written to `constant/boundaryData`).
    - Inlets and outlets: fan curves (fanPressure).
    - Outlets: non-reflecting (advective, or waveTransmissive for compressible solvers).
    - Walls: sand-grain roughness (nutkRoughWallFunction with Ks and Cs).
  - **Thermophysical models:**
    - Transport: const, Sutherland or polynomial μ(T), κ(T).
    - Thermo: constant Cp, JANAF NASA polynomials (with an air preset) or polynomial Cp(T).
    - Equation of state: perfect gas, incompressible perfect gas, ρ = const, perfect fluid, Peng–Robinson real gas, polynomial ρ(T) or Boussinesq.
    - Combinations OpenFOAM is not compiled for are refused, with a list of the ones it has. The energy form (enthalpy or internal energy) follows what OpenFOAM offers.
  - **fvOptions:** blade-element rotors (rotorDisk: blade sections and an airfoil table), fixed-temperature zones (fixedTemperatureConstraint) and velocity damping (velocityDampingConstraint).
  - **Run control and solvers:** writeControl (time steps, simulated, wall-clock or CPU time), pressure reference point and value, hierarchical/simple decomposition split and order, and the linear-solver extras (minIter, nSweeps, GAMG pre/post sweeps, mergeLevels, cacheAgglomeration).
  - **Time averaging:** fieldAverage with any fields, variance, a start time and a window.
  - **Adaptive mesh refinement** (dynamicRefineFvMesh) of hexahedral meshes in transient runs, on a field or an OpenFOAM expression such as `mag(U)`.
- FluidCraft expressions are translated to OpenFOAM's expression syntax (`x` → `pos().x()`, `t` → `time()`, `^` → `pow`, `if(c,a,b)` → `c ? a : b`, named expressions inlined).

**App**
- Outline tree with task pages for every Setup/Solution/Results node, Metal graphics window (contours smooth or banded, vectors, pathlines, mesh, planes and iso-surfaces, feature-edge outlines, axis triad, five colormaps), scaled-residual and report plots, XY plots, a console with text commands, `.fluidcraft` case packages (case + mesh + data), PNG export with legend, 19 tutorials (meshed with blockMesh or Gmsh, solved with OpenFOAM) and an in-app validation suite. The four engineering tutorials are:
  - **Wind farm:** three 80 m turbines in a row as actuator disks in a 10 m/s atmospheric boundary layer, k-ε with rough ground.
  - **Wind-turbine rotor:** the lofted three-blade rotor in a rotating MRF zone at tip-speed ratio 6, k-ω SST, reporting torque coefficient and thrust.
  - **Air-cooled heat sink:** a 10 W chip on an FR-4 board under an aluminium heat sink in a 2 m/s duct.
  - **Liquid cold plate:** a 100 W chip under a copper plate with four water channels.

## Validation

Every number here is OpenFOAM v2606's solution, meshed and set up by FluidCraft, read back and
measured by FluidCraft's post-processing (`fluidcraft-cli validate …` or the app's Validation Suite, on
an M3 Pro). A pass therefore checks the whole chain: block meshing with blockMesh, Gmsh meshing,
case writing, the OpenFOAM run and reading the fields back.

| Case | Quantity | Reference | Result |
|---|---|---|---|
| Lid-driven cavity Re=100, 64² (simpleFoam) | max \|u − u_Ghia\| / max \|v − v_Ghia\| | Ghia et al. 1982 | 0.0044 / 0.0091 (6 s) |
| Lid-driven cavity Re=1000, 128² | max \|u − u_Ghia\| / max \|v − v_Ghia\| | Ghia et al. 1982 | 0.0044 / 0.0130 (11 s) |
| Natural convection Ra=10⁵, 64² (buoyantBoussinesqSimpleFoam) | Nusselt number, u_max, v_max | 4.519, 34.73, 68.59 (de Vahl Davis 1983) | 4.526 (+0.15 %), 34.83, 68.89 |
| Flat plate, k-ω SST, Re=5×10⁶ | Cf at x = 0.97 | Kármán–Schoenherr 0.00283 | 0.00266 (−6 %, a known property of SST here) |
| Flat plate, Spalart–Allmaras | Cf at x = 0.97 | Kármán–Schoenherr 0.00281 | 0.00275 (−2.1 %) |
| Schäfer–Turek 2D-1 (Gmsh, 35k cells) | C_D / Δp / C_L | 5.57–5.59 / 0.1172–0.1176 / 0.0104–0.0110 | 5.579 / 0.1174 / 0.0085 (see notes) |
| Cylinder Re=100, O-grid (pimpleFoam, 4 outer correctors) | St / C_D mean / C_L amplitude | 0.164–0.166 / 1.33–1.35 / 0.32–0.34 | 0.1647 / 1.341 / 0.325 (15 settled periods from t = 100) |
| Sod shock tube, 400 cells (rhoCentralFoam, Kurganov) | L1 density error at t = 0.2 | exact Riemann solution | 0.0019 |
| Mach 2.5, 15° ramp (rhoCentralFoam) | p₂/p₁ | 2.4696 (oblique-shock theory) | 2.4687 |
| Turbulent pipe Re=20 000, SST, Gmsh tetrahedra + 14 snappyHexMesh layers (394k cells, wall y⁺ 0.48) | Darcy f from dp/dx / from wall shear, x/D 5.5–8.5 | Petukhov 0.02615 (pipe not fully developed, see notes) | 0.02539 (−2.9 %) / 0.02394 (−8.5 %) |

**OpenFOAM v2612** (released December 2026; checked on 24 December 2026 on an M5 Max, with v2606
beside it). `fluidcraft-cli validate all --cores 4` passes all 17 checks on both versions, the
steady and compressible cases with the same numbers to the digits shown above, and the test suite
passes on both. The cylinder wake varied between identical runs on either version at the time
(seven runs on v2606: St 0.1630–0.1647, mean C_D 1.324–1.340; eight on v2612: 0.1641–0.1646 and
1.334–1.339, and one that missed the band with 0.1574 and 1.291): potentialFoam's initialisation
replaced the velocity kick meant to start the shedding, so it started from round-off, settled near
t = 120, and the measurement from t = 100 depended on when. Since 29 December 2026 the kick is put
on potentialFoam's velocity, which has the wake settled by t = 80, and the measurement takes only
settled periods (both in the notes below): five runs on each version gave St 0.1647 and mean C_D
1.3407 every time, with a lift amplitude of 0.3245–0.3246. Two things changed in v2612 that
FluidCraft has to know about:
- **Linear-solver interface.** A solver now receives the coefficients of all coupled boundaries as
  one field with an offset per interface, where it used to receive one field per interface. The GPU
  pressure plug-in's source compiles for either (it asks `OPENFOAM >= 2612`, the version number
  OpenFOAM's `wmake` defines); FluidCraft 1.4's source did not compile for v2612, so its runs there
  said so and used GAMG.
- **Wall shear stress.** The `wallShearStress` function object now writes only the part of the
  viscous stress that lies along the wall; up to v2606 it wrote the whole viscous stress on the
  wall. FluidCraft sums that field for the viscous part of its force and moment reports, which on
  v2612 then differed from OpenFOAM's own `forceCoeffs` (Schäfer–Turek C_D 5.568 against 5.578;
  2.7 % on a coarse cylinder). FluidCraft now writes `wallTraction true;`, v2612's switch for the
  earlier output, which earlier versions ignore: the two agree again on both versions
  (`FoamPhysicsTests.forcesMatchOpenFOAMsOwn`).

With several OpenFOAM versions installed FluidCraft uses the newest, a case can name another
(OpenFOAM › Installation), and the environment variable `FLUIDCRAFT_OPENFOAM` (a version such as
`v2606`, or the path of an OpenFOAM `.app`, tree or `etc/bashrc`, which may be outside the usual
places) puts one first for the tests and the command-line tool.

OpenFOAM integration tests (`swift test`, each checked against an exact or independent result):

| Case | Quantity | Reference | Result |
|---|---|---|---|
| Composite wall, two solids k = 1 / 4 (chtMultiRegionSimpleFoam) | T profile / heat flux | exact: 400→320→300 K, 160 W/m² | within 0.01 K / 2 % |
| Stagnant fluid slab against a solid (fluid–solid coupling) | T profile / heat flux | exact series resistance | within 0.01 K / 2 % |
| Taylor–Couette with an MRF zone around the rotor | u_θ at r = 0.75, 1.25, 1.6 | exact A r + B/r | within 0.7 % |
| Channel, ideal gas at M ≈ 3·10⁻⁴ (rhoSimpleFoam) | pressure drop | simpleFoam on the same mesh | within 3 %, mass conserved to 10⁻³ |
| Heated ceiling (50 W/m², Richardson number about 65), incompressible ideal gas with gravity (buoyantSimpleFoam) | heat out of the outlet, at 1000, 1500 and 3000 iterations | 0.2 W added at the wall | −0.12 %, −0.06 %, −0.06 % (stops by itself at iteration 1431; checked to 0.5 %); no inflow at the outlet |
| The same on 2 cores, stopped at 600 iterations and continued | heat out / outlet pressure | 0.2 W / the outside air's weight at every face | −0.06 % / within 2·10⁻⁹ Pa |
| The same channel without heating, gravity on and off, with a velocity inlet or a total-pressure inlet | velocity field | identical (gravity moves nothing in air of one density) | within 3·10⁻⁶ m/s of 0.1 to 0.16 m/s; no inflow at the outlet |
| Still air at 300 K in a box with a low and a high opening at the same pressure (buoyantSimpleFoam with an outlet or a total-pressure inlet above, with an operating density, buoyantBoussinesqSimpleFoam, buoyantPimpleFoam, chtMultiRegionSimpleFoam beside a solid) | largest speed / pressure at the openings | at rest / ± the weight of 0.15 m of air | below 5·10⁻⁸ m/s / within 10⁻⁶ Pa |
| Natural-convection cavity, Ra = 10⁴, height reference at mid-height and at the origin | velocity, static pressure, wall heat | identical | within 10⁻⁷ of each |
| Periodic plane channel (cyclicAMI + meanVelocityForce) | u(y) | exact Poiseuille profile 6Ū y(H−y)/H² | within 2 % of u_max |
| Fan baffle with a flat 0.5 Pa curve (createBaffles, fan) | inlet pressure change | −0.5 Pa | within 0.05 Pa |
| Porous jump, Darcy only, uniformJump (porousBafflePressure) | inlet pressure change | D μ Ū L | within 5 % |
| Heater zone with a source `2e4*(1 + x)` and inlet `0.1*(1 + 10*t)` | inlet mass flow at t = 0.1 | 1.225 × 0.2 × A | within 10⁻³ |

Mesh checks: block meshes reproduce the spec's graded spacing (cell centres within 10⁻⁸), obstacles, patch rules and cell zones; the O-grid fills the annulus; snappyHexMesh layers on a tetrahedral cube keep its volume (to 4·10⁻⁶) with the first layer at the requested height. CAD → snappyHexMesh: an STL sphere (external flow, 3 layers, 4 cores) gives 364k cells with checkMesh OK and 100 % layer coverage; a STEP sudden expansion written in millimetres is snapped and layered to a fluid volume of 2.548 m³ against the exact 2.553 m³. Every CAD format meshes the same sphere to the same domain; internal flow finds every opening of a STEP tee and elbow in Gmsh and snappyHexMesh (tee: checkMesh OK, 98 % layer coverage).

**Engineering tutorials and CAD analysis** (OpenFOAM v2606, re-measured on 25 November 2026 after the switch to OpenFOAM's mesh converters; 4 cores on an M3 Pro). Energy balances are exact references; the rest are cross-checks.

| Case | Quantity | Reference | Result |
|---|---|---|---|
| Liquid cold plate (67 200 hex cells, laminar water, FR-4 board; 2000 iterations, 45 s) | heat into water / Δp / chip T_max | 100 W in | 99.89 W / 37.60 Pa / 342.97 K |
| Air-cooled heat sink (73 968 hex cells, SST; 1500 iterations, 68 s) | heat into air / Δp / chip T_max | 10 W in | 9.998 W / 1.346 Pa / 334.03 K |
| Cooled chip CHT tutorial (3000 iterations, 34 s) | inlet pressure / chip T_max / heat out | 0.2 W in | 0.023266 Pa / 371.83 K / 0.19990 W |
| CAD heat sink sample (Gmsh tetrahedra via gmshToFoam, conjugate, 158k cells) | heat into air / solid T_max | 10 W in | 9.98 W / 309.6 K (checkMesh flags one sliver tetrahedron in the solid, aspect ratio 5800) |
| CAD NACA 0012 wing sample (AR 4, 4°, 49k coarse tetrahedra; snappyHexMesh adds no layers at the sharp trailing edge) | C_L / C_D (planform reference) | lifting-line C_L ≈ 0.29 | 0.138 / 0.085 (coarse mesh under-predicts lift) |
| CAD example `Examples/CAD/manifold.step` (mm), dead-ended header, water 0.5 m/s, SST, 44 698 cells (tetrahedra + 12 snappyHexMesh layers) | branch flow split / mass balance | mass conservation; dividing-manifold trend | 32.1 / 33.1 / 34.8 % (rising toward the closed end); in = out to 2·10⁻⁵ |
| Wind farm, 3 actuator disks, ABL, k-ε | disk-averaged wind speed, turbines 1–3 | 1-D momentum theory: 7.5 m/s at the first disk | 8.08 / 7.68 / 7.51 m/s (converged in 275 iterations, 26 s) |
| Wind-turbine rotor, MRF, SST (197 799 tetrahedra via gmshToFoam) | C_m (C_p = 6 C_m) / thrust | — | 0.0345 (C_p ≈ 0.21) / 102.0 N |
| PINN, lid-driven cavity Re = 100 (physics only, 6×64 tanh, 10 000 Adam + 2000 L-BFGS, CPU, 7.0 min) | max \|u − u_Ghia\| / max \|v − v_Ghia\| | Ghia et al. 1982 | 0.024 / 0.025 |
| PINN, same cavity, hybrid (physics + 4096 OpenFOAM samples, 3000 Adam + 1000 L-BFGS, Apple GPU, 2.3 min with the CFD run) | max \|u − u_Ghia\| / max \|v − v_Ghia\| | Ghia et al. 1982 (the OpenFOAM data itself: 0.0044 / 0.0091) | 0.0059 / 0.0084 |

**Notes on behaviour found during validation**
- Schäfer–Turek lift (1/500 of the drag) is not mesh-converged on unstructured Gmsh meshes: OpenFOAM gives 0.0085, 0.0138, 0.0115, 0.0130 and 0.0105 on meshes of 35k–114k cells while the drag stays at 5.578–5.581. The validation suite checks it only to ±30 %; drag and Δp are the real checks.
- The cylinder wake needs PIMPLE outer correctors at Δt = 0.05 (Courant number above 1 near the cylinder): in PISO mode (1 outer corrector) the lift amplitude came out 0.41, 25 % high, and the mean drag 1.375.
- A wake that is still growing sheds more slowly and with less drag than a settled one: in the period where the cylinder's lift amplitude is 0.6 % short of its final value, the Strouhal number and the mean drag are about 0.15 % low, and at 45 % of the final amplitude they are 19 % and 16 % low. Averages from a fixed time therefore depend on when the shedding started. The Strouhal number, mean drag and lift amplitude are measured over whole periods of the settled oscillation only: the last periods of the run, counted back from its end for as long as a period's lift amplitude stays within 0.5 % of the last one's, and never fewer than four (the amplitude closes about half of the remaining distance per period, so four such periods mean the last has arrived). With the kick the cylinder's wake is settled by t = 80, and all 15 periods between t = 100 and t = 200 count (`Benchmarks.analyseShedding`, `SheddingMeasurementTests`).
- Hybrid initialization is OpenFOAM's potentialFoam where it applies (incompressible, single region, with an inlet); elsewhere — compressible, thermal or conjugate cases — FluidCraft writes uniform free-stream fields from the inlets, with the far-field speed from its Mach number. Starting the Mach 2.5 ramp from rest made rhoCentralFoam fail.
- potentialFoam sets the velocity inside the domain to zero before it solves, so nothing of the velocity in `0/U` survives it, a patch included (patches of pressure, turbulence and scalars do: it leaves those fields alone). Up to 1.4.1 a velocity patch with hybrid initialization, the default, was therefore lost without a word in the log. FluidCraft now writes the velocity patches as two fields of their own (`0/fluidcraftPatchKeep`: 0 for a component a patch sets, 1 elsewhere; `0/fluidcraftPatchValue`: the values), which `decomposePar` splits like any field, and `setExprFields -dict system/fluidcraftVelocityPatches` blends them into potentialFoam's velocity: the cells and values are the ones a standard initialization would patch. potentialFoam then runs without `-writephi`, so the solver computes its first fluxes from the patched velocity (`VelocityPatchTests`).
- potentialFoam takes the boundaries that fix the pressure for the places where its flow leaves. A p_rgh solver (of those, hybrid initialization starts the Boussinesq ones with potentialFoam) has them in `0/p_rgh`; its `0/p` is `calculated` on every boundary, which potentialFoam reads as the potential held at zero all round, walls and inlet included. Up to 1.4.1 it was given `0/p` and returned almost no flow: about 0.0001 m/s in a channel with a 1 m/s inlet, with up to 0.3 m/s sideways beside the inlet. It is now run with `-pName p_rgh` when the case has a pressure boundary, and the solver starts from the potential flow (1.00000 m/s in every cell of that channel, on one core and on two, v2606 and v2612; `VelocityPatchTests`). A p_rgh case with no pressure boundary is written as before.
- Wind farm: OpenFOAM's wakes recover faster than a Jensen engineering wake model, which puts turbine 2 at about 0.88 of turbine 1. That is the known bias of the standard k-ε model, whose eddy viscosity is too high in wakes. The realizable k-ε model or a finer mesh (the module's *cells per diameter*) is the first thing to try.
- Prism layers at sharp edges: snappyHexMesh collapses layers where they would fold (trailing edges, wing tips) and reports the thickness reached per patch; CAD Analysis also checks the face pyramids and keeps the mesh without layers if they fold.
- The 10-diameter turbulent pipe starts from a 1/7-power profile and is not fully developed (wall shear still falls at x/D = 9); compare it with other OpenFOAM runs, not with the fully developed correlations.
- Steady RANS of the 3D mixing tee does not converge (the jet-in-crossflow separation is unsteady), so that tutorial runs transient.
- OpenFOAM's heRhoThermo Boussinesq enthalpy includes p/ρ, so with the benchmark's Cp = 1 a 10 Pa hydrostatic change looks like 10 K and buoyantSimpleFoam diverges. Constant-density and Boussinesq heat transfer therefore use buoyantBoussinesqSimpleFoam/PimpleFoam, which solve temperature directly. Those solvers have no SIMPLEC, so a SIMPLEC setup is written as SIMPLE with OpenFOAM's buoyant-tutorial relaxation (p 0.7, U 0.3, T 0.5).
- rhoCentralFoam is explicit, so FluidCraft always runs it with an adjustable time step: the first step is sized from the smallest cell and the fastest acoustic wave, and maxCo is capped at 0.2 (the OpenFOAM tutorials' value; 0.5 diverged on the ramp). A steady density-based setup runs its iteration count as pseudo-time steps. Supersonic inflow (inlet or far-field Mach ≥ 1) fixes U, p and T at the inflow and extrapolates them at pressure outlets; a far field is specified by Mach number.
- On a square (non-axisymmetric) MRF zone with no moving walls, the exact solution is quiescent, but OpenFOAM shows spurious flow at the zone boundary, a known MRF artefact. MRF zones should be surfaces of revolution, as in the Taylor–Couette check.
- Steady heat-transfer cases use PBiCGStab/DILU for the energy equation and relax it to 0.7 at most. With smoothSolver, the diffusion-dominated first iteration of a heated channel did not converge, and the density collapsed.
- The residuals plotted are OpenFOAM's initial residuals (what residualControl judges), mapped onto FluidCraft's equation names.
- Gravity with an open boundary (found with the heated-ceiling test, 29 December 2026; OpenFOAM v2606 and v2612 alike). Up to 1.4.1 FluidCraft gave a pressure outlet or inlet one static pressure over its height, and started the run from one static pressure. Under gravity that says the fluid outside weighs nothing, so the fluid inside is not held: in the test channel (0.1 m high, inflow 0.1 m/s) air left through the lower half of the outlet at 1.7 m/s and came back through the upper half, 3.9 times the inlet's mass flow, with or without heating. The steady run never converged and its heat balance swung between −49 % and +23 % with the iteration count; with gentle heating it settled 1 to 5 % short, which was the kinetic and potential energy carried by that circulation (10⁻⁴ W, whatever the heating). A time-accurate run with the outside air's weight on the outlet settles to a steady flow with the balance at −0.06 %, and so does the steady run now. The remaining 0.06 % is heat conducted back through the inlet face under the heated ceiling (0.05 %), which *Total Heat Transfer Rate* does not count on flow boundaries, and potential energy.
- A steady buoyant run with strong stratification is sensitive to two more things, measured on that channel with the outlet corrected. The reference height: with it at the floor (OpenFOAM's default for this mesh) the run stalls at 50 W/m² (residuals near 0.03, balance about +1 %); at mid-height, at the ceiling and one channel height above the ceiling it converges; 5 m away the answer is nonsense. And the relaxation: with FluidCraft's general factors (p_rgh 0.3, U 0.7, h 0.7) the 50 W/m² case stalls with residuals near 0.3 and a balance several per cent off, and with 0.7, 0.3, 0.5 (what a SIMPLEC setup is written as for these solvers) near 0.02 and +0.3 %; with the factors of OpenFOAM's buoyant tutorials (0.7, 0.3, 0.3) it converges in 1431 iterations. At 5 and 20 W/m² (Richardson numbers about 7 and 26) the general factors converge in 105 and 198 iterations and are the faster ones (the tutorial factors need 488 at 5 W/m²). The defaults are unchanged; for a strongly stratified steady case set the three factors on the OpenFOAM page (Relaxation Factors).

## GPU: the live preview, and pressure solved on the GPU

**Live preview** (`Sources/FluidCraftLive`, the Live Preview tab, console `/live`). A lattice
Boltzmann solver in Metal: D2Q9 for 2D cases, D3Q19 for 3D, regularized BGK collision with a
Smagorinsky eddy viscosity (C = 0.15), pull streaming between two buffers. Arithmetic is 32-bit;
the populations are stored as 16-bit halves (see Precision). Velocity and density are written
only on the last step of each batch, and every step only at nodes next to an outlet.
The lattice is filled from the open case: nodes inside the mesh are fluid (point location in
the mesh's cells); non-fluid nodes next to fluid take the condition of the nearest boundary
face. The boundary rules:
- walls bounce back halfway, with the moving-wall term;
- inlets and far fields impose equilibrium at their velocity and density 1;
- outlets impose density 1 at the local velocity, never inflow, behind an absorbing layer of
  rising viscosity;
- symmetry and slip walls reflect;
- solid zones are walls.

Velocities ramp up from rest over 1,500 steps. Units:
- **Lattice speed.** The fastest boundary moves at lattice speed 0.07 (2D) or 0.05 (3D), leaving
  room for a 3× acceleration through gaps below lattice Mach 0.3.
- **Viscosity.** The case's own viscosity is used where the lattice can resolve it.
  Otherwise it is raised to a cell Reynolds number of 20. At 50, the mixing tee showed
  node-to-node wiggles 23× larger. The tab states the Reynolds number the preview actually
  runs at.
- **Recovery.** If a lattice ever diverges, the app restarts it with twice the viscosity, at
  most three times.

| Check (`LiveTests`) | Result | Reference |
|---|---|---|
| 2D channel, uniform inlet | developed profile within 3 % of the parabola, centre/mean 1.5 ± 0.03, flow equal at two sections to 1 % | exact Poiseuille |
| Lid-driven cavity Re = 100, filled from the cavity case (240² lattice) | max \|u − u_Ghia\| < 0.03 on the vertical centreline | Ghia et al. 1982 |
| Cylinder Re = 100, filled from the O-grid case | Strouhal number 0.152 (medium, D ≈ 10 nodes), 0.162 (fine, D ≈ 19 nodes) | 0.164–0.166 |
| 3D duct with a solid block, from a block mesh | fluid volume within 5 %, inlets and outlets found, stable for 20,000 steps | — |
| Throughput, 1.2 million-node box (M3 Pro) | 3D: 1,470 million lattice updates per second (1,200 steps/s); 2D: 3,150 million | 3D: 767 million before 16-bit storage and fewer writes |

The preview shows the flow only: no temperature, buoyancy, compressibility or turbulence
model beyond the eddy viscosity, and geometry resolved as lattice steps. OpenFOAM gives the
results to report.

**Precision.** `LiveTests.reducedPrecisionMatchesDoubleReference` runs the same scheme in
Double on the CPU. On the channel:
- **32-bit storage:** the GPU's velocities differ from double by 2.4·10⁻⁵ U, about 3 % of the
  scheme's own error there (9.2·10⁻⁴ U).
- **16-bit storage** (the default): 2.1·10⁻³ U. That is twice the channel's scheme error,
  which is exceptionally small for this textbook flow, and far below the percent-level
  resolution error of real previews. The cylinder's Strouhal number moves from 0.1523 to
  0.1528 (medium) and from 0.1616 to 0.1623 (fine), against 0.164–0.166.

16-bit storage follows FluidX3D's "FP16S" idea (Lehmann, 2022): each population is stored as its
departure from the lattice weight, f − w, which is zero for fluid at rest, scaled by 2¹⁵ to use the
half's exponent range, and expanded to 32 bits for all arithmetic. The step is limited by memory
bandwidth and the arithmetic has room to spare, so halving the bytes moved (and writing velocity
and density only when they are drawn or needed) took the 3D box from 767 to 1,470 million updates/s
(1.9×) and halves the memory a lattice needs. `LiveSolver(storage: .float32)` keeps 32-bit storage.
Double precision would change nothing visible.
Emulated double on the GPU (two floats per number, compiled with `mathMode = .safe`, since
fast math silently drops the error terms) matched CPU double to 2·10⁻¹⁴. But it was only
1.2× faster than 6 CPU cores on a sparse product, even with the work queued back to back,
because it moves as many bytes as double.

**Other GPUs.** Lattice Boltzmann speed is set by memory bandwidth. The preview reaches 830
(32-bit storage) and 1,470 (16-bit storage) million 3D lattice updates/s on an M3 Pro (about
150 GB/s). For comparison, the FluidX3D README's single-GPU table (FP32/FP32, million updates/s;
its FP16 storage modes roughly double these):

| GPU | Bandwidth (GB/s) | FluidX3D |
|---|---|---|
| Apple M2 Max | 400 | 2,405 |
| Apple M3 Ultra | 819 | 4,438 |
| Nvidia RTX 4090 | 1,008 | 5,624 |
| Nvidia RTX 5090 | 1,792 | 9,522 |
| Nvidia H100 SXM5 | 3,350 | 17,602 |
| AMD Instinct MI300X | 5,300 | 22,867 |

FluidCraft's Metal code runs only on Apple silicon.

**The ceiling for a GPU solver inside OpenFOAM runs** (measured 1 December 2026, M3 Pro):
- **Where the time goes.** OpenFOAM's own profiling of the 394k-cell turbulent pipe on 6 cores
  puts the pressure solve at 14.5 % of a steady simpleFoam run (all linear solves 31 %) and 52 %
  of a transient pimpleFoam run. The rest is building the equations, turbulence and gradients,
  which a GPU linear solver does not touch.
- **What the GPU can do.** Apple GPUs have no 64-bit floating point. A 32-bit sparse
  matrix–vector product on a 405k-row 7-point matrix takes 0.20–0.22 ms on the GPU, against
  0.47 ms in 64-bit on 6 CPU threads: 2.2–2.4×, because the CPU and GPU share the same memory
  bandwidth. It is only 1.2–1.4× when the CPU waits for the GPU after each product, as a Krylov
  solver driven from OpenFOAM must.
- **What that adds up to.** Even a perfect GPU pressure solver would make steady runs about
  1.08× and transient runs at most about 1.35× faster.

**The GPU pressure solver** (`OpenFOAM/metalSolvers`, built 3 December 2026 at the owner's
request; design in `Docs/plans/2026-12-03-metal-linear-solver-design.md`). An OpenFOAM linear
solver, `metalAMGPCG` in `libmetalSolvers`, selected in `fvSolution` and loaded with `libs`:
- **Method.** Mixed precision: OpenFOAM computes the 64-bit residual on the CPU; the GPU solves
  the correction in 32-bit with conjugate gradients preconditioned by a multigrid V-cycle (pairwise
  aggregation on the strongest couplings, weighted Jacobi smoothing, 2 sweeps, weight 0.8,
  coarse-grid correction scaled by 1.5); the loop repeats until OpenFOAM's tolerance or relTol is
  met, with OpenFOAM's residual normalisation, so logs and residual plots are unchanged. Whole
  iterations, the V-cycle included, run in one command buffer; dot products and the method's
  scalars stay on the GPU.
- **Parallel runs.** Every rank sends its matrix (with the couplings across processor and cyclic
  boundaries) to the master rank, which solves the global system on the GPU and returns each
  rank's part; residuals and convergence stay distributed.
- **Fallback.** Asymmetric matrices, other coupled boundaries (cyclicAMI, mapped), no GPU, and a
  GPU solve that fails or stops converging are solved by OpenFOAM's GAMG with the same controls,
  said once in the log. A stalled solve is finished by GAMG from where the GPU left it, to the
  relTol of the whole solve, and keeps its own initial residual in the log.
- **Changing meshes.** The plug-in keeps one plan per mesh (global numbering, matrix pattern,
  multigrid hierarchy) and compares a fingerprint of each rank's addressing on every solve; when
  any rank's mesh has changed, every rank rebuilds it together. Runs with adaptive mesh refinement
  use GAMG, because each refinement would rebuild the plan on one CPU core.
- **Install.** The app carries the plug-in ready-made for the OpenFOAM versions it was released
  for, v2606 and v2612 (`Contents/Frameworks/libmetalSolvers-v2606-darwin64ClangDPInt32Opt.dylib`
  and `…-v2612-…`, about 200 KB each, named for `WM_PROJECT_VERSION` and `WM_OPTIONS`, built for
  macOS 15 by `Scripts/build-app.sh` through `fluidcraft foam gpu-plugin`, which builds one for
  every OpenFOAM it finds; a release needs both). For a matching installation FluidCraft copies it
  into `FOAM_USER_LIBBIN` as a new file (so it carries no quarantine flag from a downloaded app) and
  checks it with OpenFOAM's `foamHasLibrary` before a run relies on it; a copy that does not load
  is removed. Other installations compile it from the source in the app with their `wmake` and
  Apple's command line developer tools. Either happens on first use or from Settings › Tools, and a
  stamp file records the plug-in version so a newer FluidCraft replaces older copies. Installs
  happen one at a time, and a built library is put in place in one step when it is complete, so
  runs that start together install it once and never find it missing. A case that uses it only
  runs where the plug-in is installed.
- **Floating-point traps.** OpenFOAM traps floating-point exceptions (`FOAM_SIGFPE`) and Apple's
  GPU driver does arithmetic that would trip them (on Apple silicon a trap arrives as SIGILL), so
  traps are off inside every call into Metal and OpenFOAM's settings are restored afterwards.

On an M3 Pro (6 performance cores, 3 December 2026, plug-in version 1, timed with a harness that
was not kept):

| Case (M3 Pro) | GAMG | GPU | |
|---|---|---|---|
| Transient pipe, 394k cells, 6 ranks: pressure solve | 86.8 ms | 46.7 ms | 1.86× |
| … time step (two pressure correctors) | 301 ms | 221 ms | **1.36×** |
| Steady pipe, 6 ranks: pressure solve | 24.6 ms | 31.3 ms | 0.79× |
| … iteration | 132 ms | 137 ms | 0.96× |
| Transient pipe, 1 core: pressure solve / time step | 634 / 1766 ms | 84 / 670 ms | 7.6× / 2.6× |
| Steady pipe, 1 core: pressure solve | 147 ms | ~42 ms | 3.5× |

On an M5 Max (6 super and 12 performance cores, 40-core GPU; OpenFOAM v2606, plug-in version 3;
6 December 2026). `Scripts/gpu-benchmark.sh 1 6 18` writes the same pipe (393,774 cells) the way
FluidCraft writes it, runs 40 iterations or time steps (Δt = 1 ms, two pressure correctors) with
GAMG and with the plug-in, and averages OpenFOAM's own wall-clock profiling over steps 21–40:

| Pipe (M5 Max) | Ranks | GAMG: step / pressure | GPU: step / pressure | Speed-up: step / pressure |
|---|---|---|---|---|
| Transient | 1 | 1270 / 750 ms | 582 / 61 ms | **2.18×** / 12.3× |
| Transient | 6 | 264 / 142 ms | 173 / 53 ms | **1.53×** / 2.68× |
| Transient | 18 | 159 / 91 ms | 141 / 64 ms | 1.13× / 1.41× |
| Steady | 1 | 528 / 77 ms | 481 / 27 ms | 1.10× / 2.91× |
| Steady | 6 | 115 / 16 ms | 123 / 21 ms | 0.93× / 0.77× |
| Steady | 18 | 84 / 15 ms | 79 / 21 ms | 1.06× / 0.75× |

The 1- and 6-rank rows repeated within about 6 % over four runs; runs on all 18 cores varied much
more (GAMG's transient step measured 159–221 ms), so the 18-rank rows are approximate. The
GPU's lead shrinks as ranks are added, because GAMG gets faster while the GPU solve stays on one
rank; on 18 ranks it is still ahead for transient runs. Steady runs gain nothing on several ranks,
as on the M3 Pro. These measurements also found that the final pressure corrector on 18 ranks could
stall at 32-bit round-off (GAMG had to finish 30 of 80 solves): since version 3, a field whose GPU
pass makes no progress asks for at least a tenfold reduction per pass from then on, and none of the
runs above needed GAMG.

Same answers: the transient pipe on 6 ranks differs from GAMG by at most 2.5·10⁻⁵ (velocity) and
4.9·10⁻⁴ (pressure) of each field's range after 20 steps; pitzDaily (12k cells, steady) converges
in 278 iterations against 283; the cavity differs by 3.4·10⁻⁸ of the lid speed, and 2 ranks
differ from 1 rank by 5.8·10⁻⁷ (`GPUSolverTests`, which also checks the fallbacks: a GPU solve forced
to stall, with a Jacobi weight of 0, is finished by GAMG to the requested relTol, and the solver named
for an asymmetric matrix, U, hands it to GAMG). Scaling the coarse-grid correction cut the
iterations per pressure solve from about 40 to 11. Steady runs gain nothing on 6 cores, as the
ceiling predicted, so the default (**Automatic**) uses the GPU for transient runs only; the
OpenFOAM page also offers Always and Never.

The same profiling found that the wall shear stress and y⁺ were computed on every iteration
(about 10 % of a steady run) although FluidCraft reads them only at the end. They now run
only at write time (`executeControl writeTime`), with identical results to within the
run-to-run variation of parallel runs.

### The GPU solver (Solver module, preview)

`Sources/FluidCraftGPU`, built 23 December 2026 to measure what a solver that runs entirely
on the Mac's GPU could gain over OpenFOAM, and since 1.4 a second choice of solver in the app.

**In the app.** *Solve with* on Run Calculation and in the module General CFD & CAD › Solver:
OpenFOAM or GPU sets what Calculate uses (`SolverSettings.engine`, kept with the case; console
`/solve/engine openfoam|gpu`, and `/gpu/solve` to run it once). A case goes to the GPU solver the
way it goes to OpenFOAM (`GPUFlowBridge` in FluidCraftFoam): FluidCraft writes its OpenFOAM
dictionaries and starting fields into a scratch folder, without the mesh, and the conditions,
per-face inlet values, SIMPLE or SIMPLEC, relaxation factors, gradient limiter and convection
scheme are read from those, so both solvers are given the same problem. What the solver cannot do
is said before anything runs: any application but simpleFoam, a turbulence model other than k-ω
SST, solid, porous or rotating zones, sources, a wall treatment other than Spalding's, outlets
without one fixed pressure. Where it departs from the case it says so in the console (Green–Gauss
gradients where the case asks for least squares; a velocity relaxation above 0.95 is held there).
The result comes back as a FluidCraft solution (pressure in Pa, mass fluxes, wall shear and y⁺),
so the Results pages, the report definitions and the residual plot work on it; it is not written
to the OpenFOAM case folder. `GPUModuleTests` (5 tests) runs the cavity tutorial's case through
this path against Ghia et al., a turbulent flat plate against the CPU reference, and the refusals.

**What it solves.** Steady, incompressible flow on any FluidCraft mesh (cells of any shape, face by
face), laminar or with the k-ω SST model, with fixed-velocity walls and inlets, fixed-pressure
outlets and slip planes. `gpu-flow foam <case>` reads a case FluidCraft wrote for OpenFOAM: its
mesh, viscosity, starting fields, and per-face inlet values. The method is simpleFoam's:
- SIMPLE or SIMPLEC on collocated cells with Rhie–Chow face fluxes;
- convection upwind in OpenFOAM's bounded form, corrected to linear-upwind;
- the velocity gradient by Green–Gauss, optionally limited per cell (`cellLimited Gauss linear 1`);
- diffusion with its non-orthogonal part and the transposed-gradient part of the stress;
- k-ω SST as in OpenFOAM's kOmegaSST (Menter 2003), with Spalding's wall function for the eddy
  viscosity and OpenFOAM's omegaWallFunction (ω held in the cells at a wall, production from the
  wall function there).

Each iteration makes 6 Jacobi sweeps on the momentum equation, 6 conjugate-gradient iterations on
the pressure correction preconditioned by a multigrid V-cycle (cells paired along their strongest
coupling, twice per level; 2 weighted Jacobi sweeps; coarse correction scaled by 1.5, as in the
OpenFOAM plug-in), and with turbulence 16 Jacobi sweeps on each of ω and k.

**On the GPU.** Every operator is a Metal kernel written as a gather: a thread writes only its own
cell or face, so nothing needs colouring or atomics. Sums for the conjugate gradients stay on the
GPU, and iterations are queued back to back with nothing read back in between; the residuals are
looked at every 20 iterations. Arithmetic and storage are 32-bit, as Apple GPUs have no 64-bit.
One trap: Metal's `tanh` of a large number is NaN (the blending functions of k-ω SST pass it up to
10⁴), so its argument is clamped.

**Double precision from the CPU.** In 32-bit the residuals stop falling near 10⁻⁷. Once they pass
10⁻⁴ (or stop falling), the CPU takes the flow over in double, and from then on:
1. the CPU computes the residuals of its state in double, on all cores, in one pass;
2. the GPU runs 40 SIMPLE iterations in 32-bit on the *correction* to that state. The kernels are
   the same ones: the boundary values are zero, the double residuals are the sources, and the
   momentum kernel adds the momentum carried by the change of the face fluxes, so the iterations
   are SIMPLE itself written for the correction (a limited gradient takes the limiter of the flow
   being corrected);
3. the CPU adds the correction to its state in double.

A correction is small, so its 32-bit error is small against the flow, and the residuals keep
falling at the rate of an all-double solver. The CPU's share of the time is a few per cent. With
turbulence a cycle is 10 iterations with the eddy viscosity frozen, followed by 10 passes of the
turbulence model on the GPU; k and ω themselves stay in 32-bit.

**Checks** (`GPUFlowTests`, 15 tests of the solver itself, no OpenFOAM needed; `FlowCPU` is the same method in double on
the CPU cores):

| Check | Result |
|---|---|
| Cavity Re = 100, 64² cells | centreline u within 0.0042 of Ghia et al. 1982 (CPU double, and GPU with the coupling) |
| Channel, 48 × 24 cells | developed profile within 0.02 of the parabola and pressure gradient within 2 % (the tests' limits), inflow = outflow |
| The same channel on a mesh slanted by 20° | the same parabola within 0.03 (the limit) |
| Diffusion of u = x·y on a slanted mesh | zero to round-off with the non-orthogonal term, plainly not zero without it |
| Limited gradient of a step | no face value beyond the neighbouring cells' |
| SIMPLEC (0.9 / 1) against SIMPLE | the same flow as SIMPLE at the same velocity relaxation, in fewer iterations than SIMPLE at 0.7 / 0.3 |
| Cavity 32², GPU alone (32-bit) | stops at residuals of 3·10⁻⁷; velocity within 2·10⁻⁶ of the double solution |
| Cavity 32², GPU with the coupling | residuals 10⁻¹⁰ in 820 iterations (CPU double: 800); velocity within 3·10⁻⁹ |
| 3D cavity 40³, GPU with the coupling | residuals fall to 2·10⁻¹⁶ |
| Turbulent channel, Re = 10⁵, 600 × 20 cells | skin friction 0.00405, against 0.00411 from Dean's correlation (−1.3 %); the GPU's flow within 10⁻⁴ of the CPU's |
| The same, GPU with the coupling | momentum and continuity residuals below a third of what 32-bit alone reaches |

Two things these tests found. The converged flow depends a little on the velocity relaxation
factor, because that factor enters the Rhie–Chow fluxes (as in OpenFOAM's steady solvers): 0.7
against 0.9 moves the cavity's velocities by 2·10⁻³ on average on 24² cells and less on 48². And
the damping of the velocity normal to a slip (or 2D) plane has to go on the diagonal: left
explicit, the out-of-plane velocity grew on every mesh whose coordinates are not exact in binary
(24 or 48 cells a side, not 32 or 64, where it stays exactly zero).

**Laminar, against OpenFOAM** (`Scripts/gpu-flow-benchmark.sh 3d 64 1 6 18`; M5 Max, OpenFOAM v2606,
23 December 2026). The same lid-driven cavity at Re = 1000 on the same mesh, simpleFoam with the
same relaxation (U 0.7, p 0.3), linear-upwind, symGaussSeidel on U to 0.1 and GAMG on p to 0.02.
Milliseconds per iteration over the first 120 (OpenFOAM) or 200 (GPU) iterations:

| Mesh | Cells | OpenFOAM, 1 rank | 6 ranks | 18 ranks | GPU, 32-bit | GPU against 18 ranks |
|---|---|---|---|---|---|---|
| 2D, 256² | 65,536 | 30.6 | 12.7 | 7.2 | 2.0 | 3.6× |
| 2D, 512² | 262,144 | 123 | 124 | 53 | 4.2 | (see below) |
| 3D, 64³ | 262,144 | 156 | 36.0 | 22.3 | 4.8 | 4.7× |
| 3D, 100³ | 1,000,000 | 584 | 139 | 94 | 16.1 | 5.9× |

In 2D OpenFOAM's multigrid needed 16 to 60 cycles per pressure solve in parallel against 5 to 6 on
one rank, so its parallel 2D times say more about that set-up than about the hardware; in 3D it
needed 3 to 4 cycles at every rank count. On a mesh of 4,096 cells the GPU gains nothing: 1.4 ms
per iteration against 1.8 ms for OpenFOAM on one rank, as the time goes into starting some 300
kernels per iteration.

An iteration of one solver is worth about as much as one of the other. Iterations until the
velocity is within 10⁻⁴ of each solver's own final flow: 4,400 (OpenFOAM) and 4,800 (GPU) on the 2D
128² cavity, 500 and 550 on 40³, 1,080 and 1,170 on 64³: the GPU solver needs 8 to 10 % more.

Time to the same accuracy, the GPU with the coupling against OpenFOAM on 18 ranks:
- **64³:** within 10⁻⁴ of the final flow in 5.8 s (GPU) against 24 to 29 s (OpenFOAM: 22.3 ms per
  iteration in the timing run, 27 ms in the run that also wrote its fields as text).
- **100³:** both were within about 4·10⁻³ of the final flow after 1,500 iterations, which took
  24 s (GPU) and 173 s (OpenFOAM, text field writes included; 92 ms per iteration over its first
  200 iterations, 118 ms over all 2,000, as its pressure solves needed more cycles later on).
  Converged to residuals of 10⁻⁹, the GPU run took 4,040 iterations and 65.5 s, 1.7 s of it in the
  CPU's 89 double-precision passes.

**Turbulent, on a real mesh, against OpenFOAM** (`Scripts/gpu-flow-benchmark.sh pipe`; 23 December
2026). The turbulent-pipe tutorial exactly as FluidCraft writes it for OpenFOAM: 393,774 cells
(Gmsh tetrahedra with snappyHexMesh prism layers), Re = 20,000, k-ω SST with Spalding and ω wall
functions, SIMPLEC (U 0.9, p 1, k and ω 0.8), limited gradients. The GPU solver read that case
folder and started from the same fields.

| | OpenFOAM, 18 ranks | GPU, 32-bit | Difference |
|---|---|---|---|
| Pressure at the inlet (m²/s²) | 0.148784 | 0.148790 | +0.004 % |
| Mean wall shear stress (m²/s²) | 0.00302003 | 0.00301992 | −0.004 % |
| Largest speed (m/s) | 1.21424 | 1.21416 | −0.007 % |
| Velocity, cell by cell | | | 5·10⁻⁵ of the largest speed on average, 1.3·10⁻³ at most |

| Milliseconds per iteration | 1 rank | 6 ranks | 18 ranks | GPU, 32-bit |
|---|---|---|---|---|
| | 407 | 94.8 | 73.6 | 6.9 |

Both converge at the same rate: the velocity was within 10⁻³ of each solver's final flow after
about 200 iterations (OpenFOAM) and 225 (GPU), and within 3·10⁻⁴ after about 300 of either. That
is 15 s and 22 s for OpenFOAM on 18 ranks, 1.5 s and 2.0 s for the GPU: about 10 times sooner.
The GPU's 1.2 s of set-up (wall distance, multigrid grouping, compiling the kernels) is not in
those times, and nor is OpenFOAM's start-up and decomposition. The same method on the 18 CPU cores
in double (`--mode cpu`) takes 55 ms per iteration.

Neither solver's residuals fall far on this mesh: OpenFOAM's level off near 3·10⁻⁶ (U) and 3·10⁻⁵
(p) after 250 iterations and never meet its residualControl, and the prototype's level off near
10⁻⁵ in double as in 32-bit. The gradient limiter does that, not precision. Without the limiter,
32-bit alone stops at residuals of 10⁻⁷ and the coupling takes momentum and continuity to 10⁻⁹
(k and ω stay near 10⁻⁷, being 32-bit), with the same inlet pressure to 4·10⁻⁵.

**What this does and does not show.** On these cases a whole solver on the GPU is 4 to 7 times
faster than OpenFOAM on every core of the same Mac for laminar flow on hexahedra, and about 10
times for a turbulent pipe on a real mesh, where moving only the pressure solve gave nothing for
steady runs; and it gives OpenFOAM's answer to four digits. That is two kinds of case on one Mac.
Not measured: heat transfer, transient runs, compressible flow, other turbulence models, meshes
with poor cells, external flows with large meshes, other Macs. Known weaknesses: the momentum
and turbulence sweeps are plain Jacobi; the GPU does a fixed amount of work per iteration, where
OpenFOAM does less as it converges; k and ω are not part of the double-precision coupling; the
wall distance and the multigrid grouping are computed on the CPU (1.2 s for the pipe).

## Analysis tools: time, reports, comparisons, modes, noise, mesh checks

Each one configures or runs OpenFOAM's own utilities where OpenFOAM has them (DMD, Curle,
`noise`, `surfaceCheck`) and adds in FluidCraft only what OpenFOAM lacks. Checked by `ModesNoiseTests`,
`MeshProblemTests`, `SurfaceCheckTests`, `CompareTests`, `SweepTests`, `GridConvergenceTests` and
`LiveSolverTests`:

| Tool | Check | Result |
|---|---|---|
| Problem cells (Mesh & Quality) | a distorted 6³ mesh through OpenFOAM's checkMesh | max skewness 0.9183, non-orthogonality 77.14°, aspect ratio 2000: identical; 36 high-aspect cells, 3 severely non-orthogonal faces, 3 inverted face pyramids: identical counts |
| Surface check (before snappyHexMesh) | OpenFOAM's surfaceCheck on a closed and an open cube | closed: clean; open: 4 open edges reported |
| Flow modes (DMD, STDMD) | cylinder tutorial, snapshots every 5 steps from 80 s (a run from before the kick reached the solver: the wake was still growing in that window, and is settled by t = 80 now) | shedding mode at 0.16418 Hz: St = 0.1642 (published 0.164–0.166); start-up modes marked as dying out |
| Far-field noise (Curle + `noise`) | a 0.25 Hz pure tone of known amplitude through the same `noise` run | peak at 0.254 Hz (bin width 0.0195 Hz); overall level 72.73 dB, exact 72.73 dB |
| Starting OpenFOAM from the live preview | cylinder, 160 s of flow from its own initial fields and from the preview (1.7 s of GPU time) | lift reaches 90 % of its amplitude at t = 35 s from its own start (potential flow with the kick; 123.5 s while potentialFoam dropped the kick) and t = 0.1 s (preview); preview start sheds at St 0.1651 from the first period |
| Compare runs | cavity 32² against itself and against 24² | itself: zero difference; 24²: every cell mapped, rms speed difference 0.028 of the lid speed |
| Grid convergence (Celik et al. 2008) | the paper's worked example; cavity on 16², 24², 36² | example: p = 1.53, φ_ext = 6.1685, GCI 2.2 % (as published); cavity lid force: order 0.10, GCI 334 % (the lid corners are singular: flagged as not converging); bottom-wall force: GCI 0.03 % |
| Parameter sweep | cavity viscosity ×1 and ×2 | two runs, lid force −0.0294 and −0.0555 |

Notes:
- **Saved times.** Transient runs now reconstruct every saved time after a parallel run
  (`reconstructPar` without `-latestTime`), so the time bar, movies and DMD's mode fields are
  there. Movies are H.264 (AVFoundation), drawn by the graphics window's renderer frame by frame,
  with the colour range fixed over the whole movie.
- **Problem cells** use OpenFOAM's definitions (primitiveMeshTools: face skewness with the
  0.2/0.4 normalisation distance, non-orthogonality of internal faces, cellClosedness aspect
  ratio) and ESI's face-centre weighting, which differs from FluidCraft's own on non-planar faces.
- **DMD** reads `filtered_dynamics_<field>.dat` (the kept modes, strongest first, in the order of
  the `modeRe_<i>` fields); `dynamics_<field>.dat` lists all raw modes with their conjugates.
- **Noise**: `noise` reports 25 Hz–10 kHz unless told otherwise, so FluidCraft sets the band to
  0 Hz up to the recording's Nyquist frequency, and picks the window length (a power of two) for
  at least three half-overlapping Hanning windows.
- **Preview as initial fields**: the lattice is sampled at every cell centre, trilinearly between
  fluid nodes (or the nearest fluid node next to walls). The state is marked as a developed flow,
  not an initialization, so a hybrid setup does not run potentialFoam over it.
- **Reports** are one HTML file (pictures as embedded PNG, charts as SVG); PDF is WebKit's print
  of that page, paginated. **Web pages** carry the view's surfaces, outline and lines as binary
  arrays and a WebGL 1 viewer, with no libraries or network access.

## Build and install

Requirements: macOS 15+, Xcode 16+ (Swift 6) to build (on the macOS 27 SDK SwiftUI's macros ship only with Xcode, so the Command Line Tools alone cannot build the app: `Scripts/build-app.sh` switches to Xcode's toolchain by itself; for `swift build` and `swift test`, run `sudo xcode-select -s /Applications/Xcode.app` or set `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`), and these programs at run time. **Settings › Tools** in the app shows whether each is installed (path and version), opens its download page, copies its Terminal command, and installs it with Homebrew on request (it asks first and shows the output):

| Tool | Needed for | Homebrew command |
|---|---|---|
| OpenFOAM (ESI, v2406 or newer, tested with v2606 and v2612; the macOS `.app` from [gerlero/openfoam-app](https://github.com/gerlero/openfoam-app), about 1 GB, or any tree with `etc/bashrc`) | required: every solve, blockMesh, snappyHexMesh, potentialFoam, mesh conversion | `brew install gerlero/openfoam/openfoam` |
| Gmsh | required for the Gmsh templates, CAD import and CAD analysis | `brew install gmsh` (or Gmsh.app from gmsh.info; any path can be chosen in Settings › Tools) |
| ParaView | optional: *Open OpenFOAM Case in ParaView* | `brew install --cask paraview` |
| Python 3 with NumPy | optional: Python post-processing scripts; PyTorch for PINNs is installed from Settings › Machine Learning | `brew install python numpy` |
| Homebrew | optional: the one-click installs above | from [brew.sh](https://brew.sh) in Terminal (it asks for your password) |

Without OpenFOAM, FluidCraft can still set up cases, import and inspect meshes (with its own readers), mesh with Gmsh and write OpenFOAM cases to run elsewhere.

```bash
Scripts/build-app.sh            # → dist/FluidCraft.app (release, ad-hoc signed)
Scripts/build-app.sh install    # also copies it to /Applications
Scripts/build-app.sh release    # Developer ID, notarized: macOS/Direct/FluidCraft.dmg and appcast.xml
swift test -c release -Xswiftc -enable-testing   # tests that need OpenFOAM are skipped without an installation
FLUIDCRAFT_OPENFOAM=v2606 swift test -c release -Xswiftc -enable-testing   # the same with one of several installed OpenFOAM versions
```

The app icon is drawn by `Scripts/make-icon.swift` (`Assets/AppIcon.icns`). The bundle is ad-hoc signed for this Mac; distributing it to others needs a Developer ID signature and notarization. `build-app.sh` embeds Sparkle (without its XPC services, which only sandboxed apps use) and, when OpenFOAM is installed, the ready-made GPU pressure solver; it signs the nested code first and the app last.

### Updates

FluidCraft checks for updates with [Sparkle 2](https://sparkle-project.org), which SwiftPM fetches
(MIT licence; its licence text goes into `Contents/Resources/Licenses`).

- **Feed.** `SUFeedURL` is `https://github.com/perseus-sepahi/fluidcraft/releases/latest/download/appcast.xml`:
  every release uploads its own `appcast.xml` next to `FluidCraft.dmg`, and GitHub's *latest*
  link always points at the newest one. The feed has one item (version, build, minimum macOS,
  release notes as HTML from `macOS/Direct/release-notes.md` without the install steps, and the
  disk image's size and EdDSA signature), written by `Scripts/make-appcast.sh`.
- **Keys.** Sparkle's `generate_keys --account fluidcraft` (in `.build/artifacts/sparkle/Sparkle/bin`)
  keeps the private Ed25519 key in the login keychain; its public key is in `macOS/Direct/sparkle-public-key.txt`
  and goes into `SUPublicEDKey`. Sparkle installs an update only when the disk image carries a
  valid signature from that key and the app inside passes its code-signature check. Keep an
  exported copy of the private key (`generate_keys --account fluidcraft -x <file>`) somewhere safe:
  it signs every later update.
- **Asking.** Sparkle asks on the second launch whether to check automatically (once a day by
  default); Settings › General and FluidCraft › Check for Updates… cover the rest. No system
  profile is sent. Builds without a feed or key, and runs driven by `FLUIDCRAFT_SCRIPT`, have no
  updater.
- **Testing an update.** `build-app.sh` takes `FLUIDCRAFT_VERSION`, `FLUIDCRAFT_BUILD`,
  `FLUIDCRAFT_BUNDLE_ID`, `FLUIDCRAFT_FEED_URL` (an `http://127.0.0.1` feed also allows local
  networking), `FLUIDCRAFT_SPARKLE_PUBLIC_KEY`, `FLUIDCRAFT_APP` and `FLUIDCRAFT_SIGN_ID`;
  `make-appcast.sh` takes `SPARKLE_KEY_FILE` and `APPCAST_OUT`. Two builds with a test bundle ID,
  a throwaway key and a feed served from this Mac update one to the other end to end.

### Homebrew

`macOS/Homebrew/fluidcraft.rb` is the cask published as `Casks/fluidcraft.rb` in
[perseus-sepahi/homebrew-tap](https://github.com/perseus-sepahi/homebrew-tap), so
`brew install --cask perseus-sepahi/tap/fluidcraft` installs the app and links its command-line
tool as `fluidcraft`. It declares `auto_updates` (Sparkle updates the app) and zaps only
preferences and caches, never `~/FluidCraft`. `Scripts/update-cask.sh <version> <dmg>` sets the
version and checksum for a release.

### Releasing

1. Set `VERSION` in `Scripts/build-app.sh` and write `macOS/Direct/release-notes.md`.
2. `Scripts/build-app.sh release`: signed, notarized and stapled disk image, then `appcast.xml`.
3. `git tag vX.Y`, push, and `gh release create vX.Y macOS/Direct/FluidCraft.dmg macOS/Direct/appcast.xml --notes-file macOS/Direct/release-notes.md`.
4. `Scripts/update-cask.sh X.Y macOS/Direct/FluidCraft.dmg`, commit, and copy the cask to the tap repository.
5. Record the release in `LAUNCH.md`.

## Command line

The CLI ships inside the bundle at `FluidCraft.app/Contents/Helpers/fluidcraft` (and as `.build/release/fluidcraft-cli`); the Homebrew cask links it as `fluidcraft`.

```bash
fluidcraft-cli tutorial flat-plate --cores 4 --vtu plate.vtu                    # mesh (blockMesh), solve (OpenFOAM), export
fluidcraft-cli validate cavity-1000                                            # a benchmark, solved with OpenFOAM and compared
fluidcraft-cli validate all --cores 4
fluidcraft-cli run case.json --mesh mesh.msh --save result.fluidcraft --vtu result.vtu
fluidcraft-cli run result.fluidcraft --continue --iterations 500
fluidcraft-cli run case.json --mesh mesh.msh --app pimpleFoam --dir ~/FluidCraft/run1 --write-only
fluidcraft-cli run --tutorial cht-chip --cores 4                                # conjugate heat transfer (chtMultiRegionSimpleFoam)
fluidcraft-cli mesh-cad part.step --axis 0 --max-size 0.2 --wall-size 0.02 --bl-first 2e-4 --bl-growth 1.2 --bl-layers 12
fluidcraft-cli mesh-pipe --bl-first 2e-4 --bl-layers 8 --foam ./checkCase        # Gmsh tetrahedra + snappyHexMesh layers
fluidcraft-cli validate pipe --re 20000 --cores 4                               # turbulent friction factor on prism layers
fluidcraft-cli run Examples/schafer-turek-3d/case.json --mesh channel.msh --bl-first 0.001 --bl-layers 8 --bl-zones cylinder
fluidcraft-cli export result.fluidcraft --foam ./foamCase
fluidcraft-cli mesh-cad part.stl --unit mm --internal --bl-first 1e-4 --bl-layers 8        # STL/OBJ/PLY/OFF/3MF through Gmsh
fluidcraft-cli foam detect                                                             # OpenFOAM installations
fluidcraft-cli foam gpu-plugin --output dir                                            # the GPU solver ready-made for each installation
fluidcraft-cli gpu-flow cavity3d --n 64 --re 1000 --mode hybrid --tol 1e-9            # the GPU solver on a built-in case
fluidcraft-cli gpu-flow foam ~/FluidCraft/run1 --mode gpu32 --compare-foam 400        # … on a case FluidCraft wrote, against OpenFOAM's result
fluidcraft-cli foam mesh body.step --unit mm --levels 3,5 --layers 5 --cores 8 --save body.fluidcraft   # snappyHexMesh
fluidcraft-cli run body.fluidcraft --turbulence kOmegaSST --cores 8 --iterations 1000 --save result.fluidcraft
fluidcraft-cli samples                                                                 # build the CAD samples as STEP in ~/FluidCraft/samples
fluidcraft-cli cad-analysis sample:heatSink --level coarse --run --cores 4             # CAD → mesh → case → run
fluidcraft-cli cad-analysis part.step --type external --axis 0 --speed 30 --unit mm --run       # drag and lift of your own model
FLUIDCRAFT_CAD_CONVERTER="ExchangerConv -i {input} -e {output}" fluidcraft-cli mesh-cad part.sldprt --internal   # native CAD via a converter
```

Case files are JSON (`CaseSetup`); any field may be omitted and takes the Fluent-like default. Minimal example:

```json
{
  "title": "channel",
  "models": { "viscous": "k-omega-sst" },
  "boundaries": {
    "inlet":  { "type": "velocity-inlet", "velocityMagnitude": 2.0, "turbulentIntensity": 0.05 },
    "outlet": { "type": "pressure-outlet" }
  },
  "run": { "iterations": 800 }
}
```

Case JSON can carry an `"openfoam"` object with any `FoamSettings` key, e.g. `{"openfoam": {"cores": 8, "turbulence": "kOmegaSSTDDES", "schemes": {"divU": "Gauss LUST grad(U)"}}}`.

**Python post-processing** (Post-Processing › Python scripts, `fluidcraft-cli post-script`). OpenFOAM computes derived fields, samples and expression fields; free-form analysis of a finished solution is what it has no interface for. FluidCraft exports a time directory of any single-region OpenFOAM case as NumPy arrays and runs your script with the `fluidcraft_post` module:

```python
import numpy as np
import fluidcraft_post as cp

case = cp.load()                         # time, cells (centres, volumes), every volume field
U, p = case["U"], case.pressure_pa()     # (n, 3) and (n,) arrays; pressure in Pa
inlet = case.patches["inlet"]            # face centres, area vectors, field values on faces
cp.report("inlet flow", -inlet.flux("U"), "m3/s")          # shown in FluidCraft
s, u = case.line([0.5, 0, 0], [0.5, 1, 0], n=200, field="U")
forces = case.function_object("forceCoeffs")                 # postProcessing/ output as arrays
case.write_field("speed", np.linalg.norm(U, axis=1))          # new field for ParaView and FluidCraft
cp.savefig("profile")                                         # Matplotlib figure shown in FluidCraft
```

- **Templates:** patch summary, pressure drop, a line plot, a total-pressure field, the residual history and field statistics.
- **Where it runs:** scripts run with the Python from Settings › Machine Learning (the PyTorch environment has NumPy and Matplotlib), in isolated mode and never through a shell. A script can run on demand, or after each solve once the case content is approved.
- **Safety:** scripts saved in a case are listed for approval like any other active content. `fluidcraft-cli post-script case.fluidcraft` needs `--trust-case-content`.
- **Check:** on the Re = 1000 cavity, a script's vertical-centreline minimum u is −0.3837, against −0.3829 from Ghia et al. (1982).

```bash
fluidcraft-cli post-script --case ~/FluidCraft/run1 --script Examples/post-scripts/analysis.py [--time 500]
fluidcraft-cli post-script result.fluidcraft --name pressure_drop --trust-case-content
fluidcraft-cli post-script --templates
```

The app console accepts text commands (`help` lists them), e.g. `/tutorial cavity`, `/solve/iterate 500`, `/display/contour pressure`, `/report/forces`, `/surface/plane mid z 0.5`, `/plot/xy temperature 0 0 0 1 0 0`, `/file/write-case ~/case.fluidcraft`, `/openfoam/set cores 8`, `/openfoam/run`, `/mesh/cad ~/part.step snappy unit=mm`. Setting `FLUIDCRAFT_SCRIPT="cmd1; cmd2"` runs commands at launch.

## Layout

```
Sources/FluidCraftMesh     mesh data structure, geometry, quality, file probes, fallback readers, writers, block-mesh
                       specs, Gmsh driver, CAD import
Sources/FluidCraftSolver   case model, solution object (loaded fields, gradients, wall quantities), initial fields, reports
Sources/FluidCraftPost     surfaces, node interpolation, planes/iso-surfaces, vectors, pathlines, VTK/CSV export
Sources/FluidCraftFoam     OpenFOAM: discovery, case writer, staged runner, log parser, field reader, blockMesh and
                       snappyHexMesh meshing, mesh conversion (fluentMeshToFoam, gmshToFoam), external tools
                       (detection, Homebrew installs), tutorials, benchmarks, validation suite, modules, PINN,
                       Python post-processing, DMD and noise, run comparison, sweeps and grid convergence,
                       surface check; GPUFlowBridge (FluidCraft cases to the GPU solver and its results back)
Sources/FluidCraftLive     live preview: lattice Boltzmann solver on the Metal GPU, filled from the open case
Sources/FluidCraftGPU      the GPU solver (Solver module, preview): steady incompressible flow, laminar and k-ω SST, on
                       Metal with double precision from the CPU; its CPU reference, the pressure multigrid, test meshes
OpenFOAM/metalSolvers      GPU pressure solver for OpenFOAM (metalAMGPCG): OpenFOAM C++ solver + Objective-C++ Metal bridge,
                       built with wmake (build.sh): ready-made into the app, or on the user's Mac
Sources/FluidCraftApp      SwiftUI app and Metal renderer; undo and redo (WorkspaceUndo, over EditHistory in
                       FluidCraftSolver), update checks (Updates, Sparkle)
Sources/FluidCraftCLI      batch interface
Tests/FluidCraftTests      unit, round-trip and OpenFOAM integration tests
```

## Compared with Ansys Fluent

FluidCraft is a front end: the physics FluidCraft can run is the physics OpenFOAM has *and* FluidCraft has a
setup page for. [OpenFOAM-coverage.md](OpenFOAM-coverage.md) lists what the installed OpenFOAM offers that FluidCraft
does not set up yet. The main gaps against Fluent, grouped by area:

**Physics not set up by FluidCraft** (most of it exists in OpenFOAM)
- Multiphase: VOF (interFoam), mixture/drift flux, Eulerian (multiphaseEulerFoam), cavitation, wall films.
- Discrete phase (particle tracking, sprays, erosion).
- Species transport and combustion (reactingFoam, XiFoam, fireFoam), pollutants.
- Surface-to-surface radiation (view factors), Rosseland, solar load. (DO and P-1 are set up.)
- Turbulence: Fluent's SBES, k-kl-ω and enhanced wall treatment have no direct OpenFOAM counterpart; transition (Langtry–Menter), Reynolds-stress models, LES and DES are set up.
- Solidification/melting, batteries, electrochemistry, aeroacoustics, fluid–structure coupling, shell conduction.

**Mesh and motion**
- Fluent Meshing (watertight and fault-tolerant workflows, surface wrapping, poly-hexcore/mosaic meshes). FluidCraft uses blockMesh, snappyHexMesh and Gmsh. Prism layers are snappyHexMesh's, which can leave gaps at sharp concave corners where Fluent collides layers.
- Polyhedral conversion, sliding mesh, overset, 6-DOF and dynamic layering: OpenFOAM has them (cyclicAMI, overPimpleDyMFoam, sixDoFRigidBodyMotion); FluidCraft sets up only adaptive refinement and cyclicAMI periodicity.

**Solver numerics**
- Fluent's coupled pressure-based solver, pseudo-transient and FMG initialization have no OpenFOAM equivalent; OpenFOAM's segregated SIMPLE/PIMPLE/PISO and the density-based rhoCentralFoam are what FluidCraft drives.

**Scale and performance**
- OpenFOAM runs in parallel with MPI (`--cores`), on one Mac here; clusters are possible by exporting the case. Fluent's multi-GPU solver has a small counterpart: OpenFOAM builds and solves its equations on the CPU, and FluidCraft can move the pressure solve to the Mac's GPU (its Metal plug-in: transient time steps about 1.5× faster on an M5 Max with 6 cores and 1.36× on an M3 Pro, no gain on steady runs; see above), or, for steady incompressible flow, solve the whole case on the GPU with its own solver (a preview: laminar or k-ω SST, one GPU, about 10 times sooner than OpenFOAM on the turbulent pipe). The GPU also runs FluidCraft's approximate live preview.

**Customisation, automation and post-processing**
- UDFs and PyFluent: FluidCraft has JSON cases, a CLI, console commands, Python post-processing scripts, OpenFOAM coded conditions through raw dictionary text, and custom OpenFOAM stages.
- Design points beyond FluidCraft's one-parameter sweeps, adjoint optimisation, reduced-order models, Workbench coupling.

**Pedigree**
- Fluent has industrial validation across many sectors. The solver here is OpenFOAM, which is widely validated; FluidCraft's own contribution is checked by the benchmarks above.
