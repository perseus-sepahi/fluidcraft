# FluidCraft launch record

## 1.3 — 6 December 2026

Pressure on the GPU in OpenFOAM: the Metal plug-in `metalAMGPCG` (32-bit multigrid-preconditioned
CG inside OpenFOAM's 64-bit residual loop; GAMG finishes anything it cannot), built per OpenFOAM
installation and used for transient runs by default. Measured on an M5 Max with
`Scripts/gpu-benchmark.sh`: transient time steps 2.18× faster on 1 rank and 1.53× on 6. Before
release, that benchmark found the final pressure corrector stalling at 32-bit round-off on 18 ranks
(GAMG finished 30 of 80 solves); plug-in version 3 fixes it. Also: save prompts before a case is
replaced, the window closes or FluidCraft quits; closing or quitting during a run stops OpenFOAM
cleanly; File › Close is back; CI on GitHub Actions (Xcode 27). First release built on the M5 Max
(notary keychain profile and gh's `workflow` scope set up for it).

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.3 (31) | GitHub release `v1.3`: `FluidCraft.dmg` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.3

## 1.2 — 2 December 2026

Saved-time bar and MP4 movies; PDF/HTML report and interactive 3D web page; run comparison, grid
convergence index (Celik et al. 2008), parameter sweeps, flow modes (OpenFOAM DMD) and far-field
noise (Curle + noise); checkMesh-limit cells in red and surfaceCheck before snappyHexMesh; box
overlays and Draw in View; OpenFOAM started from the live preview's flow. A first notarized build
(27) was not published: an automated security review found that crafted recording file names could
reach system/noiseDict and that the report's escaping missed quotes; fixed in build 28.

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.2 (28) | GitHub release `v1.2`: `FluidCraft.dmg` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.2

## 1.1.1 — 2 December 2026

Live Preview about twice as fast: populations stored as 16-bit halves (f − w, scaled by 2¹⁵; arithmetic
stays 32-bit) and velocity/density written only when drawn or next to outlets. 3D 767 → 1,470 million
lattice updates/s on an M3 Pro; cylinder Strouhal number 0.1523 → 0.1528 (published 0.164–0.166).

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.1.1 (25) | GitHub release `v1.1.1`: `FluidCraft.dmg` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.1.1

## 1.1 — 1 December 2026

Live Preview on the GPU (lattice Boltzmann in Metal), wall shear / y⁺ / wall heat flux computed at
write time only (about 10 % faster steady runs), and the tagline **"A Mac interface for OpenFOAM®"**
on the Start page, About box, README, guide, GitHub description and website.

**Name idea checked and dropped** (1 Dec 2026): "OpenFLUID" is an active open-source simulation
platform from INRAE (github.com/OpenFLUID/openfluid, since about 2010), with openfluid.org and
openfluid-project.org held through a brand-protection registrar. A name made to look like OpenFOAM
would also run against OpenCFD's trade mark guidelines (referential use only, any capitalisation),
so the OpenFOAM link is made with the referential tagline instead.

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.1 (23) | GitHub release `v1.1`: `FluidCraft.dmg` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.1
- The first 1.1 upload (build 21) showed "FluidCraft 1.0" in the console banner; about ten minutes
  after publishing, the disk image was replaced with build 23 (banner reads the bundle version) and
  the `v1.1` tag moved to that commit.

## 1.0 — 25 November 2026

**Name check** (25 Nov 2026). FluidCraft replaced Curlew; "Fluxion" was rejected first (live US
class-9 filing FLUXION 79439387 for industrial software, and an existing Mac App Store app).
Searched for "FluidCraft":
- USPTO trademark search: no marks.
- WIPO Global Brand Database (EU, UK, Canada and ~90 national registers): no marks.
- App Store (US, Canada; iPhone, iPad and Mac): no app (skill `name_check.py`).
- GitHub: two **empty** repositories reserve the name (`zhilongwei/fluidcraft`, created
  5 Oct 2026, "Craft your own fluid solvers"; `tinted-software/fluidcraft`, 2024); no code,
  no releases. Minecraft mods "Fluid Crafting" / "AE2 Fluid Crafting" are a different name and field.
- Web search: nothing else answers to the name.
- Domains: fluidcraft.app and fluidcraft.dev unregistered; fluidcraft.com parked for sale.
- Not checked: App Store Connect record (FluidCraft is not on the App Store), Google Play (no Android build).
A clean result means no conflict was found in these places, not that the name is guaranteed free.

**Editions**
| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.0 (19) | GitHub release `v1.0`: `FluidCraft.dmg` |

No App Store edition: Mac App Store apps must use App Sandbox, and a sandboxed FluidCraft could
not start OpenFOAM, mount its disk image or run Homebrew installs. No paid features, so no
Stripe, licence keys or discount codes.

**Licence**: GNU GPL v3 (`LICENSE`); `THIRD-PARTY-NOTICES.md` lists the programs FluidCraft runs
but does not include (OpenFOAM, Gmsh, ParaView, Python, PyTorch, Homebrew) and the trademarks.

**Links**
- Repository: https://github.com/perseus-sepahi/fluidcraft (public, `main`)
- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.0
- Website: https://perseus-sepahi.github.io/software/fluidcraft/ (privacy and support pages under it)

**History**: one 6 Nov 2026 commit message carried a co-author trailer; it was removed before
the first push (`git filter-branch --msg-filter`), trees unchanged. Tag `pre-openfoam-only-2026-11-24`
keeps the former built-in solvers.
