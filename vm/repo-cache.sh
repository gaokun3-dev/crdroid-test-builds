#!/usr/bin/env bash
# The .repo cache in GCS, split into shards so that a restore runs several
# download | zstd -d | tar -x streams at once instead of one.
#
#   repo-cache.sh restore <gs://prefix> <src dir> <work dir>
#       exit 0: restored; 2: no cache in GCS; 1: failed (the caller removes .repo)
#       Writes <work dir>/repo-cache.state: KIND=sharded|single, AGE=<seconds>.
#   repo-cache.sh upload <gs://prefix> <src dir> <work dir>
#
# Layout under <prefix> (gs://<cache bucket>/repo):
#   CURRENT                  "<set> <shards>"; written only after every shard of <set> is in place
#   <set>/shard-NN.tar.zst   set = set-YYYYmmddHHMMSS-<host> (UTC); each shard holds whole git directories
#   dot-repo.tar.zst         the earlier single-object cache: restored while there is no CURRENT
# An upload never deletes the three newest sets, nor the set it replaces
# (another VM may be restoring it right now); other sets go once they are older
# than KEEP_SECS. The single object goes once a sharded set has been CURRENT
# before. When the previous CURRENT cannot be read, nothing is deleted.
# Output is plain ASCII.

set -euo pipefail
CMD=${1:?restore|upload}; P=${2:?gs prefix}; SRC=${3:?src dir}; D=${4:?work dir}
SHARDS=${GK3_REPO_SHARDS:-8}
SINGLE=$P/dot-repo.tar.zst
# Other sets are deleted only after this long, so a set another VM is still
# uploading is never touched. Must exceed the VM lifetime (GK3C_MAX_RUN, 6 h).
KEEP_SECS=$((7 * 3600))

age_of() {
    local u
    u=$(gcloud storage objects describe "$1" --format='value(update_time)' 2>/dev/null) || return 1
    [ -n "$u" ] || return 1
    echo $(( $(date +%s) - $(date -d "$u" +%s) ))
}

