cmake_minimum_required(VERSION 3.25...4.5)

# Resolve the active SDK by name on each configure, without overriding SDKROOT,
# a caller's sysroot, or a cross-compilation toolchain.
if(CMAKE_HOST_APPLE AND NOT DEFINED CMAKE_OSX_SYSROOT AND "$ENV{SDKROOT}" STREQUAL ""
   AND NOT DEFINED CMAKE_TOOLCHAIN_FILE AND "$ENV{CMAKE_TOOLCHAIN_FILE}" STREQUAL ""
   AND NOT DEFINED CMAKE_SYSTEM_NAME)
  set(CMAKE_OSX_SYSROOT macosx CACHE STRING "macOS SDK name or path")
endif()

project(FrameGen VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
# All C++23 sources use headers. Avoid requiring clang-scan-deps under CMP0155.
if(NOT DEFINED CMAKE_CXX_SCAN_FOR_MODULES)
  set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
endif()

option(FRAMEGEN_BUILD_LIBRARY "Build the renderer-independent frame-generation library" ON)
option(FRAMEGEN_BUILD_TESTS "Build and register the test suite" ON)
option(FRAMEGEN_BUILD_TOOLS "Build optional benchmark tools" OFF)

# APPLE is also true when targeting iOS, watchOS and other Apple SDKs.
set(_framegen_macos OFF)
if(APPLE AND CMAKE_SYSTEM_NAME STREQUAL "Darwin")
  set(_framegen_macos ON)
endif()
option(FRAMEGEN_BUILD_METAL "Build the optional Metal backend" ${_framegen_macos})
include(CMakeDependentOption)
cmake_dependent_option(FRAMEGEN_BUILD_TEST_METAL "Build the macOS Metal test host"
  ON "FRAMEGEN_BUILD_METAL" OFF)
cmake_dependent_option(FRAMEGEN_BUILD_METAL_INJECT "Build the universal Metal 3/4 injection runtime (libfgmetal_inject.dylib + fgmetal-ctl)"
  ON "FRAMEGEN_BUILD_METAL" OFF)

if(FRAMEGEN_BUILD_METAL)
  if(NOT FRAMEGEN_BUILD_LIBRARY)
    message(FATAL_ERROR "FRAMEGEN_BUILD_METAL requires FRAMEGEN_BUILD_LIBRARY=ON.")
  endif()
  if(NOT _framegen_macos)
    message(FATAL_ERROR "FRAMEGEN_BUILD_METAL requires a macOS target.")
  endif()
  enable_language(OBJCXX)
  # CMake 3.25 leaves AppleClang's frontend variant empty, so OBJCXX_STANDARD
  # emits no dialect flag for C++23. CMake 3.26+ detects the GNU-style frontend.
  if(CMAKE_VERSION VERSION_LESS 3.26 AND CMAKE_OBJCXX_COMPILER_ID STREQUAL "AppleClang")
    add_compile_options("$<$<COMPILE_LANGUAGE:OBJCXX>:-std=c++23>")
  endif()
endif()

function(framegen_add_required_subdirectory option_name relative_path description)
  if(${option_name})
    set(_path "${CMAKE_CURRENT_SOURCE_DIR}/${relative_path}")
    if(NOT EXISTS "${_path}/CMakeLists.txt")
      message(FATAL_ERROR
        "${option_name}=ON requires ${relative_path}/CMakeLists.txt (${description}).")
    endif()
    add_subdirectory("${relative_path}")
  endif()
endfunction()

if(FRAMEGEN_BUILD_LIBRARY)
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_LIBRARY src "the core library")
endif()

if(FRAMEGEN_BUILD_TESTS)
  enable_testing()
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_TESTS tests "the test suite")
endif()

if(FRAMEGEN_BUILD_TEST_METAL)
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_TEST_METAL adapters/test-metal "the Metal test host")
endif()

if(FRAMEGEN_BUILD_METAL_INJECT)
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_METAL_INJECT adapters/metal-inject "the Metal 3/4 injection runtime")
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_METAL_INJECT adapters/d3dmetal "the Tier 1 upscaler bridge")
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_METAL_INJECT adapters/wine-reflex "the Wine Reflex shared-memory bridge")
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_METAL_INJECT adapters/dxmt "the clean C-ABI DXMT adapter")
endif()

if(FRAMEGEN_BUILD_TOOLS)
  framegen_add_required_subdirectory(FRAMEGEN_BUILD_TOOLS tools/benchmark "the benchmark tool")
endif()

option(FRAMEGEN_BUILD_R217 "Build the supervised Highball FFX live candidate" OFF)
if(FRAMEGEN_BUILD_R217)
  if(NOT FRAMEGEN_BUILD_METAL)
    message(FATAL_ERROR "R217 requires FRAMEGEN_BUILD_METAL")
  endif()
  enable_language(OBJC)
  add_subdirectory(experiments/metalfx_frame_interpolator_R93/r217-live)
endif()
