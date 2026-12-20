#!/usr/bin/env bash
# Checks of the staged inputs before the build (once the assertions of gaokun-android's
# scripts/sync-device-tree.sh, steps 2a, 2e, 3, 3a-3c). build.sh runs it.
#   bash check-set.sh <staged device/huawei/gaokun3> <gaokun-android repo> [<vendor/huawei/gaokun3>]
# With the vendor repository the proprietary files are checked there (where the build takes them
# from); without it, in the device tree as before.
set -uo pipefail
D=${1:?}; G=${2:?}; V=${3:-}; bad=0
ok() { echo "OK   $*"; }; no() { echo "FAIL $*"; bad=1; }
s() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
cd "$D"
if [ -n "$V" ]; then
  P=$V/proprietary/vendor; FW=$P/firmware; HX=$P/etc/hexagonrpcd-root
  HISTEN=$P/lib64/soundfx/libhw_histen_processing.so; MIC=$P/etc/micarray/hdrec_bf_data.bin
else
  FW=firmware; HX=hexagonrpcd-root
  HISTEN=effects/prebuilt/lib64/soundfx/libhw_histen_processing.so; MIC=micarray/prebuilt/hdrec_bf_data.bin
fi
fw=$(find "$FW" -type f ! -name README.md ! -name fingerpr.mbn ! -name gaokun3-goodix-cfg.bin | wc -l)
hx=$(find "$HX" -type f ! -name README.md | wc -l)
dtb=$(ls prebuilt-boot/dtb/*.dtb 2>/dev/null | wc -l)
[ "$fw" -eq 18 ] && [ "$hx" -eq 34 ] && [ "$dtb" -eq 1 ] && [ -f prebuilt-boot/vmlinuz.efi ] \
  && ok "firmware=$fw hexagonrpcd=$hx dtb=$dtb vmlinuz.efi" || no "firmware=$fw hexagonrpcd=$hx dtb=$dtb"
# every PRODUCT_COPY_FILES source in device.mk / fingerprint.mk under the ignored dirs exists
miss=$(grep -ohE '\$\((LOCAL_PATH|GAOKUN3_DENOISE)\)/(firmware|hexagonrpcd-root|prebuilt-boot|denoise/prebuilt)/[^: ]+' "$D/device.mk" \
  | sed -E 's#\$\(LOCAL_PATH\)/##; s#\$\(GAOKUN3_DENOISE\)/#denoise/#' | grep -v "[*]" | sort -u | while read -r p; do [ -e "$p" ] || echo "$p"; done)
[ -z "$miss" ] && ok "all PRODUCT_COPY_FILES sources in device.mk exist" || no "missing: $miss"
[ "$(s "$FW/fingerpr.mbn")" = b081543c7b6ae4360969007836747601e8c48ec48a8335a5479e45ec0e34355a ] && ok "fingerpr.mbn" || no "fingerpr.mbn"
[ "$(s "$FW/gaokun3-goodix-cfg.bin")" = 273537378e759cc19b829c6c5a3b5226da603b55f96be6bcdf9a2e66c6c26725 ] && ok "gaokun3-goodix-cfg.bin" || no "goodix cfg"
python3 -I "$G/scripts/extract-kconfig.py" prebuilt-boot/vmlinuz.efi | grep -x 'CONFIG_GAOKUN3_FPCMD=y' >/dev/null && ok "kernel has CONFIG_GAOKUN3_FPCMD=y" || no "kernel lacks GAOKUN3_FPCMD"
out=$(python3 -I "$G/scripts/wifi/ath11k-board-alias.py" "$FW/ath11k/WCN6855/hw2.0/board-2.bin" --check 2>&1) && ok "board-2.bin: $out" || no "board-2.bin: $out"
[ "$(s "$HISTEN")" = 338b774e70feeccd7718f9d2f25c5bfddf8254ddd2623fa25a778ffcaaf38a2e ] && ok "Histen engine" || no "Histen"
[ "$(s "$MIC")" = 34a5fb58b694703c1db7b70f01b2cc56fc5283109ca9d3be4b8d6207a77e1654 ] && ok "micarray weights" || no "micarray"
# Topology: one of the four-channel versions that micarray/tplg-four-channel-capture.py knows.
# Only the 466e500d ones have the DisplayPort front ends (MultiMedia5/6, hw:0,4/hw:0,5); a kernel
# with the DisplayPort audio links (displayport-N-dai-link in the DTB) must not be paired with the
# older fe7d4c4 one, or the HAL opens a PCM that does not exist once a monitor with audio is
# connected. Pull-mode topologies additionally require linux-patches:patches/audio/0015-0018 in
# vmlinuz.efi (checked via the same strings as crdroid-patches/scripts/prepare-tree.sh).
kpull_ok() {
  python3 -I - prebuilt-boot/vmlinuz.efi <<'PY'
import gzip, struct, sys, zlib
try:
    with open(sys.argv[1], "rb") as f:
        d = f.read()
    if d[:2] == b"MZ" and d[4:8] == b"zimg":
        off, size = struct.unpack_from("<II", d, 8)
        d = gzip.decompress(d[off:off + size])
except (OSError, EOFError, struct.error, zlib.error):
    sys.exit(1)
sys.exit(0 if (b"Failed to start Rx worker" in d and b"q6apm_pp%d\0" in d) else 1)
PY
}
case "$(s "$FW/qcom/sc8280xp/HUAWEI/gaokun3/audioreach-tplg.bin")" in
  071b385d55b89e9a6b7e5138a2d383a3dce3510493f086eac02dd2b4d85a9e0e)
    if kpull_ok; then
      ok "topology allows four channels (466e500d, DP + speaker/headphone pull mode)"
    else
      no "pull-mode topology requires linux-patches:patches/audio/0015-0018 in vmlinuz.efi"
    fi ;;
  8dc7d888fcaa3294c9e34376e3d55f1b5fc3f4f314aab5fccb05885ac62be103)
    if kpull_ok; then
      ok "topology allows four channels (466e500d, DP + speaker pull mode)"
    else
      no "pull-mode topology requires linux-patches:patches/audio/0015-0018 in vmlinuz.efi"
    fi ;;
  c92a816229e2edcbe5e4b873a01bbd3ef88c6a147ff8e7b214c641bbc8917095) ok "topology allows four channels (linux-firmware 466e500d, with DisplayPort)" ;;
  8f5f040b181eab482576b8c48c2bd5d55d8c9b4dfc364bc7f067fc07e3e10765)
    if grep -qa 'displayport-[0-9]-dai-link' prebuilt-boot/dtb/*.dtb 2>/dev/null; then
      no "topology has no DisplayPort front ends, but the kernel has DisplayPort audio links"
    else
      ok "topology allows four channels (audioreach-topology fe7d4c4, without DisplayPort)"
    fi ;;
  *) no "topology" ;;
esac
# The fetch script is in the patch repository (vendor/gaokun3-patches) for commits that pin it.
FD=$G/scripts/fetch-denoise-blobs.py
[ -f "$FD" ] || FD=$D/../../../vendor/gaokun3-patches/scripts/fetch-denoise-blobs.py
python3 -I "$FD" --check "$D/denoise/prebuilt" >/dev/null 2>&1 && ok "denoise/prebuilt verified" || no "denoise/prebuilt"
# Face models (commits that have face/face.mk): all four present and matching the pinned hashes. Older
# commits take them from face/prebuilt/ (SHA-256 in face.mk, which builds the ROM without face unlock
# when none is there: fail here so that they never go missing silently); newer ones from the vendor
# repository (SHA-1 in proprietary-files.txt).
if [ -f "$D/face/face.mk" ]; then
  if grep -qE '_v68\.bin:[0-9a-f]{64}' "$D/face/face.mk"; then
    want=$(grep -oE '[a-z0-9_]+_v68\.bin:[0-9a-f]{64}' "$D/face/face.mk" | awk -F: '{print $2 "  ./" $1}' | LC_ALL=C sort -k2)
    got=$(cd face/prebuilt 2>/dev/null && sha256sum ./*.bin 2>/dev/null | LC_ALL=C sort -k2)
    where=face/prebuilt
  elif [ -n "$V" ]; then
    want=$(sed -nE 's#^vendor/etc/gaokun3-face/([^|]+)\|([0-9a-f]{40})$#\2  ./\1#p' "$D/proprietary-files.txt" | LC_ALL=C sort -k2)
    got=$(cd "$P/etc/gaokun3-face" 2>/dev/null && sha1sum ./*.bin 2>/dev/null | LC_ALL=C sort -k2)
    where="the vendor repository"
  else
    want=; got=; where="no vendor repository"
  fi
  [ "$(printf '%s' "$want" | grep -c .)" = 4 ] && [ "$want" = "$got" ] && ok "face models (4, $where)" || no "face models ($where)"
fi
[ "$(s prebuilt-apps/fcitx5/fcitx5-android-arm64-v8a.apk)" = "$(cut -d' ' -f1 "$D/prebuilt-apps/fcitx5/fcitx5-android-arm64-v8a.apk.sha256")" ] && ok "fcitx5 APK" || no "fcitx5"
# CatShare: only commits whose device tree pins it (prebuilt-apps/catshare/).
if [ -f prebuilt-apps/catshare/CatShare.apk.sha256 ]; then
  [ "$(s prebuilt-apps/catshare/CatShare.apk)" = "$(cut -d' ' -f1 prebuilt-apps/catshare/CatShare.apk.sha256)" ] && ok "CatShare APK" || no "CatShare"
fi
# gk3boot-<version> (androidboot.bootloader). Versions start with a digit, which keeps the second
# stage's "gk3boot-second s1abi=2 <version>" marker out of the match.
v=$(head -1 prebuilt-gk3boot/version | tr -d '\r\n'); e=$(LC_ALL=C grep -ao "gk3boot-[0-9][A-Za-z0-9._+-]*" prebuilt-gk3boot/gk3boot.efi | sort -u | tr '\n' ' ')
[ "$e" = "gk3boot-$v " ] && ok "gk3boot.efi version $v matches the embedded string" || no "gk3boot version '$v' vs '$e'"
case "$v" in *.dirty*) no "gk3boot version is .dirty";; esac
lock=$D/prebuilt-gk3boot/gk3boot.lock
# Every binary the lock lists must match it. From gk3boot 0.5.0 the lock lists gk3boot.efi and
# gk3boot-stage1.efi (the executor is embedded in gk3boot.efi); older locks also list fastboot.img.
if [ -f "$lock" ]; then
  lk=1; [ "$v" = "$(sed -n 's/^version=//p' "$lock")" ] || lk=0
  for f in gk3boot.efi gk3boot-stage1.efi fastboot.img; do
    want=$(sed -n "s/^$f=//p" "$lock"); [ -n "$want" ] || continue
    [ "$(s prebuilt-gk3boot/$f)" = "$want" ] || lk=0
  done
  [ $lk = 1 ] && ok "gk3boot $v is the release pinned in gk3boot.lock" || no "gk3boot differs from gk3boot.lock"
fi
fb=prebuilt-gk3boot/fastboot.img
if [ -f "$lock" ] && ! grep -q '^fastboot.img=' "$lock"; then
  [ ! -e "$fb" ] && ok "no separate fastboot.img (embedded in gk3boot.efi)" || no "stray fastboot.img next to a gk3boot that embeds the executor"
else
  [ "$(head -c2 $fb | od -An -tx1 | tr -d ' \n')" = 1f8b ] && gzip -t $fb && [ "$(stat -c %s $fb)" -le 4194304 ] && ok "fastboot.img gzip, $(stat -c %s $fb) bytes" || no "fastboot.img"
fi
for x in $(find . -name '._*' -o -name .DS_Store); do no "junk file $x"; done
exit $bad
