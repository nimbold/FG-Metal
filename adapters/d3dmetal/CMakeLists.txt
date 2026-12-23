# SPDX-License-Identifier: Apache-2.0
find_library(METAL_FRAMEWORK Metal REQUIRED)
find_library(METALFX_FRAMEWORK MetalFX REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)

add_library(framegen_d3dmetal_upscaler STATIC
  upscaler_bridge.mm
)

add_library(framegen::d3dmetal_upscaler ALIAS framegen_d3dmetal_upscaler)

set_target_properties(framegen_d3dmetal_upscaler PROPERTIES
  CXX_STANDARD 23
  CXX_STANDARD_REQUIRED ON
  OBJCXX_STANDARD 23
  OBJCXX_STANDARD_REQUIRED ON
)

target_include_directories(framegen_d3dmetal_upscaler PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_link_libraries(framegen_d3dmetal_upscaler PRIVATE
  framegen::metal
  "${METAL_FRAMEWORK}"
  "${METALFX_FRAMEWORK}"
  "${FOUNDATION_FRAMEWORK}"
)

target_compile_options(framegen_d3dmetal_upscaler PRIVATE
  -Wall
  -Wextra
  -Wpedantic
  -fobjc-arc
)

if(FRAMEGEN_BUILD_TESTS)
  add_executable(framegen-upscaler-bridge-tests
    tests/upscaler_bridge_tests.mm
  )
  set_target_properties(framegen-upscaler-bridge-tests PROPERTIES
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
    OBJCXX_STANDARD 23
    OBJCXX_STANDARD_REQUIRED ON
  )
  target_link_libraries(framegen-upscaler-bridge-tests PRIVATE
    framegen::d3dmetal_upscaler
    "${METAL_FRAMEWORK}"
    "${FOUNDATION_FRAMEWORK}"
  )
  target_compile_options(framegen-upscaler-bridge-tests PRIVATE
    -Wall
    -Wextra
    -fobjc-arc
  )
  add_test(NAME framegen-upscaler-bridge-tests COMMAND framegen-upscaler-bridge-tests)
endif()
