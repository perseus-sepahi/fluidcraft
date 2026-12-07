FluidCraft 1.3 solves OpenFOAM's pressure equation on the Mac's GPU, and no longer loses work when you close the window, quit or switch cases.

## What's new

- **Pressure on the GPU in OpenFOAM.** A Metal plug-in (`metalAMGPCG`) solves the pressure equation on the Mac's GPU, in serial and parallel runs, with the same results as OpenFOAM's GAMG. Transient runs were measured about 1.5× faster per time step on an M5 Max with 6 cores, 2.2× on one core, and 1.36× on an M3 Pro with 6 cores. Steady runs gain nothing, so the default (Automatic) uses it for transient runs only; OpenFOAM page › Linear Solvers also offers Always and Never. FluidCraft builds the plug-in for your OpenFOAM on first use (about half a minute), or from Settings › Tools. Anything it does not support, and any solve it cannot finish, goes to OpenFOAM's GAMG.
- **Unsaved changes.** FluidCraft asks to save before New Case, Open, a tutorial, a module or a CAD analysis replaces the open case, and before the window closes or FluidCraft quits. The close button shows a dot while there are unsaved changes.
- **Quitting during a run.** Closing the window or quitting while OpenFOAM, PINN training or a Python script is running asks first, stops the run cleanly, then offers to save.

## Install

1. Open `FluidCraft.dmg` and drag FluidCraft to Applications.
2. Open FluidCraft. If OpenFOAM or Gmsh is missing, the Start page says so: **Settings › Tools** installs them with Homebrew (OpenFOAM for macOS is about 1 GB).
3. Try the **Lid-driven cavity** tutorial on the Start page and press ⌘R.

## Requirements

macOS 15 or later on Apple silicon. OpenFOAM (ESI release, v2406 or newer) and Gmsh; ParaView and Python are optional. Building the GPU pressure solver needs Apple's command line developer tools (`xcode-select --install`); without them, runs use GAMG.

FluidCraft is free and open source under the GNU GPL v3. Signed and notarized by Apple.
