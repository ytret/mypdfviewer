cmake_minimum_required(VERSION 3.24)

if(APPLE)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "15.0" CACHE STRING "Minimum macOS version")
endif()

project(MyPdfViewer VERSION 3.0 LANGUAGES CXX)
set(MYPDFVIEWER_VERSION "v3" CACHE STRING "User-visible release version")
set(MYPDFVIEWER_BUILD_NUMBER "15" CACHE STRING "Numeric macOS bundle build number")

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

find_package(Qt6 6.4.2 REQUIRED COMPONENTS Widgets)
find_package(Git QUIET)

if(APPLE)
    enable_language(OBJCXX)
    set(CMAKE_OBJCXX_STANDARD 20)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
    # Opening and preparing a revision: native document objects, metadata
    # extraction, and the in-memory image color-space rewrite.
    set(MACOS_DOCUMENT_SOURCES
        src/platform/macos/document/read_only_pdf_document.mm
        src/platform/macos/document/read_only_pdf_document.h
        src/platform/macos/document/device_color_spaces.mm
        src/platform/macos/document/device_color_spaces.h
        src/platform/macos/document/outline_index.mm
        src/platform/macos/document/outline_index.h
        src/platform/macos/document/page_labels.mm
        src/platform/macos/document/page_labels.h)
    # Pixels: page rasters and the surfaces that compose them over the view.
    set(MACOS_RENDERING_SOURCES
        src/platform/macos/rendering/page_raster.mm
        src/platform/macos/rendering/page_raster.h
        src/platform/macos/rendering/page_raster_source.mm
        src/platform/macos/rendering/page_raster_source.h
        src/platform/macos/rendering/preview_host.mm
        src/platform/macos/rendering/preview_host.h
        src/platform/macos/rendering/resize_preview.mm
        src/platform/macos/rendering/resize_preview.h
        src/platform/macos/rendering/selection_highlight.mm
        src/platform/macos/rendering/selection_highlight.h)
    # The adapter view: PDFKit hosting, input, sync, handoff, and search.
    set(MACOS_VIEW_SOURCES
        src/platform/macos/view/mac_pdf_view.h
        src/platform/macos/view/pdf_view.mm
        src/platform/macos/view/pdf_view_input.mm
        src/platform/macos/view/pdf_view_preview.mm
        src/platform/macos/view/pdf_view_search.mm
        src/platform/macos/view/read_only_pdf_view.mm
        src/platform/macos/view/read_only_pdf_view.h
        src/platform/macos/view/pdf_pane_host.mm
        src/platform/macos/view/pdf_pane_host.h
        src/platform/macos/view/pdf_readiness.mm
        src/platform/macos/view/pdf_readiness.h
        src/platform/macos/view/pdf_search.mm
        src/platform/macos/view/pdf_search.h
        src/platform/macos/view/pdf_support.h
        src/platform/macos/view/scroll_session.cpp
        src/platform/macos/view/scroll_session.h)
    set(PLATFORM_SOURCES ${MACOS_DOCUMENT_SOURCES} ${MACOS_RENDERING_SOURCES}
        ${MACOS_VIEW_SOURCES})
    set(APPLICATION_EVENTS src/platform/macos/application_events.mm)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    find_package(Qt6 6.4.2 REQUIRED COMPONENTS Pdf)
    if(Qt6_VERSION VERSION_LESS 6.6)
        find_package(PkgConfig REQUIRED)
        pkg_check_modules(POPPLER_QT6 REQUIRED IMPORTED_TARGET poppler-qt6)
    endif()
    set(PLATFORM_SOURCES src/platform/linux/pdf_view.cpp
                         src/platform/linux/pdf_document.cpp
                         src/platform/linux/pdf_document.h)
    set(APPLICATION_EVENTS src/platform/linux/application_events.cpp)
else()
    message(FATAL_ERROR "Supported platforms are macOS and Linux")
endif()

