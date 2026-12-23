# SPDX-License-Identifier: Apache-2.0
find_library(METAL_FRAMEWORK Metal REQUIRED)
find_library(METALFX_FRAMEWORK MetalFX REQUIRED)
find_library(QUARTZCORE_FRAMEWORK QuartzCore REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)

add_library(fgmetal_inject SHARED
  config.cpp
  ipc_control.cpp
  async_presenter.mm
  metal_hooks.mm
)

set_target_properties(fgmetal_inject PROPERTIES
  OUTPUT_NAME "fgmetal_inject"
  CXX_STANDARD 23
  CXX_STANDARD_REQUIRED ON
  CXX_EXTENSIONS OFF
  OBJCXX_STANDARD 23
  OBJCXX_STANDARD_REQUIRED ON
)

target_include_directories(fgmetal_inject PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_link_libraries(fgmetal_inject PRIVATE
  framegen::metal
  "${METAL_FRAMEWORK}"
  "${METALFX_FRAMEWORK}"
  "${QUARTZCORE_FRAMEWORK}"
  "${FOUNDATION_FRAMEWORK}"
)

target_compile_options(fgmetal_inject PRIVATE
  -Wall
  -Wextra
  -Wpedantic
  -fobjc-arc
)

# Standalone CLI tool to control running games via UNIX domain socket
add_executable(fgmetal-ctl
  fgmetal_ctl.cpp
)

set_target_properties(fgmetal-ctl PROPERTIES
  CXX_STANDARD 23
  CXX_STANDARD_REQUIRED ON
  CXX_EXTENSIONS OFF
)

target_compile_options(fgmetal-ctl PRIVATE
  -Wall
  -Wextra
  -Wpedantic
)

if(FRAMEGEN_BUILD_TESTS)
  add_executable(fgmetal-inject-synthetic-host
    tests/synthetic_host.mm
  )
  set_target_properties(fgmetal-inject-synthetic-host PROPERTIES
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
    OBJCXX_STANDARD 23
    OBJCXX_STANDARD_REQUIRED ON
  )
  target_link_libraries(fgmetal-inject-synthetic-host PRIVATE
    "${METAL_FRAMEWORK}"
    "${QUARTZCORE_FRAMEWORK}"
    "${FOUNDATION_FRAMEWORK}"
  )
  target_compile_options(fgmetal-inject-synthetic-host PRIVATE
    -Wall
    -Wextra
    -fobjc-arc
  )

  add_executable(framegen-metal-inject-tests
    tests/metal_inject_tests.cpp
  )
  set_target_properties(framegen-metal-inject-tests PROPERTIES
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
  )
  target_compile_options(framegen-metal-inject-tests PRIVATE
    -Wall
    -Wextra
    -Wpedantic
  )
  add_test(
    NAME framegen-metal-inject-tests
    COMMAND framegen-metal-inject-tests
      "$<TARGET_FILE:fgmetal-inject-synthetic-host>"
      "$<TARGET_FILE:fgmetal_inject>"
      "$<TARGET_FILE:fgmetal-ctl>"
  )
endif()
