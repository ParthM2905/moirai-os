#!/bin/bash
set -e

SDK_DIR="/workdir"
VERSIONS_DIR="${SDK_DIR}/moirai-versions"
RELEASE_DIR="${SDK_DIR}/releases"

# All paths below are relative to the SDK root
cd "$SDK_DIR"

# === Key Moirai BSP files tracked per version ===
DTS_FILE="kernel/arch/arm/boot/dts/moirai-arsm-nand.dts"
KDEFCONFIG="kernel/arch/arm/configs/myd_yr3506_nand_bsp_defconfig"
DEV_DEFCONFIG="device/rockchip/myir_yr3506/moirai_arsm_nand_defconfig"
PARAM_FILE="device/rockchip/myir_yr3506/parameter-moirai-nand.txt"
# Company Buildroot layer (BR2_EXTERNAL): defconfig, overlays, packages
MOIRAI_BR_EXT="moirai/buildroot-external"
# Generated per build (not hand-edited): /etc/moirai-release, /etc/motd
OVERLAY_VER="${MOIRAI_BR_EXT}/board/moirai-arsm/version-overlay"

# Buildroot defconfig: RK_BUILDROOT_CFG in output/.config is the literal
# "${RK_BUILDROOT_BASE_CFG}", so read the base name instead.
BR_CFG_NAME=$(grep -hE '^RK_BUILDROOT_BASE_CFG=' output/.config "$DEV_DEFCONFIG" 2>/dev/null | head -n1 | cut -d'"' -f2 || true)
BR_CFG_NAME="${BR_CFG_NAME:-myd_yr3506_nand_br}"
BR_DEFCONFIG="${MOIRAI_BR_EXT}/configs/${BR_CFG_NAME}_defconfig"
[ -f "$BR_DEFCONFIG" ] || BR_DEFCONFIG="buildroot/configs/${BR_CFG_NAME}_defconfig"
BR_OUT="buildroot/output/${BR_CFG_NAME}"

usage() {
    echo "Usage:"
    echo "  ./moirai-bsp.sh build <version> \"<notes>\"   # Save snapshot & compile new version"
    echo "  ./moirai-bsp.sh restore <version>           # Roll back configs to <version> & compile"
    echo "  ./moirai-bsp.sh list                        # List all saved BSP versions"
    echo "  ./moirai-bsp.sh diff <ver1> <ver2>          # Compare configs between two versions"
    exit 1
}

snapshot_files() {
    local TARGET_DIR="$1"
    mkdir -p "$TARGET_DIR"
    for f in "$DTS_FILE" "$KDEFCONFIG" "$DEV_DEFCONFIG" "$PARAM_FILE" "$BR_DEFCONFIG"; do
        if [ -n "$f" ] && [ -f "$f" ]; then
            cp --parents "$f" "$TARGET_DIR/"
        fi
    done
    if [ -d "$MOIRAI_BR_EXT" ]; then
        cp -a --parents "$MOIRAI_BR_EXT" "$TARGET_DIR/"
    fi
}

restore_files() {
    local SRC_DIR="$1"
    # Safety backup of current working files before overwriting
    local BACKUP_DIR="${VERSIONS_DIR}/.last-before-restore"
    rm -rf "$BACKUP_DIR"
    snapshot_files "$BACKUP_DIR"

    # Restore saved files back into the SDK tree
    cp -a "${SRC_DIR}/." "${SDK_DIR}/"
    rm -f "${SDK_DIR}/META.txt"
}

# build.sh can exit 0 even when the kernel/DTS failed; refuse to package a stale boot.img
verify_kernel() {
    local STAMP="$1"
    local DTB="kernel/arch/arm/boot/dts/moirai-arsm-nand.dtb"
    if [ ! "kernel/zboot.img" -nt "$STAMP" ] || [ ! "$DTB" -nt "$STAMP" ]; then
        echo "ERROR: kernel/zboot.img or ${DTB} was not rebuilt - kernel/DTS build failed."
        echo "       See output/sessions/*/10-kernel-build.log"
        exit 1
    fi
    echo "Kernel OK: zboot.img and DTB rebuilt."
}

# Firmware links must point at our files, not MYIR's (only 'build.sh firmware' refreshes them)
verify_firmware() {
    local P
    P="$(readlink -f output/firmware/parameter.txt)"
    if [ "$P" != "$(readlink -f "$PARAM_FILE")" ]; then
        echo "ERROR: output/firmware/parameter.txt -> ${P}, expected ${PARAM_FILE}."
        exit 1
    fi
    echo "Firmware OK: parameter.txt is ${PARAM_FILE}."
}

