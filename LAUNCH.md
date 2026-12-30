# FluidCraft launch record

## 1.4.2 — 30 December 2026

Three faults in the cases FluidCraft writes for OpenFOAM, found by the two follow-ups to 1.4.1's
weak checks (the heated-channel heat balance and the cylinder-wake validation) and by testing their
fixes together. All three were in every release up to 1.4.1, on OpenFOAM v2606 and v2612 alike.
With gravity on, a pressure outlet, pressure inlet or far field of a p_rgh solver held one pressure
over its height and the run started from one pressure, so fluid circulated through the opening
(heated channel: out at 1.7 m/s, back in at 3.9 times the inlet's mass flow, never converged);
openings now carry the weight of the still fluid outside, runs start hydrostatic, and `constant/hRef`
puts the reference height at mid-height of the mesh. **This changes the results of existing cases
with gravity and an open boundary.** A velocity patch from the Initialization page never reached the
solver under hybrid initialization, the default: potentialFoam replaced it; a `setExprFields` stage
now puts the patches on its result. And for a p_rgh (Boussinesq) case potentialFoam was shown `p`,
which has no outlet in it, and returned almost no flow; it now reads `p_rgh`. The heat balance is a
real test again (-0.06 %, no known issue left) and the wake validation gives St 0.1647 and mean C_D
1.3407 on every run. Docs/Technical.md has the details.

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.4.2 (47) | GitHub release `v1.4.2`: `FluidCraft.dmg` and `appcast.xml`; Homebrew `perseus-sepahi/tap/fluidcraft` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.4.2 (tag at e83c66e)
- Built as 1.4.1 was, with both OpenFOAM versions
  (`FLUIDCRAFT_OPENFOAM=~/OpenFOAM/test/OpenFOAM-v2612.app Scripts/build-app.sh release`).
- Checked before publishing: 191 tests on v2606 and on v2612, none a known issue; all 17 validation
  checks on both (run on the commit before the version change). In the app's window on v2606: the
  cylinder tutorial ran the stage "Velocity patches on the potential flow"; the backward-step
  tutorial with the energy equation on (a Boussinesq case, so potentialFoam ran with `-pName p_rgh`)
  gave the same mass flow, outlet velocity and wall shear with gravity on as with it off, with
  `constant/hRef` and a per-face outlet pressure written. Gravity was switched on through a saved
  case file, not by clicking its switch.
- Checked after publishing: the downloaded disk image has the cask's sha256 (c472b265…5c9752) and the
  feed is the one built; `sign_update --verify` accepts the signature; a test copy marked 1.4.1 (40)
  was offered 1.4.2 by FluidCraft › Check for Updates…, installed it and relaunched as the notarized
  release. Not seen: the release notes inside the update window (the test window was on another
  Space and its notes area was captured blank).
- Homebrew tap at 1.4.2 (`brew audit --cask --online` and `brew style` pass). Website: no change.
- The three commits of the fixes carried a co-author trailer; removed before the push
  (`git filter-branch --msg-filter`), trees unchanged.
- Suspected, not checked: hybrid initialization of a case with a velocity inlet and an outflow
  boundary but no pressure boundary may stop in potentialFoam.

## 1.4.1 — 26 December 2026

FluidCraft on OpenFOAM v2612, which `brew install gerlero/openfoam/openfoam` installs since
19 December 2026. FluidCraft 1.4 ran on it (all 17 validation cases), with two differences that
1.4.1 removes: v2612 hands a linear solver its coupled-boundary coefficients in a new form, so the
Metal pressure plug-in did not compile and runs fell back to GAMG; and its `wallShearStress`
writes only the stress along the wall, which put FluidCraft's viscous forces off OpenFOAM's own
(Schäfer–Turek C_D 5.568 against 5.578). The plug-in now builds for either interface and the app
carries it ready-made for v2606 and v2612; cases ask v2612 for the whole stress (`wallTraction
true`). Also fixed: runs that started together each installed the plug-in, and one could start
without it. The same tests found two weak checks, left as they are and written down in
Docs/Technical.md: the heated-channel energy balance (its case never converges; a known issue in
the tests) and the cylinder-wake validation (varies between identical runs).

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.4.1 (40) | GitHub release `v1.4.1`: `FluidCraft.dmg` and `appcast.xml`; Homebrew `perseus-sepahi/tap/fluidcraft` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.4.1 (tag at 7628959)
- Built with both OpenFOAM versions on this Mac: v2606 in /Applications and v2612 at
  `~/OpenFOAM/test/OpenFOAM-v2612.app` (Homebrew's `openfoam@2612` conflicts with the installed
  `openfoam` cask), found through `FLUIDCRAFT_OPENFOAM=<its path> Scripts/build-app.sh release`.
  The release script stops if the plug-in for either is missing.
- Checked before publishing: 173 tests on v2606 and on v2612 (the heat balance as a known issue on
  v2612); in the app's window on v2612 the Schäfer–Turek tutorial installed the ready-made plug-in,
  solved pressure on the GPU and reported C_D 5.5777.
- The first update through Sparkle. Checked after publishing: a test copy marked 1.4 (35) was
  offered 1.4.1 by FluidCraft › Check for Updates…, installed it and relaunched as the notarized
  release; the downloaded disk image has the cask's sha256 (e3c094a0…48ad38), the feed is the one
  built, and `sign_update --verify` accepts the signature.
- Homebrew tap at 1.4.1 (`brew audit --cask --online` and `brew style` pass); website: the
  plug-in's line names both OpenFOAM versions.

## 1.4 — 23 December 2026

A choice of solver: the module General CFD & CAD › Solver: OpenFOAM or GPU, and "Solve with" on Run
Calculation, let Calculate use OpenFOAM, as before, or FluidCraft's own solver on the GPU (a
preview: steady incompressible flow, laminar or k-ω SST, simpleFoam's method in Metal in 32-bit
with double precision from the CPU). Measured on an M5 Max against OpenFOAM v2606 on 18 ranks with
`Scripts/gpu-flow-benchmark.sh`: the turbulent-pipe tutorial (393,774 cells) about 10 times sooner
with inlet pressure and wall shear within 0.004 % of OpenFOAM's; laminar cavities of 0.26 and 1
million cells 4 to 7 times sooner. Before release its tests found that the damping at slip and 2D
planes has to be implicit (left explicit it grew on meshes of 24 or 48 cells a side) and that
Metal's `tanh` of a large number is NaN. Also: Undo and Redo; the Metal pressure plug-in
ready-made for OpenFOAM v2606; update checks with Sparkle 2; a Homebrew cask. A first 1.4 build
(33, 8 December, without the solver) was not published: the notary keychain profile was missing.

