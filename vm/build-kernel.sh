#!/usr/bin/env bash
# Builds the gaokun3 kernel (vmlinuz.efi) and DTB on the build VM from the
# gaokun-android checkout. Two recipes, chosen by what the checkout has:
#
# prepare (commits with scripts/kernel-prepare.sh, the Linux 7.4 line on):
#   the tree is the gaokun3-dev/linux tag and the config scripts come from the
#   gaokun3-dev/linux-patches commit pinned in scripts/kernel-source.conf.
#   kernel-prepare.sh fetches both, wires BakaSU (scripts/kernel-setup-bakasu.sh)
#   and generates the config from gaokun3_defconfig; the config scripts'
#   assertions must pass. Rust (RUST_VERSION, BINDGEN_VERSION below) is
#   installed for the build: Linux 7.4 has only the Rust binder.
#
# queue (earlier commits), following gaokun-android docs/BUILDING.zh-CN.md:
#   1. mainline stable LINUX_TAG from LINUX_URL, commit checked against LINUX_COMMIT;
#   2. the linux-gaokun-buildbot layer (base-patches/, git am), tree checked
#      against BASE_TREE;
#   3. gaokun-android's patch queue (scripts/kernel-apply-patches.sh) and
#      ReSukiSU at its pin (scripts/kernel-setup-resukisu.sh);
#   4. config = config-base.gz (the /proc/config.gz of a dev build) with
#      GCC_PLUGINS off, then scripts/kernel-config-android.sh, whose
#      assertions must pass.
#
# Both use kernel.org gcc (TOOLCHAIN_URL, with optional TOOLCHAIN_FALLBACK_URL
# or automatic mirrors.edge.kernel.org <-> cdn.kernel.org fallback, checked
# against TOOLCHAIN_SHA256).
#
#   build-kernel.sh <recipe dir> <gaokun-android checkout> <work dir>
#
# The recipe dir is kernel/ of the inputs bundle (recipe.env, base-patches/,
# config-base.gz; the prepare recipe uses only the TOOLCHAIN_* lines). The
# outputs land in the work dir as vmlinuz.efi and gaokun3.dtb; the last lines
# printed are KERNEL_*=value results. Run it in its own process group: the
# caller kills the group when the build fails elsewhere.

set -euo pipefail
R=${1:?recipe dir}; G=${2:?gaokun-android checkout}; K=${3:?work dir}
mkdir -p "$K"
# Absolute paths: several steps run with git -C or cd into the tree.
R=$(cd "$R" && pwd); G=$(cd "$G" && pwd); K=$(cd "$K" && pwd)
# kernel-apply-patches.sh --verify puts a worktree under TMPDIR: keep it on the
# local SSD rather than the boot disk.
export TMPDIR=$K/tmp
mkdir -p "$TMPDIR"

# The versions the Linux 7.4 test kernels were built with (7.4 needs rustc >= 1.85,
# bindgen >= 0.71.1).
RUST_VERSION=1.99.1
BINDGEN_VERSION=0.73.2

if [ -f "$G/scripts/kernel-prepare.sh" ]; then RECIPE=prepare; else RECIPE=queue; fi
echo "recipe: $RECIPE"
val() { sed -n "s/^$1=//p" "$R/recipe.env" | head -n 1; }
LINUX_URL=$(val LINUX_URL); LINUX_TAG=$(val LINUX_TAG); LINUX_COMMIT=$(val LINUX_COMMIT)
BASE_TREE=$(val BASE_TREE)
TC_URL=$(val TOOLCHAIN_URL); TC_SHA=$(val TOOLCHAIN_SHA256); TC_BIN=$(val TOOLCHAIN_BIN)
TC_URLS=("$TC_URL")
TC_FALLBACK=$(val TOOLCHAIN_FALLBACK_URL)
if [ -n "$TC_FALLBACK" ]; then
    TC_URLS+=("$TC_FALLBACK")
