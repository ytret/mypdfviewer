cmake_minimum_required(VERSION 3.24)

if(APPLE)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "15.0" CACHE STRING "Minimum macOS version")
endif()

project(MyPdfViewer VERSION 2.0 LANGUAGES CXX)
set(MYPDFVIEWER_VERSION "v2" CACHE STRING "User-visible release version")
set(MYPDFVIEWER_BUILD_NUMBER "14" CACHE STRING "Numeric macOS bundle build number")

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

find_package(Qt6 6.8 REQUIRED COMPONENTS Widgets)
find_package(Git QUIET)

if(APPLE)
    enable_language(OBJCXX)
    set(CMAKE_OBJCXX_STANDARD 20)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
    set(PLATFORM_SOURCES src/platform/macos/page_raster.mm
        src/platform/macos/page_raster.h
        src/platform/macos/mac_pdf_view.h
        src/platform/macos/pdf_view.mm
        src/platform/macos/page_labels.mm src/platform/macos/page_labels.h
        src/platform/macos/outline_index.mm src/platform/macos/outline_index.h
        src/platform/macos/pdf_view_input.mm
        src/platform/macos/pdf_view_preview.mm
        src/platform/macos/pdf_readiness.mm src/platform/macos/scroll_session.cpp
        src/platform/macos/read_only_pdf_document.mm src/platform/macos/read_only_pdf_document.h
        src/platform/macos/page_raster_source.mm src/platform/macos/page_raster_source.h
        src/platform/macos/pdf_pane_host.mm src/platform/macos/pdf_pane_host.h
        src/platform/macos/resize_preview.mm src/platform/macos/resize_preview.h
        src/platform/macos/read_only_pdf_view.mm src/platform/macos/read_only_pdf_view.h
        src/platform/macos/preview_host.mm src/platform/macos/preview_host.h
        src/platform/macos/pdf_support.h)
    set(APPLICATION_EVENTS src/platform/macos/application_events.mm)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    find_package(Qt6 6.8 REQUIRED COMPONENTS Pdf)
    set(PLATFORM_SOURCES src/platform/linux/pdf_view.cpp)
    set(APPLICATION_EVENTS src/platform/linux/application_events.cpp)
else()
    message(FATAL_ERROR "Supported platforms are macOS and Linux")
endif()

