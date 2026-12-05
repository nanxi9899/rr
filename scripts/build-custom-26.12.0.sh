#!/usr/bin/env bash
# Build RR custom bootloader 26.12.0 from official 26.9.0 base image.
# Runs inside a Linux environment as root (needs losetup/mount/zstd/cpio).
#
# 本脚本为 26.12.0 全新定制构建（借鉴 26.11.0 的方法，但不复用其产物）：
#   - 基础镜像：RROrg/rr 官方 26.9.0
#   - 定制素材：i915 6.18.56 LTS 回移包 ×16、hdddb v3.7.140（均来自本仓库 assets/）
#   - 修复 26.11.0 的 bug：固件取 16 平台并集 + 启用 modulelist 中 i915 模块
#
# i915 打包要点（严格按上游 moetayuko/intel-gpu-i915-backports DSM 包结构）：
#   1) 每个平台使用“同名平台”的驱动包合并 .ko —— 各平台 .ko 集合不同。
#   2) firmware 取全部 16 平台包的并集 —— 各平台固件不通用。
#   3) RR 官方 initrd 的 modulelist 默认把 i915 模块全部注释掉，必须取消注释，
#      否则即使 .ko/固件都打包了，启动后也不会加载这些驱动（26.11.0 的 bug）。
set -euo pipefail

VERSION="26.12.0"
BASE_VERSION="26.9.0"
VER_I915="1.6.18.56.261028.0"
I915_TAG="I915_6.18.56_LTS_261028.0"
ASSET="rr-${VERSION}.img.zip"
IMG_NAME="rr-${VERSION}.img"
WORKDIR="/root/rrbuild-26.12.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/assets"
PLATFORMS="epyc7002-7.1 epyc7002-7.2 epyc7002-7.3 epyc7002-7.4 epyc7003-7.4 epyc7003ntb-7.4 geminilakenk-7.2 geminilakenk-7.3 geminilakenk-7.4 icelaked-7.4 r1000nk-7.2 r1000nk-7.3 r1000nk-7.4 v1000nk-7.2 v1000nk-7.3 v1000nk-7.4"
BASE_IMG_LOCAL="${BASE_IMG_LOCAL:-}"   # 可选：本地基础镜像路径，避免重复下载

log() { echo "===== $* ====="; }

log "Check vendored assets under ${ASSETS_DIR}"
[ -d "${ASSETS_DIR}/i915" ] || { echo "ERROR: missing assets/i915"; exit 1; }
[ -f "${ASSETS_DIR}/hdddb/hdddb.sh" ] || { echo "ERROR: missing assets/hdddb/hdddb.sh"; exit 1; }
[ -f "${ASSETS_DIR}/hdddb/install.sh" ] || { echo "ERROR: missing assets/hdddb/install.sh"; exit 1; }
for combo in ${PLATFORMS}; do
  [ -f "${ASSETS_DIR}/i915/i915-dsm-${combo}-${VER_I915}.tar.gz" ] || { echo "ERROR: missing vendored bundle for ${combo}"; exit 1; }
done

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cd "$WORKDIR"

log "[1/10] Prepare official base image ${BASE_VERSION}"
if [ -n "${BASE_IMG_LOCAL}" ] && [ -f "${BASE_IMG_LOCAL}" ]; then
  echo "using local base image: ${BASE_IMG_LOCAL}"
  cp "${BASE_IMG_LOCAL}" "rr-${BASE_VERSION}.img.zip"
else
  curl -fL --retry 5 --retry-all-errors --retry-delay 3 -o "rr-${BASE_VERSION}.img.zip" \
    "https://github.com/RROrg/rr/releases/download/${BASE_VERSION}/rr-${BASE_VERSION}.img.zip"
fi
unzip -q -o "rr-${BASE_VERSION}.img.zip"
ls -lh rr.img

log "[2/10] Attach loop with partscan and mount partitions"
LOOP=$(losetup -fP --show rr.img)
echo "loop device: ${LOOP}"
partprobe "${LOOP}" 2>/dev/null || true
for i in $(seq 1 10); do
  [ -b "${LOOP}p3" ] && break
  sleep 1
