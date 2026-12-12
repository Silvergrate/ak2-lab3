#!/usr/bin/env bash
set -Eeuo pipefail

project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$project/logs"
exec > >(tee "$project/logs/setup-ubuntu.log") 2>&1
export LC_ALL=C

cat /etc/os-release
df -h "$HOME" "$project"
sudo apt update

vim_package=vim-gtk
if ! apt-cache show "$vim_package" 2>/dev/null | grep '^Filename:' >/dev/null; then
    vim_package=vim-gtk3
fi
ncurses_package=libncurses5-dev
if ! apt-cache show "$ncurses_package" 2>/dev/null | grep '^Filename:' >/dev/null; then
    ncurses_package=libncurses-dev
fi

sudo apt install -y --no-install-recommends git vim "$vim_package" tree curl ccache \
    make "$ncurses_package" libssl-dev bc bison flex build-essential cpio \
    ca-certificates xz-utils qemu-system-arm ipxe-qemu file python3 kmod

command -v git ccache make cpio qemu-system-arm python3
qemu-system-arm --version
