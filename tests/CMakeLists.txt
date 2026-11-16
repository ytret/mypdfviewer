# Test layout:
#   support/  shared harness for the native macOS adapter suite
#   unit/     GUI-free Qt suites built on every platform
#   macos/    native PDFKit adapter suites (Objective-C++)
#   linux/    Qt PDF adapter suite

find_package(Qt6 REQUIRED COMPONENTS Test)

set(TEST_SUPPORT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/support")
set(TEST_UNIT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/unit")
set(TEST_MACOS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/macos")
set(TEST_LINUX_DIR "${CMAKE_CURRENT_SOURCE_DIR}/linux")

# Keep test binaries next to the application binary so documented commands keep
# working from the build root.
set(TEST_TARGETS
    scroll_session_test
    state_test
    navigation_test
    outline_tree_test
    settings_test
    search_session_test
    key_bindings_test)
if(APPLE)
    list(APPEND TEST_TARGETS adapter_test macos_search_test)
else()
    list(APPEND TEST_TARGETS linux_adapter_test search_shell_test)
endif()

qt_add_executable(scroll_session_test
    ${TEST_UNIT_DIR}/scroll_session_test.cpp
    "${PROJECT_SOURCE_DIR}/src/platform/macos/view/scroll_session.cpp")
target_include_directories(scroll_session_test PRIVATE
    "${PROJECT_SOURCE_DIR}/src/platform/macos/view")
target_link_libraries(scroll_session_test PRIVATE Qt6::Test)
add_test(NAME preview_state_machine COMMAND scroll_session_test)

qt_add_executable(state_test ${TEST_UNIT_DIR}/state_test.cpp)
target_link_libraries(state_test PRIVATE reader_shell Qt6::Test)
add_test(NAME state_storage COMMAND state_test)

qt_add_executable(navigation_test ${TEST_UNIT_DIR}/navigation_test.cpp)
target_link_libraries(navigation_test PRIVATE reader_shell Qt6::Test)
add_test(NAME navigation_logic COMMAND navigation_test)

qt_add_executable(search_session_test ${TEST_UNIT_DIR}/search_session_test.cpp)
target_link_libraries(search_session_test PRIVATE reader_shell Qt6::Test)
add_test(NAME search_session COMMAND search_session_test)
set_tests_properties(search_session PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")

# Exercise widget layout without activating native windows or using PDFKit.
qt_add_executable(outline_tree_test ${TEST_UNIT_DIR}/outline_tree_test.cpp)
target_link_libraries(outline_tree_test PRIVATE reader_shell Qt6::Test)
add_test(NAME outline_restoration COMMAND outline_tree_test)
set_tests_properties(outline_restoration PROPERTIES
    ENVIRONMENT "QT_QPA_PLATFORM=offscreen")

qt_add_executable(key_bindings_test ${TEST_UNIT_DIR}/key_bindings_test.cpp)
target_link_libraries(key_bindings_test PRIVATE reader_shell Qt6::Test)
add_test(NAME key_bindings COMMAND key_bindings_test)
set_tests_properties(key_bindings PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")

qt_add_executable(settings_test ${TEST_UNIT_DIR}/settings_test.cpp)
target_link_libraries(settings_test PRIVATE reader_shell Qt6::Test)
add_test(NAME settings COMMAND settings_test)
set_tests_properties(settings PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")

if(APPLE)
    qt_add_executable(macos_search_test ${TEST_MACOS_DIR}/search_test.mm)
    target_compile_options(macos_search_test PRIVATE -fobjc-arc -Wall -Wextra)
    target_link_libraries(macos_search_test PRIVATE pdf_adapter Qt6::Test)
    add_test(NAME macos_text_search COMMAND macos_search_test)
    set_tests_properties(macos_text_search PROPERTIES TIMEOUT 60)

    qt_add_executable(device_color_spaces_test
        ${TEST_MACOS_DIR}/device_color_spaces_test.mm)
    target_compile_options(device_color_spaces_test PRIVATE -fobjc-arc
        -Wall -Wextra)
    target_link_libraries(device_color_spaces_test PRIVATE pdf_adapter Qt6::Test)
    add_test(NAME image_color_spaces COMMAND device_color_spaces_test)
    set_tests_properties(image_color_spaces PROPERTIES TIMEOUT 60)

    option(MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS
        "Register the native macOS adapter suite with CTest" OFF)
    qt_add_executable(adapter_test
        ${TEST_SUPPORT_DIR}/adapter_test.h
        ${TEST_SUPPORT_DIR}/adapter_main.mm
        ${TEST_SUPPORT_DIR}/adapter_fixture.h
        ${TEST_SUPPORT_DIR}/adapter_fixture.mm
        ${TEST_SUPPORT_DIR}/test_display.h
        ${TEST_SUPPORT_DIR}/test_display.mm
        ${TEST_MACOS_DIR}/adapter_capture_test.mm
        ${TEST_MACOS_DIR}/adapter_cursor_test.mm
        ${TEST_MACOS_DIR}/adapter_color_test.mm
        ${TEST_MACOS_DIR}/adapter_documents_test.mm
        ${TEST_MACOS_DIR}/adapter_handoff_test.mm
        ${TEST_MACOS_DIR}/adapter_lifecycle_test.mm
        ${TEST_MACOS_DIR}/adapter_resize_test.mm
        ${TEST_MACOS_DIR}/adapter_search_test.mm
        ${TEST_MACOS_DIR}/adapter_scrolling_test.mm
        ${TEST_MACOS_DIR}/adapter_window_test.mm
        ${TEST_MACOS_DIR}/adapter_zoom_test.mm)
    # Suites and harness live in sibling directories, so let the adapter
    # sources include the shared headers by bare name.
    target_include_directories(adapter_test PRIVATE ${TEST_SUPPORT_DIR})
    target_compile_options(adapter_test PRIVATE -fobjc-arc -Wall -Wextra)
    # Fixture helpers skip tests from nested helpers, where QSKIP would only
    # return to its caller. Throwing instead abandons the test function.
    target_compile_definitions(adapter_test PRIVATE QTEST_THROW_ON_SKIP)
    target_link_libraries(adapter_test PRIVATE reader_shell Qt6::Test
        "-framework ScreenCaptureKit" "-framework CoreMedia"
        "-framework CoreVideo")
    if(MYPDFVIEWER_ENABLE_INTERACTIVE_TESTS)
        add_test(NAME cursor_first_open COMMAND adapter_test browseCursorOnFirstOpen)
        set_tests_properties(cursor_first_open PROPERTIES TIMEOUT 30 RUN_SERIAL TRUE LABELS interactive)
        add_test(NAME preview_surface COMMAND adapter_test siblingPreviewHost darkPageEdges selectionHighlightAfterScroll selectionHighlightMatchesAcrossRenderingModes selectTextStartsFromPreview selectTextDoubleClickFromPreview selectTextReplacesSelectionInBounds overlayScrollLifecycle pageNumberFollowsWheelScroll lowZoomNativeHandoff scrollingToMiddleZoom momentumScrollZoom commandWheelZoom interactiveZoomStaysSharp interactiveZoomAnchorAndEdges middleZoomPixelHandoff interactiveZoomKeepsCompletedDetail interactiveZoomReusesRasterWork toolbarZoomComposesBeforeLayout zoomScaleReusesVisiblePages)
        add_test(NAME text_search COMMAND adapter_test textSearchAdapter textSearchShell)
        set_tests_properties(text_search PROPERTIES TIMEOUT 120 RUN_SERIAL TRUE LABELS interactive)
        add_test(NAME page_color COMMAND adapter_test imageColorSurfaces)
        set_tests_properties(page_color PROPERTIES TIMEOUT 180 RUN_SERIAL TRUE LABELS interactive)
        add_test(NAME preview_text_handoff COMMAND adapter_test viewportEdgeHandoff fractionalZoomTextHandoff highZoomTextHandoff endTextHandoff)
        set_tests_properties(preview_text_handoff PROPERTIES TIMEOUT 180 RUN_SERIAL TRUE LABELS interactive)
        add_test(NAME adapter_foundation COMMAND adapter_test keyboard foundation resizeReadingAnchor resizePixelHandoff liveResizeFitWidth liveResizeManualZoom liveResizeContentsDivider liveResizeFitPage liveResizeAfterScroll zoomedCropsStaySharp browsePanAfterZoom browseCursorAfterFill selectTextCursorAfterScroll browseLinkCursor browseLinkCursorZoomed scrollClipsToPane renderingPixels pageImageBudget lateThumbnail highZoomScrollPreviews pdfkitReadiness)
        add_test(NAME application_shell COMMAND adapter_test applicationShell fileDropOverPdfPane failedOpenAndLifecycle nativeMenuActivation nativeMenuFollowsDocumentFocus customMenuShortcutWithNativeFocus aboutDialog)
        add_test(NAME reading_navigation COMMAND adapter_test readingNavigation outlineFollowsReading toggleOutlineFollowing outlineHighlightSetting middleClickOutline outlineExpansionMenu largeOutlineExpansion pageLabelMetadata outlineMetadata nativeDocumentBackingLifetime)
        add_test(NAME appearance_persistence COMMAND adapter_test appearancePersistence restorationRecovery readingSnapshotLatency)
        add_test(NAME settings_integration COMMAND adapter_test settingsReading settingsMenu fallbackMenuShortcuts)
        set_tests_properties(settings_integration PROPERTIES TIMEOUT 120 RUN_SERIAL TRUE LABELS interactive)
        add_test(NAME file_lifecycle COMMAND adapter_test fileLifecycle reloadTransactions reloadBannerLayout reloadVetoStopsWithItsSlot)
        set_tests_properties(file_lifecycle application_shell reading_navigation appearance_persistence PROPERTIES TIMEOUT 60 RUN_SERIAL TRUE LABELS interactive)
        set_tests_properties(preview_surface PROPERTIES TIMEOUT 240 RUN_SERIAL TRUE LABELS interactive)
        # Trackpad pinch measurements. Skips unless MYPDFVIEWER_TEST_PDF names
        # the large manual, and captures frames for a fixed gesture profile.
        add_test(NAME pinch_zoom_metrics COMMAND adapter_test pinchZoomPerformance)
        set_tests_properties(pinch_zoom_metrics PROPERTIES TIMEOUT 240 RUN_SERIAL TRUE LABELS interactive)
        # The native suite covers every adapter behavior and runs long.
        set_tests_properties(adapter_foundation PROPERTIES TIMEOUT 150 RUN_SERIAL TRUE LABELS interactive)
    else()
        message(STATUS
            "Native adapter suite built but not registered with CTest; "
            "configure with -DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON")
    endif()
else()
    qt_add_executable(linux_adapter_test
        ${TEST_LINUX_DIR}/linux_adapter_test.cpp)
    target_link_libraries(linux_adapter_test PRIVATE reader_shell Qt6::Test)
    add_test(NAME linux_adapter COMMAND linux_adapter_test)
    set_tests_properties(linux_adapter PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen" TIMEOUT 60)

    qt_add_executable(search_shell_test
        ${TEST_LINUX_DIR}/search_shell_test.cpp)
    target_link_libraries(search_shell_test PRIVATE reader_shell Qt6::Test)
    add_test(NAME search_shell COMMAND search_shell_test)
    set_tests_properties(search_shell PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen" TIMEOUT 60)
endif()

set_target_properties(${TEST_TARGETS} PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
