// SwiftPM requires at least one compilation unit in a C target.
// The module's entire surface is the vendored header re-exported by
// include/CStableDiffusion.h; the symbols come from the static libraries
// under .build-sdcpp/lib (see scripts/build-sdcpp.sh).
// Relative include (not <CStableDiffusion.h>): keeps this file compiling
// even when tooling (clangd/sourcekit) indexes it without the target's
// -I include flags — e.g. before scripts/build-sdcpp.sh has produced the
// static libs and Package.swift conditionally excludes this target.
#include "include/CStableDiffusion.h"
