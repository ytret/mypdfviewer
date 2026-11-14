#!/bin/sh
# Standalone personal-use package; notarization remains deferred.
set -eu
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 build-directory output.app notice-source-directory" >&2
    exit 2
fi
build_dir=$(cd "$1" && pwd)
output=$2
notice_sources=$(cd "$3" && pwd)
if [ -e "$output" ]; then
    echo "Output already exists: $output" >&2
    exit 1
fi
mkdir -p "$(dirname "$output")"
ditto "$build_dir/mypdfviewer.app" "$output"
qt_bin=$(dirname "$(command -v "${MACDEPLOYQT:-macdeployqt}")")
plugin_dir=$("$qt_bin/qtpaths" --query QT_INSTALL_PLUGINS)
mkdir -p "$output/Contents/PlugIns/platforms" "$output/Contents/PlugIns/styles"
ditto "$plugin_dir/platforms/libqcocoa.dylib" "$output/Contents/PlugIns/platforms/libqcocoa.dylib"
# Keep native Qt controls as well as the Cocoa host. PDFKit renders PDF images,
# so Qt image plugins are not needed for the document.
ditto "$plugin_dir/styles/libqmacstyle.dylib" "$output/Contents/PlugIns/styles/libqmacstyle.dylib"
"${MACDEPLOYQT:-macdeployqt}" "$output" -no-strip -no-plugins \
    "-executable=$output/Contents/PlugIns/platforms/libqcocoa.dylib" \
    "-executable=$output/Contents/PlugIns/styles/libqmacstyle.dylib"
python3 "$(dirname "$0")/verify-bundle.py" --clean "$output"
python3 "$(dirname "$0")/collect-notices.py" "$output" "$notice_sources" --qtpaths "$qt_bin/qtpaths"
mkdir -p "$output/Contents/Resources"
cat > "$output/Contents/Resources/qt.conf" <<'EOF'
[Paths]
Plugins = PlugIns
EOF
codesign --force --deep --sign - "$output"
python3 "$(dirname "$0")/verify-bundle.py" --release "$output"
codesign --verify --deep --strict "$output"
echo "Standalone bundle: $output"
