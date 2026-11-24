#!/usr/bin/env bash
# Builds the gaokun3 kernel (vmlinuz.efi) and DTB on the build VM, following
# gaokun-android docs/BUILDING.zh-CN.md and the local
# experiments/prebuilts-20261124b/build-kernel.sh:
#   1. mainline stable LINUX_TAG from LINUX_URL, commit checked against LINUX_COMMIT;
#   2. the linux-gaokun-buildbot layer (base-patches/, git am), tree checked
#      against BASE_TREE;
#   3. gaokun-android's patch queue (scripts/kernel-apply-patches.sh) and
#      ReSukiSU at its pin (scripts/kernel-setup-resukisu.sh);
#   4. config = config-base.gz (the /proc/config.gz of a dev build) with
#      GCC_PLUGINS off, then scripts/kernel-config-android.sh, whose
#      assertions must pass;
#   5. kernel.org gcc (TOOLCHAIN_URL, checked against TOOLCHAIN_SHA256).
#
#   build-kernel.sh <recipe dir> <gaokun-android checkout> <work dir>
#
# The recipe dir is kernel/ of the inputs bundle (recipe.env, base-patches/,
# config-base.gz). The outputs land in the work dir as vmlinuz.efi and
# gaokun3.dtb; the last lines printed are KERNEL_*=value results. Run it in
# its own process group: the caller kills the group when the build fails
# elsewhere.

set -euo pipefail
R=${1:?recipe dir}; G=${2:?gaokun-android checkout}; K=${3:?work dir}
mkdir -p "$K"
# Absolute paths: several steps run with git -C or cd into the tree.
R=$(cd "$R" && pwd); G=$(cd "$G" && pwd); K=$(cd "$K" && pwd)
# kernel-apply-patches.sh --verify puts a worktree under TMPDIR: keep it on the
# local SSD rather than the boot disk.
export TMPDIR=$K/tmp
mkdir -p "$TMPDIR"

val() { sed -n "s/^$1=//p" "$R/recipe.env" | head -n 1; }
LINUX_URL=$(val LINUX_URL); LINUX_TAG=$(val LINUX_TAG); LINUX_COMMIT=$(val LINUX_COMMIT)
BASE_TREE=$(val BASE_TREE)
TC_URL=$(val TOOLCHAIN_URL); TC_SHA=$(val TOOLCHAIN_SHA256); TC_BIN=$(val TOOLCHAIN_BIN)
for v in LINUX_URL LINUX_TAG LINUX_COMMIT BASE_TREE TC_URL TC_SHA TC_BIN; do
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

echo "== toolchain"
retry curl -fsSL "$TC_URL" -o "$K/toolchain.tar.xz"
echo "$TC_SHA  $K/toolchain.tar.xz" | sha256sum -c --quiet
tar -xf "$K/toolchain.tar.xz" -C "$K"
export PATH="$K/$TC_BIN:$PATH"
aarch64-linux-gcc --version | head -n 1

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
mkdir -p "$O"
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
echo "KERNEL_CONFIG_DIFF=$(wc -l < "$K/config-diff.txt")"
echo "KERNEL_PATCH_FUZZ=${fuzz:-}"
