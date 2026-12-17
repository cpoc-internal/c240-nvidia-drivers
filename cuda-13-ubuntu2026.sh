#!/usr/bin/env bash
# Reproduces the NVIDIA driver + CUDA + DOCA setup built on c240m8-2
# Target: Ubuntu 26.04 (resolute), kernel 7.0.0-xx-generic, x86_64, Secure Boot ON,
#         2x NVIDIA L40S. Run as root.
#
# Design choices (learned the hard way):
#  - Use Canonical PRE-SIGNED kernel modules (linux-modules-nvidia-*), NOT DKMS.
#    DKMS builds are signed with a local key that is not enrolled in MOK, so the
#    kernel rejects them under Secure Boot, and a failing DKMS autoinstall can
#    leave linux-image half-configured.
#  - Use the 580-server-open branch so userspace == signed module version.
#    (Desktop 580-open userspace was 580.196.11 vs signed module 580.196.07 -> NVML mismatch.)
#  - Headless packages only: libnvidia-gl-580-server conflicts with libnvidia-egl-gbm1.
#  - CUDA 13.0 nvcc breaks on 26.04's glibc (rsqrt noexcept) -> use CUDA 13.3 from the ubuntu2604 repo.
#  - DOCA: userspace only (no OFED/DKMS kernel modules); no ConnectX/BlueField in this host.
set -euo pipefail

CUDA_VER="${CUDA_VER:-13-3}"            # toolkit package suffix (cuda-toolkit-13-3)
DRIVER_BRANCH="${DRIVER_BRANCH:-580}"   # signed-module branch
DOCA_REPO="${DOCA_REPO:-latest-3.6-LTS}"
KVER="$(uname -r)"

export DEBIAN_FRONTEND=noninteractive

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
. /etc/os-release
[ "$VERSION_ID" = "26.04" ] || echo "WARNING: written for Ubuntu 26.04, found $VERSION_ID"

echo "### 1. Base packages"
apt-get update
apt-get install -y curl gnupg ca-certificates build-essential

echo "### 2. NVIDIA driver (signed modules, headless, server-open branch)"
apt-get install -y \
  "linux-modules-nvidia-${DRIVER_BRANCH}-server-open-${KVER}" \
  "nvidia-headless-no-dkms-${DRIVER_BRANCH}-server-open" \
  "nvidia-utils-${DRIVER_BRANCH}-server"

# Make sure no DKMS copy shadows the signed modules (it would be unsigned).
apt-get purge -y "nvidia-dkms-${DRIVER_BRANCH}-server-open" "nvidia-dkms-${DRIVER_BRANCH}-open" 2>/dev/null || true
if command -v dkms >/dev/null; then
  for v in $(dkms status 2>/dev/null | grep -o 'nvidia/[0-9.]*' | sort -u); do
    dkms remove "$v" --all || true
  done
fi
depmod -a
echo "Module in use: $(modinfo -F filename nvidia)  signer: $(modinfo -F signer nvidia)"
modprobe nvidia
nvidia-smi

echo "### 3. CUDA apt repo for ubuntu2604 (replaces the wrong ubuntu2204 list)"
if [ -f /etc/apt/sources.list.d/cuda-ubuntu2204-x86_64.list ]; then
  mv /etc/apt/sources.list.d/cuda-ubuntu2204-x86_64.list /root/cuda-ubuntu2204-x86_64.list.disabled
fi
tmp="$(mktemp -d)"
curl -fsSL -o "$tmp/cuda-keyring.deb" \
  https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2604/x86_64/cuda-keyring_1.1-1_all.deb
dpkg -i "$tmp/cuda-keyring.deb"
rm -rf "$tmp"
apt-get update

echo "### 4. CUDA toolkit ${CUDA_VER}"
apt-get install -y "cuda-toolkit-${CUDA_VER}"     # do NOT install cuda-drivers (would pull a different driver)
cat > /etc/profile.d/cuda.sh <<'EOF'
export PATH=/usr/local/cuda/bin${PATH:+:$PATH}
export LD_LIBRARY_PATH=/usr/local/cuda/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
EOF
. /etc/profile.d/cuda.sh
nvcc --version | tail -2

echo "### 5. DOCA repo (${DOCA_REPO}, ubuntu26.04)"
DOCA_BASE="https://linux.mellanox.com/public/repo/doca/${DOCA_REPO}/ubuntu26.04/x86_64"
curl -fsSL "$DOCA_BASE/doca_keyring.gpg" -o /usr/share/keyrings/doca_keyring.gpg
gpg --show-keys --with-fingerprint /usr/share/keyrings/doca_keyring.gpg || true   # verify fingerprint if required
echo "deb [signed-by=/usr/share/keyrings/doca_keyring.gpg] $DOCA_BASE ./" > /etc/apt/sources.list.d/doca.list

# CUDA repo carries an older 'mft' with higher priority; prefer DOCA's.
cat > /etc/apt/preferences.d/doca-mft <<'EOF'
Package: mft
Pin: origin linux.mellanox.com
Pin-Priority: 900
EOF
apt-get update

echo "### 6. DOCA userspace (runtime + devel). Replaces 'sos' with doca-sosreport (hard dependency)."
apt-get install -y doca-all-userspace
# For ConnectX/BlueField hardware you would additionally need doca-all (OFED kernel DKMS modules);
# under Secure Boot those must be signed/enrolled via MOK. Not needed on this host.

echo "### 7. Verification"
nvidia-smi -L
cat > /tmp/cuda_test.cu <<'EOF'
#include <cstdio>
__global__ void k(){}
int main(){int n; cudaGetDeviceCount(&n); k<<<1,1>>>(); cudaError_t e=cudaDeviceSynchronize();
printf("devices=%d err=%s\n",n,cudaGetErrorString(e));}
EOF
nvcc /tmp/cuda_test.cu -o /tmp/cuda_test && /tmp/cuda_test
rm -f /tmp/cuda_test /tmp/cuda_test.cu
/opt/mellanox/doca/tools/doca_caps --list-devs || true   # "No DOCA device was found" is expected without a ConnectX/BlueField
dpkg -l | grep -E '^(iF|iU|iH|iR)' && echo "WARNING: broken packages above" || echo "dpkg state clean"
echo "Done. Log out/in (or 'source /etc/profile.d/cuda.sh') to get nvcc on PATH."
