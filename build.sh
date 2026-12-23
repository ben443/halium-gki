#!/bin/bash
set -xe

[ -d build ] || git clone https://gitlab.com/ubports/community-ports/halium-generic-adaptation-build-tools build

BUILD_DIR=workdir
OUT_DIR=out
DEVICE=
ONLY_CLONE=
BUILD_ROOTFS=
PASS_ARGS=()

# Parse relevant flags and build filtered args to forward to build/build.sh and make-bootimages.sh
args=("$@")
i=0
while [ $i -lt ${#args[@]} ]; do
    case "${args[$i]}" in
        -b)
            i=$((i + 1))
            BUILD_DIR="${args[$i]}"
            PASS_ARGS+=(-b "${args[$i]}")
            ;;
        -d)
            i=$((i + 1))
            DEVICE="${args[$i]}"
            PASS_ARGS+=(-d "${args[$i]}")
            ;;
        -c)
            ONLY_CLONE="true"
            PASS_ARGS+=(-c)
            ;;
        -o)
            i=$((i + 1))
            OUT_DIR="${args[$i]}"
            PASS_ARGS+=(-o "${args[$i]}")
            ;;
        -r|--rootfs)
            BUILD_ROOTFS="true"
            ;;
        *)
            PASS_ARGS+=("${args[$i]}")
            ;;
    esac
    i=$((i + 1))
done

if [ -n "$DEVICE" ]; then
    if [ ! -f "./deviceinfo-${DEVICE}" ]; then
        echo "$0: Error: no deviceinfo-${DEVICE} in $(pwd)" 1>&2
        exit 1
    fi
    ln -sf "deviceinfo-${DEVICE}" ./deviceinfo
fi

source ./deviceinfo

if [ -n "${deviceinfo_kernel_patch_dir:-}" ] || [ -n "${deviceinfo_kernel_config_fragment:-}" ]; then
    ./build/build.sh "${PASS_ARGS[@]}" -c

    KERNEL_DIR="$(realpath "$BUILD_DIR")/downloads/$(basename "${deviceinfo_kernel_source}")"
    KERNEL_DIR="${KERNEL_DIR%.git}"

    if [ -n "${deviceinfo_kernel_patch_dir:-}" ]; then
        if [ ! -d "$deviceinfo_kernel_patch_dir" ]; then
            echo "$0: Error: patch directory '$deviceinfo_kernel_patch_dir' not found" 1>&2
            exit 1
        fi
        patch_stamp="$KERNEL_DIR/.halium-patches-sha256"
        patch_hash="$(sha256sum "$deviceinfo_kernel_patch_dir"/*.patch | sha256sum | awk '{print $1}')"
        if [ -f "$patch_stamp" ] && [ "$(cat "$patch_stamp")" = "$patch_hash" ]; then
            echo "Skipping already-applied patch series: $deviceinfo_kernel_patch_dir"
        else
            for patch in "$deviceinfo_kernel_patch_dir"/*.patch; do
                [ -e "$patch" ] || continue
                patch_abs="$(realpath "$patch")"
                if git -C "$KERNEL_DIR" apply --reverse --check "$patch_abs" 2>/dev/null; then
                    echo "Skipping already-applied patch: $patch"
                else
                    echo "Applying patch: $patch"
                    git -C "$KERNEL_DIR" apply "$patch_abs"
                fi
            done
            echo "$patch_hash" > "$patch_stamp"
        fi
    fi

    if [ -n "${deviceinfo_kernel_config_fragment:-}" ]; then
        if [ ! -f "$deviceinfo_kernel_config_fragment" ]; then
            echo "$0: Error: config fragment '$deviceinfo_kernel_config_fragment' not found" 1>&2
            exit 1
        fi
        cp -f "$deviceinfo_kernel_config_fragment" "$KERNEL_DIR/arch/arm64/configs/$(basename "$deviceinfo_kernel_config_fragment")"
    fi
fi

if [ "$ONLY_CLONE" = "true" ]; then
    exit 0
fi

if [ "${deviceinfo_droidian_boot:-}" = "true" ]; then
    if [ "$BUILD_ROOTFS" = "true" ]; then
        echo "$0: Error: --rootfs is only supported for Ubuntu Touch targets; Droidian uses its own api32 rootfs zip." 1>&2
        exit 1
    fi
    ./build/build.sh "${PASS_ARGS[@]}" -k
    ./make-droidian-bootimage.sh "${PASS_ARGS[@]}"
else
    ./build/build.sh "${PASS_ARGS[@]}"
    ./make-bootimages.sh "${PASS_ARGS[@]}"

    if [ "$BUILD_ROOTFS" = "true" ]; then
        ./make-rootfs.sh -b "$BUILD_DIR" -o "$OUT_DIR"
    fi
fi
