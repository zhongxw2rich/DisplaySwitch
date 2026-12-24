#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="DisplaySwitch"
APP_BUNDLE="${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
BUILD_TMP="build"
DIST_DIR="dist"

UNIVERSAL=false
PACKAGE=false

for arg in "$@"; do
    case "$arg" in
        --universal) UNIVERSAL=true ;;
        --package) PACKAGE=true ;;
        *)
            echo "未知参数: $arg"
            echo "用法: ./build.sh [--universal] [--package]"
            exit 1
            ;;
    esac
done

SOURCES=(
    Sources/PrivateDisplayBridge.swift
    Sources/DisplayManager.swift
    Sources/WindowLayoutManager.swift
    Sources/LayoutSelfTester.swift
    Sources/ScreenPreviewManager.swift
    Sources/HotKeyManager.swift
    Sources/ControlPanelWindow.swift
    Sources/AppAssignmentWindow.swift
    Sources/StatusBarController.swift
    Sources/main.swift
)

FRAMEWORKS=(
    -framework AppKit
    -framework SwiftUI
    -framework ApplicationServices
    -framework ScreenCaptureKit
    -framework CoreGraphics
    -framework IOKit
    -framework Carbon
    -framework ServiceManagement
)

echo "==> 清理旧构建产物..."
rm -rf "${APP_BUNDLE}" "${BUILD_TMP}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}" "${BUILD_TMP}"

echo "==> 生成应用图标 AppIcon.icns..."
swift scripts/generate_icon.swift "${RESOURCES_DIR}/AppIcon.icns"

if [ "${UNIVERSAL}" = true ]; then
    echo "==> 编译 Universal Binary (arm64 + x86_64)..."
    swiftc -O -target arm64-apple-macosx13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "${BUILD_TMP}/${APP_NAME}-arm64"
    swiftc -O -target x86_64-apple-macosx13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "${BUILD_TMP}/${APP_NAME}-x86_64"
    lipo -create -output "${MACOS_DIR}/${APP_NAME}" "${BUILD_TMP}/${APP_NAME}-arm64" "${BUILD_TMP}/${APP_NAME}-x86_64"
else
    ARCH="$(uname -m)"
    echo "==> 编译原生 Swift 应用 (${ARCH})..."
    swiftc -O -target "${ARCH}-apple-macosx13.0" "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "${MACOS_DIR}/${APP_NAME}"
fi

cp Resources/Info.plist "${CONTENTS_DIR}/Info.plist"
chmod +x "${MACOS_DIR}/${APP_NAME}"

SIGN_ID="${SIGN_IDENTITY:-}"
if [ -z "${SIGN_ID}" ]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -q "DisplaySwitch Local Dev"; then
        SIGN_ID="DisplaySwitch Local Dev"
    else
        SIGN_ID="-"
    fi
fi

if [ "${SIGN_ID}" = "-" ]; then
    echo "==> 进行本地 Ad-hoc 代码签名..."
else
    echo "==> 使用本地证书签名 (${SIGN_ID})..."
fi
codesign --force --deep --sign "${SIGN_ID}" "${APP_BUNDLE}"

if [ "${PACKAGE}" = true ]; then
    mkdir -p "${DIST_DIR}"
    SUFFIX=$([ "${UNIVERSAL}" = true ] && echo "universal" || uname -m)
    ZIP_NAME="${APP_NAME}-macos-${SUFFIX}.zip"
    rm -f "${DIST_DIR}/${ZIP_NAME}"
    echo "==> 打包发布压缩包 ${DIST_DIR}/${ZIP_NAME}..."
    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${DIST_DIR}/${ZIP_NAME}"
    (cd "${DIST_DIR}" && shasum -a 256 "${ZIP_NAME}" > SHA256SUMS.txt)
    echo "==> 发布包已生成: $(pwd)/${DIST_DIR}/${ZIP_NAME}"
fi

rm -rf "${BUILD_TMP}"
echo "==> 构建成功: $(pwd)/${APP_BUNDLE}"
