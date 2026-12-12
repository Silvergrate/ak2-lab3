#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

output_dir=${1:-/mnt/lab3}
work_dir=${LAB3_WORK_DIR:-"$HOME/.cache/ak2-lab3"}
jobs=${LAB3_JOBS:-4}

die() {
    printf 'Lab 3: %s\n' "$*" >&2
    exit 1
}

[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] ||
    die 'Run this script in the x86-64 Linux build VM.'
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die 'LAB3_JOBS must be a positive integer.'
for command in git curl make gcc ccache xz tar cpio gzip flock sha256sum; do
    command -v "$command" >/dev/null || die "Missing required tool: $command"
done

mkdir -p "$output_dir" "$work_dir"
output_dir=$(cd "$output_dir" && pwd -P)
work_dir=$(cd "$work_dir" && pwd -P)
downloads="$output_dir/downloads"
artifacts="$output_dir/artifacts"
logs="$output_dir/logs"
sources="$output_dir/sources"
repos="$work_dir/repos"
toolchains="$work_dir/toolchains"
state="$work_dir/state"
mkdir -p "$downloads" "$artifacts" "$logs" "$repos" "$toolchains" "$state"

exec 9>"$work_dir/build.lock"
flock -n 9 || die "Another build is using $work_dir."
exec > >(tee -a "$logs/build.log") 2>&1
trap 'printf "Lab 3: build failed at line %s (status %s).\n" "$LINENO" "$?" >&2' ERR
printf '\n===== Lab 3 build %s =====\n' "$(date -Is)"