set(CMAKE_AUTOMOC ON)
add_library(pdf_adapter STATIC
    src/pdf_view.h
    src/input/document_keys.cpp src/input/document_keys.h
    src/documents/file_snapshot.cpp src/documents/file_snapshot.h
    src/documents/pdf_document.h
    src/documents/search.h
    ${PLATFORM_SOURCES}
)
target_include_directories(pdf_adapter PUBLIC src)
target_compile_options(pdf_adapter PRIVATE -Wall -Wextra -Wpedantic
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
target_link_libraries(pdf_adapter PUBLIC Qt6::Widgets)
if(APPLE)
    find_package(ZLIB REQUIRED)
    target_link_libraries(pdf_adapter PUBLIC ZLIB::ZLIB
        "-framework AppKit" "-framework PDFKit" "-framework QuartzCore"
        "-framework IOSurface")
else()
    target_link_libraries(pdf_adapter PUBLIC Qt6::Pdf)
    if(Qt6_VERSION VERSION_LESS 6.6)
        target_link_libraries(pdf_adapter PRIVATE PkgConfig::POPPLER_QT6)
    endif()
endif()

set(BUILD_INFO_HEADER "${CMAKE_CURRENT_BINARY_DIR}/generated/build_info.h")
# Git state can change between builds without triggering CMake to reconfigure.
add_custom_target(build_info
    COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}"
        "-DOUTPUT_FILE=${BUILD_INFO_HEADER}" "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
        -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/BuildInfo.cmake"
    BYPRODUCTS "${BUILD_INFO_HEADER}"
    VERBATIM
)

add_library(reader_shell STATIC
    src/app/application_controller.cpp src/app/application_controller.h
    src/app/command_catalog.cpp src/app/command_catalog.h
    src/documents/document_registry.cpp src/documents/document_registry.h
    src/navigation/outline_model.cpp src/navigation/outline_model.h
    src/navigation/search_session.cpp src/navigation/search_session.h
    src/state/state_store.cpp src/state/state_store.h
    src/state/app_settings.h src/state/settings_store.cpp src/state/settings_store.h
    src/state/key_bindings.cpp src/state/key_bindings.h
    src/ui/settings_window.cpp src/ui/settings_window.h
    src/ui/key_binding_editor.cpp src/ui/key_binding_editor.h
    src/ui/pdf_file_dialog.cpp src/ui/pdf_file_dialog.h
    src/ui/outline_tree.cpp src/ui/outline_tree.h
    src/ui/find_bar.cpp src/ui/find_bar.h
    src/ui/tab_controller.cpp src/ui/tab_controller.h
    src/ui/tab_find.cpp src/ui/tab_outline.cpp src/ui/tab_reading.cpp
    src/main_window.cpp src/main_window.h
    src/app/window_preparation.cpp src/app/window_preparation.h
    ${APPLICATION_EVENTS}
)
add_dependencies(reader_shell build_info)
target_include_directories(reader_shell PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/generated")
target_link_libraries(reader_shell PUBLIC pdf_adapter)
target_compile_options(reader_shell PRIVATE -Wall -Wextra -Wpedantic
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")

qt_add_executable(mypdfviewer MACOSX_BUNDLE src/main.cpp)

target_include_directories(mypdfviewer PRIVATE src)
target_compile_definitions(mypdfviewer PRIVATE MYPDFVIEWER_VERSION="${MYPDFVIEWER_VERSION}")
target_compile_options(mypdfviewer PRIVATE
    -Wall -Wextra -Wpedantic
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
)
target_link_libraries(mypdfviewer PRIVATE reader_shell)
set_target_properties(mypdfviewer PROPERTIES
    MACOSX_BUNDLE_BUNDLE_NAME "My PDF Viewer"
    MACOSX_BUNDLE_GUI_IDENTIFIER "dev.ytret.mypdfviewer"
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/resources/Info.plist.in"
)

if(APPLE)
    set(APP_ICON resources/icons/app-icon.icns)
    set_source_files_properties(${APP_ICON} PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
    target_sources(mypdfviewer PRIVATE ${APP_ICON})
    set_target_properties(mypdfviewer PROPERTIES MACOSX_BUNDLE_ICON_FILE app-icon.icns)
endif()
qt_add_resources(mypdfviewer "app_icon"
    PREFIX "/"
    BASE "resources/icons"
    FILES resources/icons/app-icon-256.png
)

include(GNUInstallDirs)
install(TARGETS mypdfviewer BUNDLE DESTINATION . RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    install(FILES resources/dev.ytret.mypdfviewer.desktop
        DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
    foreach(size IN ITEMS 48 256)
        install(FILES "resources/icons/app-icon-${size}.png"
            DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}/apps"
            RENAME dev.ytret.mypdfviewer.png)
    endforeach()
endif()

include(CTest)
if(BUILD_TESTING)
    add_subdirectory(tests)
endif()