| OS | Edition | Version / build | Where |
|---|---|---|---|
| macOS 15+, Apple silicon | Direct (Developer ID, hardened runtime, notarized, stapled) | 1.4 (35) | GitHub release `v1.4`: `FluidCraft.dmg` and `appcast.xml`; Homebrew `perseus-sepahi/tap/fluidcraft` |

- Release: https://github.com/perseus-sepahi/fluidcraft/releases/tag/v1.4
- Updates: the feed is `appcast.xml` on the latest GitHub release, signed with the EdDSA key in the
  login keychain (account `fluidcraft`; public key in `macOS/Direct/sparkle-public-key.txt`). The key
  signs every later update: keep a copy of it outside this Mac
  (`.build/artifacts/sparkle/Sparkle/bin/generate_keys --account fluidcraft -x <file>`).
- Homebrew tap: https://github.com/perseus-sepahi/homebrew-tap, created with this release
  (`Casks/fluidcraft.rb`, copied from `macOS/Homebrew/fluidcraft.rb` after `Scripts/update-cask.sh`);
  `brew audit --cask --online` and `brew style` pass.
- Checked after publishing: the downloaded disk image has the cask's sha256 (3eca068f…fea143), the
  feed from `releases/latest/download/appcast.xml` is the one built, and Sparkle's `sign_update
  --verify` accepts the image's signature.
- Website: the privacy policy describes update checks (effective 23 December 2026); the support
  page has the Homebrew install.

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
