# FluidCraft

[![CI](https://github.com/perseus-sepahi/fluidcraft/actions/workflows/ci.yml/badge.svg)](https://github.com/perseus-sepahi/fluidcraft/actions/workflows/ci.yml)

**A Mac interface for OpenFOAM®.** Computational fluid dynamics in one native macOS app: set up
a flow or heat-transfer case, mesh it, solve it with OpenFOAM and look at the results.

![FluidCraft showing the velocity field of a lid-driven cavity](Docs/screenshots/cavity.jpg)

FluidCraft is the interface; [OpenFOAM](https://www.openfoam.com) is the solver (with a GPU solver
of FluidCraft's own, in preview, as a second choice for some cases). You work through
a familiar Mesh → Setup → Solution → Results sequence; FluidCraft writes the case for OpenFOAM,
runs it on your Mac's cores and reads the results back into its own graphics. Meshes come from
OpenFOAM's blockMesh and snappyHexMesh and from Gmsh, including meshes of your own CAD models.

FluidCraft is free and open source under the GNU GPL v3.

## Download

**[Download FluidCraft for Mac](https://github.com/perseus-sepahi/fluidcraft/releases/latest/download/FluidCraft.dmg)**:
macOS 15 or later, Apple silicon, signed and notarized. Open the disk image and drag FluidCraft
to Applications. Or install it with [Homebrew](https://brew.sh):

```bash
brew install --cask perseus-sepahi/tap/fluidcraft
```

FluidCraft › Check for Updates… finds new versions, and FluidCraft can check on its own (it asks
the second time you open it).

FluidCraft needs **OpenFOAM** and **Gmsh** to solve and mesh. On first launch the Start page says
whether they are installed, and **Settings › Tools** installs them with one click (through
Homebrew), or shows where to download them.

## What it does

- **Modules for common jobs**: wind farms with actuator disks, a wind-turbine rotor, an
  air-cooled heat sink and a liquid cold plate (conjugate heat transfer), and CAD analysis that
  takes a STEP, IGES or STL model, sizes the domain, meshes it and sets up the run.
- **A full setup** when you build your own case: laminar and turbulent flow (k-ε, k-ω SST,
  Spalart–Allmaras, LES/DES), heat transfer and buoyancy, compressible and supersonic flow,
  solid and porous zones, rotating zones, periodic boundaries, expressions of x, y, z and t.
- **Meshing** with blockMesh, Gmsh and snappyHexMesh, prism layers sized from a y⁺ target, and
  import of Fluent, Gmsh and OpenFOAM meshes through OpenFOAM's own converters.
- **Live preview on the GPU**: the flow of the case you are setting up, computed on the Mac's
  GPU many times a second (a lattice Boltzmann solver in Metal), so you see where it goes and
  whether it sheds vortices before starting an OpenFOAM run, and can start OpenFOAM from it.
- **A choice of solver** (the Solver module): Calculate solves with OpenFOAM, as always, or, in
  preview, with FluidCraft's own solver on the Mac's GPU. That one does steady, incompressible
  flow, laminar or with k-ω SST, and needs no OpenFOAM. On the turbulent-pipe tutorial (394,000
  cells) it gave OpenFOAM's inlet pressure and wall shear within 0.004 %, about 10 times sooner
  than OpenFOAM on the 18 cores of an M5 Max; small cases gain nothing.
- **Pressure on the GPU in OpenFOAM**: a Metal plug-in that solves OpenFOAM's pressure equation
  on the Mac's GPU, serial or parallel, with the same results: transient runs about 1.5× faster
  per time step on an M5 Max with 6 cores and 2.2× on one core (1.36× on an M3 Pro with 6 cores).
  It comes ready-made for OpenFOAM v2606 and v2612; for other versions FluidCraft builds it.
- **Results** in the app: contours, vectors, pathlines, cut planes, iso-surfaces, XY plots, forces
  and flow reports; step through and play the saved times of a transient run and write them to a
  movie; one-click export to ParaView.
- **Reports and sharing**: a PDF or HTML report of the case (setup, mesh quality, residuals,
  monitors, pictures), and the 3D view as an interactive web page that opens in any browser.
- **Studies**: compare two runs field by field (also on different meshes), grid convergence
  index from three meshes, parameter sweeps, flow modes (DMD) and far-field noise (Curle).
- **Mesh checks**: the cells over checkMesh's limits shown in red in the 3D view, and
  OpenFOAM's surface check on CAD before snappyHexMesh.
- **Python scripts** for your own post-processing, **physics-informed neural networks**
  (PyTorch), and an optional **AI assistant** for questions about the open case.
- **Tutorials and a validation suite** that solve published benchmarks and compare the results.

![The Start page](Docs/screenshots/start.jpg)

## Checked against published results

Every number is OpenFOAM's solution, set up and read back by FluidCraft:

| Case | Result | Reference |
|---|---|---|
| Lid-driven cavity, Re = 100 | centreline velocities within 0.0044 / 0.0091 | Ghia et al. 1982 |
| Natural convection, Ra = 10⁵ | Nusselt number 4.526 | 4.519 (de Vahl Davis 1983) |
| Turbulent flat plate, Spalart–Allmaras | skin friction −2.1 % | Kármán–Schoenherr |
| Cylinder wake, Re = 100 | Strouhal number 0.1645 | 0.164–0.166 |
| Mach 2.5 flow over a 15° ramp | pressure ratio 2.4687 | 2.4696 (oblique-shock theory) |
| Liquid-cooled chip | 99.89 W carried away of 100 W in | energy balance |

The full tables, with the meshes and settings used, are in the [technical reference](Docs/Technical.md#validation).

## Privacy

FluidCraft has no accounts, analytics or server of its own, and your cases stay on your Mac. It
connects to the internet only when you ask it to: installing tools with Homebrew, sending a
question to the AI provider you chose in Settings › AI (with a summary of the open case if you
leave that on), or checking for updates. A local model through Ollama keeps even AI questions on
your Mac. An update check, when you ask for one or let FluidCraft check on its own, downloads the
list of releases from GitHub and sends nothing about your Mac or your cases. Full policy:
[perseus-sepahi.github.io/software/fluidcraft/privacy](https://perseus-sepahi.github.io/software/fluidcraft/privacy/).

## Help and support

- In the app: **Help › FluidCraft Guide** (also in [Docs/Guide](Docs/Guide/index.html)).
- Bugs and requests: [GitHub issues](https://github.com/perseus-sepahi/fluidcraft/issues).
- Support page: [perseus-sepahi.github.io/software/fluidcraft/support](https://perseus-sepahi.github.io/software/fluidcraft/support/).

## Building from source

Requires macOS 15 and Xcode 16 or later (Swift 6). On the macOS 27 SDK the Command Line Tools
alone cannot build the app, because SwiftUI's macros ship only with Xcode: `Scripts/build-app.sh`
switches to Xcode's toolchain by itself, and for `swift test` select Xcode first
(`sudo xcode-select -s /Applications/Xcode.app`) or set
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

```bash
Scripts/build-app.sh            # dist/FluidCraft.app, signed for this Mac only
Scripts/build-app.sh install    # also copies it to /Applications
swift test -c release -Xswiftc -enable-testing   # tests that need OpenFOAM skip without it
FLUIDCRAFT_OPENFOAM=v2606 swift test -c release -Xswiftc -enable-testing   # with one of several OpenFOAM versions (or the path of its .app)
Scripts/gpu-benchmark.sh 1 6    # GPU pressure solver against GAMG on 1 and 6 cores (needs OpenFOAM)
Scripts/gpu-flow-benchmark.sh pipe   # the GPU solver against simpleFoam on the turbulent pipe (needs OpenFOAM and Gmsh)
```

SwiftPM fetches [Sparkle](https://sparkle-project.org) (update checks), the one library
FluidCraft includes. When OpenFOAM is installed, `build-app.sh` also builds the GPU pressure solver
ready-made for it and puts it in the app; a release needs that, and Sparkle's signing key for the
update feed (see [Scripts/make-appcast.sh](Scripts/make-appcast.sh)).

Every push and pull request is built and tested on GitHub Actions ([CI](.github/workflows/ci.yml)).
The runner has no OpenFOAM or Gmsh (and may have no Metal GPU), so the tests that need them run
only on a Mac that has them.

The [technical reference](Docs/Technical.md) covers every module and setting, the command-line
tool (`FluidCraft.app/Contents/Helpers/fluidcraft`), the code layout and a comparison with
Ansys Fluent.

## Licence and credits

FluidCraft is by Perseus Sepahi and is released under the [GNU General Public License v3](LICENSE).
It includes Sparkle (MIT licence) for updates, and runs OpenFOAM, Gmsh and other programs that you
install separately; see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

FluidCraft was called Curlew until November 2026. Cases saved as `.curlew` still open, and the
old app's settings are carried over on first launch.

OPENFOAM® is a registered trade mark of OpenCFD Limited, producer and distributor of the OpenFOAM
software via www.openfoam.com. FluidCraft is not approved or endorsed by OpenCFD Limited. Ansys
and Fluent are trademarks of ANSYS, Inc.; FluidCraft is not affiliated with ANSYS, Inc.