set(CMAKE_AUTOMOC ON)
add_library(pdf_adapter STATIC
    src/pdf_view.h
    src/documents/file_snapshot.cpp src/documents/file_snapshot.h
    src/documents/pdf_document.h
    ${PLATFORM_SOURCES}
)
target_include_directories(pdf_adapter PUBLIC src)
target_compile_options(pdf_adapter PRIVATE -Wall -Wextra -Wpedantic
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
target_link_libraries(pdf_adapter PUBLIC Qt6::Widgets)
if(APPLE)
    target_link_libraries(pdf_adapter PUBLIC
        "-framework AppKit" "-framework PDFKit" "-framework QuartzCore"
        "-framework IOSurface")
else()
    target_link_libraries(pdf_adapter PUBLIC Qt6::Pdf)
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
    src/documents/document_registry.cpp src/documents/document_registry.h
    src/navigation/outline_model.cpp src/navigation/outline_model.h
    src/state/state_store.cpp src/state/state_store.h
    src/ui/outline_tree.cpp src/ui/outline_tree.h
    src/ui/tab_controller.cpp src/ui/tab_controller.h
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
    find_package(Qt6 REQUIRED COMPONENTS Test)
    qt_add_executable(scroll_session_test tests/scroll_session_test.cpp src/platform/macos/scroll_session.cpp)
    target_include_directories(scroll_session_test PRIVATE src/platform/macos)
    target_link_libraries(scroll_session_test PRIVATE Qt6::Test)
    add_test(NAME preview_state_machine COMMAND scroll_session_test)
    qt_add_executable(state_test tests/state_test.cpp)
    target_link_libraries(state_test PRIVATE reader_shell Qt6::Test)
    add_test(NAME state_storage COMMAND state_test)
    qt_add_executable(navigation_test tests/navigation_test.cpp)
    target_link_libraries(navigation_test PRIVATE reader_shell Qt6::Test)
    add_test(NAME navigation_logic COMMAND navigation_test)
    if(APPLE)
        option(MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS
            "Register the native macOS adapter suite with CTest" OFF)
        qt_add_executable(adapter_test
            tests/adapter_test.h tests/adapter_main.mm
            tests/adapter_fixture.h tests/adapter_fixture.mm
            tests/test_display.h tests/test_display.mm
            tests/adapter_capture_test.mm
            tests/adapter_cursor_test.mm
            tests/adapter_documents_test.mm
            tests/adapter_handoff_test.mm
            tests/adapter_lifecycle_test.mm
            tests/adapter_resize_test.mm
            tests/adapter_scrolling_test.mm
            tests/adapter_window_test.mm
            tests/adapter_zoom_test.mm)
        target_compile_options(adapter_test PRIVATE -fobjc-arc -Wall -Wextra)
        target_link_libraries(adapter_test PRIVATE reader_shell Qt6::Test "-framework ScreenCaptureKit" "-framework CoreMedia" "-framework CoreVideo")
        if(MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS)
            add_test(NAME cursor_first_open COMMAND adapter_test browseCursorOnFirstOpen)
            set_tests_properties(cursor_first_open PROPERTIES TIMEOUT 30 RUN_SERIAL TRUE LABELS interactive)
            add_test(NAME preview_surface COMMAND adapter_test siblingPreviewHost darkPageEdges overlayScrollLifecycle pageNumberFollowsWheelScroll lowZoomNativeHandoff scrollingToMiddleZoom momentumScrollZoom commandWheelZoom)
            add_test(NAME preview_text_handoff COMMAND adapter_test highZoomTextHandoff endTextHandoff)
            set_tests_properties(preview_text_handoff PROPERTIES TIMEOUT 180 RUN_SERIAL TRUE LABELS interactive)
            add_test(NAME adapter_foundation COMMAND adapter_test keyboard foundation resizeReadingAnchor liveResizeFitWidth liveResizeManualZoom liveResizeContentsDivider liveResizeFitPage liveResizeAfterScroll zoomedCropsStaySharp browsePanAfterZoom browseCursorAfterFill browseLinkCursor browseLinkCursorZoomed scrollClipsToPane renderingPixels pageImageBudget lateThumbnail highZoomScrollPreviews pdfkitReadiness)
            add_test(NAME application_shell COMMAND adapter_test applicationShell fileDropOverPdfPane failedOpenAndLifecycle nativeMenuActivation aboutDialog)
            add_test(NAME reading_navigation COMMAND adapter_test readingNavigation outlineFollowsReading toggleOutlineFollowing middleClickOutline outlineExpansionMenu largeOutlineExpansion pageLabelMetadata outlineMetadata nativeDocumentBackingLifetime)
            add_test(NAME appearance_persistence COMMAND adapter_test appearancePersistence restorationRecovery readingSnapshotLatency)
            add_test(NAME file_lifecycle COMMAND adapter_test fileLifecycle reloadTransactions reloadBannerLayout)
            set_tests_properties(file_lifecycle application_shell reading_navigation appearance_persistence PROPERTIES TIMEOUT 60 RUN_SERIAL TRUE LABELS interactive)
            set_tests_properties(preview_surface PROPERTIES TIMEOUT 180 RUN_SERIAL TRUE LABELS interactive)
            # The native suite covers every adapter behavior and runs long.
            set_tests_properties(adapter_foundation PROPERTIES TIMEOUT 150 RUN_SERIAL TRUE LABELS interactive)
        else()
            message(STATUS
                "Native adapter suite built but not registered with CTest; "
                "configure with -DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON")
        endif()
    else()
        qt_add_executable(linux_adapter_test tests/linux_adapter_test.cpp)
        target_link_libraries(linux_adapter_test PRIVATE reader_shell Qt6::Test)
        add_test(NAME linux_adapter COMMAND linux_adapter_test)
        set_tests_properties(linux_adapter PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen" TIMEOUT 60)
    endif()
endif()
