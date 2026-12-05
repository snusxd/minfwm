cmake_minimum_required(VERSION 3.20)
project(minfwm LANGUAGES CXX OBJCXX OBJC)

# The daemon runs a per-frame render loop; an unoptimized build stutters while
# dragging. Default single-config builds to Release unless asked otherwise.
if(NOT CMAKE_CONFIGURATION_TYPES AND NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

execute_process(
    COMMAND git rev-parse --short HEAD
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    OUTPUT_VARIABLE MINFWM_BUILD_COMMIT
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET
)
if(NOT MINFWM_BUILD_COMMIT)
    set(MINFWM_BUILD_COMMIT "unknown")
endif()
set(MINFWM_BUILD_VERSION "${MINFWM_BUILD_COMMIT}" CACHE STRING "Version shown by minfwm version")

include(CTest)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Optimization for ARM64 (only when actually targeting arm64, not x86_64 cross-builds)
if(APPLE AND ((CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR
              (NOT CMAKE_OSX_ARCHITECTURES AND CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64")))
    add_compile_options("-mcpu=apple-m1")
endif()

# Frameworks
find_library(CORE_GRAPHICS_FRAMEWORK CoreGraphics)
find_library(APP_KIT_FRAMEWORK AppKit)
find_library(APPLICATION_SERVICES_FRAMEWORK ApplicationServices)
find_library(FOUNDATION_FRAMEWORK Foundation)
find_library(QUARTZ_CORE_FRAMEWORK QuartzCore)
find_library(SCREEN_CAPTURE_KIT_FRAMEWORK ScreenCaptureKit REQUIRED)

set(COMMON_LIBS
    ${CORE_GRAPHICS_FRAMEWORK}
    ${APP_KIT_FRAMEWORK}
    ${APPLICATION_SERVICES_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
    ${QUARTZ_CORE_FRAMEWORK}
)

# Shared common code (IPC, logging, etc.)
add_library(minfwm_common INTERFACE)
target_include_directories(minfwm_common INTERFACE src/common)

add_library(minfwm_ipc_transport STATIC src/common/LocalSocketListener.cpp)
target_link_libraries(minfwm_ipc_transport PUBLIC minfwm_common)

# Pure C++ state and geometry core.
add_library(minfwm_core STATIC
    src/core/Geometry.cpp
    src/core/Camera.cpp
    src/core/Visibility.cpp
    src/core/DisplayState.cpp
    src/core/PanGesture.cpp
)
target_compile_features(minfwm_core PUBLIC cxx_std_20)
target_include_directories(minfwm_core PUBLIC src/core)

# Objective-C++ adapter for AX window ownership and identity.
add_library(minfwm_window_pool STATIC src/daemon/WindowPool.mm)
target_compile_features(minfwm_window_pool PUBLIC cxx_std_20)
target_include_directories(minfwm_window_pool PUBLIC src/daemon src/core)
target_link_libraries(minfwm_window_pool PUBLIC minfwm_core ${COMMON_LIBS})

add_library(minfwm_window_runtime STATIC
    src/daemon/WindowRenderer.mm
    src/daemon/AXBackend.mm
    src/daemon/WindowPosition.mm
)
target_link_libraries(minfwm_window_runtime PUBLIC minfwm_window_pool)

# Screenshots/canvases stay behind an Objective-C++ adapter; test doubles do
# not touch WindowServer, Accessibility, or Screen Recording permissions.
add_library(minfwm_overview_preview STATIC src/daemon/OverviewPreview.mm)
set_source_files_properties(src/daemon/OverviewPreview.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
target_link_libraries(minfwm_overview_preview PUBLIC minfwm_window_pool ${SCREEN_CAPTURE_KIT_FRAMEWORK})

# Embedded native scripting addition (loader + payload compiled for Dock's ABI).
find_package(Python3 COMPONENTS Interpreter REQUIRED)
set(MINFWM_SA_GEN_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
set(MINFWM_SA_LOADER_OBJ "${MINFWM_SA_GEN_DIR}/minfwm_sa_loader.o")
set(MINFWM_SA_LOADER_H "${MINFWM_SA_GEN_DIR}/sa_loader_embedded.h")
set(MINFWM_SA_INJECTOR_BIN "${MINFWM_SA_GEN_DIR}/minfwm_sa_injector")
set(MINFWM_SA_PAYLOAD_BIN "${MINFWM_SA_GEN_DIR}/minfwm_sa_payload")
set(MINFWM_SA_EMBEDDED_H "${MINFWM_SA_GEN_DIR}/sa_embedded.h")

if((CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR
   (NOT CMAKE_OSX_ARCHITECTURES AND CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    set(MINFWM_SA_ARCH_FLAGS -arch arm64e)
elseif((CMAKE_OSX_ARCHITECTURES STREQUAL "x86_64") OR
       (NOT CMAKE_OSX_ARCHITECTURES AND CMAKE_SYSTEM_PROCESSOR STREQUAL "x86_64"))
    set(MINFWM_SA_ARCH_FLAGS -arch x86_64)
else()
    set(MINFWM_SA_ARCH_FLAGS -arch arm64e -arch x86_64)
endif()

set(MINFWM_SA_SYSROOT_FLAGS "")
if(CMAKE_OSX_SYSROOT)
    set(MINFWM_SA_SYSROOT_FLAGS -isysroot "${CMAKE_OSX_SYSROOT}")
endif()

add_custom_command(
    OUTPUT "${MINFWM_SA_LOADER_OBJ}"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${MINFWM_SA_GEN_DIR}"
    COMMAND "${CMAKE_OBJC_COMPILER}" -x c ${MINFWM_SA_ARCH_FLAGS} ${MINFWM_SA_SYSROOT_FLAGS}
        -O2 -c "${CMAKE_SOURCE_DIR}/src/sa/loader.c" -o "${MINFWM_SA_LOADER_OBJ}"
    DEPENDS "${CMAKE_SOURCE_DIR}/src/sa/loader.c" "${CMAKE_SOURCE_DIR}/src/sa/common.h"
    VERBATIM
)

add_custom_command(
    OUTPUT "${MINFWM_SA_PAYLOAD_BIN}"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${MINFWM_SA_GEN_DIR}"
    COMMAND "${CMAKE_OBJC_COMPILER}" ${MINFWM_SA_ARCH_FLAGS} ${MINFWM_SA_SYSROOT_FLAGS}
        -shared -fno-objc-arc -O2
        -framework Foundation -framework CoreGraphics -framework ApplicationServices
        "${CMAKE_SOURCE_DIR}/src/sa/payload.m" -o "${MINFWM_SA_PAYLOAD_BIN}"
    COMMAND codesign --force --sign - "${MINFWM_SA_PAYLOAD_BIN}"
    DEPENDS "${CMAKE_SOURCE_DIR}/src/sa/payload.m"
            "${CMAKE_SOURCE_DIR}/src/sa/minfwm_transform.m"
            "${CMAKE_SOURCE_DIR}/src/sa/common.h"
    VERBATIM
)

add_custom_command(
    OUTPUT "${MINFWM_SA_LOADER_H}"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/src/sa/embed_sa.py"
        --loader "${MINFWM_SA_LOADER_OBJ}"
        --output "${MINFWM_SA_LOADER_H}"
    DEPENDS "${CMAKE_SOURCE_DIR}/src/sa/embed_sa.py"
            "${MINFWM_SA_LOADER_OBJ}"
    VERBATIM
)

add_custom_command(
    OUTPUT "${MINFWM_SA_INJECTOR_BIN}"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${MINFWM_SA_GEN_DIR}"
    COMMAND "${CMAKE_OBJC_COMPILER}" -x c ${MINFWM_SA_ARCH_FLAGS} ${MINFWM_SA_SYSROOT_FLAGS}
        -O2 -I "${MINFWM_SA_GEN_DIR}" -I "${CMAKE_SOURCE_DIR}/src/sa"
        "${CMAKE_SOURCE_DIR}/src/sa/injector.c" -o "${MINFWM_SA_INJECTOR_BIN}"
    COMMAND codesign --force --sign - "${MINFWM_SA_INJECTOR_BIN}"
    DEPENDS "${CMAKE_SOURCE_DIR}/src/sa/injector.c"
            "${CMAKE_SOURCE_DIR}/src/sa/common.h"
            "${MINFWM_SA_LOADER_H}"
    VERBATIM
)

add_custom_command(
    OUTPUT "${MINFWM_SA_EMBEDDED_H}"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_SOURCE_DIR}/src/sa/embed_sa.py"
        --injector "${MINFWM_SA_INJECTOR_BIN}"
        --payload "${MINFWM_SA_PAYLOAD_BIN}"
        --output "${MINFWM_SA_EMBEDDED_H}"
    DEPENDS "${CMAKE_SOURCE_DIR}/src/sa/embed_sa.py"
            "${MINFWM_SA_INJECTOR_BIN}"
            "${MINFWM_SA_PAYLOAD_BIN}"
    VERBATIM
)

add_custom_target(minfwm_sa_embedded DEPENDS "${MINFWM_SA_EMBEDDED_H}")

add_library(minfwm_sa_loader STATIC
    src/sa/SALoader.mm
    "${MINFWM_SA_EMBEDDED_H}"
)
add_dependencies(minfwm_sa_loader minfwm_sa_embedded)
target_include_directories(minfwm_sa_loader PUBLIC src/sa "${MINFWM_SA_GEN_DIR}")
target_link_libraries(minfwm_sa_loader PUBLIC minfwm_common ${COMMON_LIBS})

# Daemon adapters, also linked by socket lifecycle tests without starting AX.
add_library(minfwm_daemon_runtime STATIC
    src/daemon/DaemonRunLoop.mm
    src/daemon/DisplayFrameClock.mm
    src/daemon/WindowManager.mm
    src/daemon/AXObserver.mm
    src/daemon/InputInterceptor.mm
    src/daemon/TrackpadInput.mm
    src/daemon/IPCServer.mm
    src/daemon/YabaiSA.mm
    src/daemon/ConfigManager.mm
)
target_include_directories(minfwm_daemon_runtime SYSTEM PRIVATE third_party/tomlplusplus)
target_link_libraries(minfwm_daemon_runtime PUBLIC minfwm_ipc_transport minfwm_window_runtime minfwm_overview_preview minfwm_sa_loader ${COMMON_LIBS})

# CLI and daemon share one executable. LaunchAgent starts it with the `daemon`
# subcommand; normal invocations continue to use the CLI commands.
add_executable(minfwm
    src/cli/main.mm
    src/cli/IPCClient.mm
    src/cli/CommandLine.cpp
    src/cli/DaemonControl.mm
    src/daemon/main.mm
)
target_link_libraries(minfwm PRIVATE minfwm_common minfwm_daemon_runtime ${COMMON_LIBS})
target_compile_definitions(minfwm PRIVATE
    MINFWM_BUILD_COMMIT="${MINFWM_BUILD_COMMIT}"
    MINFWM_BUILD_VERSION="${MINFWM_BUILD_VERSION}"
    MINFWM_SOURCE_DIR="${CMAKE_SOURCE_DIR}"
    MINFWM_BUILD_DIR="${CMAKE_BINARY_DIR}"
)

# TCC keys an ad-hoc signature by cdhash, so each rebuild would re-prompt for
# Accessibility. Signing with a persistent identity (tools/create_signing_identity.sh)
# keeps the designated requirement, and therefore the grant, stable.
set(MINFWM_CODESIGN_IDENTITY "minfwm Local Signing" CACHE STRING
    "Code-signing identity for the minfwm binary; empty keeps the ad-hoc linker signature")
if(MINFWM_CODESIGN_IDENTITY)
    execute_process(
        COMMAND security find-certificate -c "${MINFWM_CODESIGN_IDENTITY}"
        RESULT_VARIABLE MINFWM_CODESIGN_LOOKUP
        OUTPUT_QUIET ERROR_QUIET
    )
    if(MINFWM_CODESIGN_LOOKUP EQUAL 0)
        add_custom_command(TARGET minfwm POST_BUILD
            COMMAND codesign --force --sign "${MINFWM_CODESIGN_IDENTITY}"
                --identifier com.minfwm.daemon "$<TARGET_FILE:minfwm>"
            VERBATIM
        )
    else()
        message(WARNING "Signing identity '${MINFWM_CODESIGN_IDENTITY}' not found; "
            "minfwm stays ad-hoc signed and macOS will ask for Accessibility after every rebuild. "
            "Run tools/create_signing_identity.sh and re-run cmake.")
    endif()
endif()

# Run explicitly on a desktop session; never run as part of automated CTest.
add_executable(minfwm_manual_window_move EXCLUDE_FROM_ALL tools/ManualWindowMove.mm)
target_link_libraries(minfwm_manual_window_move PRIVATE minfwm_daemon_runtime)

if(BUILD_TESTING)
    add_executable(minfwm_permission_gate_tests tests/PermissionGateTests.cpp)
    target_include_directories(minfwm_permission_gate_tests PRIVATE src/daemon)
    add_test(NAME minfwm_permission_gate_tests COMMAND minfwm_permission_gate_tests)

    add_executable(minfwm_window_position_tests tests/WindowPositionTests.mm)
    target_include_directories(minfwm_window_position_tests PRIVATE src/common src/daemon)
    target_link_libraries(minfwm_window_position_tests PRIVATE ${COMMON_LIBS})
    add_test(NAME minfwm_window_position_tests COMMAND minfwm_window_position_tests)
    add_executable(minfwm_window_interaction_tests tests/WindowInteractionTests.mm)
    target_link_libraries(minfwm_window_interaction_tests PRIVATE minfwm_daemon_runtime)
    add_test(NAME minfwm_window_interaction_tests COMMAND minfwm_window_interaction_tests)
    add_executable(minfwm_daemon_run_loop_tests tests/DaemonRunLoopTests.mm)
    target_link_libraries(minfwm_daemon_run_loop_tests PRIVATE minfwm_daemon_runtime)
    add_test(NAME minfwm_daemon_run_loop_tests COMMAND minfwm_daemon_run_loop_tests)
    set_tests_properties(minfwm_daemon_run_loop_tests PROPERTIES TIMEOUT 2)
    add_executable(minfwm_transform_payload_tests tests/TransformPayloadTests.m)
    target_link_libraries(minfwm_transform_payload_tests PRIVATE ${COMMON_LIBS})
    add_test(NAME minfwm_transform_payload_tests COMMAND minfwm_transform_payload_tests)
    add_executable(minfwm_ipc_tests
        tests/IPCProtocolTests.cpp
        src/cli/CommandLine.cpp
    )
    target_include_directories(minfwm_ipc_tests PRIVATE src/cli)
    target_link_libraries(minfwm_ipc_tests PRIVATE minfwm_common)
    add_test(NAME minfwm_ipc_protocol COMMAND minfwm_ipc_tests)

    add_executable(minfwm_local_socket_tests tests/LocalSocketTests.cpp)
    target_link_libraries(minfwm_local_socket_tests PRIVATE minfwm_ipc_transport)
    add_test(NAME minfwm_local_socket_tests COMMAND minfwm_local_socket_tests)

    add_executable(minfwm_ipc_server_tests tests/IPCServerTests.cpp src/cli/IPCClient.mm)
    target_include_directories(minfwm_ipc_server_tests PRIVATE src/cli)
    target_link_libraries(minfwm_ipc_server_tests PRIVATE minfwm_daemon_runtime)
    add_test(NAME minfwm_ipc_server_tests COMMAND minfwm_ipc_server_tests)
    set_tests_properties(minfwm_ipc_server_tests PROPERTIES TIMEOUT 10)
endif()

if(BUILD_TESTING)
    add_executable(minfwm_native_interaction_tests tests/NativeWindowInteractionTests.cpp)
    target_link_libraries(minfwm_native_interaction_tests PRIVATE minfwm_core)
    add_test(NAME minfwm_native_interaction_tests COMMAND minfwm_native_interaction_tests)
    add_executable(minfwm_geometry_tests tests/GeometryTests.cpp)
    target_link_libraries(minfwm_geometry_tests PRIVATE minfwm_core)
    add_test(NAME minfwm_geometry_tests COMMAND minfwm_geometry_tests)

    add_executable(minfwm_pan_gesture_tests tests/PanGestureTests.cpp)
    target_link_libraries(minfwm_pan_gesture_tests PRIVATE minfwm_core)
    add_test(NAME minfwm_pan_gesture_tests COMMAND minfwm_pan_gesture_tests)

    add_executable(minfwm_overview_zorder_tests tests/OverviewZOrderTests.cpp)
    target_link_libraries(minfwm_overview_zorder_tests PRIVATE minfwm_core)
    add_test(NAME minfwm_overview_zorder_tests COMMAND minfwm_overview_zorder_tests)

    add_executable(minfwm_window_space_policy_tests tests/WindowSpacePolicyTests.cpp)
    target_link_libraries(minfwm_window_space_policy_tests PRIVATE minfwm_core)
    add_test(NAME minfwm_window_space_policy_tests COMMAND minfwm_window_space_policy_tests)

    add_executable(minfwm_window_pool_tests tests/WindowPoolTests.mm)
    target_link_libraries(minfwm_window_pool_tests PRIVATE minfwm_window_pool)
    add_test(NAME minfwm_window_pool_tests COMMAND minfwm_window_pool_tests)

    add_executable(minfwm_bookmark_focus_tests tests/BookmarkFocusTests.mm)
    target_link_libraries(minfwm_bookmark_focus_tests PRIVATE minfwm_window_pool)
    add_test(NAME minfwm_bookmark_focus_tests COMMAND minfwm_bookmark_focus_tests)

    add_executable(minfwm_window_renderer_tests tests/WindowRendererTests.mm)
    target_link_libraries(minfwm_window_renderer_tests PRIVATE minfwm_window_runtime)
    add_test(NAME minfwm_window_renderer_tests COMMAND minfwm_window_renderer_tests)

    add_executable(minfwm_overview_preview_tests tests/OverviewPreviewTests.mm)
    set_source_files_properties(tests/OverviewPreviewTests.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
    target_link_libraries(minfwm_overview_preview_tests PRIVATE minfwm_overview_preview)
    add_test(NAME minfwm_overview_preview_tests COMMAND minfwm_overview_preview_tests)

    add_executable(minfwm_overview_capture_lifetime_tests tests/OverviewCaptureLifetimeTests.mm)
    set_source_files_properties(tests/OverviewCaptureLifetimeTests.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
    target_link_libraries(minfwm_overview_capture_lifetime_tests PRIVATE minfwm_window_pool ${SCREEN_CAPTURE_KIT_FRAMEWORK})
    add_test(NAME minfwm_overview_capture_lifetime_tests COMMAND minfwm_overview_capture_lifetime_tests)
    set_tests_properties(minfwm_overview_capture_lifetime_tests PROPERTIES TIMEOUT 5)

    add_executable(minfwm_config_tests
        tests/ConfigTests.mm
        src/daemon/ConfigManager.mm
    )
    target_include_directories(minfwm_config_tests PRIVATE src/daemon)
    target_include_directories(minfwm_config_tests SYSTEM PRIVATE third_party/tomlplusplus)
    target_link_libraries(minfwm_config_tests PRIVATE ${COMMON_LIBS})
    add_test(NAME minfwm_config_tests COMMAND minfwm_config_tests)

    add_executable(minfwm_yabai_sa_tests
        tests/YabaiSATests.mm
        src/daemon/YabaiSA.mm
    )
    target_include_directories(minfwm_yabai_sa_tests PRIVATE src/daemon)
    target_link_libraries(minfwm_yabai_sa_tests PRIVATE minfwm_window_runtime minfwm_sa_loader minfwm_common ${COMMON_LIBS})
    add_test(NAME minfwm_yabai_sa_tests COMMAND minfwm_yabai_sa_tests)

    add_test(NAME minfwm_service_cli_tests
        COMMAND bash "${CMAKE_SOURCE_DIR}/tests/ServiceCliTests.sh" $<TARGET_FILE:minfwm>)
    add_test(NAME minfwm_package_app_tests
        COMMAND bash "${CMAKE_SOURCE_DIR}/tests/PackageAppTests.sh" "${CMAKE_SOURCE_DIR}" $<TARGET_FILE:minfwm>)
endif()
