#!/bin/sh
# Wrap an existing build directory into a standalone, ad-hoc signed .app.
#
# Usage: package-macos-app.sh build-directory output.app notice-source-directory
#
# Copies the built bundle, deploys Qt with only the Cocoa platform and macOS
# style plugins, normalizes development library IDs and rpaths, collects
# dependency notices, writes the plugin configuration, ad-hoc signs, and
# verifies that every Mach-O dependency resolves inside the bundle or in macOS.
# The output path must not exist. Notarization and release signing are out of
# scope.
set -eu

usage() {
    echo "Usage: $0 build-directory output.app notice-source-directory" >&2
    exit 2
}

require_absent_output() {
    output=$1
    if [ -e "$output" ]; then
        echo "Output already exists: $output" >&2
        exit 1
    fi

    mkdir -p "$(dirname "$output")"
}

copy_bundle() {
    # The build tree keeps the CMake bundle name; ditto preserves bundle metadata.
    ditto "$1" "$2"
}

deploy_qt() {
    # Keep native Qt controls as well as the Cocoa host. PDFKit renders PDF
    # images, so Qt image plugins are not needed for the document.
    output=$1
    plugin_dir=$("$qt_bin/qtpaths" --query QT_INSTALL_PLUGINS)
    platform_plugin=$output/Contents/PlugIns/platforms/libqcocoa.dylib
    style_plugin=$output/Contents/PlugIns/styles/libqmacstyle.dylib

    mkdir -p "$(dirname "$platform_plugin")" "$(dirname "$style_plugin")"
    ditto "$plugin_dir/platforms/libqcocoa.dylib" "$platform_plugin"
    ditto "$plugin_dir/styles/libqmacstyle.dylib" "$style_plugin"

    # Deploy Qt frameworks and libraries, including the two plugin binaries.
    "$macdeployqt" "$output" -no-strip -no-plugins \
        "-executable=$platform_plugin" \
        "-executable=$style_plugin"
}

check_bundle() {
    # Some deployment tools leave development library IDs and rpaths behind;
    # --clean normalizes them before --release checks the finished bundle.
    python3 "$script_dir/verify-bundle.py" "$@"
}

collect_notices() {
    # License texts and attribution metadata go into Resources/Notices.
    python3 "$script_dir/collect-notices.py" "$1" "$2" --qtpaths "$qt_bin/qtpaths"
}

write_qt_config() {
    mkdir -p "$1/Contents/Resources"
    cat > "$1/Contents/Resources/qt.conf" <<'EOF'
[Paths]
Plugins = PlugIns
EOF
}

sign_bundle() {
    # Ad-hoc signature only; notarization is deferred.
    codesign --force --deep --sign - "$1"
}

verify_signature() {
    codesign --verify --deep --strict "$1"
}

main() {
    [ "$#" -eq 3 ] || usage

    build_dir=$(cd "$1" && pwd)
    output=$2
    notice_sources=$(cd "$3" && pwd)
    script_dir=$(cd "$(dirname "$0")" && pwd)

    require_absent_output "$output"

    macdeployqt=${MACDEPLOYQT:-macdeployqt}
    qt_bin=$(dirname "$(command -v "$macdeployqt")")

    copy_bundle "$build_dir/mypdfviewer.app" "$output"
    deploy_qt "$output"
    check_bundle --clean "$output"
    collect_notices "$output" "$notice_sources"
    write_qt_config "$output"
    sign_bundle "$output"
    check_bundle --release "$output"
    verify_signature "$output"

    echo "Standalone bundle: $output"
}

main "$@"