# build.sh can report success even when Buildroot failed; refuse to package a stale rootfs
verify_rootfs() {
    local STAMP="$1"
    local KREL
    KREL="$(cat kernel/include/config/kernel.release 2>/dev/null || true)"

    if [ ! "${BR_OUT}/images/rootfs.ubi" -nt "$STAMP" ]; then
        echo "ERROR: ${BR_OUT}/images/rootfs.ubi was not rebuilt - Buildroot failed."
        echo "       See the latest log in output/sessions/."
        exit 1
    fi
    if [ -z "$KREL" ] || [ ! -d "${BR_OUT}/target/lib/modules/${KREL}" ]; then
        echo "ERROR: rootfs has no /lib/modules/${KREL} - kernel/module mismatch."
        exit 1
    fi
    if [ "$(ls "${BR_OUT}/target/lib/modules" | wc -l)" -ne 1 ]; then
        echo "ERROR: rootfs has more than one /lib/modules/* directory."
        exit 1
    fi
    echo "Rootfs OK: rebuilt, modules for ${KREL} present."
}

compile_and_package() {
    local VER="$1"
    local SHORT_DATE="$(date -u '+%Y%m%d')"
    mkdir -p "$RELEASE_DIR"

    local STAMP
    STAMP="$(mktemp)"

    # Synchronized Kernel + Rootfs + Update Image build (prevents module mismatch panics)
    ./build.sh kernel
    verify_kernel "$STAMP"
    # Drop modules of previous versions; 91-modules.sh reinstalls the current ones
    rm -rf "${BR_OUT}/target/lib/modules"
    ./build.sh rootfs
    verify_rootfs "$STAMP"
    ./build.sh firmware
    verify_firmware
    ./build.sh updateimg
    rm -f "$STAMP"

    local OUT_NAME="moirai-arsm-nand-${VER}-${SHORT_DATE}.img"
    cp output/update/Image/update.img "${RELEASE_DIR}/${OUT_NAME}"
    (cd "$RELEASE_DIR" && md5sum "${OUT_NAME}" > "${OUT_NAME}.md5")

    echo ""
    echo "SUCCESS: ${RELEASE_DIR}/${OUT_NAME}"
    cat "${RELEASE_DIR}/${OUT_NAME}.md5"
}

CMD="$1"
case "$CMD" in
    build)
        VER="$2"
        NOTES="${3:-No notes provided}"
        [ -z "$VER" ] && usage

        SNAP_DIR="${VERSIONS_DIR}/${VER}"
        if [ -d "$SNAP_DIR" ]; then
            echo "ERROR: Version '${VER}' already exists in ${SNAP_DIR}."
            echo "Use './moirai-bsp.sh restore ${VER}' to rebuild it, or pick a new version."
            exit 1
        fi

        BUILD_DATE="$(date -u '+%Y-%m-%d_%H:%M:%S_UTC')"
        mkdir -p "${OVERLAY_VER}/etc"

        # 1. Stamp /etc/moirai-release and /etc/motd
        cat << EOV > "${OVERLAY_VER}/etc/moirai-release"
PROJECT="Moirai Smart Autorickshaw Meter"
BOARD="MYC-YR3506B-256N256D (SPI-NAND)"
BSP_VERSION="${VER}"
DTS="moirai-arsm-nand"
BUILD_DATE="${BUILD_DATE}"
NOTES="${NOTES}"
EOV
        cat << EOM > "${OVERLAY_VER}/etc/motd"
=============================================
 MOIRAI ARSM BSP ${VER} (${BUILD_DATE})
=============================================
EOM

        # 2. Stamp Kernel LOCALVERSION
        sed -i '/^CONFIG_LOCALVERSION=/d' "$KDEFCONFIG"
        echo "CONFIG_LOCALVERSION=\"-moirai-${VER}\"" >> "$KDEFCONFIG"

        # 3. Save snapshot of all configs before compiling
        snapshot_files "$SNAP_DIR"
        echo "VERSION=${VER} | DATE=${BUILD_DATE} | NOTES=${NOTES}" > "${SNAP_DIR}/META.txt"

        # 4. Compile & package (drop the snapshot on failure so the version can be retried)
        trap 'echo "Build of ${VER} failed - removing snapshot ${SNAP_DIR}"; rm -rf "${SNAP_DIR}"' EXIT
        compile_and_package "$VER"
        trap - EXIT
        ;;

    restore)
        VER="$2"
        [ -z "$VER" ] && usage
        SNAP_DIR="${VERSIONS_DIR}/${VER}"
        if [ ! -d "$SNAP_DIR" ]; then
            echo "ERROR: Version '${VER}' not found in ${VERSIONS_DIR}."
            exit 1
        fi

        echo "Restoring all configs from ${VER} (previous working files backed up to moirai-versions/.last-before-restore)..."
        restore_files "$SNAP_DIR"
        compile_and_package "${VER}-restored"
        ;;

    list)
        if [ ! -d "$VERSIONS_DIR" ]; then
            echo "No saved versions yet."
            exit 0
        fi
        for d in "${VERSIONS_DIR}"/*/; do
            [ -f "${d}META.txt" ] && cat "${d}META.txt"
        done
        ;;

    diff)
        V1="$2"
        V2="$3"
        [ -z "$V1" ] || [ -z "$V2" ] && usage
        diff -ru "${VERSIONS_DIR}/${V1}" "${VERSIONS_DIR}/${V2}" || true
        ;;

    *)
        usage
        ;;
esac
