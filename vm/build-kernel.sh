#!/usr/bin/env bash
# Builds the gaokun3 Linux 7.4 kernel (vmlinuz.efi) and DTB on the build VM
# from the gaokun-android checkout using scripts/kernel-prepare.sh.
#
# kernel-prepare.sh fetches the gaokun3-dev/linux tag and gaokun3-dev/linux-patches
# commit pinned in scripts/kernel-source.conf, wires BakaSU
# (scripts/kernel-setup-bakasu.sh), and generates the config from gaokun3_defconfig;
# all config assertions must pass. Rust (RUST_VERSION, BINDGEN_VERSION below) is
# installed for Linux 7.4's Rust binder.
#
#   build-kernel.sh <gaokun-android checkout> <work dir>
#
# The outputs land in the work dir as vmlinuz.efi and gaokun3.dtb; the last lines
# printed are KERNEL_*=value results. Run it in its own process group: the
# caller kills the group when the build fails elsewhere.

set -euo pipefail
G=${1:?gaokun-android checkout}; K=${2:?work dir}
mkdir -p "$K"
# Absolute paths: several steps run with git -C or cd into the tree.
G=$(cd "$G" && pwd); K=$(cd "$K" && pwd)
export TMPDIR=$K/tmp
mkdir -p "$TMPDIR"

# Kernel cross-compiler (kernel.org crosstool gcc 12.2.0 nolibc) and the Rust
# toolchain Linux 7.4's binder requires (rustc >= 1.85, bindgen >= 0.71.1).
TOOLCHAIN_URL=https://mirrors.edge.kernel.org/pub/tools/crosstool/files/bin/x86_64/12.2.0/x86_64-gcc-12.2.0-nolibc-aarch64-linux.tar.xz
TOOLCHAIN_FALLBACK_URL=https://cdn.kernel.org/pub/tools/crosstool/files/bin/x86_64/12.2.0/x86_64-gcc-12.2.0-nolibc-aarch64-linux.tar.xz
TOOLCHAIN_SHA256=0aebb71e8ab23738e21bbceb48ac7f72976b84c9619a9e1309c3eabd44451ba9
TOOLCHAIN_BIN=gcc-12.2.0-nolibc/aarch64-linux/bin
RUST_VERSION=1.99.1
BINDGEN_VERSION=0.73.2

[ -f "$G/scripts/kernel-prepare.sh" ] || { echo "gaokun-android checkout lacks scripts/kernel-prepare.sh"; exit 1; }

T=$K/linux; O=$K/out
retry() {
    local i
    for i in 1 2 3; do
        "$@" && return 0
        echo "attempt $i failed: $*"; sleep 30
    done
    return 1
}

fetch_toolchain() {
    local u
    for u in "$TOOLCHAIN_URL" "$TOOLCHAIN_FALLBACK_URL"; do
        rm -f "$K/toolchain.tar.xz"
        if curl -fsSL --connect-timeout 30 --speed-time 30 --speed-limit 10240 --max-time 600 \
            "$u" -o "$K/toolchain.tar.xz" \
            && echo "$TOOLCHAIN_SHA256  $K/toolchain.tar.xz" | sha256sum -c --quiet; then
            return 0
        fi
        rm -f "$K/toolchain.tar.xz"
        echo "toolchain fetch failed: $u"
    done
    return 1
}

echo "== toolchain"
retry fetch_toolchain
tar -xf "$K/toolchain.tar.xz" -C "$K"
export PATH="$K/$TOOLCHAIN_BIN:$PATH"
aarch64-linux-gcc --version | head -n 1

mkdir -p "$O"
echo "== Rust $RUST_VERSION, bindgen $BINDGEN_VERSION"
export RUSTUP_HOME=$K/rustup CARGO_HOME=$K/cargo
export PATH="$CARGO_HOME/bin:$PATH"
RI=https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init
retry curl -fsSL "$RI" -o "$K/rustup-init"
retry curl -fsSL "$RI.sha256" -o "$K/rustup-init.sha256"
echo "$(cut -d' ' -f1 "$K/rustup-init.sha256")  $K/rustup-init" | sha256sum -c --quiet
chmod 755 "$K/rustup-init"
# rustfmt: bindgen formats the generated bindings with it, as in the local builds.
retry "$K/rustup-init" -y -q --no-modify-path --profile minimal \
    --default-toolchain "$RUST_VERSION" -c rust-src -c rustfmt > "$K/rust.log" 2>&1 \
    || { tail -n 30 "$K/rust.log"; exit 1; }
retry cargo install -q --locked --root "$CARGO_HOME" "bindgen-cli@$BINDGEN_VERSION" >> "$K/rust.log" 2>&1 \
    || { tail -n 30 "$K/rust.log"; exit 1; }
rustc --version
bindgen --version

KSRC=$(sed -n 's/^LINUX_TREE_TAG=//p' "$G/scripts/kernel-source.conf" | tr -d '"')
echo "== $KSRC"
# kernel-prepare.sh fetches into an empty directory only: start over on a retry.
prepare_tree() {
    rm -rf "$T"
    CROSS_COMPILE=aarch64-linux- bash "$G/scripts/kernel-prepare.sh" "$T" >> "$K/prepare.log" 2>&1
}
retry prepare_tree || { tail -n 30 "$K/prepare.log"; exit 1; }
echo "tree $(git -C "$T" rev-parse HEAD), linux-patches $(git -C "$T/.linux-patches" rev-parse HEAD)"
KSRC="$KSRC ($(git -C "$T" rev-parse --short=12 HEAD))"
git -C "$T/KernelSU" log -1 --format='BakaSU %H'
make -s -C "$T" O="$O" ARCH=arm64 CROSS_COMPILE=aarch64-linux- rustavailable > "$K/rustavailable.log" 2>&1 \
    || { cat "$K/rustavailable.log"; exit 1; }

echo "== config"
# The tree is in place: this run only checks it and generates the config.
CROSS_COMPILE=aarch64-linux- bash "$G/scripts/kernel-prepare.sh" "$T" "$O" > "$K/config-android.log" 2>&1 \
    || { tail -n 30 "$K/config-android.log"; exit 1; }
echo "config generated from gaokun3_defconfig, assertions passed"

echo "== build"
KBUILD_BUILD_USER=gk3cloud KBUILD_BUILD_HOST=gce \
    make -C "$T" O="$O" ARCH=arm64 CROSS_COMPILE=aarch64-linux- LOCALVERSION=+ \
        -j"$(nproc)" vmlinuz.efi qcom/sc8280xp-huawei-gaokun3.dtb > "$K/make.log" 2>&1 \
    || { grep -n ' error\|Error [0-9]' "$K/make.log" | head -n 20; exit 1; }
echo "compiler warnings: $(grep -c 'warning:' "$K/make.log" || true)"
cp "$O/arch/arm64/boot/vmlinuz.efi" "$K/vmlinuz.efi"
cp "$O/arch/arm64/boot/dts/qcom/sc8280xp-huawei-gaokun3.dtb" "$K/gaokun3.dtb"
cp "$O/.config" "$K/kernel-config.txt"

echo "KERNEL_RELEASE=$(cat "$O/include/config/kernel.release")"
echo "KERNEL_VMLINUZ_SHA256=$(sha256sum "$K/vmlinuz.efi" | cut -d' ' -f1)"
echo "KERNEL_DTB_SHA256=$(sha256sum "$K/gaokun3.dtb" | cut -d' ' -f1)"
echo "KERNEL_SOURCE=$KSRC"
