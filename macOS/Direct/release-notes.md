FluidCraft 1.4 adds Undo and Redo, installs its GPU pressure solver without a compiler, checks for updates, and installs with Homebrew.

## What's new

- **Undo and Redo.** Edit › Undo (⌘Z) and Redo (⇧⌘Z) step back and forward through changes to the case setup, the module pages and the post-processing surfaces, and the menu says what each step changed (for example *Undo Boundary Conditions*). A slider drag or an edited value is one step; while you type in a field, ⌘Z undoes the typing as usual. Opening another case or loading a mesh starts a new history.
- **GPU pressure solver, ready-made.** FluidCraft now comes with its Metal pressure solver built for OpenFOAM v2606, so it no longer needs Apple's command line developer tools: on first use FluidCraft installs it into OpenFOAM and checks that OpenFOAM loads it. For other OpenFOAM versions it is still built from source.
- **Update checks.** FluidCraft › Check for Updates… looks for a new version, and the second time you open FluidCraft it asks whether to check automatically (about once a day; Settings › General turns it on or off). A check downloads the list of releases from GitHub and sends nothing about your Mac or your cases. Updates are verified with FluidCraft's signing key before they are installed.
- **Homebrew.** `brew install --cask perseus-sepahi/tap/fluidcraft` installs FluidCraft and puts its command-line tool, `fluidcraft`, on your path.

## Install

1. Open `FluidCraft.dmg` and drag FluidCraft to Applications, or run `brew install --cask perseus-sepahi/tap/fluidcraft`.
2. Open FluidCraft. If OpenFOAM or Gmsh is missing, the Start page says so: **Settings › Tools** installs them with Homebrew (OpenFOAM for macOS is about 1 GB).
3. Try the **Lid-driven cavity** tutorial on the Start page and press ⌘R.

FluidCraft 1.3 has no update checks, so this update is a download; from 1.4 on, new versions arrive through FluidCraft › Check for Updates….

## Requirements

macOS 15 or later on Apple silicon. OpenFOAM (ESI release, v2406 or newer) and Gmsh; ParaView and Python are optional. The GPU pressure solver comes ready-made for OpenFOAM v2606; for other versions FluidCraft builds it, which needs Apple's command line developer tools (`xcode-select --install`), and without them runs use GAMG.

FluidCraft is free and open source under the GNU GPL v3. Signed and notarized by Apple.
