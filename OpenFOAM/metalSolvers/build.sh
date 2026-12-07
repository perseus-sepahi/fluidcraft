#!/bin/bash
# Build the FluidCraft Metal solver plug-in (libmetalSolvers) for the OpenFOAM whose environment
# is active in this shell (source <OpenFOAM>/etc/bashrc first). Installs into $FOAM_USER_LIBBIN.
set -euo pipefail
cd "$(dirname "$0")"
: "${WM_PROJECT_DIR:?source the OpenFOAM etc/bashrc first}"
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
