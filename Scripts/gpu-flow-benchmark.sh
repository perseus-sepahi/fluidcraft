#!/bin/bash
# The prototype GPU flow solver (fluidcraft-cli gpu-flow) against OpenFOAM's simpleFoam.
#
#   Scripts/gpu-flow-benchmark.sh <2d|3d> <n> [ranks ...]        default ranks: 1 6
#       the lid-driven cavity at Re 1000 on the same mesh (n × n cells in 2D, n³ in 3D): laminar,
#       SIMPLE with the same relaxation (U 0.7, p 0.3), linear-upwind convection
#   Scripts/gpu-flow-benchmark.sh pipe [ranks ...]               default ranks: 18
#       FluidCraft's turbulent-pipe tutorial as FluidCraft writes it for OpenFOAM (393,774 cells from
#       Gmsh and snappyHexMesh, k-ω SST, SIMPLEC); the GPU solver reads that same case, and its
#       result is held against OpenFOAM's fields. Needs Gmsh as well.
#
#   ITER=120      OpenFOAM iterations (cavity: the GPU runs 200; pipe: default 400, both run ITER);
#                 times are per iteration after the first 50
#   CHECK=250     cavity only: run to convergence instead and print, every CHECK iterations, how far
#                 each solver's velocity still is from its own final flow, with OpenFOAM's time so far
#                 (set ITER to the OpenFOAM iterations, e.g. ITER=1500)
#
# Needs OpenFOAM (the openfoam.com .app in /Applications, or FOAM_BASHRC=<…/etc/bashrc>). OpenFOAM's
# times are its ExecutionTime (the master rank's processor time, which is the wall time while the
# ranks never wait). With CHECK they include writing the fields as text. Cases stay in $WORK.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIM="${1:?usage: gpu-flow-benchmark.sh <2d|3d> <n> [ranks ...] | pipe [ranks ...]}"
if [ "$DIM" = pipe ]; then shift; N=0; RANKS=("$@"); [ ${#RANKS[@]} -gt 0 ] || RANKS=(18); ITER="${ITER:-400}"
else N="${2:?n}"; shift 2; RANKS=("$@"); [ ${#RANKS[@]} -gt 0 ] || RANKS=(1 6); ITER="${ITER:-120}"; fi
RE="${RE:-1000}"; CHECK="${CHECK:-}"
WORK="${WORK:-$(mktemp -d -t fluidcraft-gpu-flow)}"
mkdir -p "$WORK"

if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p 2>/dev/null)" = /Library/Developer/CommandLineTools ] \
   && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
(cd "$ROOT" && swift build -c release --product fluidcraft-cli >/dev/null 2>&1) || { echo "building fluidcraft-cli failed" >&2; exit 1; }
CLI="$(cd "$ROOT" && swift build -c release --show-bin-path)/fluidcraft-cli"

if [ -z "${FOAM_BASHRC:-}" ]; then
    APP="$(ls -d /Applications/OpenFOAM-v*.app 2>/dev/null | sort | tail -1)"
    [ -n "$APP" ] || { echo "OpenFOAM not found: install it, or set FOAM_BASHRC to its etc/bashrc" >&2; exit 1; }
    "$APP/Contents/Resources/volume" -quiet mount
    FOAM_BASHRC="$("$APP/Contents/Resources/volume" -show-prefix)/etc/bashrc"
fi
foam() { local dir="$1"; shift; ( set +eu; . "$FOAM_BASHRC" >/dev/null 2>&1; cd "$dir" && "$@" ); }

write_case() {      # <dir> <ranks>
    local D="$1" NP="$2" NU NZ Z SIDES SIDEU SIDEP
    NU=$(python3 -c "print(1.0/$RE)")
    if [ "$DIM" = 3d ]; then NZ=$N; Z=1; SIDES=wall; SIDEU="type noSlip;"; SIDEP="type zeroGradient;"
    else NZ=1; Z=$(python3 -c "print(1.0/$N)"); SIDES=empty; SIDEU="type empty;"; SIDEP="type empty;"; fi
    local H='FoamFile { version 2.0; format ascii; class dictionary; object dict; }'
    rm -rf "$D"; mkdir -p "$D"/{0,constant,system}
    cat > "$D/system/blockMeshDict" <<E
$H
scale 1;
vertices ((0 0 0) (1 0 0) (1 1 0) (0 1 0) (0 0 $Z) (1 0 $Z) (1 1 $Z) (0 1 $Z));
blocks (hex (0 1 2 3 4 5 6 7) ($N $N $NZ) simpleGrading (1 1 1));
boundary (
    movingWall { type wall; faces ((3 7 6 2)); }
    fixedWalls { type wall; faces ((0 4 7 3) (2 6 5 1) (1 5 4 0)); }
    frontAndBack { type $SIDES; faces ((0 3 2 1) (4 5 6 7)); }
);
E
    cat > "$D/0/U" <<E
FoamFile { version 2.0; format ascii; class volVectorField; object U; }
dimensions [0 1 -1 0 0 0 0];
internalField uniform (0 0 0);
boundaryField { movingWall { type fixedValue; value uniform (1 0 0); } fixedWalls { type noSlip; } frontAndBack { $SIDEU } }
E
    cat > "$D/0/p" <<E
FoamFile { version 2.0; format ascii; class volScalarField; object p; }
dimensions [0 2 -2 0 0 0 0];
internalField uniform 0;
boundaryField { movingWall { type zeroGradient; } fixedWalls { type zeroGradient; } frontAndBack { $SIDEP } }
E
    echo "$H transportModel Newtonian; nu $NU;" > "$D/constant/transportProperties"
    echo "$H simulationType laminar;" > "$D/constant/turbulenceProperties"
    cat > "$D/system/controlDict" <<E
$H
application simpleFoam; startFrom startTime; startTime 0; stopAt endTime; endTime $ITER; deltaT 1;
writeControl timeStep; writeInterval ${CHECK:-$ITER}; purgeWrite 0; writeFormat $([ -n "$CHECK" ] && echo ascii || echo binary);
writePrecision 12; timeFormat general; runTimeModifiable false;
E
    cat > "$D/system/fvSchemes" <<E
$H
ddtSchemes { default steadyState; }
gradSchemes { default Gauss linear; }
divSchemes { default none; div(phi,U) bounded Gauss linearUpwind grad(U); div((nuEff*dev2(T(grad(U))))) Gauss linear; }
laplacianSchemes { default Gauss linear corrected; }
interpolationSchemes { default linear; }
snGradSchemes { default corrected; }
E
    cat > "$D/system/fvSolution" <<E
$H
solvers {
    p { solver GAMG; smoother GaussSeidel; tolerance 1e-14; relTol 0.02; }
    U { solver smoothSolver; smoother symGaussSeidel; tolerance 1e-14; relTol 0.1; }
}
SIMPLE { nNonOrthogonalCorrectors 0; consistent no; pRefCell 0; pRefValue 0; }
relaxationFactors { equations { U 0.7; } fields { p 0.3; } }
E
    echo "$H numberOfSubdomains $NP; method scotch;" > "$D/system/decomposeParDict"
}

report() {          # <dir> <ranks>
    python3 - "$1" "$2" "$CHECK" <<'PY'
import os, re, sys
d, ranks, check = sys.argv[1], sys.argv[2], sys.argv[3]
it = None; rows = {}; t = {}
for line in open(os.path.join(d, 'log.simpleFoam'), errors='ignore'):
    m = re.match(r'^Time = (\d+)', line)
    if m: it = int(m.group(1)); rows[it] = {}; continue
    m = re.search(r'Solving for (\w+), Initial residual = ([\d.e+-]+), Final residual = ([\d.e+-]+), No Iterations (\d+)', line)
    if m and it: rows[it][m.group(1)] = int(m.group(4))
    m = re.match(r'^ExecutionTime = ([\d.]+) s', line)
    if m and it: t[it] = float(m.group(1))
if not t:
    print("OpenFOAM failed:", open(os.path.join(d, 'log.simpleFoam'), errors='ignore').read()[-600:]); sys.exit(1)
last = max(t); first = min(50, last // 4) or 1
per = (t[last] - t[first]) / (last - first) * 1000
u = sum(r.get('Ux', 0) for r in rows.values()) / len(rows); p = sum(r.get('p', 0) for r in rows.values()) / len(rows)
print(f"OpenFOAM, {ranks} ranks: {last} iterations, {per:.2f} ms each ({u:.1f} sweeps on U, {p:.1f} multigrid cycles on p)")
if check:
    def read(time):
        s = open(os.path.join(d, time, 'U')).read()
        a = s.index('(', s.index('internalField')); b = s.index('boundaryField')
        return [tuple(map(float, m)) for m in re.findall(r'\(([-\d.e+]+) ([-\d.e+]+) ([-\d.e+]+)\)', s[a:b])]
    times = sorted((x for x in os.listdir(d) if x.isdigit() and x != '0'), key=int)
    final = read(times[-1]); scale = max((x*x + y*y + z*z) ** 0.5 for x, y, z in final)
    out = []
    for time in times[:-1]:
        worst = max(((a-x)**2 + (b-y)**2 + (c-z)**2) ** 0.5 for (a, b, c), (x, y, z) in zip(read(time), final)) / scale
        out.append(f"{time}: {worst:.1e} after {t[int(time)]:.1f} s")
    print("  largest velocity difference from the final flow at iteration: " + "; ".join(out))
PY
}

if [ "$DIM" = pipe ]; then
    echo "Turbulent pipe (FluidCraft's tutorial), k-omega SST, $ITER iterations"
    [ -d "$WORK/pipe/system" ] || "$CLI" run --tutorial turbulent-pipe --write-only --dir "$WORK/pipe" --app simpleFoam --iterations "$ITER" --cores 2 > "$WORK/log.write" 2>&1 \
        || { tail -5 "$WORK/log.write"; exit 1; }
    for NP in "${RANKS[@]}"; do
        D="$WORK/pipe-$NP"; rm -rf "$D"; cp -R "$WORK/pipe" "$D"
        perl -0pi -e "s/^endTime\\s+[^;]+;/endTime         $ITER;/m; s/^writeInterval\\s+[^;]+;/writeInterval   $ITER;/m" "$D/system/controlDict"
        if [ "$NP" -gt 1 ]; then
            perl -0pi -e "s/numberOfSubdomains\\s+\\d+/numberOfSubdomains $NP/" "$D/system/decomposeParDict"
            foam "$D" decomposePar -force > "$D/log.decomposePar" 2>&1 || { tail -5 "$D/log.decomposePar"; exit 1; }
            foam "$D" mpirun -np "$NP" simpleFoam -parallel > "$D/log.simpleFoam" 2>&1 || true
            foam "$D" reconstructPar -latestTime > "$D/log.reconstructPar" 2>&1
        else
            foam "$D" simpleFoam > "$D/log.simpleFoam" 2>&1 || true
        fi
        CHECK= report "$D" "$NP"
    done
    "$CLI" gpu-flow foam "$D" --mode gpu32 --tol 1e-30 --max-iter "$ITER" --compare-foam "$ITER" | sed -n 2,8p
    echo "Cases: $WORK"
    exit 0
fi
CELLS=$(python3 -c "print($N**(3 if '$DIM'=='3d' else 2))")
echo "Lid-driven cavity, $DIM, $CELLS cells, Re $RE"
for NP in "${RANKS[@]}"; do
    D="$WORK/cavity-$DIM-$N-$NP"
    write_case "$D" "$NP"
    foam "$D" blockMesh > "$D/log.blockMesh" 2>&1 || { tail -5 "$D/log.blockMesh"; exit 1; }
    if [ "$NP" -gt 1 ]; then
        foam "$D" decomposePar > "$D/log.decomposePar" 2>&1 || { tail -5 "$D/log.decomposePar"; exit 1; }
        foam "$D" mpirun -np "$NP" simpleFoam -parallel > "$D/log.simpleFoam" 2>&1 || true
        [ -z "$CHECK" ] || foam "$D" reconstructPar > "$D/log.reconstructPar" 2>&1
    else
        foam "$D" simpleFoam > "$D/log.simpleFoam" 2>&1 || true
    fi
    report "$D" "$NP"
done
CASE=cavity; [ "$DIM" = 3d ] && CASE=cavity3d
if [ -n "$CHECK" ]; then
    MARKS=$(python3 -c "print(','.join(str(k) for k in range($CHECK, $ITER, $CHECK)))")
    "$CLI" gpu-flow $CASE --n "$N" --re "$RE" --mode hybrid --tol 1e-9 --max-iter $((ITER * 4)) --checkpoints "$MARKS" | sed -n 2,4p
else
    "$CLI" gpu-flow $CASE --n "$N" --re "$RE" --mode gpu32 --tol 1e-30 --max-iter 200 | sed -n 2p | sed -E 's/, residuals.*//'
    "$CLI" gpu-flow $CASE --n "$N" --re "$RE" --mode cpu --tol 1e-30 --max-iter 100 | sed -n 2p | sed -E 's/, residuals.*//'
fi
echo "Cases: $WORK"
