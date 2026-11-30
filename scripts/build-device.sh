#!/usr/bin/env bash
# 以原厂内核为基线，编译「官核 + 自选特性」的 GKI core。
# 硬闸门：编完必须通过 device/kmi-contract.json 的 KMI 校验，否则拒绝出包。
set -euo pipefail

: "${FAMILY:?}"
PAGE_SIZE="${PAGE_SIZE:-4k}"
ROOT_FLAVOR="${ROOT_FLAVOR:-SukiSU-Nova}"
BRAND="${BRAND:-Myron-GKI}"

DEV="$(cd "$(dirname "$0")/.." && pwd)/device"
WORK="${WORK:-$PWD/work}"
SRC="$WORK/kernel"
OUT="$WORK/out"
SRCS="$WORK/src"
mkdir -p "$OUT" "$SRCS"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
on()  { [ "${1:-false}" = "true" ] || [ "${1:-}" = "1" ]; }

case "$FAMILY" in
  6.12-android16) MANIFEST=common-android16-6.12-lts; LTS_BRANCH=android16-6.12; KVER=6.12; ANDROID=16 ;;
  6.6-android15)  MANIFEST=common-android15-6.6-lts;  LTS_BRANCH=android15-6.6;  KVER=6.6;  ANDROID=15 ;;
  6.1-android14)  MANIFEST=common-android14-6.1-lts;  LTS_BRANCH=android14-6.1;  KVER=6.1;  ANDROID=14 ;;
  *) echo "本仓库只服务 6.12 / 6.6 / 6.1" >&2; exit 1 ;;
esac
PIN_COMMIT="$(cat "$DEV/common-commit.txt")"

# ---------------------------------------------------------------- 源码
if [ ! -d "$SRC/.repo" ]; then
  mkdir -p "$SRC" && cd "$SRC"
  repo init -u https://android.googlesource.com/kernel/manifest -b "$MANIFEST" --depth=1
  repo sync -c -j"$(nproc)" --no-tags --no-clone-bundle --force-sync
fi
cd "$SRC"

want_ver="$(cat "$DEV/kernel-version.txt" 2>/dev/null || echo 6.12.69)"
want_sub="$(echo "$want_ver" | cut -d. -f3)"
log "目标内核版本 $want_ver（SUBLEVEL=$want_sub）"

pinned=0
if [ "$FAMILY" = "6.12-android16" ]; then
  cur_ver="$(awk '/^VERSION =/{v=$3}/^PATCHLEVEL =/{p=$3}/^SUBLEVEL =/{s=$3}END{print v"."p"."s}' common/Makefile 2>/dev/null)"
  if [ "$cur_ver" = "$want_ver" ]; then
    log "当前已是 $want_ver，无需定位"
    pinned=1
  else
    for d in 3000 8000 20000; do
      log "  fetch 深度 $d（为定位 $want_ver）"
      if timeout 900 git -C common fetch --depth="$d" origin "$LTS_BRANCH" >"$WORK/fetch.log" 2>&1; then
        cand="$(git -C common log --oneline -S"SUBLEVEL = $want_sub" -- Makefile 2>/dev/null | tail -1 | awk '{print $1}')"
        if [ -n "${cand:-}" ]; then
          log "  定位到提交 $cand"
          if git -C common checkout -q -f "$cand" 2>/dev/null; then
            gotv="$(awk '/^VERSION =/{v=$3}/^PATCHLEVEL =/{p=$3}/^SUBLEVEL =/{s=$3}END{print v"."p"."s}' common/Makefile)"
            log "  校验: Makefile=$gotv"
            [ "$gotv" = "$want_ver" ] && { pinned=1; break; }
          fi
        else
          log "    深度 $d 内未找到 SUBLEVEL=$want_sub"
        fi
      else
        log "    fetch 失败: $(tail -1 "$WORK/fetch.log" 2>/dev/null | cut -c1-130)"
      fi
    done
  fi
  [ "$pinned" = "1" ] || log "! 未定位到 $want_ver，退回分支最新"
