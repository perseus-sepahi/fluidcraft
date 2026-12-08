#!/bin/bash
# Build the FluidCraft Metal solver plug-in (libmetalSolvers) for the OpenFOAM whose environment
# is active in this shell (source <OpenFOAM>/etc/bashrc first). Installs into $FOAM_USER_LIBBIN,
# or into $FCMETAL_LIBBIN when that is set (the ready-made copy Scripts/build-app.sh puts in the app).
set -euo pipefail
cd "$(dirname "$0")"
: "${WM_PROJECT_DIR:?source the OpenFOAM etc/bashrc first}"
if [ -n "${FCMETAL_LIBBIN:-}" ]; then export FOAM_USER_LIBBIN="$FCMETAL_LIBBIN"; fi
# the oldest macOS FluidCraft runs on, so a copy built on a newer Mac loads on every Mac it supports
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
export FCMETAL_DIR="$PWD/Make/fcmetal-$WM_OPTIONS"
mkdir -p "$FCMETAL_DIR" "$FOAM_USER_LIBBIN"
echo "Metal bridge"
xcrun clang++ -std=c++17 -O3 -fobjc-arc -fPIC -Wall -c bridge/FCMetal.mm -o "$FCMETAL_DIR/FCMetal.o"
rm -f "$FCMETAL_DIR/libfcMetalBridge.a"
ar rcs "$FCMETAL_DIR/libfcMetalBridge.a" "$FCMETAL_DIR/FCMetal.o"
echo "OpenFOAM library"
rm -f "$FOAM_USER_LIBBIN/libmetalSolvers.dylib"     # wmake does not see changes to the bridge archive
wmake libso
ls -l "$FOAM_USER_LIBBIN/libmetalSolvers.dylib"
