#!/bin/sh
# Luros's external build entry: package only through luros_project_build.
set -eu
: "${LUROS_PROJECT_ROOT:?run this through luros_project_build}"
: "${LUROS_PACKAGE_DIR:?}" "${LUROS_BUILD_ID:?}" "${TMPDIR:?}"
: "${LUROS_BOOTSTRAP:?}" "${LUROS_ARCHITECTURE:?}" "${LUROS_CONFIGURATION:?}"
: "${LUROS_PREFIX?}"
cd "${LUROS_PROJECT_ROOT:?}"
case "$LUROS_BOOTSTRAP:$LUROS_ARCHITECTURE:$LUROS_PREFIX" in
    roothide:iphoneos-arm64e:) ;;
    rootless:iphoneos-arm64:/var/jb) ;;
    *) printf '%s\n' 'error: inconsistent bootstrap, architecture or prefix' >&2; exit 64 ;;
esac
case "$LUROS_CONFIGURATION" in debug|release) ;; *) exit 64 ;; esac
if [ "$#" -ne 0 ]; then
    printf '%s\n' 'error: this external entry takes no overrides' >&2
    exit 64
fi
# Keep tool locations relocatable. A workspace uses its prepared environment.
if [ -n "${LUROS_SWIFTC:-}" ]; then
    test -x "${LUROS_SWIFTC:?}"
    LUROS_TOOLCHAIN_BIN="$(dirname "${LUROS_SWIFTC:?}")"
    export LUROS_TOOLCHAIN_BIN
    PATH="${LUROS_TOOLCHAIN_BIN:?}:$PATH"
    export PATH
fi
# External workspaces cannot bind a Luros toolchain. With the C-only CLT
# prepared, select its registered Swift 5.10 sibling on this device.
if [ -z "${LUROS_SWIFTC:-}" ] && ! command -v swiftc >/dev/null 2>&1; then
    : "${LUROS_TOOLCHAIN_BIN:?}"
    case "$LUROS_TOOLCHAIN_BIN" in
        */16a7cb73330e02589ef32bcd/usr/bin)
            sibling="${LUROS_TOOLCHAIN_BIN%/*/*/*}/816a881e78152c102f019c8b/usr/bin"
            if [ -x "$sibling/swiftc" ]; then
                LUROS_TOOLCHAIN_BIN="$sibling"
                PATH="${LUROS_TOOLCHAIN_BIN:?}:$PATH"
                export LUROS_TOOLCHAIN_BIN PATH
            fi ;;
    esac
fi
if ! command -v swiftc >/dev/null 2>&1; then
    printf '%s\n' 'error: the prepared environment needs Swift 5.10 or later' >&2
    exit 69
fi
exec sh Scripts/build-on-device.sh
