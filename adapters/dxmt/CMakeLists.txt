# SPDX-License-Identifier: Apache-2.0
find_library(METAL_FRAMEWORK Metal REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)

add_library(fgmetal_dxmt_adapter SHARED
  fgmetal_dxmt_adapter.mm
)

add_library(framegen::dxmt_adapter ALIAS fgmetal_dxmt_adapter)

set_target_properties(fgmetal_dxmt_adapter PROPERTIES
  OUTPUT_NAME "fgmetal_dxmt_adapter"
  CXX_STANDARD 23
  CXX_STANDARD_REQUIRED ON
  OBJCXX_STANDARD 23
  OBJCXX_STANDARD_REQUIRED ON
)

target_include_directories(fgmetal_dxmt_adapter PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_link_libraries(fgmetal_dxmt_adapter PRIVATE
  framegen::metal
  "${METAL_FRAMEWORK}"
  "${FOUNDATION_FRAMEWORK}"
)

target_compile_options(fgmetal_dxmt_adapter PRIVATE
  -Wall
  -Wextra
  -Wpedantic
  -fobjc-arc
)

if(FRAMEGEN_BUILD_TESTS)
  add_executable(framegen-dxmt-adapter-tests
    tests/dxmt_adapter_tests.mm
  )
  # Older CMake Objective-C++ link rules omit LC_RPATH for the adapter.
  # Use the C++ driver so CMake computes the build-tree search path.
  set_target_properties(framegen-dxmt-adapter-tests PROPERTIES
    LINKER_LANGUAGE CXX
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
    OBJCXX_STANDARD 23
    OBJCXX_STANDARD_REQUIRED ON
  )
  target_link_libraries(framegen-dxmt-adapter-tests PRIVATE
    framegen::dxmt_adapter
    "${METAL_FRAMEWORK}"
    "${FOUNDATION_FRAMEWORK}"
  )
  target_compile_options(framegen-dxmt-adapter-tests PRIVATE
    -Wall
    -Wextra
    -fobjc-arc
  )
  add_test(NAME framegen-dxmt-adapter-tests COMMAND framegen-dxmt-adapter-tests)
endif()
