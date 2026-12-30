FluidCraft 1.4.2 fixes three faults in the cases FluidCraft writes for OpenFOAM. One of them changes results: a case with gravity and an open boundary gives a different flow than it did in 1.4.1 and earlier.

## What's fixed

- **Gravity with open boundaries (results change).** With gravity on, a pressure outlet, pressure inlet or far field of a heat-transfer case held one pressure over its whole height, as if the fluid outside weighed nothing. Fluid then left through the lower part of the opening and came back through the upper part. In a heated channel 0.1 m high with an inflow of 0.1 m/s, air left at 1.7 m/s and returned at 3.9 times the inlet's mass flow, with or without heating, and the steady run never converged. An opening now carries the weight of the still fluid outside it, and a run starts from a pressure in balance with that weight. The pressure you set for the boundary is the pressure at mid-height of the mesh, and the pressures FluidCraft reports for such a case count the fluid's weight from that height (before, from the coordinate origin). The same channel now converges and its heat balance closes to 0.06 %. Run existing cases with gravity and an open boundary again: their flow will differ.
- **Velocity patches with hybrid initialization.** A velocity patch set on the Initialization page never reached the solver when the initialization was hybrid, which is the default, and nothing in the log said so. It now does. Patches of pressure, turbulence and scalars were not affected.
- **Hybrid initialization with a Boussinesq fluid.** The potential flow that starts such a case came back as almost no flow: about 0.0001 m/s in a channel with a 1 m/s inlet. The run still finished, from a poor first guess. It now starts from the real potential flow.

Also: the cylinder-wake validation case now gives the same Strouhal number (0.1647) and mean drag (1.3407) on every run. It used to vary between identical runs.

## New in 1.4

A choice of solver for each case (OpenFOAM, or a preview of FluidCraft's own solver on the GPU), Undo and Redo, update checks, and installation with Homebrew: see the [1.4 release](https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.4).

## Install

1. If you have FluidCraft 1.4 or 1.4.1, choose FluidCraft › Check for Updates…. Otherwise open `FluidCraft.dmg` and drag FluidCraft to Applications, or run `brew install --cask perseus-sepahi/tap/fluidcraft`.
2. Open FluidCraft. If OpenFOAM or Gmsh is missing, the Start page says so: **Settings › Tools** installs them with Homebrew (OpenFOAM for macOS is about 1 GB).
3. Try the **Lid-driven cavity** tutorial on the Start page and press ⌘R.

## Requirements

macOS 15 or later on Apple silicon. OpenFOAM (ESI release, v2406 or newer; tested with v2606 and v2612) and Gmsh; ParaView and Python are optional. The GPU pressure solver comes ready-made for OpenFOAM v2606 and v2612; for other versions FluidCraft builds it, which needs Apple's command line developer tools (`xcode-select --install`), and without them runs use GAMG.

FluidCraft is free and open source under the GNU GPL v3. Signed and notarized by Apple.