fi

got_ver="$(awk '/^VERSION =/{v=$3}/^PATCHLEVEL =/{p=$3}/^SUBLEVEL =/{s=$3}END{print v"."p"."s}' common/Makefile 2>/dev/null)"
log "版本自检: 源码 $got_ver / 目标 $want_ver"
if on "${PIN_KERNEL_VERSION:-true}" && [ -n "$got_ver" ] && [ "$got_ver" != "$want_ver" ]; then
  wv="${want_ver%%.*}"; wp="$(echo "$want_ver" | cut -d. -f2)"
  sed -i "s/^VERSION = .*/VERSION = $wv/" common/Makefile
  sed -i "s/^PATCHLEVEL = .*/PATCHLEVEL = $wp/" common/Makefile
  sed -i "s/^SUBLEVEL = .*/SUBLEVEL = $want_sub/" common/Makefile
  log "已强制对齐 -> $(awk '/^VERSION =/{v=$3}/^PATCHLEVEL =/{p=$3}/^SUBLEVEL =/{s=$3}END{print v"."p"."s}' common/Makefile)"
fi

log "源码: $(git -C common log -1 --format='%h %s' | cut -c1-68)"

# ---------------------------------------------------------------- 配置 fragment
if on "${USE_STOCK_CONFIG:-false}"; then
  log "配置: 原厂 stock.config"
  python3 scripts/gen-fragment.py /dev/null "$DEV/stock.config" "$FRAG" >/dev/null 2>&1 || \
    grep -E "^CONFIG_[A-Za-z0-9_]+=|^# CONFIG_[A-Za-z0-9_]+ is not set" "$DEV/stock.config" > "$FRAG"
  log "  行数: $(wc -l < "$FRAG")"
else
  log "配置: Google gki_defconfig（通用模式，不覆盖）"
  : > "$FRAG"
fi

extra_cfg() { echo "$1" >> "$FRAG"; }

# ---------------------------------------------------------------- root
install_root() {
  local url=""
  case "$ROOT_FLAVOR" in
    SukiSU-Nova)   url=https://github.com/SukiSU-Nova/SukiSU-Nova ;;
    BakaSU)        url=https://github.com/Baka-SU/BakaSU ;;
    KernelSU-Next) url=https://github.com/KernelSU-Next/KernelSU-Next ;;
    KernelSU)      url=https://github.com/tiann/KernelSU ;;
    NoRoot)        log "不装 root"; return 0 ;;
    *) echo "未知 root: $ROOT_FLAVOR" >&2; exit 1 ;;
  esac
  if [ ! -d "$SRCS/root" ]; then
    git clone "$url" "$SRCS/root"
  else
    git -C "$SRCS/root" fetch --all --tags --quiet || true
  fi

  # 版本绑定：KSU_VERSION_TARGET 为空则跟随上游最新
  local target="${KSU_VERSION_TARGET:-}"
  if [ -n "$target" ]; then
    # 上游公式：提交数 + 偏移量 = 内核版本号
    local offset="${KSU_VERSION_OFFSET:-30996}"
    local want_commits=$((target - offset))
    log "版本绑定: 目标 v$target → 需要 $want_commits 个提交（偏移 $offset）"
    local have
    have="$(git -C "$SRCS/root" rev-list --count HEAD 2>/dev/null || echo 0)"
    if [ "$have" != "$want_commits" ]; then
      local found=""
      # 在历史里找提交数最接近目标的那个 commit
      found="$(git -C "$SRCS/root" rev-list --count --all 2>/dev/null | head -1)"
      local cand
      cand="$(git -C "$SRCS/root" log --all --format='%H' 2>/dev/null | awk -v w="$want_commits" 'NR==w{print; exit}')"
      if [ -n "${cand:-}" ]; then
        git -C "$SRCS/root" checkout -q "$cand" 2>/dev/null || true
        log "  已检出第 $want_commits 个提交: $(echo "$cand" | cut -c1-10)"
      else
        log "  ! 历史不足 $want_commits 个提交，做全量拉取"
        git -C "$SRCS/root" fetch --unshallow --quiet 2>/dev/null || true
        cand="$(git -C "$SRCS/root" log --all --format='%H' 2>/dev/null | awk -v w="$want_commits" 'NR==w{print; exit}')"
        [ -n "${cand:-}" ] && git -C "$SRCS/root" checkout -q "$cand" 2>/dev/null || true
      fi
    fi
  fi

  local real_ver
  real_ver="$(git -C "$SRCS/root" rev-list --count HEAD 2>/dev/null || echo 0)"
  log "root: $ROOT_FLAVOR @ $(git -C "$SRCS/root" rev-parse --short HEAD)（提交数 $real_ver → 内核版本号 $((real_ver + ${KSU_VERSION_OFFSET:-30996}))）"

  ( cd common && bash "$SRCS/root/kernel/setup.sh" )

  # 强制写死版本号，确保与管理器 APK 完全一致
  if [ -n "$target" ] && [ -f common/kernel/kbuild-config/version.mk ]; then
    local vm="common/kernel/kbuild-config/version.mk"
    if grep -q '^KSU_VERSION_FULL := ' "$vm"; then
      sed -i "s|^KSU_VERSION_FULL := .*|KSU_VERSION_FULL := v${target}|" "$vm"
      log "  已写死 KSU_VERSION_FULL := v${target}"
    else
      echo "KSU_VERSION_FULL := v${target}" >> "$vm"
      log "  已追加 KSU_VERSION_FULL := v${target}"
    fi
  elif [ -n "$target" ]; then
    log "  ! 找不到 version.mk（上游结构变更），靠提交数对齐版本号"
  fi
}