done
ls -l "${LOOP}"p* 2>/dev/null || true
[ -b "${LOOP}p1" ] && [ -b "${LOOP}p3" ] || { echo "ERROR: partition devices not found"; exit 1; }
mkdir -p /mnt/rrp1 /mnt/rrp3
mount "${LOOP}p1" /mnt/rrp1
mount "${LOOP}p3" /mnt/rrp3
df -h /mnt/rrp1 /mnt/rrp3

log "[3/10] Set version on p1"
printf '%s' "${VERSION}" > /mnt/rrp1/RR_VERSION
cat /mnt/rrp1/RR_VERSION; echo

log "[4/10] Patch initrd consts.sh and enable i915 modules in modulelist"
rm -rf /tmp/rrinitrd && mkdir -p /tmp/rrinitrd
zstd -dc /mnt/rrp3/initrd-rr | cpio -idm -D /tmp/rrinitrd >/dev/null 2>&1 || true
[ -f /tmp/rrinitrd/opt/rr/include/consts.sh ] || { echo "ERROR: consts.sh not extracted"; exit 1; }
sed -i "s/^RR_VERSION=.*/RR_VERSION=\"${VERSION}\"/" /tmp/rrinitrd/opt/rr/include/consts.sh
sed -i 's/^RR_RELEASE=.*/RR_RELEASE=""/' /tmp/rrinitrd/opt/rr/include/consts.sh
grep -E '^RR_VERSION|^RR_RELEASE' /tmp/rrinitrd/opt/rr/include/consts.sh
# 取消注释 modulelist 里实际存在的 i915 相关模块（含 i2c-algo-bit / hdmi，这些包里都有）
MLIST_FILE="/tmp/rrinitrd/opt/rr/patch/modulelist"
if [ -f "${MLIST_FILE}" ]; then
  sed -i -E 's/^#(N[[:space:]]+(dmabuf|drm|drm_buddy|drm_client_lib|drm_display_helper|drm_kms_helper|drm_mipi_dsi|drm_panel_orientation_quirks|i2c-algo-bit|i915-compat|intel-gtt|ttm|i915|auxiliary|gpu_buddy|hdmi)\.ko)/\1/' "${MLIST_FILE}"
  echo "-- i915 modulelist entries enabled:"
  grep -E '^N[[:space:]]+(dmabuf|drm|drm_buddy|drm_client_lib|drm_display_helper|drm_kms_helper|drm_mipi_dsi|drm_panel_orientation_quirks|i2c-algo-bit|i915-compat|intel-gtt|ttm|i915|auxiliary|gpu_buddy|hdmi)\.ko' "${MLIST_FILE}" || true
else
  echo "WARN: modulelist not found at ${MLIST_FILE}; skipping modulelist patch"
fi
cp /mnt/rrp3/initrd-rr /tmp/initrd-rr.orig
(cd /tmp/rrinitrd && find . -print0 2>/dev/null | cpio --null -o -H newc -R root:root 2>/dev/null | zstd -19 -T0 -f -c - > /tmp/initrd-rr.new) || true
[ -s /tmp/initrd-rr.new ] || { echo "ERROR: initrd repack failed"; exit 1; }
cp /tmp/initrd-rr.new /mnt/rrp3/initrd-rr
ls -lh /tmp/initrd-rr.orig /mnt/rrp3/initrd-rr

