add_library(framegen STATIC
    core/backend_registry.cpp
    core/c_api.cpp
    core/frame_generator.cpp
    core/texture.cpp
    pacing/low_latency_controller.cpp
    pacing/presentation_scheduler.cpp
    pacing/vrr_pacer.cpp
    quality/temporal_quality_controller.cpp
)
add_library(framegen::core ALIAS framegen)
add_library(framegen::framegen ALIAS framegen)

# The C API starts a retirement worker. Propagate any platform thread flags
# to consumers of the static library, including the C header smoke test.
set(THREADS_PREFER_PTHREAD_FLAG ON)
find_package(Threads REQUIRED)
target_link_libraries(framegen PUBLIC Threads::Threads)
target_compile_features(framegen PUBLIC cxx_std_23)
target_include_directories(framegen
    PUBLIC
        $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/../include>
    PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/core
)
target_compile_definitions(framegen PRIVATE FRAMEGEN_BUILDING_LIBRARY=1)

if(CMAKE_CXX_COMPILER_ID MATCHES "AppleClang|Clang|GNU")
    target_compile_options(framegen PRIVATE -Wall -Wextra -Wpedantic)
endif()

# Optional platform backends live outside the renderer-neutral core.
if(FRAMEGEN_BUILD_METAL AND APPLE)
    add_subdirectory(metal)
endif()
