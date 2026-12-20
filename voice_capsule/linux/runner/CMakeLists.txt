cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX C)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "paste_clipboard.cc"
  "engine_liveness.c"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)
# 直接调用 Xlib 设置窗口放大时旧画面的位置
target_link_libraries(${BINARY_NAME} PRIVATE X11)
# dlsym: 运行时探测 fl_dart_project_set_ui_thread_policy (见 my_application.cc)
target_link_libraries(${BINARY_NAME} PRIVATE ${CMAKE_DL_LIBS})

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

pkg_check_modules(INPUT REQUIRED IMPORTED_TARGET xtst atspi-2 gobject-2.0 wayland-client xkbcommon)
find_program(WAYLAND_SCANNER wayland-scanner)
if(NOT WAYLAND_SCANNER)
  message(FATAL_ERROR "缺少 wayland-scanner，请安装 libwayland-dev")
endif()
# 协议来源 https://github.com/atx/wtype/blob/master/protocol/virtual-keyboard-unstable-v1.xml
# https://github.com/swaywm/wlr-protocols/blob/master/unstable/wlr-data-control-unstable-v1.xml
foreach(PROTOCOL virtual-keyboard wlr-data-control)
  set(XML "${CMAKE_CURRENT_SOURCE_DIR}/${PROTOCOL}-unstable-v1.xml")
  set(OUT "${CMAKE_CURRENT_BINARY_DIR}/${PROTOCOL}")
  add_custom_command(OUTPUT "${OUT}.c" "${OUT}.h"
    COMMAND "${WAYLAND_SCANNER}" client-header "${XML}" "${OUT}.h"
    COMMAND "${WAYLAND_SCANNER}" private-code "${XML}" "${OUT}.c"
    DEPENDS "${XML}" VERBATIM)
  list(APPEND INPUT_PROTOCOLS "${OUT}.c" "${OUT}.h")
endforeach()
add_executable(nextalk-input input_helper.cc wayland_paste.cc ${INPUT_PROTOCOLS})
target_include_directories(nextalk-input PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
apply_standard_settings(nextalk-input)
target_link_libraries(nextalk-input PRIVATE PkgConfig::INPUT X11)
add_dependencies(${BINARY_NAME} nextalk-input)
