# Bash 3.2+. Each app owns its Info.plist, signing policy and installation.
build_swift_app() (
    set -euo pipefail
    local root=$1 product=$2 bundle=$3 executable=$4
    local arch binary temp
    [[ "$bundle" == "$root"/*/*.app && "$bundle" != */../* && -n "$executable" && "$executable" != */* ]] || exit 2
    local -a archs=("") binaries=() args
    if [[ -n "${BUILD_ARCHS:-}" ]]; then
        read -r -a archs <<< "$BUILD_ARCHS"
        [[ ${#archs[@]} -gt 0 ]] || { echo "BUILD_ARCHS is empty" >&2; exit 2; }
    fi
    for arch in "${archs[@]}"; do
        args=(--package-path "$root" -c release --product "$product")
        if [[ -n "$arch" ]]; then args+=(--arch "$arch"); fi
        swift build "${args[@]}"
        binary="$(swift build "${args[@]}" --show-bin-path)/$product"
        [[ -x "$binary" ]] || { echo "Missing executable $binary" >&2; exit 1; }
        binaries+=("$binary")
    done

    if [[ ${#binaries[@]} -gt 1 ]]; then
        temp=$(mktemp -d)
        trap 'rm -rf "$temp"' EXIT
        binary="$temp/$product"
        lipo -create "${binaries[@]}" -output "$binary"
    fi

    rm -rf "$bundle"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    cp "$binary" "$bundle/Contents/MacOS/$executable"
    chmod +x "$bundle/Contents/MacOS/$executable"
)

build_svg_icon() (
    set -euo pipefail
    local source=$1 destination=$2 temp
    temp=$(mktemp -d)
    trap 'rm -rf "$temp"' EXIT
    swift "$(dirname "${BASH_SOURCE[0]}")/generate-icon.swift" "$temp/AppIcon.iconset" "$source"
    iconutil -c icns "$temp/AppIcon.iconset" -o "$destination"
)
