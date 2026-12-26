FluidCraft 1.4.1 makes FluidCraft complete on OpenFOAM v2612, the version Homebrew installs since December 2026. Results from OpenFOAM v2606 are unchanged.

## What's fixed

- **GPU pressure solver on OpenFOAM v2612.** OpenFOAM v2612 changed how it hands a matrix to its linear solvers, so FluidCraft 1.4 could not build its Metal pressure solver there: runs said so and solved pressure with GAMG. The solver now works with v2612, and FluidCraft comes with it ready-made for v2606 and for v2612, so neither needs Apple's command line developer tools.
- **Forces and moments on OpenFOAM v2612.** v2612's wall shear stress output leaves out the part of the viscous stress that is normal to the wall. FluidCraft adds that output up for the viscous part of its force, drag, lift and moment reports, which were therefore slightly off on v2612: 0.2 % of the drag of the Schäfer–Turek cylinder, 2.7 % on a coarse mesh. FluidCraft now asks v2612 for the whole stress, and its reports agree with OpenFOAM's own on both versions.
- **Runs that start together.** When several runs started at once on an OpenFOAM that did not have the GPU pressure solver yet, each installed it, and a run could start while it was missing and stop with *Unknown symmetric matrix solver type metalAMGPCG*. It is now installed once, and stays in place while it is replaced.

## New in 1.4

A choice of solver for each case (OpenFOAM, or a preview of FluidCraft's own solver on the GPU), Undo and Redo, update checks, and installation with Homebrew: see the [1.4 release](https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.4).

## Install

1. If you have FluidCraft 1.4, choose FluidCraft › Check for Updates…. Otherwise open `FluidCraft.dmg` and drag FluidCraft to Applications, or run `brew install --cask perseus-sepahi/tap/fluidcraft`.
2. Open FluidCraft. If OpenFOAM or Gmsh is missing, the Start page says so: **Settings › Tools** installs them with Homebrew (OpenFOAM for macOS is about 1 GB).
3. Try the **Lid-driven cavity** tutorial on the Start page and press ⌘R.

## Requirements

macOS 15 or later on Apple silicon. OpenFOAM (ESI release, v2406 or newer; tested with v2606 and v2612) and Gmsh; ParaView and Python are optional. The GPU pressure solver comes ready-made for OpenFOAM v2606 and v2612; for other versions FluidCraft builds it, which needs Apple's command line developer tools (`xcode-select --install`), and without them runs use GAMG.

FluidCraft is free and open source under the GNU GPL v3. Signed and notarized by Apple.
