#!/bin/bash
# The GPU pressure solver against OpenFOAM's GAMG on the turbulent-pipe tutorial (393,774 cells:
# Gmsh tetrahedra with snappyHexMesh prism layers, k-ω SST), steady (simpleFoam) and transient
# (pimpleFoam, Δt = 1 ms, two pressure correctors per step), for each number of MPI ranks given.
#
#   Scripts/gpu-benchmark.sh [ranks ...]          default: 1 6
#
# Needs OpenFOAM (the openfoam.com .app in /Applications, or FOAM_BASHRC=<…/etc/bashrc>), Gmsh and the
# plug-in built for that OpenFOAM (Settings › Tools, or any GPU run). Times are wall clock from
# OpenFOAM's own profiling, per iteration or time step, averaged over steps 21–40: the first 20 warm
# up, and the GPU builds its matrix plan on the first solve. Cases stay in $WORK.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RANKS=("$@"); [ ${#RANKS[@]} -gt 0 ] || RANKS=(1 6)
WORK="${WORK:-$(mktemp -d -t fluidcraft-gpu-benchmark)}"
mkdir -p "$WORK"

# like build-app.sh: Xcode's toolchain when only the Command Line Tools are selected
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
# run a command in a case folder, in OpenFOAM's environment
foam() { local dir="$1"; shift; ( set +eu; . "$FOAM_BASHRC" >/dev/null 2>&1; cd "$dir" && "$@" ); }

# the two cases, as FluidCraft writes them; profiling on, fields written after steps 20 and 40
for app in simpleFoam pimpleFoam; do
    [ -d "$WORK/$app/system" ] && continue
    echo "==> Writing the $app case (Gmsh and snappyHexMesh)"
    "$CLI" run --tutorial turbulent-pipe --write-only --dir "$WORK/$app" --app "$app" --iterations 40 --cores 2 >/dev/null
    perl -0pi -e 's/^writeInterval\s+[^;]+;/writeInterval   20;/m' "$WORK/$app/system/controlDict"
    printf '\nprofiling\n{\n    active      true;\n    cpuInfo     false;\n    memInfo     false;\n    sysInfo     false;\n}\n' \
        >> "$WORK/$app/system/controlDict"
done

# wall seconds of the time loop and of the pressure solves at one write time: "<loop> <p>". The first
# lduMatrix::solver.p is the solver itself; a GAMG fallback inside it adds a second one, nested.
totals() {
    awk '/description/ { d = $0; sub(/^[^"]*"/, "", d); sub(/".*$/, "", d) }
         /totalTime/   { t = $2; sub(/;/, "", t) }
         /^    }/      { if (d ~ /^time\.run\(\)/) loop = t; if (d == "lduMatrix::solver.p" && p == "") p = t; d = "" }
         END           { print loop, p }' "$1"
}

# run <app> <gamg|gpu> <ranks>: prints milliseconds per step, "<step> <pressure solve>"
run() {
    local app=$1 solver=$2 n=$3 d="$WORK/run-$1-$2-$3"
    rm -rf "$d"; cp -R "$WORK/$app" "$d"
    if [ "$solver" = gpu ]; then
        perl -0pi -e 's/(\n    p(?:Final)?\n    \{\n        solver\s+)GAMG;/${1}metalAMGPCG;/g' "$d/system/fvSolution"
        perl -0pi -e 's/^(application\s)/libs            (metalSolvers);\n\n$1/m' "$d/system/controlDict"
    fi
    perl -pi -e "s/^numberOfSubdomains\s+\d+;/numberOfSubdomains $n;/" "$d/system/decomposeParDict"
    local out="$d"
    if [ "$n" -gt 1 ]; then
        foam "$d" decomposePar -force > "$d/log.decomposePar" 2>&1
        foam "$d" mpirun -np "$n" "$app" -parallel > "$d/log.$app" 2>&1
        out="$d/processor0"
    else
        foam "$d" "$app" > "$d/log.$app" 2>&1
    fi
    if [ "$solver" = gpu ] && ! grep -q "metalAMGPCG:  Solving for p" "$d/log.$app"; then
        echo "the GPU did not solve p in $d (is the plug-in built?)" >&2; exit 1
    fi
    if grep -q "GAMG instead" "$d/log.$app"; then echo "note: $(grep -m1 'GAMG instead' "$d/log.$app")" >&2; fi
    local times; times=($(ls "$out" | grep -E '^[0-9][0-9.e+-]*$' | sort -g))
    local a b; a=($(totals "$out/${times[1]}/uniform/profiling")); b=($(totals "$out/${times[2]}/uniform/profiling"))
    awk -v l1="${a[0]}" -v p1="${a[1]}" -v l2="${b[0]}" -v p2="${b[1]}" 'BEGIN { printf "%.1f %.1f\n", (l2 - l1) / 20 * 1000, (p2 - p1) / 20 * 1000 }'
}

printf "\n%-10s %5s  %22s  %22s  %s\n" "run" "ranks" "GAMG step / p solve" "GPU step / p solve" "speed-up step / p solve"
for app in pimpleFoam simpleFoam; do
    for n in "${RANKS[@]}"; do
        g=($(run "$app" gamg "$n")); m=($(run "$app" gpu "$n"))
        awk -v app="$app" -v n="$n" -v gs="${g[0]}" -v gp="${g[1]}" -v ms="${m[0]}" -v mp="${m[1]}" 'BEGIN {
            printf "%-10s %5d  %10.1f / %6.1f ms  %10.1f / %6.1f ms  %.2f× / %.2f×\n", app, n, gs, gp, ms, mp, gs / ms, gp / mp }'
    done
done
echo "(cases in $WORK)"
