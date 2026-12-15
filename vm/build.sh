#!/usr/bin/env bash
# Builds crDroid for gaokun3 on a throwaway GCE VM, uploads the artifacts to
# a GitHub release and deletes this VM on exit.
#
# Started by cloud-init as the transient systemd unit gk3-build (see start_vm
# in gk3cloud). All parameters come from instance metadata:
#   gk3-commit     gaokun-android commit to build (full SHA)
#   gk3-bundle     gs:// URL of a git bundle that contains gk3-commit
#   gk3-inputs-bucket  gs:// bucket holding prebuilts/<name>.tar.zst and prebuilts/CURRENT
#   gk3-inputs-name    optional prebuilts bundle name (default: the one named in CURRENT)
#   gk3-cache      gs:// bucket for the .repo cache and the ccache
#   gk3-logs       gs:// bucket for logs and result.json
#   gk3-gh-release API URL of the (draft) GitHub release that takes the artifacts
#   gk3-gh-token   GitHub token that may upload to it: the token of the workflow
#                  run that started this VM, valid only while that run lasts
#   gk3-flags      space-separated: keep-on-fail spot no-ccache prebuilt-kernel prebuilt-gk3boot
#   gk3-version    optional GK3_VERSION (ro.vendor.gaokun3.version)
#   gk3-gk3boot    gs:// prefix where the workflow's arm64 job leaves gk3boot.tar
#   gk3-run        <run id>-<attempt> of that workflow run (names its failure log)
#
# The recipe follows gaokun-android docs/BUILDING.zh-CN.md (commits before
# gaokun3-dev/mesa also regenerate Mesa, docs/dev/mesa-a17.md). The kernel
# and DTB are built here from the same gaokun-android commit (build-kernel.sh,
# recipe in kernel/ of the inputs bundle) unless prebuilt-kernel is set;
# gk3boot.efi and fastboot.img
# come from the gk3boot release pinned in prebuilt-gk3boot/gk3boot.lock (always, when the
# device tree is its own repository), or, for
# commits from before the gk3boot repository, from the workflow's arm64 job
# (gk3cloud ci-gk3boot), which builds them from the same commit, unless
# prebuilt-gk3boot is set (ignored for commits with the lock). Output is plain ASCII.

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
INPUTS_B=$(attr gk3-inputs-bucket)
INPUTS_NAME=$(attr gk3-inputs-name)
INPUTS=
CACHE=$(attr gk3-cache)
LOGS="$(attr gk3-logs)/$NAME"
GH_RELEASE=$(attr gk3-gh-release)
FLAGS=" $(attr gk3-flags) "
GK3_VER=$(attr gk3-version)
GK3B_URL=$(attr gk3-gk3boot)
RUN=$(attr gk3-run)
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
KMODE=; KERNEL_PID=; K_REL=; K_SRC=; K_VSHA=; K_DSHA=; K_DIFF=; K_FUZZ=   # KMODE: prebuilt building built failed
GMODE=; G_VER=; G_ESHA=; G_FSHA=   # gk3boot; GMODE as KMODE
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
    GK3_K_VSHA=$K_VSHA GK3_K_DSHA=$K_DSHA GK3_K_DIFF=$K_DIFF GK3_K_FUZZ=$K_FUZZ \
    GK3_GMODE=$GMODE GK3_G_VER=$G_VER GK3_G_ESHA=$G_ESHA GK3_G_FSHA=$G_FSHA \
    GK3_INPUTS=$([ -n "$INPUTS" ] && basename "$INPUTS" .tar.zst) \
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
        "vmlinuz_sha256": e["GK3_K_VSHA"] or None, "dtb_sha256": e["GK3_K_DSHA"] or None,
        "config_diff_lines": int(e["GK3_K_DIFF"]) if e["GK3_K_DIFF"].isdigit() else None,
        "patch_fuzz": int(e["GK3_K_FUZZ"]) if e["GK3_K_FUZZ"].isdigit() else None}
gk3b = {"source": e["GK3_GMODE"] or None, "version": e["GK3_G_VER"] or None,
        "efi_sha256": e["GK3_G_ESHA"] or None, "fastboot_sha256": e["GK3_G_FSHA"] or None}
