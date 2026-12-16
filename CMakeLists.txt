cmake_minimum_required(VERSION 3.20)
project(GitHubRepoViewer VERSION 1.0.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

add_library(GitHubRepoViewer SHARED
    src/Plugin.mm
    src/Panel.mm
    src/GitHubApi.mm
    src/Core.mm
)
target_include_directories(GitHubRepoViewer PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    src)
target_compile_definitions(GitHubRepoViewer PRIVATE GHRV_VERSION="${PROJECT_VERSION}")
target_link_libraries(GitHubRepoViewer PRIVATE "-framework Cocoa" "-framework Security")
target_compile_options(GitHubRepoViewer PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(GitHubRepoViewer PROPERTIES PREFIX "" SUFFIX ".dylib")
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(GitHubRepoViewer PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/GitHubRepoViewer")
install(TARGETS GitHubRepoViewer DESTINATION "${PLUGIN_INSTALL_DIR}")

# Core logic tests (host-arch only, not part of the plugin).
add_executable(core_test EXCLUDE_FROM_ALL
    test/core_test.mm
    src/Core.mm)
target_include_directories(core_test PRIVATE src)
target_compile_options(core_test PRIVATE -fobjc-arc)
target_link_libraries(core_test PRIVATE "-framework Cocoa" "-framework Security")