restore() {
    local cur set n age objs pids p i bad=0
    if cur=$(gcloud storage cat "$P/CURRENT" 2>/dev/null) && [ -n "$cur" ]; then
        set=${cur%% *}; n=${cur##* }
        age=$(age_of "$P/CURRENT") || age=0
        mapfile -t objs < <(gcloud storage ls "$P/$set/shard-*.tar.zst" 2>/dev/null)
        if [ "${#objs[@]}" -ne "$n" ]; then
            echo "repo cache: $set has ${#objs[@]} shards, CURRENT says $n"
            return 1
        fi
        echo "repo cache: $set, $n shards, age $((age / 3600)) h"
        pids=(); i=0
        # Each stream gets a timeout and one retry; shards are disjoint, and tar
        # replaces what a failed attempt left behind.
        for p in "${objs[@]}"; do
            ( t=$(date +%s)
              for a in 1 2; do
                  if timeout 1800 bash -o pipefail -c 'gcloud storage cat "$1" | zstd -dc | tar -x -C "$2"' _ "$p" "$SRC"; then
                      echo "  $(basename "$p"): $(( $(date +%s) - t )) s"; exit 0
                  fi
                  echo "  $(basename "$p"): attempt $a failed"
              done
              exit 1 ) > "$D/repo-restore-$i.log" 2>&1 &
            pids+=("$!"); i=$((i + 1))
        done
        for p in "${pids[@]}"; do wait "$p" || bad=1; done
        for i in $(seq 0 $((n - 1))); do tail -n 3 "$D/repo-restore-$i.log"; done
        [ "$bad" = 0 ] || return 1
        printf 'KIND=sharded\nAGE=%s\n' "$age" > "$D/repo-cache.state"
        return 0
    fi
    if age=$(age_of "$SINGLE"); then
        echo "repo cache: $SINGLE (single object), age $((age / 3600)) h"
        gcloud storage cat "$SINGLE" | zstd -dc | tar -x -C "$SRC" || return 1
        printf 'KIND=single\nAGE=%s\n' "$age" > "$D/repo-cache.state"
        return 0
    fi
    return 2
}

upload() {
    local set old oldset old_ok=0 n i f ok=1 obj now ts t listed keep3
    set=set-$(date -u +%Y%m%d%H%M%S)-$(hostname -s)
    rm -f "$D"/repo-shard-*.list
    # Whole git directories (and the few loose files) of .repo, largest first,
    # each to the currently smallest shard; NUL-separated paths relative to SRC.
    python3 -I - "$SRC" "$SHARDS" "$D" <<'PY'
import os, sys
src, n, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
root = os.path.join(src, ".repo")
entries = []

def size_of(path):
    total = 0
    for dp, _, files in os.walk(path):
        for f in files:
            try:
                total += os.lstat(os.path.join(dp, f)).st_size
            except OSError:
                pass
    return total

def walk(d):
    for name in sorted(os.listdir(d)):
        p = os.path.join(d, name)
        rel = os.path.relpath(p, src)
        if os.path.isdir(p) and not os.path.islink(p):
            # Descend only through projects/ and project-objects/ down to the
            # git directories; everything else at the top of .repo stays whole.
            if name.endswith(".git") or (d == root and name not in ("projects", "project-objects")):
                entries.append((size_of(p), rel))
            else:
                walk(p)
        else:
            entries.append((os.lstat(p).st_size, rel))

walk(root)
entries.sort(key=lambda e: (-e[0], e[1]))
bins = [[0, []] for _ in range(n)]
for size, rel in entries:
    b = min(bins, key=lambda x: x[0])
    b[0] += size
    b[1].append(rel)
k = 0
for total, paths in bins:
    if paths:
        with open(os.path.join(out, "repo-shard-%02d.list" % k), "w") as f:
            f.write("\0".join(paths) + "\0")
        print("shard-%02d: %d entries, %.1f GiB" % (k, len(paths), total / 2**30))
        k += 1
PY
    n=0
    for f in "$D"/repo-shard-*.list; do
        obj="$P/$set/$(basename "$f" .list | sed 's/^repo-//').tar.zst"
        t=$(date +%s)
        if tar -C "$SRC" --null -T "$f" -cf - | zstd -q -T6 -3 \
                | timeout 7200 gcloud storage cp -q - "$obj"; then
            n=$((n + 1))
            echo "$(basename "$obj"): $(( $(date +%s) - t )) s"
        else
            echo "upload failed: $obj"; ok=0; break
        fi
    done
    listed=0
    for i in 1 2 3; do
        listed=$(gcloud storage ls "$P/$set/shard-*.tar.zst" 2>/dev/null | wc -l) && [ "$listed" -eq "$n" ] && break
        sleep 10
    done
    if [ "$ok" = 1 ] && [ "$listed" -eq "$n" ]; then
        # A missing CURRENT and a failed read look alike; without a reliable
        # answer the cleanup below is skipped.
        old=
        for i in 1 2 3; do
            if old=$(gcloud storage cat "$P/CURRENT" 2>/dev/null); then old_ok=1; break; fi
            old=; sleep 5
        done
        echo "$set $n" | gcloud storage cp -q - "$P/CURRENT"
        echo "repo cache: CURRENT = $set ($n shards), was: ${old:-none}"
    else
        echo "repo cache: upload of $set incomplete; CURRENT unchanged"
        gcloud storage rm -r -q "$P/$set/" >/dev/null 2>&1 || true
        return 1
    fi
    # Clean up: keep the new set and the one it replaced; delete other sets old
    # enough that no VM can still be uploading them, and the single-object cache
    # once a sharded set had already been CURRENT (VMs started since then
    # restore shards, not the single object).
    if [ "$old_ok" != 1 ]; then
        echo "repo cache: previous CURRENT unknown; no cleanup this time"
        return 0
    fi
    oldset=${old%% *}
    [ -n "$oldset" ] && gcloud storage rm -q "$SINGLE" >/dev/null 2>&1 && echo "repo cache: deleted $SINGLE"
    now=$(date -u +%s)
    keep3=$(gcloud storage ls "$P/" 2>/dev/null | sed -n 's#.*/\(set-[0-9]\{14\}[^/]*\)/$#\1#p' | sort | tail -n 3 | tr '\n' ' ' || true)
    gcloud storage ls "$P/" 2>/dev/null | sed -n 's#.*/\(set-[0-9]\{14\}[^/]*\)/$#\1#p' | while read -r f; do
        [ "$f" = "$set" ] || [ "$f" = "$oldset" ] && continue
        [[ " $keep3 " == *" $f "* ]] && continue
        ts=$(date -u -d "${f:4:8} ${f:12:2}:${f:14:2}:${f:16:2}" +%s 2>/dev/null) || continue
        if [ $((now - ts)) -gt "$KEEP_SECS" ]; then
            gcloud storage rm -r -q "$P/$f/" >/dev/null 2>&1 && echo "repo cache: deleted $f"
        fi
    done || true
    return 0
}

case $CMD in
    restore) restore ;;
    upload) upload ;;
    *) echo "unknown command: $CMD"; exit 2 ;;
esac