download() {
    local destination=$1
    local check=$2
    local url
    local -a resume
    shift 2
    if [[ -s $destination ]] && "$check" "$destination"; then
        return
    fi
    for url in "$@"; do
        if [[ -s $destination ]] && "$check" "$destination"; then
            return
        fi
        printf 'Downloading %s\n' "$url"
        resume=()
        if [[ $url == https://armkeil.blob.core.windows.net/* && -s $destination.part ]]; then
            resume=(--continue-at -)
        fi
        if curl --location --fail --silent --show-error --connect-timeout 20 \
            --speed-limit 1024 --speed-time 20 --max-time 300 \
            --retry 1 "${resume[@]}" --output "$destination.part" "$url" &&
            "$check" "$destination.part"; then
            mv -f -- "$destination.part" "$destination"
            return
        fi
    done
    die "Could not download a valid copy of ${destination##*/}."
}

valid_xz() {
    xz -t -- "$1"
}

valid_mbox() {
    grep -a -m 1 '^From ' "$1" >/dev/null &&
        grep -a -m 1 '^diff --git ' "$1" >/dev/null
}

install_toolchain() {
    local tuple=$1
    local release="gcc-arm-8.3-2019.03-x86_64-$tuple"
    local archive="$release.tar.xz"
    local vendor='https://developer.arm.com/-/media/Files/downloads/gnu-a/8.3-2019.03/binrel'
    local query stage
    local -a mirrors
    if [[ -x "$toolchains/$release/bin/$tuple-gcc" && -s "$downloads/$archive" ]]; then
        return
    fi
    if [[ $tuple == arm-eabi ]]; then
        query='revision=402e6a13-cb73-48dc-8218-ad75d6be0e01&la=en&hash=D665067126F18E366570F5B4FCCB3882DF2E7BF8'
        mirrors=("https://k-space.ee.armbian.com/dl/_toolchain/$archive")
    else
        query='revision=e09a1c45-0ed3-4a8e-b06b-db3978fd8d56&la=en&hash=93ED4444B8B3A812B893373B490B90BBB28FD2E3'
        mirrors=(
            "https://storage.googleapis.com/mirror.tensorflow.org/developer.arm.com/media/Files/downloads/gnu-a/8.3-2019.03/binrel/$archive"
            "https://k-space.ee.armbian.com/dl/_toolchain/$archive"
        )
    fi
    download "$downloads/$archive" valid_xz \
        "https://armkeil.blob.core.windows.net/developer/Files/downloads/gnu-a/8.3-2019.03/binrel/$archive" \
        "$vendor/$archive?$query" "$vendor/$archive" "${mirrors[@]}"
    if [[ -x "$toolchains/$release/bin/$tuple-gcc" ]]; then
        return
    fi
    stage=$(mktemp -d "$toolchains/.$release.XXXXXX")
    tar -xf "$downloads/$archive" -C "$stage"
    [[ -x "$stage/$release/bin/$tuple-gcc" ]] ||
        die "The toolchain archive did not contain $tuple-gcc."
    mv -- "$stage/$release" "$toolchains/"
    rmdir "$stage"
}

clone_release() {
    local repository=$1
    local release=$2
    local url stage
    shift 2
    if [[ -d "$repos/$repository/.git" ]]; then
        git -C "$repos/$repository" rev-parse --verify "$release^{commit}" >/dev/null
        return
    fi
    [[ ! -e "$repos/$repository" ]] || die "Unexpected directory at $repos/$repository."
    for url in "$@"; do
        stage=$(mktemp -d "$repos/.$repository.XXXXXX")
        printf 'Cloning %s (%s)\n' "$url" "$release"
        if timeout 180 git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=30 clone \
            --depth 1 --single-branch --branch "$release" "$url" "$stage"; then
            mv -- "$stage" "$repos/$repository"
            return
        fi
    done
    die "Could not obtain $repository at $release."
}

publish() {
    local source=$1
    local destination=$2
    [[ -s $source ]] || die "Expected output was empty or missing: $source"
    cp -- "$source" "$destination.part"
    mv -f -- "$destination.part" "$destination"
}

write_stamp() {
    printf '%s\n' "$2" > "$1.part"
    mv -f -- "$1.part" "$1"
}

stamp_matches() {
    [[ -f $1 && $(<"$1") == "$2" ]]
}

clone_release u-boot v2019.07 \
    https://gitlab.denx.de/u-boot/u-boot.git https://github.com/u-boot/u-boot.git &
uboot_fetch=$!
clone_release linux-stable linux-4.19.y \
    https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux-stable.git \
    https://github.com/gregkh/linux.git &
kernel_fetch=$!
clone_release busybox 1_31_stable \
    https://git.busybox.net/busybox https://github.com/mirror/busybox.git &
busybox_fetch=$!
for fetch in "$uboot_fetch" "$kernel_fetch" "$busybox_fetch"; do
    wait "$fetch" || die 'A source repository could not be fetched.'
done

install_toolchain arm-eabi
install_toolchain arm-linux-gnueabihf
baremetal="$toolchains/gcc-arm-8.3-2019.03-x86_64-arm-eabi/bin"
linux_toolchain="$toolchains/gcc-arm-8.3-2019.03-x86_64-arm-linux-gnueabihf/bin"
original_path=$PATH
export CCACHE_DIR="$work_dir/ccache"
ccache -M 5G
ccache -s

uboot="$repos/u-boot"
kernel="$repos/linux-stable"
busybox="$repos/busybox"
rootfs="$busybox/_install"

patch="$downloads/u-boot-patchwork-130450.mbox"
download "$patch" valid_mbox https://patchwork.ozlabs.org/series/130450/mbox/
uboot_base=$(git -C "$uboot" rev-parse 'v2019.07^{commit}')
patch_checksum=$(sha256sum "$patch")
patch_checksum=${patch_checksum%% *}
uboot_commit=$(git -C "$uboot" rev-parse HEAD)
if ! stamp_matches "$state/u-boot-patch" "$patch_checksum $uboot_commit"; then
    if [[ -d "$uboot/.git/rebase-apply" ]]; then
        git -C "$uboot" am --abort
        uboot_commit=$(git -C "$uboot" rev-parse HEAD)
    fi
    [[ $uboot_commit == "$uboot_base" ]] ||
        die 'U-Boot has a different checkout. The required patch state cannot be verified.'
    printf 'Applying U-Boot patch series 130450\n'
    if ! git -C "$uboot" -c user.name='Lab 3 Build' -c user.email='lab3@localhost' am "$patch"; then
        if [[ -d "$uboot/.git/rebase-apply" ]]; then
            git -C "$uboot" am --abort
        fi
        die 'The required U-Boot patch series did not apply.'
    fi
    uboot_commit=$(git -C "$uboot" rev-parse HEAD)
    write_stamp "$state/u-boot-patch" "$patch_checksum $uboot_commit"
fi

kernel_commit=$(git -C "$kernel" rev-parse 'linux-4.19.y^{commit}')
busybox_commit=$(git -C "$busybox" rev-parse '1_31_stable^{commit}')
[[ $(git -C "$kernel" rev-parse HEAD) == "$kernel_commit" ]] ||
    die 'The Linux checkout does not match linux-4.19.y.'
[[ $(git -C "$busybox" rev-parse HEAD) == "$busybox_commit" ]] ||
    die 'The BusyBox checkout does not match 1_31_stable.'
{
    printf 'U-Boot: v2019.07 (%s), with patch series 130450 (%s)\n' "$uboot_base" "$uboot_commit"
    printf 'Linux: linux-4.19.y (%s)\n' "$kernel_commit"
    printf 'BusyBox: 1_31_stable (%s)\n' "$busybox_commit"
    "$baremetal/arm-eabi-gcc" --version
    "$linux_toolchain/arm-linux-gnueabihf-gcc" --version
} > "$state/versions.txt"
publish "$state/versions.txt" "$output_dir/versions.txt"

export ARCH=arm
export PATH="$baremetal:$original_path"
export CROSS_COMPILE='ccache arm-eabi-'

printf '\n===== U-Boot =====\n'
if [[ ! -s "$uboot/.config" ]] || ! stamp_matches "$state/u-boot-config" "$uboot_commit"; then
    make -C "$uboot" am335x_boneblack_defconfig
    write_stamp "$state/u-boot-config" "$uboot_commit"
fi
if [[ -f "$state/u-boot-host-fcommon" ]]; then
    make -C "$uboot" -j"$jobs" HOSTCC='gcc -fcommon'
elif ! make -C "$uboot" -j"$jobs" 2>&1 | tee "$logs/u-boot-make.log"; then
    if grep -q 'yylloc' "$logs/u-boot-make.log"; then
        printf 'Retrying U-Boot with -fcommon for the host DTC linker.\n'
        make -C "$uboot" -j"$jobs" HOSTCC='gcc -fcommon'
        touch "$state/u-boot-host-fcommon"
    else
        die 'U-Boot compilation failed.'
    fi
fi
publish "$uboot/MLO" "$artifacts/MLO"
publish "$uboot/u-boot.img" "$artifacts/u-boot.img"

printf '\n===== Linux =====\n'
mkdir -p "$kernel/fragments"
cat > "$state/bbb.cfg" <<'EOF'
# Use multi_v7_defconfig as a base for merge_config.sh
# --- USB ---
# Enable USB on BBB (AM335x)
CONFIG_USB_ANNOUNCE_NEW_DEVICES=y
CONFIG_USB_EHCI_ROOT_HUB_TT=y
CONFIG_AM335X_PHY_USB=y
CONFIG_USB_MUSB_TUSB6010=y
CONFIG_USB_MUSB_OMAP2PLUS=y
CONFIG_USB_MUSB_HDRC=y
CONFIG_USB_MUSB_DSPS=y
CONFIG_USB_MUSB_AM35X=y
CONFIG_USB_CONFIGFS=y
CONFIG_NOP_USB_XCEIV=y
# For USB keyboard and mouse
CONFIG_USB_HID=y
CONFIG_USB_HIDDEV=y
# For PL2303, FTDI, etc
CONFIG_USB_SERIAL=y
CONFIG_USB_SERIAL_PL2303=y
CONFIG_USB_SERIAL_GENERIC=y
CONFIG_USB_SERIAL_SIMPLE=y
CONFIG_USB_SERIAL_FTDI_SIO=y
# For USB mass storage devices (like flash USB stick)
CONFIG_USB_ULPI=y
CONFIG_USB_ULPI_BUS=y
# --- Networking ---
CONFIG_BRIDGE=y
# --- Device Tree Overlays (.dtbo support) ---
CONFIG_OF_OVERLAY=y
EOF
cp -- "$state/bbb.cfg" "$kernel/fragments/bbb.cfg"
publish "$state/bbb.cfg" "$artifacts/bbb.cfg"
fragment_checksum=$(sha256sum "$state/bbb.cfg")
kernel_config_key="$kernel_commit ${fragment_checksum%% *}"
if [[ ! -s "$kernel/.config" ]] || ! stamp_matches "$state/linux-config" "$kernel_config_key"; then
    (
        cd "$kernel"
        ./scripts/kconfig/merge_config.sh arch/arm/configs/multi_v7_defconfig fragments/bbb.cfg
    )
    write_stamp "$state/linux-config" "$kernel_config_key"
fi
make -C "$kernel" -j"$jobs" zImage modules am335x-boneblack.dtb
publish "$kernel/arch/arm/boot/zImage" "$artifacts/zImage"
publish "$kernel/arch/arm/boot/dts/am335x-boneblack.dtb" "$artifacts/am335x-boneblack.dtb"
publish "$kernel/System.map" "$artifacts/System.map"
publish "$kernel/.config" "$artifacts/config"

printf '\n===== BusyBox and root filesystem =====\n'
export PATH="$linux_toolchain:$original_path"
export CROSS_COMPILE='ccache arm-linux-gnueabihf-'
if [[ ! -s "$busybox/.config" ]] || ! stamp_matches "$state/busybox-config" "$busybox_commit"; then
    make -C "$busybox" defconfig
    write_stamp "$state/busybox-config" "$busybox_commit"
fi
make -C "$busybox" -j"$jobs"
make -C "$busybox" install
mkdir -p "$rootfs"/{boot,dev,etc/init.d,lib,proc,root,sys/kernel/debug,tmp}
cat > "$rootfs/etc/init.d/rcS" <<'EOF'
#!/bin/sh
mount -t sysfs none /sys
mount -t proc none /proc
mount -t debugfs none /sys/kernel/debug
echo /sbin/mdev > /proc/sys/kernel/hotplug
mdev -s
EOF
chmod +x "$rootfs/etc/init.d/rcS"
ln -sfn bin/busybox "$rootfs/init"
cp -- "$kernel/arch/arm/boot/zImage" "$kernel/arch/arm/boot/dts/am335x-boneblack.dtb" \
    "$kernel/System.map" "$rootfs/boot/"
cp -- "$kernel/.config" "$rootfs/boot/config"

PATH="$baremetal:$original_path" CROSS_COMPILE='ccache arm-eabi-' \
    make -C "$kernel" INSTALL_MOD_PATH="$rootfs" modules_install
arm-linux-gnueabihf-readelf -d "$rootfs/bin/busybox" | grep NEEDED
lib_dir=$(arm-linux-gnueabihf-gcc -print-sysroot)/lib
cp -a -- "$lib_dir"/*.so* "$rootfs/lib/"
cat > "$rootfs/etc/mdev.conf" <<'EOF'
$MODALIAS=.* root:root 660 @modprobe "$MODALIAS"
EOF
printf '%s\n' 'root:x:0:' > "$rootfs/etc/group"
printf '%s\n' 'root:x:0:0:root:/root:/bin/sh' > "$rootfs/etc/passwd"
printf '%s\n' 'root::10933:0:99999:7:::' > "$rootfs/etc/shadow"
printf '%s\n' 'nameserver 8.8.8.8' > "$rootfs/etc/resolv.conf"
chmod 600 "$rootfs/etc/shadow"

(
    cd "$rootfs"
    find . | LC_ALL=C sort | cpio -o -H newc --owner=0:0 | gzip > "$state/rootfs.cpio.gz.part"
)
gzip -t "$state/rootfs.cpio.gz.part"
mv -f -- "$state/rootfs.cpio.gz.part" "$state/rootfs.cpio.gz"
publish "$rootfs/bin/busybox" "$artifacts/busybox"
publish "$state/rootfs.cpio.gz" "$artifacts/rootfs.cpio.gz"

if [[ ${LAB3_ARCHIVE_SOURCES:-1} == 1 ]]; then
    printf '\n===== Source snapshots =====\n'
    mkdir -p "$sources"
    for repository in u-boot linux-stable busybox; do
        commit=$(git -C "$repos/$repository" rev-parse HEAD)
        archive="$sources/$repository-$commit.tar.gz"
        if [[ ! -s $archive ]]; then
            git -C "$repos/$repository" archive --format=tar --prefix="$repository/" "$commit" |
                gzip > "$archive.part"
            gzip -t "$archive.part"
            mv -f -- "$archive.part" "$archive"
        fi
    done
fi

(
    cd "$artifacts"
    sha256sum MLO u-boot.img zImage am335x-boneblack.dtb System.map config bbb.cfg \
        busybox rootfs.cpio.gz > SHA256SUMS.part
    mv -f -- SHA256SUMS.part SHA256SUMS
    sha256sum -c SHA256SUMS
)
ccache -s
printf 'Build complete. Artifacts are in %s\n' "$artifacts"
