# tools/reshade/CMakeLists.txt
#
# Standalone ReShade FX -> SPIR-V -> Metal Shading Language compiler library.
#
#   ReShadeFX  : crosire/reshade "source/effect_*.cpp" (no runtime, no D3D, no
#                Win32 code) driving the ReShade FX language front end and its
#                SPIR-V back end.
#   SPIRV-Cross: Khronos SPIRV-Cross core + MSL back end (spirv_msl.cpp), which
#                translates the SPIR-V to Metal Shading Language.
#   bridge.cpp : the pure C ABI glue (macos/FNVReShadeBridge.h) plus the small,
#                dependency-free JSON serializer used for reflection output.
#
# Source checkouts are provided by build_reshade.sh; this file never downloads
# or vendors third-party code itself.
#
# Configure (done by build_reshade.sh):
#   cmake -S tools/reshade -B <cache>/build \
#     -DRESHADE_SRC_DIR=<cache>/src/reshade \
#     -DSPIRV_CROSS_SRC_DIR=<cache>/src/SPIRV-Cross \
#     -DIMGUI_SRC_DIR=<cache>/src/imgui \
#     -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
#     -DCMAKE_BUILD_TYPE=Release

cmake_minimum_required(VERSION 3.20)

project(macbeth_reshade LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# ---------------------------------------------------------------------------
# Locate the pinned third-party source trees
# ---------------------------------------------------------------------------
if(NOT RESHADE_SRC_DIR)
  set(RESHADE_SRC_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../Library/Caches/fnv-macos/reshade/src/reshade")
endif()
if(NOT SPIRV_CROSS_SRC_DIR)
  set(SPIRV_CROSS_SRC_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../Library/Caches/fnv-macos/reshade/src/SPIRV-Cross")
endif()

if(NOT EXISTS "${RESHADE_SRC_DIR}/source/effect_codegen_spirv.cpp")
  message(FATAL_ERROR
    "ReShadeFX sources not found in RESHADE_SRC_DIR='${RESHADE_SRC_DIR}'.\n"
    "Run tools/reshade/build_reshade.sh, which clones crosire/reshade into the cache.")
endif()
if(NOT EXISTS "${SPIRV_CROSS_SRC_DIR}/spirv_msl.cpp")
  message(FATAL_ERROR
    "SPIRV-Cross sources not found in SPIRV_CROSS_SRC_DIR='${SPIRV_CROSS_SRC_DIR}'.\n"
    "Run tools/reshade/build_reshade.sh, which clones KhronosGroup/SPIRV-Cross into the cache.")
endif()

# Dear ImGui (Stage R2A overlay). Never vendored into the repo; build_reshade.sh
# shallow-clones ocornut/imgui at a pinned tag into the cache.
if(NOT IMGUI_SRC_DIR)
  set(IMGUI_SRC_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../Library/Caches/fnv-macos/reshade/src/imgui")
endif()
if(NOT EXISTS "${IMGUI_SRC_DIR}/imgui.cpp")
  message(FATAL_ERROR
    "Dear ImGui sources not found in IMGUI_SRC_DIR='${IMGUI_SRC_DIR}'.\n"
    "Run tools/reshade/build_reshade.sh, which clones ocornut/imgui into the cache.")
endif()
if(NOT EXISTS "${IMGUI_SRC_DIR}/backends/imgui_impl_metal.mm")
  message(FATAL_ERROR
    "imgui_impl_metal.mm not found in IMGUI_SRC_DIR='${IMGUI_SRC_DIR}'.")
endif()

# ReShadeFX includes <spirv.hpp> and <GLSL.std.450.h>. Those live in the ReShade
# "deps/spirv" submodule (SPIRV-Headers); when the submodule is not checked out
# we fall back to the copies shipped with SPIRV-Cross (same upstream files).
set(RESHADE_SPIRV_INCLUDE_DIR "${RESHADE_SRC_DIR}/deps/spirv/include/spirv/unified1")
if(NOT EXISTS "${RESHADE_SPIRV_INCLUDE_DIR}/spirv.hpp")
  if(EXISTS "${SPIRV_CROSS_SRC_DIR}/spirv.hpp")
    set(RESHADE_SPIRV_INCLUDE_DIR "${SPIRV_CROSS_SRC_DIR}")
  else()
    message(FATAL_ERROR "Could not find spirv.hpp (checked '${RESHADE_SPIRV_INCLUDE_DIR}' and '${SPIRV_CROSS_SRC_DIR}').")
  endif()
endif()

# ---------------------------------------------------------------------------
# ReShadeFX: standalone effect compiler sources only
# ---------------------------------------------------------------------------
set(RESHADE_FX_SOURCES
  "${RESHADE_SRC_DIR}/source/effect_codegen_spirv.cpp"
  "${RESHADE_SRC_DIR}/source/effect_expression.cpp"
  "${RESHADE_SRC_DIR}/source/effect_lexer.cpp"
  "${RESHADE_SRC_DIR}/source/effect_parser_exp.cpp"
  "${RESHADE_SRC_DIR}/source/effect_parser_stmt.cpp"
  "${RESHADE_SRC_DIR}/source/effect_preprocessor.cpp"
  "${RESHADE_SRC_DIR}/source/effect_symbol_table.cpp"
)

# ---------------------------------------------------------------------------
# SPIRV-Cross: core + MSL back end
# ---------------------------------------------------------------------------
set(SPIRV_CROSS_SOURCES
  "${SPIRV_CROSS_SRC_DIR}/spirv_cross.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_parser.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_cross_parsed_ir.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_cfg.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_glsl.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_msl.cpp"
  "${SPIRV_CROSS_SRC_DIR}/spirv_cross_util.cpp"
)

set(MACBETH_RESHADE_SOURCES
  "${CMAKE_CURRENT_SOURCE_DIR}/bridge.cpp"
)

# ---------------------------------------------------------------------------
# Overlay (Stage R2A): Dear ImGui core + Metal renderer backend + our overlay
# ---------------------------------------------------------------------------
set(IMGUI_SOURCES
  "${IMGUI_SRC_DIR}/imgui.cpp"
  "${IMGUI_SRC_DIR}/imgui_draw.cpp"
  "${IMGUI_SRC_DIR}/imgui_tables.cpp"
  "${IMGUI_SRC_DIR}/imgui_widgets.cpp"
  "${IMGUI_SRC_DIR}/backends/imgui_impl_metal.mm"
  "${CMAKE_CURRENT_SOURCE_DIR}/overlay.mm"
)

set_source_files_properties(
  "${IMGUI_SRC_DIR}/imgui.cpp"
  "${IMGUI_SRC_DIR}/imgui_draw.cpp"
  "${IMGUI_SRC_DIR}/imgui_tables.cpp"
  "${IMGUI_SRC_DIR}/imgui_widgets.cpp"
  "${IMGUI_SRC_DIR}/backends/imgui_impl_metal.mm"
  "${CMAKE_CURRENT_SOURCE_DIR}/overlay.mm"
  PROPERTIES COMPILE_OPTIONS "-fobjc-arc"
)

# ---------------------------------------------------------------------------
# Target
# ---------------------------------------------------------------------------
add_library(macbeth_reshade SHARED
  ${RESHADE_FX_SOURCES}
  ${SPIRV_CROSS_SOURCES}
  ${MACBETH_RESHADE_SOURCES}
  ${IMGUI_SOURCES}
)

# Keep the whole archive: the overlay surface is only referenced from overlay.mm
# and imgui_impl_metal.mm, but ld64 must not strip the exported C ABI.
set_target_properties(macbeth_reshade PROPERTIES
  OUTPUT_NAME "macbeth_reshade"
  PREFIX "lib"
  SUFFIX ".dylib"
  MACOSX_RPATH ON
  INSTALL_NAME_DIR "@rpath"
  BUILD_WITH_INSTALL_RPATH ON
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN ON
  POSITION_INDEPENDENT_CODE ON
)

target_include_directories(macbeth_reshade PRIVATE
  # macOS-compatible <malloc.h> shim for effect_symbol_table.cpp
  "${CMAKE_CURRENT_SOURCE_DIR}/compat"
  "${RESHADE_SRC_DIR}/source"
  "${RESHADE_SRC_DIR}/include"
  "${RESHADE_SPIRV_INCLUDE_DIR}"
  "${RESHADE_SRC_DIR}/deps/spirv/include"
  "${SPIRV_CROSS_SRC_DIR}"
  "${IMGUI_SRC_DIR}"
  "${IMGUI_SRC_DIR}/backends"
  "${CMAKE_CURRENT_SOURCE_DIR}/../../macos"
)

target_compile_definitions(macbeth_reshade PRIVATE
  # Keep the ReShadeFX code on its non-Windows code paths.
  NOMINMAX
  _CRT_SECURE_NO_WARNINGS
  __STDC_FORMAT_MACROS
)

target_compile_options(macbeth_reshade PRIVATE
  -Wall
  -Wextra
  -Wno-unused-parameter
  -Wno-missing-field-initializers
  -Wno-deprecated-declarations
  -fvisibility=hidden
  -fvisibility-inlines-hidden
  -fno-strict-aliasing
)

# The MSL output source embeds large string literals; keep debug info small.
if(CMAKE_BUILD_TYPE STREQUAL "Release")
  target_compile_options(macbeth_reshade PRIVATE -O2)
else()
  target_compile_options(macbeth_reshade PRIVATE -O0 -g)
endif()

if(APPLE)
  target_link_libraries(macbeth_reshade PRIVATE
    "-framework Foundation"
    "-framework Metal"
    "-framework QuartzCore"
  )
endif()

# Export only the three C ABI entry points. macos/FNVReShadeBridge.h marks them
# with __attribute__((visibility("default"))), and the visibility preset above
# hides everything else; this explicit ld64 export list is a belt-and-braces
# guard so a stray default-visibility symbol can never leak out of the dylib.
# The list file is generated at configure time from the same source of truth.
set(EXPORTED_SYMBOLS
  "_fnv_reshade_bridge_version"
  "_fnv_reshade_compile_fx"
  "_fnv_reshade_free_result"
  # Overlay (ABI v2)
  "_fnv_reshade_overlay_init"
  "_fnv_reshade_overlay_shutdown"
  "_fnv_reshade_overlay_set_visible"
  "_fnv_reshade_overlay_is_visible"
  "_fnv_reshade_overlay_mouse_move"
  "_fnv_reshade_overlay_mouse_button"
  "_fnv_reshade_overlay_mouse_scroll"
  "_fnv_reshade_overlay_key"
  "_fnv_reshade_overlay_char"
  "_fnv_reshade_overlay_render"
)
set(EXPORTS_FILE "${CMAKE_CURRENT_BINARY_DIR}/macbeth_reshade.exports")
file(WRITE "${EXPORTS_FILE}" "")
foreach(symbol IN LISTS EXPORTED_SYMBOLS)
  file(APPEND "${EXPORTS_FILE}" "${symbol}\n")
endforeach()
target_link_options(macbeth_reshade PRIVATE
  "LINKER:-exported_symbols_list,${EXPORTS_FILE}"
)
