#!/usr/bin/env bash
# Builds crDroid for gaokun3 on a throwaway GCE VM, uploads the artifacts to
# a GitHub release and deletes this VM on exit.
#
# Started by cloud-init as the transient systemd unit gk3-build (see start_vm
# in gk3cloud). All parameters come from instance metadata:
#   gk3-commit     gaokun-android commit to build (full SHA)
#   gk3-bundle     gs:// URL of a git bundle that contains gk3-commit
#   gk3-cache      gs:// bucket for the .repo cache and the ccache
#   gk3-logs       gs:// bucket for logs and result.json
#   gk3-gh-release API URL of the (draft) GitHub release that takes the artifacts
#   gk3-gh-token   GitHub token that may upload to it: the token of the workflow
#                  run that started this VM, valid only while that run lasts
#   gk3-flags      space-separated: keep-on-fail spot no-ccache
#   gk3-version    optional GK3_VERSION (ro.vendor.gaokun3.version)
#
# The recipe follows gaokun-android docs/BUILDING.zh-CN.md (the standard 7.4
# layout): the kernel and DTB are built here from the same gaokun-android commit
# (build-kernel.sh -> scripts/kernel-prepare.sh) in parallel with repo sync,
# placed into prebuilt-boot/, and then vendor/gaokun3-patches/scripts/prepare-tree.sh
# checks the pinned repositories, the kernel, XML files, and fetches gk3boot,
# fcitx5, CatShare, denoise blobs and applies the AOSP/crDroid patch queue.
# Output is plain ASCII (apart from prepare-tree.sh).

set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
export HOME=/root LANG=C.UTF-8 LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive

LOG=/var/log/gk3-build.log
exec > >(tee -a "$LOG") 2>&1

MD=http://metadata.google.internal/computeMetadata/v1
md()   { curl -sf -H 'Metadata-Flavor: Google' "$MD/$1"; }
attr() { md "instance/attributes/$1" || true; }