print(json.dumps({
    "name": e["GK3_NAME"], "zone": e["GK3_ZONE"], "machine": e["GK3_MACHINE"],
    "commit": e["GK3_COMMIT"], "flags": e["GK3_FLAGS"].split(),
    "status": e["GK3_STATUS"], "rc": int(e["GK3_RC"]),
    "failed_stage": e["GK3_FAILED_STAGE"] if e["GK3_STATUS"] != "ok" else None,
    "repo_cache_hit": e["GK3_CACHE_HIT"] == "1",
    "build_utc": e["GK3_BUILD_UTC"] or None, "security_patch": e["GK3_SPL"] or None,
    "release": e["GK3_RELEASE"] or None,
    "inputs": e["GK3_INPUTS"] or None, "ccache": cc, "kernel": kern, "gk3boot": gk3b,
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
    [ -f "$W/gk3boot.log" ] && gcloud storage cp -q "$W/gk3boot.log" "$LOGS/gk3boot.log"
    if [ -d "$W/kernel" ]; then
        ( cd "$W" && tar -cf "$W/kernel-logs.tar" kernel.log $(ls kernel/*.log kernel/config-diff.txt kernel/kernel-config.txt 2>/dev/null) )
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
# AOSP/LineageOS host packages, plus what the gaokun-android scripts check for:
# meson/ninja/pkg-config/ply/yaml/libyaml (libcamera generation, commits before
# gaokun3-dev/libcamera), cabextract
# (fetch-denoise-blobs.py), python3 >= 3.11 (Mesa regeneration, commits
# before gaokun3-dev/mesa), libclang (bindgen
# for the kernel's Rust code, build-kernel.sh).
# no-ccache leaves ccache out: crDroid's envsetup.sh enables it whenever it is
# installed.
EXTRA_PKGS=()
[ "$USE_CC" = 1 ] && EXTRA_PKGS+=(ccache)
"${APT[@]}" install --no-install-recommends "${EXTRA_PKGS[@]}" \
    mdadm git git-lfs gnupg curl rsync zip unzip zstd lz4 lzop patch bc bison flex gperf \
    build-essential g++-multilib gcc-multilib lib32readline-dev lib32z1-dev zlib1g-dev \
    libncurses-dev lib32ncurses-dev libssl-dev libelf-dev dwarves libxml2 libxml2-utils \
    xsltproc squashfs-tools imagemagick fontconfig python3 python-is-python3 \
    python3-yaml python3-ply python3-jinja2 meson ninja-build pkg-config libyaml-dev \
    cabextract libclang-dev >/dev/null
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
# Commits whose local manifest has the device tree repository: repo sync checks it out and
# scripts/prepare-tree.sh prepares the tree. Older commits carry device/huawei/gaokun3 themselves.
DEVREPO=0
if grep -q 'path="device/huawei/gaokun3"' "$G/manifests/local_manifest_gaokun3.xml"; then
    DEVREPO=1
    echo "device tree: the repository pinned in the local manifest"
fi

# Commits with prebuilt-gk3boot/gk3boot.lock take gk3boot from the pinned release
# of the gk3boot repository. Older commits: gk3boot is built by the workflow's
# arm64 job while this VM starts, and the gk3boot stage waits for it right before
# the prebuilts check; commits before build-prebuilt.sh use the inputs bundle's
# prebuilt-gk3boot (so does that job).
if [ "$DEVREPO" = 1 ] || [ -f "$G/device/huawei/gaokun3/prebuilt-gk3boot/gk3boot.lock" ]; then
    # device.mk refuses any other version, so the inputs bundle's copy cannot be used.
    # (The device tree repository always has the lock.)
    GMODE=release
    echo "gk3boot: the release pinned in prebuilt-gk3boot/gk3boot.lock"
    has prebuilt-gk3boot && echo "gk3boot: prebuilt-gk3boot ignored: this commit pins a gk3boot release"
elif has prebuilt-gk3boot; then
    GMODE=prebuilt
    echo "gk3boot: using prebuilt-gk3boot from the inputs bundle (prebuilt-gk3boot)"
elif [ -f "$G/scripts/gk3boot/build-prebuilt.sh" ]; then
    [ -n "$GK3B_URL" ] && [ -n "$RUN" ] || die "gk3-gk3boot or gk3-run missing from the metadata"
    GMODE=building
    echo "gk3boot: built by the workflow's arm64 job"
else
    GMODE=prebuilt
    echo "WARNING: this commit has no scripts/gk3boot/build-prebuilt.sh; using the inputs bundle's prebuilt-gk3boot"
fi

stage inputs
# Resolved here: only this VM's account may read the inputs bucket.
[ -n "$INPUTS_NAME" ] || INPUTS_NAME=$(gcloud storage cat "$INPUTS_B/prebuilts/CURRENT" | tr -d '\n')
[[ $INPUTS_NAME =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid prebuilts bundle name: $INPUTS_NAME"
INPUTS=$INPUTS_B/prebuilts/$INPUTS_NAME.tar.zst
mkdir -p "$W/inputs"
gcloud storage cat "$INPUTS" | zstd -dc | tar -x -C "$W/inputs"
( cd "$W/inputs/device/huawei/gaokun3" && sha256sum -c --quiet ../../../SHA256SUMS ) \
    || die "prebuilts bundle does not match its SHA256SUMS"
echo "prebuilts: $(basename "$INPUTS"), $(wc -l < "$W/inputs/SHA256SUMS") files verified"

# The kernel needs only the checkout and the inputs: build it behind the source
# and tree stages, and wait for it in the kernel stage right before the build.
if has prebuilt-kernel; then
    KMODE=prebuilt
    echo "kernel: using prebuilt-boot from the inputs bundle (prebuilt-kernel)"
elif [ -f "$W/inputs/kernel/recipe.env" ]; then
    ( cd "$W/inputs/kernel" && sha256sum -c --quiet SHA256SUMS ) \
        || die "kernel recipe does not match kernel/SHA256SUMS"
    KMODE=building
    echo "kernel: building in the background (kernel.log)"
    setsid nice -n 5 bash /opt/gk3/build-kernel.sh "$W/inputs/kernel" "$G" "$W/kernel" > "$W/kernel.log" 2>&1 &
    KERNEL_PID=$!
else
    KMODE=prebuilt
    echo "WARNING: the inputs bundle has no kernel recipe; using its prebuilt-boot"
fi

stage repo-restore
mkdir -p "$SRC"
CACHE_REFRESH=1
rc=0; bash /opt/gk3/repo-cache.sh restore "$REPO_CACHE" "$SRC" "$W" || rc=$?
case $rc in
    0)  CACHE_HIT=1
        kind=$(sed -n 's/^KIND=//p' "$W/repo-cache.state")
        age=$(sed -n 's/^AGE=//p' "$W/repo-cache.state")
        # A single-object cache is refreshed at once, which converts it to shards.
        if [ "$kind" = sharded ] && [ "${age:-0}" -lt "$CACHE_MAX_AGE" ]; then CACHE_REFRESH=0; fi ;;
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

# ---------------------------------------------------------------- tree preparation
stage tree
cd "$SRC"
# Commits whose local manifest pins gaokun3-dev/libcamera get external/libcamera from repo sync
# (prepare-tree.sh checks it). Older commits replace it with upstream libcamera + patches/libcamera.
LCREPO=0
if grep -q 'name="gaokun3-dev/libcamera"' "$G/manifests/local_manifest_gaokun3.xml"; then
    [ "$DEVREPO" = 1 ] || die "the local manifest pins gaokun3-dev/libcamera but not the device tree repository"
    LCREPO=1
    echo "libcamera: the repository pinned in the local manifest"
else
    LC_PIN=$(sed -n 's/^PIN=\([0-9a-f]\{40\}\).*/\1/p' "$G/scripts/camera/setup-libcamera-tree.sh")
    [ -n "$LC_PIN" ] || die "cannot read the libcamera PIN from setup-libcamera-tree.sh"
    git clone -q https://gitlab.freedesktop.org/camera/libcamera.git "$W/libcamera" \
        || git clone -q https://git.libcamera.org/libcamera/libcamera.git "$W/libcamera" \
        || die "cannot clone libcamera"
fi
# Commits whose local manifest pins gaokun3-dev/crdroid-patches run its copy in the tree
# (vendor/gaokun3-patches) of prepare-tree.sh and fetch-gk3boot.py; older commits carry them in scripts/.
PS=$G/scripts
if grep -q 'path="vendor/gaokun3-patches"' "$G/manifests/local_manifest_gaokun3.xml"; then
    [ "$DEVREPO" = 1 ] || die "the local manifest pins gaokun3-dev/crdroid-patches but not the device tree repository"
    PS=$SRC/vendor/gaokun3-patches/scripts
    echo "patches: the repository pinned in the local manifest"
fi
DT=device/huawei/gaokun3
INP=$W/inputs/$DT
if [ "$DEVREPO" = 1 ]; then
    git -C "$DT" rev-parse --git-dir >/dev/null 2>&1 || die "$DT is not a checkout of the device tree repository"
    # From the inputs bundle only the kernel slot (prebuilt-boot) is used, plus the face models for
    # commits whose proprietary-files.txt does not list them yet (their face/face.mk reads
    # face/prebuilt/). The proprietary files come from the vendor repository and prepare-tree.sh
    # fetches the rest. Single files, so that no README from the bundle replaces a tracked one.
    if [ -f "$DT/face/face.mk" ] && ! grep -q '^vendor/etc/gaokun3-face/' "$DT/proprietary-files.txt"; then
        for f in "$INP"/face/prebuilt/*.bin; do
            [ -f "$f" ] && cp -a "$f" "$DT/face/prebuilt/"
        done
    fi
    if [ "$LCREPO" = 1 ]; then
        bash "$PS/prepare-tree.sh" "$SRC" || die "prepare-tree.sh failed"
    else
        bash "$G/scripts/prepare-tree.sh" "$SRC" --libcamera "$W/libcamera" || die "prepare-tree.sh failed"
    fi
    # After prepare-tree.sh, which would check the bundle's kernel; the kernel stage replaces it.
    [ -f "$INP/prebuilt-boot/vmlinuz.efi" ] && [ -d "$INP/prebuilt-boot/dtb" ] \
        || die "the inputs bundle has no prebuilt-boot/vmlinuz.efi and dtb/"
    cp -a "$INP/prebuilt-boot/vmlinuz.efi" "$DT/prebuilt-boot/"
    rm -rf "$DT/prebuilt-boot/dtb"
    cp -a "$INP/prebuilt-boot/dtb" "$DT/prebuilt-boot/"
else
    rm -rf "$DT"
    mkdir -p device/huawei
    cp -a "$G/$DT" device/huawei/
    cp -a "$INP/." "$DT/"
    # The inputs bundle has no CatShare: fetch the release the device tree pins
    # (prebuilt-apps/catshare/CatShare.apk.url and .sha256); commits without them skip this.
    c=$DT/prebuilt-apps/catshare
    if [ -f "$c/CatShare.apk.url" ] && [ ! -f "$c/CatShare.apk" ]; then
        curl -fsSL --retry 3 -o "$c/CatShare.apk" "$(head -n 1 "$c/CatShare.apk.url")" \
            || die "cannot download CatShare from $(head -n 1 "$c/CatShare.apk.url")"
        ( cd "$c" && sha256sum -c --quiet CatShare.apk.sha256 ) \
            || die "CatShare.apk does not match prebuilt-apps/catshare/CatShare.apk.sha256"
        echo "CatShare: fetched $(cut -c1-16 "$c/CatShare.apk.sha256")"
    fi
    # boot_control links libgk3core. Commits from before the gk3boot repository keep
    # its sources outside the device tree (tools/gk3boot/core); newer ones get it from
    # bootable/gk3boot through the local manifest.
    if [ -d "$G/tools/gk3boot/core" ]; then
        cp -a "$G/tools/gk3boot/core" "$DT/gk3core"
    else
        [ -f bootable/gk3boot/core/Android.bp ] || die "neither tools/gk3boot/core nor bootable/gk3boot is there"
    fi
    python3 "$G/scripts/crdroid-tree-fixes.py" "$SRC" || die "crdroid-tree-fixes.py failed"
    bash "$G/scripts/camera/setup-libcamera-tree.sh" "$SRC" "$W/libcamera" \
        || die "setup-libcamera-tree.sh failed"
    bash "$G/scripts/mesa-a17/regen.sh" "$SRC/external/mesa3d" --allow-crdroid-tree --tree "$SRC" \
        || die "mesa regen.sh failed"
fi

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

# ---------------------------------------------------------------- kernel
# Waited for only now: nothing above needs it.
stage kernel
if [ -n "$KERNEL_PID" ]; then
    T0=$(date +%s)
    if ! wait "$KERNEL_PID"; then
        KMODE=failed
        # The tails of the gaokun-android scripts' logs in it are not ASCII.
        tail -n 40 "$W/kernel.log" | LC_ALL=C sed 's/[^[:print:][:space:]]/?/g'
        die "kernel build failed (kernel-logs.tar.zst)"
    fi
    KMODE=built
    grep -a -E '^(recipe: |== |rustc |bindgen |tree |config differs|config generated|[<>] CONFIG_|patch queue|WARNING|  [^ ]+\.patch$|compiler warnings|ReSukiSU |BakaSU |KERNEL_)' "$W/kernel.log"
    echo "kernel: waited $(( $(date +%s) - T0 )) s"
    K_REL=$(sed -n 's/^KERNEL_RELEASE=//p' "$W/kernel.log")
    K_SRC=$(sed -n 's/^KERNEL_SOURCE=//p' "$W/kernel.log")
    K_DIFF=$(sed -n 's/^KERNEL_CONFIG_DIFF=//p' "$W/kernel.log")
    K_FUZZ=$(sed -n 's/^KERNEL_PATCH_FUZZ=//p' "$W/kernel.log")
fi
PB=$SRC/device/huawei/gaokun3/prebuilt-boot
DTBS=("$PB"/dtb/*.dtb)
[ "${#DTBS[@]}" -eq 1 ] && [ -f "${DTBS[0]}" ] || die "expected exactly one DTB in $PB/dtb"
if [ "$KMODE" = built ]; then
    cp "$W/kernel/vmlinuz.efi" "$PB/vmlinuz.efi"
    cp "$W/kernel/gaokun3.dtb" "${DTBS[0]}"
fi
K_VSHA=$(sha256sum "$PB/vmlinuz.efi" | cut -d' ' -f1)
K_DSHA=$(sha256sum "${DTBS[0]}" | cut -d' ' -f1)
echo "kernel ($KMODE): vmlinuz.efi $K_VSHA, $(basename "${DTBS[0]}") $K_DSHA"

# ---------------------------------------------------------------- gk3boot
stage gk3boot
PG=$SRC/device/huawei/gaokun3/prebuilt-gk3boot
if [ "$GMODE" = release ]; then
    # fetch-gk3boot.py also checks that the lock and the manifest pin the same commit.
    python3 -I "$PS/fetch-gk3boot.py" "$PG" || { GMODE=fetch-failed; die "cannot fetch the pinned gk3boot release"; }
elif [ "$GMODE" = building ]; then
    T0=$(date +%s)
    # The job is usually done by now; it may also still be waiting for a runner.
    until gcloud storage cp -q "$GK3B_URL/gk3boot.tar" "$W/gk3boot.tar" 2>/dev/null; do
        if gcloud storage cp -q "$GK3B_URL/failed-$RUN.log" "$W/gk3boot.log" 2>/dev/null; then
            GMODE=failed
            # The script's own messages are Chinese; this log stays ASCII (the full
            # log is uploaded as gk3boot.log).
            tail -n 40 "$W/gk3boot.log" | LC_ALL=C sed 's/[^[:print:][:space:]]/?/g'
            die "gk3boot build failed in the workflow's arm64 job (gk3boot.log)"
        fi
        if [ $(( $(date +%s) - T0 )) -ge 2400 ]; then
            GMODE=failed
            die "no gk3boot.tar from the workflow's arm64 job after 40 min"
        fi
        sleep 15 & wait $!
    done
    mkdir -p "$W/gk3boot"
    tar -xf "$W/gk3boot.tar" -C "$W/gk3boot" --no-same-owner \
        gk3boot.efi fastboot.img version commit gk3boot.log || { GMODE=failed; die "cannot unpack gk3boot.tar"; }
    cp "$W/gk3boot/gk3boot.log" "$W/gk3boot.log"
    [ "$(cat "$W/gk3boot/commit")" = "$COMMIT" ] || { GMODE=failed; die "gk3boot.tar was built from another commit"; }
    GMODE=built
    echo "gk3boot: waited $(( $(date +%s) - T0 )) s"
    mkdir -p "$PG"
    cp "$W/gk3boot/gk3boot.efi" "$W/gk3boot/fastboot.img" "$W/gk3boot/version" "$PG/"
fi
G_VER=$(head -n 1 "$PG/version" | tr -d '\r\n')
G_ESHA=$(sha256sum "$PG/gk3boot.efi" | cut -d' ' -f1)
# gk3boot 0.5.0 on embeds the executor in gk3boot.efi (the boot image's second section): no fastboot.img
G_FSHA=
[ -f "$PG/fastboot.img" ] && G_FSHA=$(sha256sum "$PG/fastboot.img" | cut -d' ' -f1)
echo "gk3boot ($GMODE): version $G_VER, gk3boot.efi $G_ESHA, fastboot.img ${G_FSHA:-none (embedded in gk3boot.efi)}"
VD=
[ -d "$SRC/vendor/huawei/gaokun3/proprietary" ] && VD=$SRC/vendor/huawei/gaokun3
bash /opt/gk3/check-set.sh "$SRC/device/huawei/gaokun3" "$G" $VD || die "prebuilts check failed"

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
cp "$W/crdroid-manifest.xml" "$ART/"
( cd "$ART" && sha256sum -- * > "$STATE/SHA256SUMS" && cp "$STATE/SHA256SUMS" SHA256SUMS )
ls -l "$ART"

stage upload
[ -n "$GH_RELEASE" ] || die "no gk3-gh-release in the instance metadata"
# The token stays out of the log and of the shell's environment.
GK3_GH_TOKEN=$(attr gk3-gh-token) python3 -I /opt/gk3/gh-upload.py "$GH_RELEASE" "$ART"/* \
    > "$STATE/files.json" || die "upload to the GitHub release failed"

echo "=== done: build $BUILD_UTC, artifacts uploaded to $GH_RELEASE"
DONE=1