log "[5/10] Merge i915 modules into 16 platform packages"
for combo in ${PLATFORMS}; do
  modfile="${combo}-5.10.55.tgz"
  i915file="i915-dsm-${combo}-${VER_I915}.tar.gz"
  [ -f "/mnt/rrp3/modules/${modfile}" ] || { echo "ERROR: missing ${modfile}"; exit 1; }
  [ -f "${ASSETS_DIR}/i915/${i915file}" ] || { echo "ERROR: missing vendored ${i915file}"; exit 1; }
  w="modwork/${combo}"
  rm -rf "${w}" && mkdir -p "${w}"
  tar -xzf "/mnt/rrp3/modules/${modfile}" -C "${w}"
  t=$(mktemp -d)
  tar -xzf "${ASSETS_DIR}/i915/${i915file}" -C "${t}"
  [ -d "${t}/modules" ] || { echo "ERROR: no modules dir in ${i915file}"; rm -rf "${t}"; exit 1; }
  (cd "${t}/modules" && find . -type f -name '*.ko' -print0) | while IFS= read -r -d '' ko; do
    mkdir -p "${w}/$(dirname "${ko}")"
    cp -f "${t}/modules/${ko}" "${w}/${ko}"
  done
  [ -f "${w}/i915.ko" ] || { echo "ERROR: i915.ko missing after merge for ${combo}"; rm -rf "${t}"; exit 1; }
  KO_COUNT=$(find "${w}" -type f -name '*.ko' | wc -l)
  rm -rf "${t}"
  (cd "${w}" && tar -czf "/tmp/${modfile}.new" .)
  cp "/tmp/${modfile}.new" "/mnt/rrp3/modules/${modfile}"
  echo "-- ${combo} OK (${KO_COUNT} .ko)"
done

log "[6/10] Merge i915 firmware from ALL 16 platform bundles (union)"
rm -rf fwwork && mkdir -p fwwork
tar -xzf /mnt/rrp3/modules/firmware.tgz -C fwwork
mkdir -p fwwork/i915
for combo in ${PLATFORMS}; do
  i915file="i915-dsm-${combo}-${VER_I915}.tar.gz"
  f="${ASSETS_DIR}/i915/${i915file}"
  [ -f "${f}" ] || { echo "ERROR: missing vendored ${i915file}"; exit 1; }
  t=$(mktemp -d)
  tar -xzf "${f}" -C "${t}"
  [ -d "${t}/firmware" ] || { echo "ERROR: no firmware dir in ${i915file}"; rm -rf "${t}"; exit 1; }
  (cd "${t}/firmware" && find . -type f -print0) | while IFS= read -r -d '' fw; do
    mkdir -p "fwwork/i915/$(dirname "${fw}")"
    cp -f "${t}/firmware/${fw}" "fwwork/i915/${fw}"
  done
  rm -rf "${t}"
done
FW_COUNT=$(find fwwork/i915 -type f | wc -l)
echo "-- merged i915 firmware files: ${FW_COUNT}"
[ "${FW_COUNT}" -ge 40 ] || { echo "ERROR: too few i915 firmware files (${FW_COUNT})"; exit 1; }
(cd fwwork && tar -czf /tmp/firmware.tgz.new .)
cp /tmp/firmware.tgz.new /mnt/rrp3/modules/firmware.tgz
ls -lh /mnt/rrp3/modules/firmware.tgz

log "[7/10] Replace hdddb with v3.7.140"
grep -m1 'scriptver=' "${ASSETS_DIR}/hdddb/hdddb.sh"
rm -rf hddwork && mkdir -p hddwork/root/usr/bin
cp "${ASSETS_DIR}/hdddb/install.sh" hddwork/install.sh
cp "${ASSETS_DIR}/hdddb/hdddb.sh" hddwork/root/usr/bin/hdddb.sh
(cd hddwork && tar -czf /tmp/hdddb-all.tgz .)
cp /tmp/hdddb-all.tgz /mnt/rrp3/addons/hdddb/all.tgz
ls -lh /mnt/rrp3/addons/hdddb/all.tgz

log "[8/10] Verify version consistency before unmount"
echo "-- p1 RR_VERSION: $(cat /mnt/rrp1/RR_VERSION)"
echo "-- initrd RR_VERSION: $(grep -m1 '^RR_VERSION' /tmp/rrinitrd/opt/rr/include/consts.sh)"

log "[9/10] Unmount and package"
sync
umount /mnt/rrp1 /mnt/rrp3
losetup -d "${LOOP}"
mv rr.img "${IMG_NAME}"
zip -6 "${ASSET}" "${IMG_NAME}"
sha256sum "${IMG_NAME}" "${ASSET}" > "sha256sum-${VERSION}.txt"
cat "sha256sum-${VERSION}.txt"
echo "===== BUILD DONE (${VERSION}) ====="
echo "Artifacts in: ${WORKDIR}"
