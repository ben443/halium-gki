#!/bin/bash
set -xeuo pipefail

[ -d build ] || git clone https://gitlab.com/ubports/community-ports/halium-generic-adaptation-build-tools build

BUILD_DIR=workdir
DEVICE=
OUT_DIR=out

while [ $# -gt 0 ]; do
    case "$1" in
        -b)
            BUILD_DIR="$2"
            shift
            ;;
        -d)
            DEVICE="$2"
            shift
            ;;
        -o)
            OUT_DIR="$2"
            shift
            ;;
        -*)
            echo "$0: Error: unknown option $1" 1>&2
            exit 1
            ;;
        *)
            echo "$0: Error: unexpected argument $1" 1>&2
            exit 1
            ;;
    esac
    shift
done

if [ -n "$DEVICE" ]; then
    if [ ! -f "./deviceinfo-${DEVICE}" ]; then
        echo "$0: Error: no deviceinfo-${DEVICE} in $(pwd)" 1>&2
        exit 1
    fi
    ln -sf "deviceinfo-${DEVICE}" ./deviceinfo
fi

if [ ! -f ./deviceinfo ]; then
    echo "$0: Error: ./deviceinfo not found (pass -d <device> or create symlink)" 1>&2
    exit 1
fi

set +u
source ./deviceinfo
set -u

DEVICE_TARBALL="${OUT_DIR}/device_${deviceinfo_codename}.tar.xz"
if [ ! -f "$DEVICE_TARBALL" ]; then
    echo "$0: Error: device tarball '$DEVICE_TARBALL' not found. Run ./build.sh first." 1>&2
    exit 1
fi

mkdir -p "$OUT_DIR"
OUT_ABS="$(realpath "$OUT_DIR")"
DEVICE_TARBALL_ABS="$(realpath "$DEVICE_TARBALL")"
OTA_DIR="${BUILD_DIR}/ota"

# Clean leftover staging dirs from any previous interrupted run; prepare-fake-ota.sh
# calls `mkdir "$OUTPUT/version"` without -p and `rm -rf "./$OUTPUT/rootfs"`.
rm -rf "${OTA_DIR}/rootfs" "${OTA_DIR}/version"
mkdir -p "$OTA_DIR"

./build/prepare-fake-ota.sh "$DEVICE_TARBALL_ABS" "$OTA_DIR"

# Also clean up in case an absolute -b path prevented prepare-fake-ota.sh's relative rm.
rm -rf "${OTA_DIR}/rootfs" "${OTA_DIR}/version"

build_rootfs_rootless() {
    local ota_abs
    ota_abs="$(realpath "$OTA_DIR")"
    local img_size="${deviceinfo_system_partition_size:-3584M}"
    local sector_size="${deviceinfo_rootfs_image_sector_size:-}"
    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN

    fakeroot -- bash -euo pipefail -c '
        ota_dir="$1"
        tmp_dir="$2"
        out_dir="$3"
        img_size="$4"
        sector_size="$5"

        while read -r cmd arg1 _rest; do
            if [ "$cmd" = "update" ] && [ -n "${arg1:-}" ]; then
                echo "Rootless rootfs: unpacking $arg1"
                xzcat "${ota_dir}/${arg1}" | tar --numeric-owner -xf - -C "$tmp_dir"
            fi
        done < "${ota_dir}/ubuntu_command"

        if [ -e "${tmp_dir}/system/var/lib/lxc/android/system.img" ]; then
            mv "${tmp_dir}/system/var/lib/lxc/android/system.img" \
               "${tmp_dir}/system/var/lib/lxc/android/android-rootfs.img"
        fi

        if [ -d "${tmp_dir}/partitions" ]; then
            shopt -s nullglob
            part_files=("${tmp_dir}/partitions/"*)
            shopt -u nullglob
            if [ ${#part_files[@]} -gt 0 ]; then
                cp -f "${part_files[@]}" "${out_dir}/"
            fi
            rm -rf "${tmp_dir}/partitions"
        fi

        rm -f "${out_dir}/rootfs.img"
        truncate -s "$img_size" "${out_dir}/rootfs.img"

        sector_args=()
        if [ -n "$sector_size" ]; then
            sector_args=(-b "$sector_size")
        fi

        # Omit ^orphan_file here for e2fsprogs 1.46 compatibility (Ubuntu 22.04);
        # strip it afterward with tune2fs if host e2fsprogs 1.47+ enabled it.
        mke2fs -t ext4 -F -O ^metadata_csum "${sector_args[@]}" -d "${tmp_dir}/system" "${out_dir}/rootfs.img"
        if dumpe2fs -h "${out_dir}/rootfs.img" | grep -q "orphan_file"; then
            tune2fs -O "^orphan_file" "${out_dir}/rootfs.img"
        fi
    ' _ "$ota_abs" "$tmp" "$OUT_ABS" "$img_size" "$sector_size"

    img2simg "${OUT_ABS}/rootfs.img" "${OUT_ABS}/system.img"
}

if [ "${ROOTFS_ROOTLESS:-0}" != "1" ] && { [ "$(id -u)" -eq 0 ] || sudo -n losetup -f >/dev/null 2>&1; }; then
    ./build/system-image-from-ota.sh "${OTA_DIR}/ubuntu_command" "$OUT_ABS"
else
    build_rootfs_rootless
fi