elif [[ "$TC_URL" == https://mirrors.edge.kernel.org/* ]]; then
    TC_URLS+=("https://cdn.kernel.org/${TC_URL#https://mirrors.edge.kernel.org/}")
elif [[ "$TC_URL" == https://cdn.kernel.org/* ]]; then
    TC_URLS+=("https://mirrors.edge.kernel.org/${TC_URL#https://cdn.kernel.org/}")
fi
NEED=(TC_URL TC_SHA TC_BIN)
[ "$RECIPE" = queue ] && NEED+=(LINUX_URL LINUX_TAG LINUX_COMMIT BASE_TREE)
for v in "${NEED[@]}"; do
    [ -n "${!v}" ] || { echo "recipe.env lacks $v"; exit 1; }
done

T=$K/linux; O=$K/out
retry() {
    local i
    for i in 1 2 3; do
        "$@" && return 0
        echo "attempt $i failed: $*"; sleep 30
    done
    return 1
}
clone_linux() {
    rm -rf "$T"
    git -c advice.detachedHead=false clone -q --depth 1 --branch "$LINUX_TAG" "$LINUX_URL" "$T"
}

fetch_toolchain() {
    local u
    for u in "${TC_URLS[@]}"; do
        rm -f "$K/toolchain.tar.xz"
        if curl -fsSL --connect-timeout 30 --speed-time 30 --speed-limit 10240 --max-time 600 \
            "$u" -o "$K/toolchain.tar.xz" \
            && echo "$TC_SHA  $K/toolchain.tar.xz" | sha256sum -c --quiet; then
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
export PATH="$K/$TC_BIN:$PATH"
aarch64-linux-gcc --version | head -n 1

KSRC=
mkdir -p "$O"
if [ "$RECIPE" = prepare ]; then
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
else
    echo "== $LINUX_TAG"
    retry clone_linux
    got=$(git -C "$T" rev-parse 'HEAD^{commit}')
    [ "$got" = "$LINUX_COMMIT" ] || { echo "$LINUX_TAG is $got, expected $LINUX_COMMIT"; exit 1; }

    echo "== base patches ($(ls "$R"/base-patches/*.patch | wc -l))"
    git -C "$T" am -q "$R"/base-patches/*.patch
    got=$(git -C "$T" rev-parse 'HEAD^{tree}')
    [ "$got" = "$BASE_TREE" ] || { echo "base tree is $got, expected $BASE_TREE"; exit 1; }

    echo "== gaokun-android patch queue"
    bash "$G/scripts/kernel-apply-patches.sh" "$T" > "$K/apply-patches.log" 2>&1 \
        || { tail -n 30 "$K/apply-patches.log"; exit 1; }
    bash "$G/scripts/kernel-apply-patches.sh" "$T" --verify >> "$K/apply-patches.log" 2>&1 \
        || { tail -n 30 "$K/apply-patches.log"; exit 1; }
    # The active patch list should apply to the base without fuzz; the script falls
    # back to patch --fuzz=3 and only notes it, so surface it here.
    fuzz=$(sed -n 's/.*其中用了 fuzz \([0-9]*\).*/\1/p' "$K/apply-patches.log" | head -n 1)
    echo "patch queue applied, fuzz=${fuzz:-?}"
    if [ "${fuzz:-0}" != 0 ]; then
        echo "WARNING: ${fuzz:-?} patches applied only with fuzz (apply-patches.log):"
        sed -n '/fuzz=3/s/.*[[:space:]]\([^[:space:]]*\.patch\)$/  \1/p' "$K/apply-patches.log" | sort -u
    fi

    echo "== ReSukiSU"
    # The script clones ReSukiSU from GitHub (removing a partial clone first), so a
    # retry is safe.
    retry bash -c 'bash "$1/scripts/kernel-setup-resukisu.sh" "$2" >> "$3/resukisu.log" 2>&1' _ "$G" "$T" "$K" \
        || { tail -n 30 "$K/resukisu.log"; exit 1; }
    git -C "$T/KernelSU" log -1 --format='ReSukiSU %H'

    echo "== config"
    zcat "$R/config-base.gz" > "$O/.config"
    # kernel.org gcc has plugin support; the release toolchain has not.
    "$T/scripts/config" --file "$O/.config" --disable GCC_PLUGINS
    ( cd "$T" && ARCH=arm64 CROSS_COMPILE=aarch64-linux- bash "$G/scripts/kernel-config-android.sh" "$O" ) \
        > "$K/config-android.log" 2>&1 || { tail -n 30 "$K/config-android.log"; exit 1; }
    # Differences from the reference config, apart from toolchain-derived symbols:
    # expected only where kernel-config-android.sh changed since that dev build.
    TOOLCHAIN='CONFIG_(AS_VERSION|LD_VERSION|CC_VERSION_TEXT|CC_CAN_LINK|PAHOLE_VERSION|RUSTC_[A-Z_]+|RUST_IS_AVAILABLE|OPENSSL_SUPPORTS_ML_DSA|GCC_PLUGINS|GCC_VERSION|AS_HAS_[A-Z0-9_]+|CC_HAS_[A-Z0-9_]+|LD_CAN_[A-Z0-9_]+|TOOLS_SUPPORT_[A-Z0-9_]+)='
    diff <(zcat "$R/config-base.gz" | grep -v '^#' | grep . | sort) \
         <(grep -v '^#' "$O/.config" | grep . | sort) \
        | grep -E '^[<>]' | grep -v -E "^[<>] $TOOLCHAIN" > "$K/config-diff.txt" || true
    echo "config differs from config-base.gz in $(wc -l < "$K/config-diff.txt") lines (toolchain symbols aside):"
    cat "$K/config-diff.txt"
    KSRC="$LINUX_TAG + patch queue"
fi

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
# Queue recipe only: differences from config-base.gz, patches applied with fuzz.
echo "KERNEL_CONFIG_DIFF=$([ -f "$K/config-diff.txt" ] && wc -l < "$K/config-diff.txt")"
echo "KERNEL_PATCH_FUZZ=${fuzz:-}"