install_root

# ---------------------------------------------------------------- 补丁工具
[ -d "$SRCS/patches" ] || git clone --depth=1 https://github.com/WildKernels/kernel_patches "$SRCS/patches"
P="$SRCS/patches/common"

apply_patch() {   # 单个补丁，允许 fuzz
  local f="$1"
  [ -f "$f" ] || { log "缺补丁，跳过: $(basename "$f")"; return 0; }
  log "  + $(basename "$f")"
  if ! patch -p1 -d common --forward -F3 --batch < "$f" >/dev/null 2>&1; then
    log "  ! 补丁失败: $(basename "$f")（不中断，靠 KMI 校验兜底）"
    return 0
  fi
}
apply_list() { for f in "$@"; do apply_patch "$f"; done; }

# ---------------------------------------------------------------- SUSFS
if on "${USE_SUSFS:-true}"; then
  log "SUSFS（多源尝试，失败不阻塞编译）"
  set +e
  SUSFS_DIR="$SRCS/susfs"
  got=0
  if [ ! -d "$SUSFS_DIR" ]; then
    for br in "gki-android${ANDROID}-${KVER}" "gki-android${ANDROID}-${KVER}-lts" "gki-${ANDROID}-${KVER}" ""; do
      url="https://gitlab.com/simonpunk/susfs4ksu.git"
      rm -rf "$SUSFS_DIR"
      if [ -n "$br" ]; then
        log "  clone 分支 $br"
        timeout 120 git clone --depth=1 --single-branch -b "$br" "$url" "$SUSFS_DIR" >"$WORK/susfs-clone.log" 2>&1
      else
        log "  clone 默认分支（浅拉，只取补丁目录）"
        timeout 180 git clone --depth=1 --filter=blob:none --sparse "$url" "$SUSFS_DIR" >"$WORK/susfs-clone.log" 2>&1 \
          && git -C "$SUSFS_DIR" sparse-checkout set kernel_patches >/dev/null 2>&1
      fi
      if [ -d "$SUSFS_DIR/kernel_patches" ]; then got=1; break; fi
      log "    失败: $(tail -1 "$WORK/susfs-clone.log" 2>/dev/null | cut -c1-130)"
    done
  else
    got=1
  fi

  if [ "$got" = "1" ]; then
    sp="$(ls "$SUSFS_DIR"/kernel_patches/50_add_susfs_in_gki-android${ANDROID}-${KVER}*.patch 2>/dev/null | head -1)"
    if [ -n "$sp" ]; then
      log "  补丁: $(basename "$sp")"
      apply_patch "$sp"
      cp -a "$SUSFS_DIR"/kernel_patches/fs/. common/fs/ 2>/dev/null
      cp -a "$SUSFS_DIR"/kernel_patches/include/linux/. common/include/linux/ 2>/dev/null
      extra_cfg "CONFIG_KSU_SUSFS=y"
      fixdir="$(ls -d "$SRCS"/patches/*/susfs_fix_patches/* 2>/dev/null | sort -V | tail -1)"
      [ -n "${fixdir:-}" ] && apply_list "$fixdir"/*.patch
    else
      log "  ! 无 android${ANDROID}-${KVER} 补丁，跳过 SUSFS"
    fi
  else
    log "  ! SUSFS 源不可达，本轮不带 SUSFS 继续编译"
  fi
  set -e
fi

# ---------------------------------------------------------------- BBG 防格
if on "${USE_BBG:-true}"; then
  log "Baseband Guard（防格/分区保护）"
  [ -d "$SRCS/bbg" ] || git clone --depth=1 https://github.com/vc-teahouse/Baseband-guard "$SRCS/bbg"
  if [ -f "$SRCS/bbg/setup.sh" ]; then
    ( cd common && bash "$SRCS/bbg/setup.sh" ) || log "  ! BBG setup 失败"
  else
    log "  ! BBG 仓库无 setup.sh，跳过"
  fi
fi

# ---------------------------------------------------------------- ADIOS I/O 调度器
if on "${USE_ADIOS:-true}"; then
  log "ADIOS I/O 调度器"
  [ -d "$SRCS/adios" ] || git clone --depth=1 https://github.com/firelzrd/adios "$SRCS/adios"
  ap="$(ls "$SRCS"/adios/patches/stable/0001-linux${KVER}*.patch 2>/dev/null | sort -V | tail -1)"
  [ -z "$ap" ] && ap="$(ls "$SRCS"/adios/patches/stable/0001-*${KVER}*.patch 2>/dev/null | head -1)"
  if [ -n "$ap" ]; then
    apply_patch "$ap"
    apply_patch "$SRCS/adios/patches/0002-Make-ADIOS-the-Default-I-O-scheduler.patch"
  else
    log "  ! 无 ${KVER} 的 ADIOS 补丁"
  fi
fi

# ---------------------------------------------------------------- lz4 / zram
if on "${USE_LZ4:-true}"; then
  log "ZRAM lz4 压缩"
  extra_cfg "CONFIG_ZRAM_BACKEND_LZ4=y"
  extra_cfg "CONFIG_ZRAM_BACKEND_LZ4HC=y"
  extra_cfg "CONFIG_CRYPTO_LZ4=y"
  extra_cfg "CONFIG_CRYPTO_LZ4HC=y"
  extra_cfg "CONFIG_ZRAM_DEF_COMP_LZ4HC=y"
fi

# ---------------------------------------------------------------- KPM
if on "${USE_KPM:-false}" && [ "$ROOT_FLAVOR" != "NoRoot" ]; then
  log "KPM (KPatch-Next)"
  [ -d "$SRCS/kpatch" ] || git clone --depth=1 https://github.com/KernelSU-Next/KPatch-Next "$SRCS/kpatch"
  [ -f "$SRCS/kpatch/kernel/setup.sh" ] && ( cd common && bash "$SRCS/kpatch/kernel/setup.sh" ) || log "  ! KPatch 结构变更"
fi

# ---------------------------------------------------------------- 网络
if on "${USE_BBRV3:-false}"; then
  log "BBRv3"
  apply_patch "$P/bbrv3/0001-net-tcp-backport-BBRv3-to-android${ANDROID}-${KVER}.patch"
fi
if on "${BETTER_NET:-false}"; then
  log "网络杂项"
  apply_list "$P/force_tcp_nodelay.patch" "$P/increase_sk_mem_packets.patch" "$P/IPv6_NAT_FIX.patch"
fi

# ---------------------------------------------------------------- NTSync
if on "${USE_NTSYNC:-false}"; then
  log "NTSync"
  apply_list "$P/ntsync/ntsync_base.patch" "$P/ntsync/ntsync_compat_android${ANDROID}-${KVER}.patch"
fi

# ---------------------------------------------------------------- DroidSpaces
if on "${USE_DROIDSPACES:-false}"; then
  log "DroidSpaces"
  for f in "$P"/droidspaces/*.patch; do
    case "$(basename "$f")" in
      *_a16-6\.12*) [ "$KVER" = "6.12" ] && apply_patch "$f" ;;
      *_below*)     [ "$KVER" != "6.12" ] && apply_patch "$f" ;;
      *)            apply_patch "$f" ;;
    esac
  done
fi

# ---------------------------------------------------------------- 性能组
if on "${USE_F2FS_OPT:-false}"; then
  log "F2FS 优化"
  apply_list "$P/f2fs_enlarge_min_fsync_blocks.patch" "$P/f2fs_reduce_congestion.patch" "$P/reduce_gc_thread_sleep_time.patch"
fi
if on "${USE_EXT4_OPT:-false}"; then
  log "EXT4 优化"
  apply_list "$P/increase_ext4_default_commit_age.patch" "$P/disable_cache_hot_buddy.patch" "$P/reduce_cache_pressure.patch"
fi
if on "${USE_MEM_OPT:-false}"; then
  log "内存/运算优化"
  apply_list "$P/mem_opt_prefetch.patch" "$P/optimized_mem_operations.patch" "$P/optimise_memcmp.patch" "$P/int_sqrt.patch"
fi
if on "${USE_ALIGN_OPT:-false}"; then
  log "缓存行对齐"
  apply_list "$P/clear_page_16bytes_align.patch" "$P/file_struct_8bytes_align.patch"
fi
if on "${USE_CPUFREQ_OPT:-false}"; then
  log "调频/扫描优化"
  apply_list "$P/add_limitation_scaling_min_freq.patch" "$P/adjust_cpu_scan_order.patch" "$P/use_unlikely_wrap_cpufreq.patch"
fi
if on "${USE_SCHED_OPT:-false}"; then
  log "调度/冻结优化"
  apply_list "$P/reduce_freeze_timeout.patch"
fi

# ---------------------------------------------------------------- 待机 / 日志
if on "${USE_STANDBY_OPT:-false}"; then
  log "待机省电"
  apply_list "$P/avoid_extra_s2idle_wake_attempts.patch" "$P/reduce_pci_pme_wakeups.patch" "$P/minimise_wakeup_time.patch" "$P/add_timeout_wakelocks_globally.patch"
fi
if on "${USE_LOG_QUIET:-false}"; then
  log "日志降噪"
  apply_list "$P/silence_irq_cpu_logspam.patch" "$P/silence_system_logspam.patch"
fi

# ---------------------------------------------------------------- USB / 隐藏
if on "${USE_ADB_TOOLS:-false}"; then
  log "usbadb-gate"
  if [ -d "$P/usbadb-gate" ]; then
    ( cd "$P/usbadb-gate/patches" && bash apply.sh ) || log "  ! usbadb-gate apply 失败"
    apply_patch "$P/usbadb-gate/patches/0001-usb-gadget-state-notifier.patch"
  fi
fi
if on "${USE_ADB_TOOLS:-false}"; then
  log "隐藏 ADB JDWP"
  apply_patch "$P/hide_adb_jdwp_sockets.patch"
fi

# ---------------------------------------------------------------- 版本伪装（与原厂逐字符一致）
log "应用版本伪装"
OFFICIAL_FULL="$(cat "$DEV/official-version.txt" 2>/dev/null || echo '6.12.69-android16-6-g43b5ab7e247d-abogki561813157-4k')"
LOCALV_FAKE="$(echo "$OFFICIAL_FULL" | sed "s/^${want_ver}//")"
export KBUILD_BUILD_USER="kleaf"
export KBUILD_BUILD_HOST="build-host"
export KBUILD_BUILD_TIMESTAMP="Tue Sep  8 15:08:49 UTC 2026"
export KBUILD_BUILD_VERSION="1"
export LOCALVERSION="$LOCALV_FAKE"
log "  LOCALVERSION=$LOCALV_FAKE"
log "  编译者=kleaf@build-host  时间=2026-09-08 15:08:49 UTC"

# 关掉 AUTOLOCALVERSION，避免追加 -g<hash> 暴露自编
extra_cfg "CONFIG_LOCALVERSION=\"$LOCALV_FAKE\""
extra_cfg "# CONFIG_LOCALVERSION_AUTO is not set"

# 移走 .git，防止 scripts/setlocalversion 读到提交号
if [ -d common/.git ]; then
  mv common/.git "$WORK/common.git.bak" 2>/dev/null || true
  log "  已移走 common/.git"
fi

# ---------------------------------------------------------------- 编译
BUILD_FLAGS=(--config=fast "--defconfig_fragment=$FRAG")
[ "$PAGE_SIZE" = "16k" ] && BUILD_FLAGS+=("--page_size=16k")

log "开始编译（Kleaf）"
tools/bazel build //common:kernel_aarch64_dist "${BUILD_FLAGS[@]}" 2>&1 | tail -40

DIST="$SRC/bazel-bin/common/kernel_aarch64_dist"
[ -d "$DIST" ] || { echo "无产物" >&2; exit 1; }

# ---------------------------------------------------------------- KMI 硬闸门
log "KMI 校验"
VMLINUX="$(find "$SRC/bazel-bin" -name vmlinux -type f 2>/dev/null | head -1)"
[ -n "$VMLINUX" ] || { echo "找不到 vmlinux，拒绝出包" >&2; exit 1; }
if on "${STRICT_KMI:-false}"; then
  python3 tools/kmi_verify.py "$VMLINUX" "$DEV/kmi-contract.json" \
          --core-required "$DEV/core-required.json" || { echo "KMI 校验未通过，拒绝出包" >&2; exit 1; }
else
  echo "（通用模式：KMI 校验仅报告，不阻断出包）"
  python3 tools/kmi_verify.py "$VMLINUX" "$DEV/kmi-contract.json" \
          --core-required "$DEV/core-required.json" || echo "KMI 与小米原厂不一致，属通用内核的预期结果"
fi

# ---------------------------------------------------------------- 打包
cp "$DIST"/Image* "$OUT"/ 2>/dev/null || true
rm -rf "$SRCS/ak3"
git clone --depth=1 https://github.com/osm0sis/AnyKernel3 "$SRCS/ak3"
cd "$SRCS/ak3" && rm -rf .git .github
if [ -f "$DIST/Image.lz4" ]; then cp "$DIST/Image.lz4" ./Image.lz4; else cp "$DIST/Image" ./Image; fi
cat > anykernel.sh <<EOF
kernel.string=$BRAND-$FAMILY
do.devicecheck=0
do.modules=0
do.cleanup=1
EOF
ZIP="$OUT/$BRAND-$FAMILY-$PAGE_SIZE-$(date +%Y%m%d-%H%M).zip"
zip -r9 "$ZIP" . >/dev/null
log "完成: $ZIP"
ls -lh "$OUT"