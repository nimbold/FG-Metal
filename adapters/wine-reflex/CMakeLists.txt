# SPDX-License-Identifier: Apache-2.0
add_library(fgmetal_reflex SHARED
  fgmetal_reflex.c
)

add_library(framegen::wine_reflex ALIAS fgmetal_reflex)

set_target_properties(fgmetal_reflex PROPERTIES
  OUTPUT_NAME "fgmetal_reflex"
  C_STANDARD 11
  C_STANDARD_REQUIRED ON
)

target_include_directories(fgmetal_reflex PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_compile_options(fgmetal_reflex PRIVATE
  -Wall
  -Wextra
  -Wpedantic
)

if(FRAMEGEN_BUILD_TESTS)
  add_executable(framegen-wine-reflex-tests
    tests/wine_reflex_tests.cpp
  )
  set_target_properties(framegen-wine-reflex-tests PROPERTIES
    CXX_STANDARD 23
    CXX_STANDARD_REQUIRED ON
  )
  target_link_libraries(framegen-wine-reflex-tests PRIVATE
    framegen::wine_reflex
    framegen::core
  )
  target_compile_options(framegen-wine-reflex-tests PRIVATE
    -Wall
    -Wextra
    -Wpedantic
  )
  add_test(NAME framegen-wine-reflex-tests COMMAND framegen-wine-reflex-tests)
endif()
