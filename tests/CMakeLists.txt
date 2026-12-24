if(NOT TARGET framegen::core)
    message(FATAL_ERROR "framegen-tests requires FRAMEGEN_BUILD_LIBRARY=ON")
endif()

add_executable(framegen-tests
    core_tests.cpp
)

target_link_libraries(framegen-tests PRIVATE framegen::core)
target_include_directories(framegen-tests PRIVATE
    ${PROJECT_SOURCE_DIR}/src/quality
)
target_compile_features(framegen-tests PRIVATE cxx_std_23)

if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()

add_test(NAME framegen-tests COMMAND framegen-tests)

add_executable(framegen-pacing-host
    pacing_host.cpp
)
target_link_libraries(framegen-pacing-host PRIVATE framegen::core)
target_compile_features(framegen-pacing-host PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-pacing-host PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-pacing-host COMMAND framegen-pacing-host)

add_executable(framegen-vrr-pacer-tests
    vrr_pacer_tests.cpp
)
target_link_libraries(framegen-vrr-pacer-tests PRIVATE framegen::core)
target_compile_features(framegen-vrr-pacer-tests PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-vrr-pacer-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-vrr-pacer-tests COMMAND framegen-vrr-pacer-tests)

add_executable(framegen-low-latency-tests
    low_latency_tests.cpp
)
target_link_libraries(framegen-low-latency-tests PRIVATE framegen::core)
target_compile_features(framegen-low-latency-tests PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-low-latency-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-low-latency-tests COMMAND framegen-low-latency-tests)

add_executable(framegen-dxvk-ab-ledger-tests
    dxvk_ab_ledger_tests.cpp
)
target_compile_features(framegen-dxvk-ab-ledger-tests PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-dxvk-ab-ledger-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-dxvk-ab-ledger-tests COMMAND framegen-dxvk-ab-ledger-tests)

# Deterministic model of the live runtime's R133/R135/R137 ownership and
# cross-queue failure interactions. This does not compile or execute Metal.
add_executable(framegen-r135-failure-model
    r135_failure_model.cpp
)
target_compile_features(framegen-r135-failure-model PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-r135-failure-model PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-r135-failure-model COMMAND framegen-r135-failure-model)

add_executable(framegen-c-api-tests
    c_api_tests.cpp
)
target_link_libraries(framegen-c-api-tests PRIVATE framegen::core)
target_include_directories(framegen-c-api-tests PRIVATE
    ${PROJECT_SOURCE_DIR}/src/core
)
target_compile_features(framegen-c-api-tests PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-c-api-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-c-api-tests COMMAND framegen-c-api-tests)

add_executable(framegen-c-api-header-smoke
    c_api_header_smoke.c
)
target_link_libraries(framegen-c-api-header-smoke PRIVATE framegen::core)
set_target_properties(framegen-c-api-header-smoke PROPERTIES
    LINKER_LANGUAGE CXX
)
add_test(NAME framegen-c-api-header-smoke COMMAND framegen-c-api-header-smoke)

add_executable(framegen-property-and-model-tests
    property_and_model_tests.cpp
)
target_link_libraries(framegen-property-and-model-tests PRIVATE framegen::core)
target_include_directories(framegen-property-and-model-tests PRIVATE
    ${PROJECT_SOURCE_DIR}
    ${PROJECT_SOURCE_DIR}/src/core
    ${PROJECT_SOURCE_DIR}/src/quality
)
target_compile_features(framegen-property-and-model-tests PRIVATE cxx_std_23)
if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen-property-and-model-tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME framegen-property-and-model-tests COMMAND framegen-property-and-model-tests)

if(TARGET framegen::metal)
    add_executable(framegen-metal-c-api-tests
        metal_c_api_tests.mm
    )
    target_link_libraries(framegen-metal-c-api-tests PRIVATE framegen::metal)
    target_include_directories(framegen-metal-c-api-tests PRIVATE
        ${PROJECT_SOURCE_DIR}/src/metal
    )
    target_compile_features(framegen-metal-c-api-tests PRIVATE cxx_std_23)
    target_compile_options(framegen-metal-c-api-tests PRIVATE
        -fobjc-arc -Wall -Wextra -Wpedantic
    )
    target_compile_definitions(framegen-metal-c-api-tests PRIVATE
        FRAMEGEN_TEST_MODEL_WEIGHTS_PATH="${PROJECT_SOURCE_DIR}/models/local/rife-v4.26/rife-v4.26.fgweights"
    )
    set_target_properties(framegen-metal-c-api-tests PROPERTIES
        OBJCXX_STANDARD 23
        OBJCXX_STANDARD_REQUIRED YES
        OBJCXX_EXTENSIONS NO
    )
    add_test(NAME framegen-metal-c-api-tests COMMAND framegen-metal-c-api-tests)
    set_tests_properties(framegen-metal-c-api-tests PROPERTIES
        SKIP_RETURN_CODE 77
        ENVIRONMENT "FRAMEGEN_METAL_BACKEND=RIFE;FRAMEGEN_MODEL_WEIGHTS=${PROJECT_SOURCE_DIR}/models/local/rife-v4.26/rife-v4.26.fgweights"
    )

    add_executable(framegen-metal-of-tests
        metal_of_tests.mm
    )
    target_link_libraries(framegen-metal-of-tests PRIVATE framegen::metal)
    target_include_directories(framegen-metal-of-tests PRIVATE
        ${PROJECT_SOURCE_DIR}/src/metal
    )
    target_compile_features(framegen-metal-of-tests PRIVATE cxx_std_23)
    target_compile_options(framegen-metal-of-tests PRIVATE
        -fobjc-arc -Wall -Wextra -Wpedantic
    )
    set_target_properties(framegen-metal-of-tests PROPERTIES
        OBJCXX_STANDARD 23
        OBJCXX_STANDARD_REQUIRED YES
        OBJCXX_EXTENSIONS NO
    )
    add_test(NAME framegen-metal-of-tests COMMAND framegen-metal-of-tests)
    set_tests_properties(framegen-metal-of-tests PROPERTIES
        SKIP_RETURN_CODE 77
    )

    add_executable(framegen-metal4-tests
        metal4_pipeline_tests.mm
    )
    target_link_libraries(framegen-metal4-tests PRIVATE framegen::metal)
    target_include_directories(framegen-metal4-tests PRIVATE
        ${PROJECT_SOURCE_DIR}/src/metal
        ${PROJECT_BINARY_DIR}/src/metal
    )
    target_compile_features(framegen-metal4-tests PRIVATE cxx_std_23)
    target_compile_options(framegen-metal4-tests PRIVATE
        -fobjc-arc -Wall -Wextra -Wpedantic
    )
    set_target_properties(framegen-metal4-tests PROPERTIES
        OBJCXX_STANDARD 23
        OBJCXX_STANDARD_REQUIRED YES
        OBJCXX_EXTENSIONS NO
    )
    add_test(NAME framegen-metal4-tests COMMAND framegen-metal4-tests)
    set_tests_properties(framegen-metal4-tests PROPERTIES
        SKIP_RETURN_CODE 77
    )
endif()
