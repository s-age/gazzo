#ifndef GAZZO_C_STABLE_DIFFUSION_SHIM_H
#define GAZZO_C_STABLE_DIFFUSION_SHIM_H

// Shim over the vendored stable-diffusion.cpp C API.
//
// vendor/ is gitignored — run scripts/build-sdcpp.sh first; it clones the
// pinned commit so this relative include resolves. Package.swift only
// enables the CStableDiffusion / sd-spike targets once the script's static
// libraries exist, so a fresh clone still builds green without the vendor
// tree.
#include "../../../vendor/stable-diffusion.cpp/include/stable-diffusion.h"

#endif  // GAZZO_C_STABLE_DIFFUSION_SHIM_H
