# Settings for the GCE build pipeline, sourced by cloud/gk3cloud.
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

GK3C_SA=${GK3C_SA:-gk3-builder}
GK3C_ROLE=${GK3C_ROLE:-gk3SelfDelete}
GK3C_SECRET=${GK3C_SECRET:-gk3-r2}

# gaokun-android checkout used to resolve --ref and to cut the source bundle.
GK3C_REPO=${GK3C_REPO:-$WS/gaokun-android}
# Prebuilts bundle uploaded by `gk3cloud inputs` when no directory is given.
GK3C_INPUTS_DIR=${GK3C_INPUTS_DIR:-$WS/build/prebuilts-20261125}
# Where `gk3cloud fetch` puts artifacts (build/ is git-ignored).
GK3C_FETCH_DIR=${GK3C_FETCH_DIR:-$WS/build/cloud}