NAME=$(md instance/name)
ZONE=$(md instance/zone); ZONE=${ZONE##*/}
MACHINE=$(md instance/machine-type); MACHINE=${MACHINE##*/}
COMMIT=$(attr gk3-commit)
BUNDLE=$(attr gk3-bundle)
CACHE=$(attr gk3-cache)
LOGS="$(attr gk3-logs)/$NAME"
GH_RELEASE=$(attr gk3-gh-release)
FLAGS=" $(attr gk3-flags) "
GK3_VER=$(attr gk3-version)
has() { [[ $FLAGS == *" $1 "* ]]; }

W=/build                       # local SSD (RAID0)
SRC=$W/src                     # crDroid tree
G=$W/gaokun-android            # checkout of $COMMIT
ART=$W/artifacts
OUT=$SRC/out/target/product/gaokun3
REPO_CACHE=$CACHE/repo               # sharded .repo cache, see repo-cache.sh
CACHE_MAX_AGE=$((7 * 86400))   # refresh the .repo cache when older than this
STATE=/var/log/gk3             # small state files; survives a failed mount
# ccache for C/C++. With USE_CCACHE and CCACHE_EXEC set, build/make/core/ccache.mk
# wraps the compilers and sets compiler_check=content and the sloppiness a
# fresh checkout needs. The cache travels between builds as one plain tar;
# ccache compresses its entries itself.
CCACHE_OBJ=$CACHE/ccache/ccache.tar
CCD=$W/ccache
CCACHE_SIZE=20G   # one full build is about 10 GB
USE_CC=1; has no-ccache && USE_CC=0

STAGE=boot; STAGE_T=$(date +%s); TIMES=()
STATUS=failed; RC=1; DONE=0; CACHE_HIT=0; CACHE_PID=; PUSH_PID=
CC_SRC=empty; CC_RESTORE_PID=; CC_PID=; CC_T0=   # CC_SRC: empty restoring restored failed
KMODE=; KERNEL_PID=; K_REL=; K_SRC=; K_VSHA=; K_DSHA=   # KMODE: building built failed
GMODE=; G_VER=; G_ESHA=; G_S1SHA=   # gk3boot (always pinned release via prepare-tree.sh)
BUILD_UTC=; SPL=
mkdir -p "$STATE"

die() { echo "FATAL [$STAGE]: $*"; exit 1; }

stage() {
    local now; now=$(date +%s)
    TIMES+=("$STAGE $((now - STAGE_T))")
    STAGE=$1; STAGE_T=$now
    echo "=== $(date -u +%FT%TZ) stage: $1"
}

write_result() {
    printf '%s\n' "${TIMES[@]}" > "$STATE/timings.txt"
    GK3_NAME=$NAME GK3_ZONE=$ZONE GK3_MACHINE=$MACHINE GK3_COMMIT=$COMMIT \
    GK3_FLAGS=$FLAGS GK3_STATUS=$STATUS GK3_RC=$RC GK3_FAILED_STAGE=$1 \
    GK3_CACHE_HIT=$CACHE_HIT GK3_BUILD_UTC=$BUILD_UTC GK3_SPL=$SPL GK3_RELEASE=$GH_RELEASE \
    GK3_CCACHE=$USE_CC GK3_CC_SRC=$CC_SRC GK3_KMODE=$KMODE GK3_K_REL=$K_REL GK3_K_SRC=$K_SRC \
    GK3_K_VSHA=$K_VSHA GK3_K_DSHA=$K_DSHA \
    GK3_GMODE=$GMODE GK3_G_VER=$G_VER GK3_G_ESHA=$G_ESHA GK3_G_S1SHA=$G_S1SHA \
    GK3_STATE=$STATE python3 -I - > "$STATE/result.json" <<'PY'
import json, os
e = os.environ
st = e["GK3_STATE"]
timings = []
with open(os.path.join(st, "timings.txt")) as f:
    for line in f:
        if line.strip():
            name, secs = line.rsplit(None, 1)
            timings.append([name, int(secs)])
files = []
p = os.path.join(st, "files.json")
if os.path.exists(p):
    with open(p) as f:
        files = json.load(f)
cc = {"enabled": e["GK3_CCACHE"] == "1", "source": e["GK3_CC_SRC"]}
p = os.path.join(st, "ccache-stats.tsv")
if os.path.exists(p):
    s = {}
    with open(p) as f:
        for line in f:
            k, _, v = line.rstrip("\n").partition("\t")
            if v.isdigit():
                s[k] = int(v)
    hits = s.get("direct_cache_hit", 0) + s.get("preprocessed_cache_hit", 0)
    miss = s.get("cache_miss", 0)
    cc.update(hits=hits, misses=miss,
              hit_rate=round(hits / (hits + miss), 4) if hits + miss else None,
              size_gib=round(s.get("cache_size_kibibyte", 0) / 2**20, 2),
              files=s.get("files_in_cache", 0))
kern = {"source": e["GK3_KMODE"] or None, "release": e["GK3_K_REL"] or None,
        "tree": e["GK3_K_SRC"] or None,
        "vmlinuz_sha256": e["GK3_K_VSHA"] or None, "dtb_sha256": e["GK3_K_DSHA"] or None}
gk3b = {"source": e["GK3_GMODE"] or None, "version": e["GK3_G_VER"] or None,
        "efi_sha256": e["GK3_G_ESHA"] or None, "stage1_sha256": e["GK3_G_S1SHA"] or None}
print(json.dumps({
    "name": e["GK3_NAME"], "zone": e["GK3_ZONE"], "machine": e["GK3_MACHINE"],
    "commit": e["GK3_COMMIT"], "flags": e["GK3_FLAGS"].split(),
    "status": e["GK3_STATUS"], "rc": int(e["GK3_RC"]),
    "failed_stage": e["GK3_FAILED_STAGE"] if e["GK3_STATUS"] != "ok" else None,
    "repo_cache_hit": e["GK3_CACHE_HIT"] == "1",
    "build_utc": e["GK3_BUILD_UTC"] or None, "security_patch": e["GK3_SPL"] or None,
    "release": e["GK3_RELEASE"] or None,
    "ccache": cc, "kernel": kern, "gk3boot": gk3b,
    "timings": timings, "files": files,
}, indent=1))
PY
}

finish() {
    RC=$?
    set +e
    local failed=$STAGE
    stage finish
    # Only a run that reached the last line is "ok". A SIGTERM (max-run-duration,
    # gk3cloud kill) can reach this trap with $? == 0.
    [ "$RC" -eq 0 ] && [ "$DONE" = 1 ] && STATUS=ok
    [ "$STATUS" != ok ] && [ "$RC" -eq 0 ] && RC=143
    # A Spot preemption also stops this unit; the shutdown script reports it.
    if [ "$(md instance/preempted)" = TRUE ]; then
        echo "=== preempted during stage $failed"
        exit 0
    fi
    echo "=== result: status=$STATUS rc=$RC stage=$failed"
    [ -n "$PUSH_PID" ] && kill "$PUSH_PID" 2>/dev/null
    write_result "$failed"
    for f in error.log soong.log; do
        [ -f "$SRC/out/$f" ] && gcloud storage cp -q "$SRC/out/$f" "$LOGS/$f"
    done
    # Start and end time of every ninja step: shows where the build time goes.
    [ -f "$SRC/out/.ninja_log" ] && zstd -q -f -T0 "$SRC/out/.ninja_log" -o "$W/ninja_log.zst" \
        && gcloud storage cp -q "$W/ninja_log.zst" "$LOGS/ninja_log.zst"
    # The kernel build's own logs and its final .config. A kernel job still
    # running (another stage failed) is stopped first; it has its own process
    # group (setsid).
    # KMODE stays "building" only until the job has been waited for, so the
    # PID cannot have been reused by then.
    if [ "$KMODE" = building ] && kill -0 "$KERNEL_PID" 2>/dev/null; then
        kill -- -"$KERNEL_PID" 2>/dev/null; sleep 2
    fi
    if [ -d "$W/kernel" ]; then
        ( cd "$W" && tar -cf "$W/kernel-logs.tar" kernel.log $(ls kernel/*.log kernel/kernel-config.txt 2>/dev/null) )
        # tar exits 1 when a file changed while it was read; the archive is still usable.
        [ $? -le 1 ] && zstd -q -f -T0 "$W/kernel-logs.tar" -o "$W/kernel-logs.tar.zst" \
            && gcloud storage cp -q "$W/kernel-logs.tar.zst" "$LOGS/kernel-logs.tar.zst"
    fi
    if [ "$STATUS" != ok ]; then
        for f in "$W/m.log" "$W/repo-sync.log"; do
            [ -f "$f" ] && zstd -q -f -T0 "$f" -o "$f.zst" \
                && gcloud storage cp -q "$f.zst" "$LOGS/$(basename "$f").zst"
        done
    fi
    # Report before the (possibly long) wait for the cache uploads, so a
    # preemption during that wait cannot hide the outcome.
    gcloud storage cp -q "$LOG" "$LOGS/build.log"
    gcloud storage cp -q "$STATE/result.json" "$LOGS/result.json"
    local waited=0
    if [ -n "$CACHE_PID" ]; then
        echo "=== waiting for the .repo cache upload"
        wait "$CACHE_PID"; echo "=== cache upload rc=$? (log: $W/cache-upload.log)"
        tail -n 5 "$W/cache-upload.log" 2>/dev/null
        waited=1
    fi
    if [ -n "$CC_PID" ]; then
        echo "=== waiting for the ccache upload"
        wait "$CC_PID"
        echo "=== ccache upload rc=$? after $(( $(date +%s) - CC_T0 )) s (log: $W/ccache-upload.log)"
        tail -n 5 "$W/ccache-upload.log" 2>/dev/null
        waited=1
    fi
    [ "$waited" = 1 ] && gcloud storage cp -q "$LOG" "$LOGS/build.log"
    if [ "$STATUS" != ok ] && has keep-on-fail; then
        echo "=== keep-on-fail: VM left running; max-run-duration still applies"
        exit "$RC"
    fi
    if ! gcloud compute instances delete "$NAME" --zone "$ZONE" --quiet; then
        # A stopped VM costs only its boot disk; `gk3cloud status` lists it.
        echo "=== self-delete failed; powering off"
        poweroff
    fi
}
trap finish EXIT
trap 'exit 143' TERM INT HUP

echo "=== gk3 build $NAME zone=$ZONE machine=$MACHINE commit=$COMMIT flags=[$FLAGS]"

# ---------------------------------------------------------------- packages
stage packages
APT=(apt-get -q -y -o DPkg::Lock::Timeout=600)
# First-boot apt jobs would hold the apt and dpkg locks.
systemctl stop apt-daily.timer apt-daily-upgrade.timer apt-daily.service \
    apt-daily-upgrade.service unattended-upgrades.service 2>/dev/null || true
dpkg --configure -a >/dev/null 2>&1 || true
"${APT[@]}" update >/dev/null
if ! command -v gcloud >/dev/null; then
    curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
        | gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
        > /etc/apt/sources.list.d/google-cloud-sdk.list
    "${APT[@]}" update >/dev/null
    "${APT[@]}" install google-cloud-cli >/dev/null
fi
# AOSP/LineageOS host packages, plus what the gaokun-android scripts need:
# cabextract (fetch-denoise-blobs.py) and libclang-dev (bindgen for Linux 7.4's
# Rust binder, build-kernel.sh).
# no-ccache leaves ccache out: crDroid's envsetup.sh enables it whenever it is
# installed.
EXTRA_PKGS=()
[ "$USE_CC" = 1 ] && EXTRA_PKGS+=(ccache)
"${APT[@]}" install --no-install-recommends "${EXTRA_PKGS[@]}" \
    mdadm git git-lfs gnupg curl rsync zip unzip zstd lz4 lzop patch bc bison flex gperf \
    build-essential g++-multilib gcc-multilib lib32readline-dev lib32z1-dev zlib1g-dev \
    libncurses-dev lib32ncurses-dev libssl-dev libelf-dev dwarves libxml2 libxml2-utils \
    xsltproc squashfs-tools imagemagick fontconfig python3 python-is-python3 \
    python3-yaml pkg-config cabextract libclang-dev >/dev/null
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo
chmod 755 /usr/local/bin/repo
git config --global user.name Akisaira
git config --global user.email akisaira@outlook.com
git config --global color.ui false
git config --global advice.detachedHead false
git lfs install --skip-repo >/dev/null

# Push the log every minute so `gk3cloud log -f` can follow the build.
( set +e; while sleep 60; do gcloud storage cp -q "$LOG" "$LOGS/build.log" >/dev/null 2>&1; done ) &
PUSH_PID=$!

# ---------------------------------------------------------------- local SSD
stage disks
mapfile -t SSD < <(ls /dev/disk/by-id/google-local-nvme-ssd-* 2>/dev/null || true)
[ "${#SSD[@]}" -ge 1 ] || die "no local NVMe SSD found (machine type without -lssd?)"
if [ "${#SSD[@]}" -gt 1 ]; then
    mdadm --create /dev/md0 --level=0 --raid-devices="${#SSD[@]}" --run --force "${SSD[@]}"
    DEV=/dev/md0
else
    DEV=${SSD[0]}
fi
mkfs.ext4 -q -F -m 0 -E lazy_itable_init=1,lazy_journal_init=1,nodiscard "$DEV"
mkdir -p "$W"
mount -o noatime "$DEV" "$W"
df -h "$W" | tail -n 1

# The ccache restore needs only the disk: run it behind the source stages and
# wait for it right before the build.
if [ "$USE_CC" = 1 ]; then
    mkdir -p "$CCD"
    if gcloud storage objects describe "$CCACHE_OBJ" >/dev/null 2>&1; then
        echo "ccache: restoring $CCACHE_OBJ in the background"
        ( timeout 2400 gcloud storage cat "$CCACHE_OBJ" | tar -x -C "$CCD" ) \
            > "$W/ccache-restore.log" 2>&1 &
        CC_RESTORE_PID=$!; CC_SRC=restoring
    else
        echo "ccache: none at $CCACHE_OBJ yet; starting with an empty cache"
    fi
fi

# ---------------------------------------------------------------- sources
stage gaokun-android
gcloud storage cp -q "$BUNDLE" "$W/src.bundle"
git init -q "$G"
git -C "$G" fetch -q "$W/src.bundle" '+refs/*:refs/bundle/*'
git -C "$G" checkout -q --detach "$COMMIT"
echo "gaokun-android: $(git -C "$G" log -1 --format='%h %cs %s')"
[ -f "$G/scripts/kernel-prepare.sh" ] \
    || die "commit $COMMIT lacks scripts/kernel-prepare.sh (only post-7.4 commits are supported)"
grep -q 'path="device/huawei/gaokun3"' "$G/manifests/local_manifest_gaokun3.xml" \
    && grep -q 'path="vendor/gaokun3-patches"' "$G/manifests/local_manifest_gaokun3.xml" \
    || die "commit $COMMIT uses a pre-split local manifest (only the standard build layout is supported)"

# The kernel needs only the gaokun-android checkout: build it in parallel with
# repo-restore / repo-sync and wait for it before prepare-tree.sh.
KMODE=building
echo "kernel: building in the background (kernel.log)"
setsid nice -n 5 bash /opt/gk3/build-kernel.sh "$G" "$W/kernel" > "$W/kernel.log" 2>&1 &
KERNEL_PID=$!

stage repo-restore
mkdir -p "$SRC"
CACHE_REFRESH=1
rc=0; bash /opt/gk3/repo-cache.sh restore "$REPO_CACHE" "$SRC" "$W" || rc=$?
case $rc in
    0)  CACHE_HIT=1
        age=$(sed -n 's/^AGE=//p' "$W/repo-cache.state")
        if [ "${age:-0}" -lt "$CACHE_MAX_AGE" ]; then CACHE_REFRESH=0; fi ;;
    2)  echo "repo cache: none, syncing from scratch" ;;
    *)  echo "WARNING: repo cache restore failed; syncing from scratch"
        rm -rf "$SRC/.repo" ;;
esac

stage repo-sync
cd "$SRC"
repo init -q -u https://github.com/crdroidandroid/android.git -b 17.0 --git-lfs
mkdir -p .repo/local_manifests
cp "$G/manifests/local_manifest_gaokun3.xml" .repo/local_manifests/
ok=0
for i in 1 2 3; do
    if repo sync -c -j16 --force-sync --no-tags --no-clone-bundle --optimized-fetch \
            >> "$W/repo-sync.log" 2>&1; then
        ok=1; break
    fi
    echo "repo sync attempt $i failed:"; tail -n 20 "$W/repo-sync.log"
    sleep 60
done
[ "$ok" = 1 ] || die "repo sync failed three times"
repo manifest -r -o "$W/crdroid-manifest.xml"
du -sh .repo | cut -f1 | sed 's/^/.repo size: /'

# ---------------------------------------------------------------- kernel
# Wait for the background kernel build and place vmlinuz.efi + DTB into
# prebuilt-boot/ before prepare-tree.sh runs, so prepare-tree.sh validates the
# freshly built kernel (DTB count, fingerprint driver, pull-mode audio patches)
# along with all pinned repos and fetched inputs.
stage kernel
T0=$(date +%s)
if ! wait "$KERNEL_PID"; then
    KMODE=failed
    # The tails of the gaokun-android scripts' logs in it are not ASCII.
    tail -n 40 "$W/kernel.log" | LC_ALL=C sed 's/[^[:print:][:space:]]/?/g'
    die "kernel build failed (kernel-logs.tar.zst)"
fi
KMODE=built
grep -a -E '^(== |rustc |bindgen |tree |config generated|WARNING|compiler warnings|BakaSU |KERNEL_)' "$W/kernel.log"
echo "kernel: waited $(( $(date +%s) - T0 )) s"
K_REL=$(sed -n 's/^KERNEL_RELEASE=//p' "$W/kernel.log")
K_SRC=$(sed -n 's/^KERNEL_SOURCE=//p' "$W/kernel.log")
PB=$SRC/device/huawei/gaokun3/prebuilt-boot
rm -rf "$PB/dtb"
mkdir -p "$PB/dtb"
cp "$W/kernel/vmlinuz.efi" "$PB/vmlinuz.efi"
cp "$W/kernel/gaokun3.dtb" "$PB/dtb/gaokun3.dtb"
K_VSHA=$(sha256sum "$PB/vmlinuz.efi" | cut -d' ' -f1)
K_DSHA=$(sha256sum "$PB/dtb/gaokun3.dtb" | cut -d' ' -f1)
echo "kernel (built): vmlinuz.efi $K_VSHA, gaokun3.dtb $K_DSHA"

# ---------------------------------------------------------------- tree preparation
stage tree
cd "$SRC"
bash vendor/gaokun3-patches/scripts/prepare-tree.sh "$SRC" \
    --manifest "$G/manifests/local_manifest_gaokun3.xml" \
    || die "prepare-tree.sh failed"

PG=$SRC/device/huawei/gaokun3/prebuilt-gk3boot
GMODE=release
G_VER=$(head -n 1 "$PG/version" | tr -d '\r\n')
G_ESHA=$(sha256sum "$PG/gk3boot.efi" | cut -d' ' -f1)
G_S1SHA=
[ -f "$PG/gk3boot-stage1.efi" ] && G_S1SHA=$(sha256sum "$PG/gk3boot-stage1.efi" | cut -d' ' -f1)
echo "gk3boot (release): version $G_VER, gk3boot.efi $G_ESHA, gk3boot-stage1.efi ${G_S1SHA:-none}"

if [ "$CACHE_REFRESH" = 1 ]; then
    # Started after the tree stage: crdroid-tree-fixes.py writes objects and indexes
    # into the project git dirs under .repo, and tar fails on files that change while
    # it reads them. Runs during the build at idle priority. CURRENT moves to the new set only
    # once all its shards are uploaded, so an interrupted upload leaves the old cache.
    echo "repo cache: uploading a fresh copy in the background"
    nice -n 19 ionice -c 3 bash /opt/gk3/repo-cache.sh upload "$REPO_CACHE" "$SRC" "$W" \
        > "$W/cache-upload.log" 2>&1 &
    CACHE_PID=$!
fi

# ---------------------------------------------------------------- ccache
if [ -n "$CC_RESTORE_PID" ]; then
    stage ccache-restore
    if wait "$CC_RESTORE_PID"; then
        CC_SRC=restored
        echo "ccache: restored $(du -sh "$CCD" | cut -f1)"
    else
        CC_SRC=failed
        echo "WARNING: ccache restore failed; starting with an empty cache"
        tail -n 5 "$W/ccache-restore.log"
        rm -rf "$CCD"; mkdir -p "$CCD"
    fi
fi

# ---------------------------------------------------------------- build
stage build
set +eu
if [ "$USE_CC" = 1 ]; then
    # The same settings crDroid's setup_ccache would make; with CCACHE_EXEC set
    # it leaves them alone. direct_mode stays off as in crDroid: it can reuse a
    # stale object when a newly added header would change what __has_include
    # or the include path search picks, or when a header that is only probed
    # with __has_include is removed (both reproduced with ccache 4.12).
    export USE_CCACHE=1 CCACHE_EXEC=$(command -v ccache) CCACHE_DIR=$CCD
    ccache -o compression=true -o direct_mode=false -M "$CCACHE_SIZE" > /dev/null
    ccache -z > /dev/null
    ccache -p | grep -E ' (cache_dir|max_size|compression|direct_mode|temporary_dir) = '
fi
if has candidate; then export GK3_VERSION="${GK3_VER:?missing candidate version}"; fi
# shellcheck disable=SC1091
source build/envsetup.sh > /dev/null
lunch lineage_gaokun3-cp2a-userdebug || die "lunch failed"
# BUILD_NUMBER feeds the incremental in the fingerprint (see scripts/release.sh).
export BUILD_NUMBER=$(date -u +%Y%m%d%H%M%S)
[ -n "$GK3_VER" ] && export GK3_VERSION=$GK3_VER
echo "BUILD_NUMBER=$BUILD_NUMBER GK3_VERSION=${GK3_VERSION:-<unset>}"
# The build output goes to m.log; the main log gets a progress line every 5 min.
( while sleep 300; do
      echo "--- $(date -u +%T) $(tail -c 4000 "$W/m.log" 2>/dev/null | tr '\r' '\n' | grep -a '^\[' | tail -n 1)"
  done ) &
PROG_PID=$!
# bacon and superimage in ONE invocation, or the two get different build stamps.
m -j"$(nproc)" bacon superimage > "$W/m.log" 2>&1
mrc=$?
kill "$PROG_PID" 2>/dev/null
tail -n 30 "$W/m.log"
if [ "$USE_CC" = 1 ]; then
    ccache -s
    ccache --print-stats > "$STATE/ccache-stats.tsv"
    grep -a -m 1 'logger.go:[0-9]*: CC_WRAPPER' "$SRC/out/soong.log" | sed 's/.*: CC_WRAPPER/CC_WRAPPER =/'
    cc_hits=$(awk -F'\t' '$1 == "direct_cache_hit" || $1 == "preprocessed_cache_hit" { s += $2 } END { print s + 0 }' "$STATE/ccache-stats.tsv")
    cc_miss=$(awk -F'\t' '$1 == "cache_miss" { print $2 + 0 }' "$STATE/ccache-stats.tsv")
    [ $((cc_hits + ${cc_miss:-0})) -eq 0 ] && echo "WARNING: ccache saw no compilations"
    # Upload whenever this run added entries, also after a failed m: entries
    # are checksummed, and the next run reuses whatever did compile. The object
    # is replaced only by a complete upload (atomic move), so a failed or killed
    # upload keeps the previous cache. finish waits for it after reporting.
    if [ "${cc_miss:-1}" != 0 ]; then
        echo "ccache: uploading $(du -sh "$CCD" | cut -f1) to $CCACHE_OBJ in the background"
        CC_T0=$(date +%s)
        ( tar -C "$CCD" --exclude=./tmp -cf - . \
              | timeout 3600 gcloud storage cp -q - "$CCACHE_OBJ.part" \
          && timeout 600 gcloud storage mv -q "$CCACHE_OBJ.part" "$CCACHE_OBJ" ) \
            > "$W/ccache-upload.log" 2>&1 &
        CC_PID=$!
    fi
fi
df -h "$W" | tail -n 1
set -eu
[ "$mrc" -eq 0 ] || die "m bacon superimage failed (rc=$mrc)"

# ---------------------------------------------------------------- artifacts
stage collect
ZIP=$(ls -t "$OUT"/crDroidAndroid-*.zip 2>/dev/null | head -n 1 || true)
[ -n "$ZIP" ] || die "no OTA zip in $OUT"
BUILD_UTC=$(sed -n 's/^ro\.build\.date\.utc=//p' "$OUT/system/build.prop" 2>/dev/null | head -n 1 || true)
[ -n "$BUILD_UTC" ] || die "no ro.build.date.utc in system/build.prop"
SPL=$(sed -n 's/^ro\.build\.version\.security_patch=//p' "$OUT/system/build.prop" 2>/dev/null | head -n 1 || true)
JTS=$(sed -n 's/.*"timestamp"[^0-9]*\([0-9]\+\).*/\1/p' "$OUT/gaokun3.json" 2>/dev/null | head -n 1 || true)
[ "$JTS" = "$BUILD_UTC" ] || echo "WARNING: gaokun3.json timestamp=${JTS:-<none>} != ro.build.date.utc=$BUILD_UTC"
mkdir -p "$ART"
cp "$ZIP" "$OUT/boot.img" "$ART/"
[ -f "$OUT/gaokun3.json" ] && cp "$OUT/gaokun3.json" "$ART/"
cp "$OUT/system/build.prop" "$ART/system-build.prop"
cp "$OUT/vendor/build.prop" "$ART/vendor-build.prop"
if has candidate; then
    stage candidate
    # release.sh normally deletes the dry-run directory on exit. Keep that
    # directory on the ephemeral SSD without changing any release checks.
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
    export GK3_REPO="$G" GK3_KTREE="$W/kernel/linux" TMPDIR="$W" ANDROID_BUILD_TOP="$SRC"
    export GK3_CANDIDATE_DIR="$W/candidate"
    mkdir "$GK3_CANDIDATE_DIR"
    free=$(df -B1 --output=avail "$W" | tail -1)
    need=$(( 2 * $(stat -c %s "$OUT/super.img") + $(stat -c %s "$ZIP") + 4 * 1024**3 ))
    (( free >= need )) || die "insufficient SSD space for candidate"
    sed 's/^S=$(mktemp -d); trap .* EXIT$/S=$GK3_CANDIDATE_DIR/' "$G/scripts/release.sh" > "$W/candidate.sh"
    grep -Fxq 'S=$GK3_CANDIDATE_DIR' "$W/candidate.sh" || die "unknown release staging layout"
    bash "$W/candidate.sh" --no-build --dry-run
    (
        cd "$GK3_CANDIDATE_DIR"
        sha256sum -c install-artifacts.sha256
        zstd -t super.img.zst
        mv install-artifacts.sha256 kernel-source.txt kernel-config.txt kernel-patches.tar.gz crdroid-manifest.xml "$ART/"
        if (( $(stat -c %s super.img.zst) >= 2147483648 )); then
            split -b 1900M -d super.img.zst "$ART/super.img.zst.part-"
        else
            mv super.img.zst "$ART/"
        fi
    )
else
    cp "$W/crdroid-manifest.xml" "$ART/"
fi
( cd "$ART" && sha256sum -- * > "$STATE/SHA256SUMS" && cp "$STATE/SHA256SUMS" SHA256SUMS )
ls -l "$ART"

stage upload
[ -n "$GH_RELEASE" ] || die "no gk3-gh-release in the instance metadata"
# The token stays out of the log and of the shell's environment.
GK3_GH_TOKEN=$(attr gk3-gh-token) python3 -I /opt/gk3/gh-upload.py "$GH_RELEASE" "$ART"/* \
    > "$STATE/files.json" || die "upload to the GitHub release failed"

echo "=== done: build $BUILD_UTC, artifacts uploaded to $GH_RELEASE"
DONE=1
