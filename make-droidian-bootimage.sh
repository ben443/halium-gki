#!/bin/bash
set -xeuo pipefail

BUILD_DIR=workdir
OUT=out

while [ $# -gt 0 ]; do
    case "$1" in
        -b) BUILD_DIR="$2"; shift ;;
        -d) shift ;;
        -o) OUT="$2"; shift ;;
        -c|-k|-m) ;;
        -*) echo "$0: Error: unknown option $1" 1>&2; exit 1 ;;
        *) OUT="$2"; break ;;
    esac
    shift
done

BUILD_DIR="$(realpath "$BUILD_DIR")"
TMPDOWN="$BUILD_DIR/downloads"
OUT="$(realpath "$OUT")"
TMP="$BUILD_DIR/tmp"
mkdir -p "$TMPDOWN" "$OUT" "$TMP/partitions"

set +u
source ./deviceinfo
set -u

: "${deviceinfo_droidian_initramfs_deb_url:?deviceinfo_droidian_initramfs_deb_url must be set}"
: "${deviceinfo_droidian_initramfs_deb_sha256:?deviceinfo_droidian_initramfs_deb_sha256 must be set}"
: "${deviceinfo_bootimg_header_version:?deviceinfo_bootimg_header_version must be set}"
: "${deviceinfo_bootimg_os_version:?deviceinfo_bootimg_os_version must be set}"
: "${deviceinfo_bootimg_os_patch_level:?deviceinfo_bootimg_os_patch_level must be set}"
: "${deviceinfo_bootimg_partition_size:?deviceinfo_bootimg_partition_size must be set}"

INITRD_DEB="$TMPDOWN/droidian-initramfs.deb"
verify_sha256() {
    echo "${deviceinfo_droidian_initramfs_deb_sha256}  ${INITRD_DEB}" | sha256sum -c -
}

if [ ! -f "$INITRD_DEB" ] || ! verify_sha256; then
    echo "Downloading Droidian initramfs package..."
    curl -fsSL --retry 3 --output "$INITRD_DEB" "$deviceinfo_droidian_initramfs_deb_url"
    verify_sha256
else
    echo "Using cached Droidian initramfs package (SHA256 verified): $INITRD_DEB"
fi

BASE_LZ4="$TMPDOWN/droidian-initrd-base.lz4"
BASE_GZ="$TMPDOWN/droidian-initrd-base.gz"
dpkg-deb --fsys-tarfile "$INITRD_DEB" | tar -xOf - \
    ./usr/lib/aarch64-linux-gnu/halium-generic-initramfs/initrd.img-halium-generic.lz4 > "$BASE_LZ4"
dpkg-deb --fsys-tarfile "$INITRD_DEB" | tar -xOf - \
    ./usr/lib/aarch64-linux-gnu/halium-generic-initramfs/initrd.img-halium-generic > "$BASE_GZ"

FINAL_RAMDISK="$TMPDOWN/droidian-boot-ramdisk.lz4"

if [ -n "${deviceinfo_droidian_ramdisk_patch_dir:-}" ]; then
    if [ ! -d "$deviceinfo_droidian_ramdisk_patch_dir" ]; then
        echo "$0: Error: Droidian ramdisk patch directory '$deviceinfo_droidian_ramdisk_patch_dir' not found" 1>&2
        exit 1
    fi
    PATCH_DIR_ABS="$(realpath "$deviceinfo_droidian_ramdisk_patch_dir")"

    OVERLAY_TMP="$(mktemp -d)"
    trap 'rm -rf "$OVERLAY_TMP"' EXIT

    gzip -dc "$BASE_GZ" | (cd "$OVERLAY_TMP" && cpio -id --no-absolute-filenames scripts/halium scripts/panic/telnet)

    for patch in "$PATCH_DIR_ABS"/*.patch; do
        [ -e "$patch" ] || continue
        echo "Applying Droidian initramfs patch: $patch"
        (cd "$OVERLAY_TMP" && git apply "$patch")
    done

    sh -n "$OVERLAY_TMP/scripts/halium"
    sh -n "$OVERLAY_TMP/scripts/panic/telnet"
    chmod 0644 "$OVERLAY_TMP/scripts/halium"
    chmod 0755 "$OVERLAY_TMP/scripts/panic/telnet"

    OVERLAY_LZ4="$TMPDOWN/droidian-ramdisk-overlay.lz4"
    (
        cd "$OVERLAY_TMP"
        fakeroot -- sh -c 'chown 0:0 scripts/halium scripts/panic/telnet && printf "scripts/halium\nscripts/panic/telnet\n" | cpio -o -H newc' \
            | lz4 -l -9 > "$OVERLAY_LZ4"
    )

    cat "$BASE_LZ4" "$OVERLAY_LZ4" > "$FINAL_RAMDISK"
else
    cp -f "$BASE_LZ4" "$FINAL_RAMDISK"
fi

KERNEL_IMG="$TMPDOWN/KERNEL_OBJ/arch/arm64/boot/${deviceinfo_kernel_image_name:-Image}"
MKBOOTIMG="$TMPDOWN/android_system_tools_mkbootimg/mkbootimg.py"
AVBTOOL="$TMPDOWN/avb/avbtool"
BOOT_IMG="$TMP/partitions/boot.img"

rm -f "$BOOT_IMG"
# Do not pass --pagesize for boot image header version 4
python3 "$MKBOOTIMG" \
    --kernel "$KERNEL_IMG" \
    --ramdisk "$FINAL_RAMDISK" \
    --cmdline "${deviceinfo_kernel_cmdline:-}" \
    --header_version "$deviceinfo_bootimg_header_version" \
    --os_version "$deviceinfo_bootimg_os_version" \
    --os_patch_level "$deviceinfo_bootimg_os_patch_level" \
    -o "$BOOT_IMG"

"$AVBTOOL" add_hash_footer \
    --image "$BOOT_IMG" \
    --partition_name boot \
    --partition_size "$deviceinfo_bootimg_partition_size"

ACTUAL_SIZE="$(stat -c '%s' "$BOOT_IMG")"
if [ "$ACTUAL_SIZE" != "$deviceinfo_bootimg_partition_size" ]; then
    echo "$0: Error: boot.img size $ACTUAL_SIZE != expected $deviceinfo_bootimg_partition_size" 1>&2
    exit 1
fi

"$AVBTOOL" info_image --image "$BOOT_IMG"

cp -f "$BOOT_IMG" "$OUT/boot.img"
tar -cf "$OUT/boot.tar" -C "$TMP/partitions" boot.img

if [ -f "$TMPDOWN/KERNEL_OBJ/Module.symvers" ]; then
    cp -f "$TMPDOWN/KERNEL_OBJ/Module.symvers" "$OUT/Module.symvers"
fi

if [ -d "$TMP/system/lib/modules" ] && [ -n "$(find "$TMP/system/lib/modules" -name '*.ko' -print -quit)" ]; then
    tar -cJf "$OUT/modules-${deviceinfo_codename}-droidian.tar.xz" -C "$TMP/system" --owner=root --group=root lib/modules
fi
