#!/bin/bash
# GCE shutdown-script for build VMs. On a Spot preemption GCE gives the guest
# about 30 seconds; save the build log and mark the run as preempted.
# Other shutdowns (the VM deleting itself, max-run-duration) are left to build.sh.
MD=http://metadata.google.internal/computeMetadata/v1
md() { curl -sf -H 'Metadata-Flavor: Google' "$MD/$1"; }
[ "$(md instance/preempted)" = TRUE ] || exit 0
export PATH=$PATH:/snap/bin
LOGS="$(md instance/attributes/gk3-logs)/$(md instance/name)"
echo "=== $(date -u +%FT%TZ) preempted" >> /var/log/gk3-build.log
# build.sh writes this file once the outcome is known (e.g. while it waits
# for the cache upload); keep that outcome instead of reporting a preemption.
if [ -f /var/log/gk3/result.json ]; then
    timeout 10 gcloud storage cp -q /var/log/gk3/result.json "$LOGS/result.json"
else
    printf '{"name": "%s", "status": "preempted"}\n' "$(md instance/name)" \
        | timeout 10 gcloud storage cp -q - "$LOGS/result.json"
fi
timeout 15 gcloud storage cp -q /var/log/gk3-build.log "$LOGS/build.log"
