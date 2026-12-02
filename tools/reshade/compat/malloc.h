// tools/reshade/compat/malloc.h
//
// ReShadeFX's effect_symbol_table.cpp includes <malloc.h> purely for the
// Microsoft C runtime's alloca() declaration. macOS never had <malloc.h>, so
// this compatibility header (placed first on the include path by
// tools/reshade/CMakeLists.txt) forwards to the standard headers that do
// provide malloc/free and alloca.
#pragma once

#include <alloca.h>
#include <malloc/malloc.h>
#include <stdlib.h>
