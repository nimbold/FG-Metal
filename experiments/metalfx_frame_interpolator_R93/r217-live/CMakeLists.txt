set(runtime "${CMAKE_CURRENT_SOURCE_DIR}/../r127-alpha-runtime")
add_library(r217-runtime STATIC ../FfxMetalFXLiveProvider.mm R164HudProtect.m
    "${runtime}/R123DisplayPump.m" ../MetalFXFrameInterpolationProvider.m)
target_include_directories(r217-runtime PUBLIC . .. "${runtime}" PRIVATE "${PROJECT_SOURCE_DIR}/src/metal")
target_compile_definitions(r217-runtime PUBLIC FGMETAL_R217=1)
target_compile_options(r217-runtime PUBLIC -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-unused-function)
target_link_libraries(r217-runtime PUBLIC framegen::metal "-framework ImageIO")
set_target_properties(r217-runtime PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)

add_library(fgmetal_r217 SHARED "${runtime}/observer-title-inprocess-r127.m")
target_link_libraries(fgmetal_r217 PRIVATE r217-runtime)
set_target_properties(fgmetal_r217 PROPERTIES LINKER_LANGUAGE CXX)

if(FRAMEGEN_BUILD_TESTS)
    add_executable(r217-provider ../ffx_live_provider_smoke.mm)
    target_include_directories(r217-provider PRIVATE ..)
    target_compile_options(r217-provider PRIVATE -fobjc-arc)
    target_link_libraries(r217-provider PRIVATE fgmetal_r217 "-framework Foundation" "-framework Metal" "-framework QuartzCore")
    # Use CMake's C++ runtime search path rules for the adjacent dylib on 3.25.
    set_target_properties(r217-provider PROPERTIES OBJCXX_STANDARD 23 LINKER_LANGUAGE CXX)
    add_test(NAME r217-provider COMMAND r217-provider)
    set_tests_properties(r217-provider PROPERTIES FAIL_REGULAR_EXPRESSION "SKIP")

    add_executable(r217-observer observer_test.m)
    target_link_libraries(r217-observer PRIVATE r217-runtime)
    set_target_properties(r217-observer PROPERTIES LINKER_LANGUAGE CXX)
    add_test(NAME r217-air COMMAND r217-observer --air)
    add_test(NAME r217-incomplete-profile COMMAND r217-observer)
    set_tests_properties(r217-incomplete-profile PROPERTIES ENVIRONMENT
        "FGMETAL_R123_PUMP=1;FGMETAL_R164_HUD_BARS_PROTECT=1;FGMETAL_R169_LETTERBOX_PROTECT=1;FGMETAL_R184_SOULS_PROTECT=0")
    add_test(NAME r217-observer COMMAND r217-observer)
    set_tests_properties(r217-observer PROPERTIES ENVIRONMENT
        "FGMETAL_R123_PUMP=1;FGMETAL_R164_HUD_BARS_PROTECT=1;FGMETAL_R169_LETTERBOX_PROTECT=1;FGMETAL_R184_SOULS_PROTECT=1;FGMETAL_R134_TIMELINE=1;FRAMEGEN_METAL_BACKEND=RIFE")

    add_executable(r217-motion motion_test.m)
    target_compile_options(r217-motion PRIVATE -fobjc-arc)
    target_link_libraries(r217-motion PRIVATE "-framework Foundation" "-framework Metal")
    add_test(NAME r217-motion COMMAND r217-motion "${PROJECT_SOURCE_DIR}/src/metal/postprocess.metal")

    add_executable(r217-cadence cadence_test.m)
    target_link_libraries(r217-cadence PRIVATE r217-runtime)
    set_target_properties(r217-cadence PROPERTIES LINKER_LANGUAGE CXX)
    add_test(NAME r217-cadence COMMAND r217-cadence)
endif()
