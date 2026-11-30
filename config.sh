# Settings for the GCE build pipeline, sourced by gk3cloud.
# Every value can be overridden from the environment.

GK3C_PROJECT=${GK3C_PROJECT:-$(gcloud config get-value project 2>/dev/null || true)}
GK3C_REGION=${GK3C_REGION:-us-east1}
GK3C_ZONES=${GK3C_ZONES:-"us-east1-b us-east1-c us-east1-d"}
# 60 vCPU, 4 local SSDs (1500 GB): fills the default Spot quotas of 64 CPUs and
# 1500 GB local SSD in us-east1, so only one build VM runs at a time.
GK3C_MACHINE=${GK3C_MACHINE:-c3d-standard-60-lssd}
GK3C_IMAGE_FAMILY=${GK3C_IMAGE_FAMILY:-ubuntu-2404-lts-amd64}
GK3C_IMAGE_PROJECT=${GK3C_IMAGE_PROJECT:-ubuntu-os-cloud}
GK3C_BOOT_DISK=${GK3C_BOOT_DISK:-50GB}
# Hard upper bound on a VM's lifetime; GCE deletes the VM when it is reached.
# vm/repo-cache.sh keeps other .repo cache sets for 7 h (KEEP_SECS): keep it above this.
GK3C_MAX_RUN=${GK3C_MAX_RUN:-6h}

# Service account of the build VMs, and its custom role (self-delete only).
GK3C_SA=${GK3C_SA:-gk3-builder}
GK3C_ROLE=${GK3C_ROLE:-gk3SelfDelete}

# GitHub: this repository (workflow and releases) and the source repository.
GK3C_GH_REPO=${GK3C_GH_REPO:-gaokun3-dev/crdroid-test-builds}
GK3C_SRC_REPO=${GK3C_SRC_REPO:-gaokun3-dev/gaokun-android}
# The source branch whose builds are published; builds of other commits stay drafts.
GK3C_SRC_BRANCH=${GK3C_SRC_BRANCH:-dev}
# Service account the workflow impersonates through Workload Identity Federation.
GK3C_DISPATCH_SA=${GK3C_DISPATCH_SA:-gk3-dispatch}
GK3C_WIF_POOL=${GK3C_WIF_POOL:-github}
GK3C_WIF_PROVIDER=${GK3C_WIF_PROVIDER:-gaokun3-dev}

# gaokun-android checkout used to resolve refs and to cut the source bundle:
# next to this repository (as in the GitHub workflow), else one level up.
if [ -z "${GK3C_REPO:-}" ]; then
    GK3C_REPO=$HERE/../gaokun-android
    if [ ! -e "$GK3C_REPO/.git" ] && [ -e "$HERE/../../gaokun-android/.git" ]; then
        GK3C_REPO=$HERE/../../gaokun-android
    fi
fi
# Where `gk3cloud fetch` puts a build's directory when no DIR is given (default: .).
GK3C_FETCH_DIR=${GK3C_FETCH_DIR:-}
