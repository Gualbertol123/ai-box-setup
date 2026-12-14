#!/usr/bin/env bash
# setup-server.sh — turn a fresh Ubuntu Server 24.04 LTS PC with an NVIDIA GPU
# (built for a GTX 1080 / Pascal) into a private, multi-user AI platform,
# reachable only over Tailscale.
#
#   sudo bash setup-server.sh            run the next phase (1, then 2)
#   sudo bash setup-server.sh check      preflight + model plan, changes nothing
#   sudo bash setup-server.sh phase1     force a phase
#   sudo bash setup-server.sh phase2     (also: re-apply config after edits)
#
# Phase 1: system, NVIDIA driver 580, CUDA 12.9, Docker, Cockpit. Then reboot.
# Phase 2: llama.cpp, models, the app stack, Tailscale, firewall, backups.
#
# Settings: ai-box.conf next to this script (see ai-box.conf.example), or after
# install /etc/ai-box/ai-box.conf. Every step is safe to re-run.
# Full log: /var/log/ai-box-setup.log

set -Eeuo pipefail

# ------------------------------------------------------------- constants ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
NV_BRANCH="580"                     # last NVIDIA branch with Pascal support
CUDA_VER="12-9"                     # last CUDA that builds for Pascal (sm_61)
CUDA_HOME="/usr/local/cuda-12.9"
SVC_USER="llm"
LLAMA_DIR="/opt/llama.cpp"
MODELS_DIR="/opt/models"
STACK_DIR="/opt/ai-box"
KIT_DIR="/opt/ai-box/kit"           # copy of this kit, for later re-runs
HF_VENV="/opt/hf-venv"
ENV_BIG="/etc/llama-server-big.env"
ENV_FAST="/etc/llama-server-fast.env"
CONF_DIR="/etc/ai-box"
CONF="$CONF_DIR/ai-box.conf"
STATE="$CONF_DIR/state.env"         # what setup decided (read by `ai-box`)
STATE_DIR="/var/lib/ai-box-setup"
LOG="/var/log/ai-box-setup.log"
PORT_BIG=8080
PORT_FAST=8081

# ---------------------------------------------------------------- output ----
say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m!!  %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mXX  %s\033[0m\n' "$*" >&2; printf '    Full log: %s\n' "$LOG" >&2; exit 1; }
rnd()  { python3 -c 'import secrets; print(secrets.token_hex(24))'; }
on_err() { printf '\n\033[1;31mXX  Failed (line %s): %s\033[0m\n    Full log: %s\n    Fix the cause and re-run — finished steps are skipped.\n' "$1" "$2" "$LOG" >&2; }
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

# retry N cmd...  — for network steps
retry() {
  local n="$1" i; shift
  for ((i = 1; i <= n; i++)); do
    "$@" && return 0
    [[ $i -lt $n ]] && { warn "Attempt $i/$n failed: $*  — retrying in $((i * 10))s"; sleep $((i * 10)); }
  done
  return 1
}
apt_get() { retry 3 apt-get "$@"; }
yesish()  { [[ "${1,,}" =~ ^(y|yes|on|true|1)$ ]]; }

[[ $EUID -eq 0 ]] || { echo "Run with sudo:  sudo bash $0 ${*:-}"; exit 1; }
mkdir -p "$STATE_DIR" "$CONF_DIR"; chmod 700 "$CONF_DIR"
touch "$LOG"; chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1
printf '\n===== %s  setup-server.sh %s =====\n' "$(date -Is)" "${*:-}" >>"$LOG"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

# ---------------------------------------------------------------- config ----
KNOBS=(MODEL_PROFILE BIG_REPO BIG_QUANT BIG_ALIAS BIG_SIZE_GB FAST_ENABLE FAST_REPO
  FAST_QUANT FAST_ALIAS BIG_CTX BIG_PARALLEL FAST_CTX FAST_PARALLEL BIG_VISION
  BIG_EXTRA_ARGS FAST_EXTRA_ARGS HF_TOKEN LLAMA_REF GPU_POWER_LIMIT TS_HOSTNAME
  TS_AUTHKEY EXPOSE_GATEWAY ALLOW_LAN_SSH DOCKER_SUBNET TZ BACKUP_DIR BACKUP_KEEP
  BACKUP_TIME AUTO_REBOOT OPT_DISK POOL_DISK GROW_ROOT)
declare -A CLI_OVERRIDE=()
for v in "${KNOBS[@]}"; do [[ -n "${!v+x}" ]] && CLI_OVERRIDE[$v]="${!v}"; done

load_config() {
  # defaults
  MODEL_PROFILE=auto BIG_REPO="" BIG_QUANT="" BIG_ALIAS="" BIG_SIZE_GB=""
  FAST_ENABLE=auto FAST_REPO="unsloth/Qwen3.5-9B-GGUF" FAST_QUANT="Q4_K_M" FAST_ALIAS="qwen3.5-9b"
  BIG_CTX=131072 BIG_PARALLEL=2 FAST_CTX=32768 FAST_PARALLEL=4 BIG_VISION=yes
  BIG_EXTRA_ARGS="" FAST_EXTRA_ARGS="" HF_TOKEN="" LLAMA_REF=auto GPU_POWER_LIMIT=""
  TS_HOSTNAME=ai-box TS_AUTHKEY="" EXPOSE_GATEWAY=yes ALLOW_LAN_SSH=auto
  DOCKER_SUBNET=172.30.0.0/24 TZ=auto BACKUP_DIR=auto BACKUP_KEEP=7 BACKUP_TIME=03:00
  AUTO_REBOOT=no OPT_DISK=auto POOL_DISK=auto GROW_ROOT=auto

  # A conf next to the script is the newest intent: install it as the live copy.
  local kit_conf="$SCRIPT_DIR/ai-box.conf"
  if [[ -f "$kit_conf" && "$(readlink -f "$kit_conf")" != "$(readlink -f "$CONF")" ]]; then
    if [[ ! -f "$CONF" ]] || ! cmp -s "$kit_conf" "$CONF"; then
      [[ -f "$CONF" ]] && cp -a "$CONF" "$CONF.bak.$(date +%Y%m%d%H%M%S)"
      install -m 600 "$kit_conf" "$CONF"
      echo "Using settings from $kit_conf (installed as $CONF)"
    fi
  fi
  if [[ ! -f "$CONF" ]]; then
    if [[ -f "$SCRIPT_DIR/ai-box.conf.example" ]]; then
      install -m 600 "$SCRIPT_DIR/ai-box.conf.example" "$CONF"
    else
      : >"$CONF"; chmod 600 "$CONF"
    fi
  fi
  # shellcheck disable=SC1090
  source "$CONF"
  for v in "${!CLI_OVERRIDE[@]}"; do printf -v "$v" '%s' "${CLI_OVERRIDE[$v]}"; done

  [[ "$TZ" == auto ]] && TZ="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)"
  [[ "$BACKUP_DIR" == auto ]] && { if mountpoint -q /srv/data 2>/dev/null; then BACKUP_DIR=/srv/data/backups; else BACKUP_DIR=/var/backups/ai-box; fi; }
  return 0
}

save_state() {  # save_state KEY VALUE  — upsert into $STATE
  local k="$1" v="$2"
  touch "$STATE"; chmod 600 "$STATE"
  if grep -q "^$k=" "$STATE"; then
    python3 - "$STATE" "$k" "$v" <<'PY'
import sys, shlex
p, k, v = sys.argv[1:]
lines = open(p).read().splitlines()
out = [f"{k}={shlex.quote(v)}" if l.startswith(k + "=") else l for l in lines]
open(p, "w").write("\n".join(out) + "\n")
PY
  else
    printf '%s=%q\n' "$k" "$v" >>"$STATE"
  fi
}

# ------------------------------------------------------------- hardware ----
ram_gib()  { awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo; }
free_gib() { df -BG --output=avail "$1" 2>/dev/null | tail -1 | tr -dc '0-9'; }
phys_cores() { lscpu -p=Core,Socket | grep -v '^#' | sort -u | wc -l; }

# GPUs, biggest VRAM first: "index|uuid|name|mem_mib|compute_cap"
gpu_list() {
  nvidia-smi --query-gpu=index,uuid,name,memory.total,compute_cap --format=csv,noheader,nounits 2>/dev/null \
    | sed 's/, /|/g' | sort -t'|' -k4,4nr
}

# Resolve MODEL_PROFILE / FAST_ENABLE into concrete choices.
plan_models() {
  local ram; ram="$(ram_gib)"
  local prof="$MODEL_PROFILE"
  if [[ "$prof" == auto ]]; then
    if   ((ram >= 60)); then prof=xl
    elif ((ram >= 44)); then prof=large
    elif ((ram >= 30)); then prof=medium
    else prof=small; fi
  fi
  local q4="unsloth/Qwen4-35B-A3B-GGUF"
  case "$prof" in
    xl)     P_BIG_REPO=$q4; P_BIG_QUANT=UD-Q4_K_XL; P_BIG_ALIAS=qwen4; P_BIG_GB=37 ;;
    large)  P_BIG_REPO=$q4; P_BIG_QUANT=UD-IQ4_XS;  P_BIG_ALIAS=qwen4; P_BIG_GB=33 ;;
    medium) P_BIG_REPO=$q4; P_BIG_QUANT=UD-IQ3_XXS; P_BIG_ALIAS=qwen4; P_BIG_GB=30 ;;
    small)  P_BIG_REPO="unsloth/Qwen3.5-9B-GGUF"; P_BIG_QUANT=Q4_K_M; P_BIG_ALIAS=qwen3.5-9b; P_BIG_GB=6 ;;
    custom)
      [[ -n "$BIG_REPO" && -n "$BIG_QUANT" && -n "$BIG_ALIAS" ]] \
        || die "MODEL_PROFILE=custom needs BIG_REPO, BIG_QUANT and BIG_ALIAS in $CONF"
      P_BIG_REPO=$BIG_REPO; P_BIG_QUANT=$BIG_QUANT; P_BIG_ALIAS=$BIG_ALIAS; P_BIG_GB=${BIG_SIZE_GB:-40} ;;
    *) die "Unknown MODEL_PROFILE '$MODEL_PROFILE' (auto|xl|large|medium|small|custom)" ;;
  esac
  P_PROFILE=$prof

  case "${FAST_ENABLE,,}" in
    yes|on|true|1) P_FAST=yes ;;
    no|off|false|0) P_FAST=no ;;
    *) if [[ "$prof" != small && "$ram" -ge 38 ]]; then P_FAST=yes; else P_FAST=no; fi ;;
  esac
  # The small profile already IS the 9B model: no point running it twice.
  [[ "$P_FAST" == yes && "$P_BIG_REPO" == "$FAST_REPO" && "$P_BIG_QUANT" == "$FAST_QUANT" ]] && P_FAST=no
  P_FAST_GB=6
  P_VISION=no; yesish "$BIG_VISION" && P_VISION=yes
  P_FAST_NEED=0; [[ "$P_FAST" == yes ]] && P_FAST_NEED=$P_FAST_GB
  P_NEED_GB=$((P_BIG_GB + P_FAST_NEED + 25))   # models + llama.cpp build + Docker images
}

print_plan() {
  local ram; ram="$(ram_gib)"
  echo "    RAM ${ram} GiB  ·  CPU $(phys_cores) cores  ·  free disk on /opt $(free_gib /opt) GiB"
  if command -v nvidia-smi >/dev/null && gpu_list | grep -q .; then
    gpu_list | while IFS='|' read -r i _ n m c; do echo "    GPU$i $n  ${m} MiB  sm_${c/./}"; done
  else
    lspci | grep -iE 'vga|3d' | grep -i nvidia | sed 's/^/    /'
  fi
  echo "    Model profile: $P_PROFILE  →  big: $P_BIG_REPO [$P_BIG_QUANT] as '$P_BIG_ALIAS' (~${P_BIG_GB} GB)"
  if [[ "$P_FAST" == yes ]]; then
    echo "    Fast model: $FAST_REPO [$FAST_QUANT] as '$FAST_ALIAS' (CPU or 2nd GPU)"
  else
    echo "    Fast model: off (FAST_ENABLE=$FAST_ENABLE, RAM ${ram} GiB)"
  fi
  echo "    Context: ${BIG_CTX} tokens shared by ${BIG_PARALLEL} slots · vision: $P_VISION"
}

preflight() {
  command -v lspci >/dev/null || apt-get install -y pciutils >/dev/null
  . /etc/os-release
  [[ "${VERSION_ID:-}" == "24.04" ]] || die "This kit targets Ubuntu Server 24.04 LTS; found ${PRETTY_NAME:-unknown}.
    (Pascal GPUs need driver 580 + CUDA 12.9, which are packaged for 24.04.)"
  [[ "$(dpkg --print-architecture)" == amd64 ]] || die "amd64 only."
  lspci | grep -iE 'vga|3d' | grep -qi nvidia || die "No NVIDIA GPU found on the PCI bus."
  getent hosts archive.ubuntu.com >/dev/null || die "No DNS / internet. Check the network cable and: ip a; resolvectl status"
  local ram; ram="$(ram_gib)"
  ((ram >= 15)) || warn "Only ${ram} GiB RAM. The stack wants 16 GiB minimum; expect swapping."
}

# ================================================================== DISKS ====
# Where things live:
#   system SSD  the OS. Its root volume is grown into the free space the
#               Ubuntu installer leaves unused (it gives root only 100 GB).
#   OPT_DISK    a second SSD mounted at /opt: models, llama.cpp, the stack,
#               and every Docker image/volume (/opt/docker).
#   POOL_DISK   a big HDD for /srv/data, the SSD+HDD pool (setup-storage.sh).
# "auto" picks an empty internal disk, or one this kit already formatted.
# USB sticks and disks with data on them are never picked automatically.
# Nothing is touched before you confirm the plan.

OPT_LABELS="aibox-opt opt"      # "opt" = an earlier manual  mkfs.ext4 -L opt
POOL_LABEL="aibox-hdd"

system_disks() {  # physical disks under / /boot /boot/efi (through LVM/RAID/LUKS)
  local m src
  for m in / /boot /boot/efi; do
    src="$(findmnt -no SOURCE "$m" 2>/dev/null)" || continue
    lsblk -nrso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}'
  done | sort -u
}
disk_desc() { lsblk -dno SIZE,MODEL "$1" 2>/dev/null | sed 's/  */ /g; s/^ //; s/ $//'; }
disk_gib()  { echo $(( $(lsblk -bdno SIZE "$1") / 1073741824 )); }
disk_label() { lsblk -nrpo LABEL "$1" 2>/dev/null | grep -v '^$' | head -n1 || true; }
disk_blank() {  # no partitions and no filesystem/RAID/LVM signature
  [[ "$(lsblk -nro NAME "$1" | wc -l)" -eq 1 && -z "$(wipefs -n "$1" 2>/dev/null | tail -n +2)" ]]
}
disk_in_use() {
  lsblk -nro MOUNTPOINTS "$1" 2>/dev/null | grep -q . && return 0
  swapon --noheadings --show=NAME 2>/dev/null | grep -q "^$1" && return 0
  lsblk -nro FSTYPE "$1" 2>/dev/null | grep -qE 'LVM2_member|linux_raid_member|crypto_LUKS|zfs_member'
}
label_in() { local x; for x in $2; do [[ "$1" == "$x" ]] && return 0; done; return 1; }

# Internal whole disks that aren't the system disk. $1 = 0 SSD | 1 HDD, $2 = min GiB
candidate_disks() {
  local sys; sys="$(system_disks)"
  lsblk -dnpo NAME,TYPE,RM,TRAN,ROTA | while read -r n t rm tran rota; do
    [[ "$t" == disk && "$rm" == 0 && "$tran" != usb ]] || continue
    [[ "$n" == /dev/zram* || "$n" == /dev/loop* ]] && continue
    grep -qx "$n" <<<"$sys" && continue
    [[ "$rota" == "$1" ]] || continue
    (( $(disk_gib "$n") >= $2 )) || continue
    echo "$n"
  done
}

# What to do with a disk -> ACT = reuse | format | erase | skip:<reason>
classify_disk() {  # dev "labels"
  local dev="$1" labels="$2"
  if [[ "$(lsblk -ndo TYPE "$dev" 2>/dev/null)" != disk ]]; then ACT="skip:not a whole disk"; return; fi
  if grep -qx "$dev" <<<"$(system_disks)"; then ACT="skip:it holds the operating system"; return; fi
  if label_in "$(disk_label "$dev")" "$labels" && ! lsblk -nro MOUNTPOINTS "$dev" | grep -qv '^$\|^/opt$\|^/mnt/hdd$'; then
    ACT=reuse; return
  fi
  if disk_in_use "$dev"; then ACT="skip:it is mounted or part of a volume"; return; fi
  if disk_blank "$dev"; then ACT=format; else ACT=erase; fi
}

plan_disks() {
  D_OPT="" D_OPT_ACT=none D_POOL="" D_POOL_ACT=none D_GROW_GB=0 D_SKIPPED=""
  local c ACT
  # ---- /opt ----
  if mountpoint -q /opt; then
    D_OPT="$(findmnt -no SOURCE /opt)"; D_OPT_ACT=mounted
  elif [[ "${OPT_DISK,,}" =~ ^(none|no)$ ]]; then :
  elif [[ "$OPT_DISK" == auto ]]; then
    for c in $(candidate_disks 0 120); do
      classify_disk "$c" "$OPT_LABELS"
      [[ "$ACT" == erase ]] && D_SKIPPED+="$c:OPT_DISK "
      [[ "$ACT" == reuse || "$ACT" == format ]] || continue
      if [[ -z "$D_OPT" ]] || (( $(disk_gib "$c") > $(disk_gib "$D_OPT") )); then D_OPT="$c"; D_OPT_ACT="$ACT"; fi
    done
  else
    D_OPT="$(readlink -f "$OPT_DISK")"; classify_disk "$D_OPT" "$OPT_LABELS"; D_OPT_ACT="$ACT"
  fi
  # ---- storage pool ----
  if mountpoint -q /srv/data; then
    D_POOL="$(findmnt -no SOURCE /mnt/hdd 2>/dev/null || echo /srv/data)"; D_POOL_ACT=mounted
  elif [[ "${POOL_DISK,,}" =~ ^(none|no)$ ]]; then :
  elif [[ "$POOL_DISK" == auto ]]; then
    for c in $(candidate_disks 1 400); do
      [[ "$c" == "$D_OPT" ]] && continue
      classify_disk "$c" "$POOL_LABEL"
      [[ "$ACT" == erase ]] && D_SKIPPED+="$c:POOL_DISK "
      [[ "$ACT" == reuse || "$ACT" == format ]] || continue
      if [[ -z "$D_POOL" ]] || (( $(disk_gib "$c") > $(disk_gib "$D_POOL") )); then D_POOL="$c"; D_POOL_ACT="$ACT"; fi
    done
  else
    D_POOL="$(readlink -f "$POOL_DISK")"; classify_disk "$D_POOL" "$POOL_LABEL"; D_POOL_ACT="$ACT"
    [[ "$D_POOL" == "$D_OPT" ]] && D_POOL_ACT="skip:same disk as OPT_DISK"
  fi
  # ---- grow root: Ubuntu's LVM install leaves most of the system disk unused ----
  local root_src vg; root_src="$(findmnt -no SOURCE /)"
  if [[ ! "${GROW_ROOT,,}" =~ ^(no|none|false|0)$ && "$root_src" == /dev/mapper/* ]] && command -v lvs >/dev/null; then
    vg="$(lvs --noheadings -o vg_name "$root_src" 2>/dev/null | tr -d ' ')"
    [[ -n "$vg" ]] && D_GROW_GB="$(vgs --noheadings --units g --nosuffix -o vg_free "$vg" 2>/dev/null | tr -d ' ' | cut -d. -f1)"
    [[ "$D_GROW_GB" =~ ^[0-9]+$ ]] || D_GROW_GB=0
    ((D_GROW_GB >= 5)) || D_GROW_GB=0
  fi
  return 0
}

print_disk_plan() {
  local rootsz; rootsz="$(df -h --output=size / | tail -1 | tr -d ' ')"
  if ((D_GROW_GB > 0)); then
    echo "    System disk: grow the root volume ($rootsz) by ${D_GROW_GB} GiB of unused space — no data touched"
  else
    echo "    System disk: root volume $rootsz (nothing to grow)"
  fi
  case "$D_OPT_ACT" in
    mounted) echo "    /opt: already its own disk ($D_OPT)" ;;
    reuse)   echo "    /opt: $D_OPT ($(disk_desc "$D_OPT")) — already formatted for this, contents kept" ;;
    format)  echo "    /opt: $D_OPT ($(disk_desc "$D_OPT")) — empty, will be FORMATTED for models + Docker" ;;
    erase)   echo "    /opt: $D_OPT ($(disk_desc "$D_OPT")) — HAS DATA, will be ERASED for models + Docker" ;;
    none)    echo "    /opt: stays on the system disk (no spare SSD found, or OPT_DISK=none)" ;;
    skip:*)  echo "    /opt: NOT using $D_OPT — ${D_OPT_ACT#skip:}" ;;
  esac
  case "$D_POOL_ACT" in
    mounted) echo "    Storage pool /srv/data: already set up" ;;
    reuse)   echo "    Storage pool: $D_POOL ($(disk_desc "$D_POOL")) — already formatted for this, contents kept" ;;
    format)  echo "    Storage pool: $D_POOL ($(disk_desc "$D_POOL")) — empty, will be FORMATTED for /srv/data" ;;
    erase)   echo "    Storage pool: $D_POOL ($(disk_desc "$D_POOL")) — HAS DATA, will be ERASED for /srv/data" ;;
    none)    echo "    Storage pool: none (no spare HDD found, or POOL_DISK=none)" ;;
    skip:*)  echo "    Storage pool: NOT using $D_POOL — ${D_POOL_ACT#skip:}" ;;
  esac
  local x
  for x in $D_SKIPPED; do
    echo "    (left alone: ${x%%:*} ($(disk_desc "${x%%:*}")) has data on it. To erase and use it,"
    echo "     set ${x#*:}=${x%%:*} in $CONF and re-run.)"
  done
  return 0
}

confirm_disk_plan() {
  local destructive=() d a=""
  [[ "$D_OPT_ACT" == skip:* && "$OPT_DISK" != auto ]] && die "OPT_DISK=$OPT_DISK can't be used: ${D_OPT_ACT#skip:}"
  [[ "$D_POOL_ACT" == skip:* && "$POOL_DISK" != auto ]] && die "POOL_DISK=$POOL_DISK can't be used: ${D_POOL_ACT#skip:}"
  [[ "$D_OPT_ACT" == format || "$D_OPT_ACT" == erase ]] && destructive+=("$D_OPT")
  [[ "$D_POOL_ACT" == format || "$D_POOL_ACT" == erase ]] && destructive+=("$D_POOL")
  ((${#destructive[@]} == 0 && D_GROW_GB == 0)) && return 0
  if ((${#destructive[@]})); then
    echo
    lsblk -o NAME,SIZE,TYPE,ROTA,FSTYPE,LABEL,MOUNTPOINTS,MODEL "${destructive[@]}" | sed 's/^/    /'
  fi
  if [[ "${DISKS_CONFIRM:-}" == yes ]]; then echo "    (confirmed by DISKS_CONFIRM=yes)"; return 0; fi
  [[ -t 0 ]] || die "The disk plan needs your OK: run this at the keyboard, or with DISKS_CONFIRM=yes."
  echo
  read -r -p "Apply this disk plan? Type 'yes': " a || true
  [[ "$a" == yes ]] || die "Disk plan not confirmed; nothing changed.
    To change it, set OPT_DISK / POOL_DISK / GROW_ROOT in $CONF
    (a device like /dev/sda, or none to leave a disk alone), then re-run."
  for d in "${destructive[@]}"; do
    disk_blank "$d" && continue
    read -r -p "$d has data on it. Type 'ERASE $d' to wipe it: " a || true
    [[ "$a" == "ERASE $d" ]] || die "Not confirmed; nothing changed."
  done
}

grow_root() {
  ((D_GROW_GB > 0)) || return 0
  say "Growing the root volume by ${D_GROW_GB} GiB"
  lvextend -r -l +100%FREE "$(findmnt -no SOURCE /)"
  ok "root is now $(df -h --output=size / | tail -1 | tr -d ' ')"
}

setup_opt_disk() {
  local dev="$D_OPT"
  case "$D_OPT_ACT" in
    format|erase)
      say "Formatting $dev for /opt"
      wipefs -a "$dev"
      mkfs.ext4 -F -m 1 -L aibox-opt "$dev"
      udevadm settle ;;
    reuse) say "Using $dev for /opt (its contents are kept)" ;;
    *) return 0 ;;
  esac
  # the filesystem: the whole disk, or its labelled partition
  local lbl fsdev uuid; lbl="$(disk_label "$dev")"
  fsdev="$(lsblk -nrpo NAME,LABEL "$dev" | awk -v L="$lbl" '$2==L {print $1; exit}')"
  uuid="$(blkid -s UUID -o value "$fsdev")"
  [[ -n "$uuid" ]] || die "Couldn't read the UUID of $fsdev."
  # Anything already in /opt (an earlier run) moves onto the new disk.
  if [[ -n "$(ls -A /opt 2>/dev/null)" ]]; then
    local tmp=/mnt/aibox-opt-move; mkdir -p "$tmp"; mount "$fsdev" "$tmp"
    say "Moving the current /opt contents onto $fsdev"
    rsync -aHAX /opt/ "$tmp/"; umount "$tmp"; rmdir "$tmp"
    find /opt -mindepth 1 -delete
  fi
  cp -a /etc/fstab "/etc/fstab.ai-box.$(date +%Y%m%d%H%M%S)"
  local keep; keep="$(grep -vE '^[^#]*[[:space:]]/opt[[:space:]]' /etc/fstab || true)"
  printf '%s\n' "$keep" >/etc/fstab      # rewrite in place (keeps the inode)
  # nofail: if this disk ever dies the box still boots (SSH, Tailscale and
  # Cockpit keep working for repair); Docker and the models won't start
  # without it (RequiresMountsFor=/opt), so nothing fills the system disk.
  echo "UUID=$uuid /opt ext4 defaults,noatime,nofail,x-systemd.device-timeout=30s 0 2" >>/etc/fstab
  systemctl daemon-reload
  mount /opt
  mountpoint -q /opt || die "/opt didn't mount."
  ok "/opt is on $fsdev ($(df -h --output=size /opt | tail -1 | tr -d ' '))"
}

opt_is_separate() { mountpoint -q /opt; }

pin_services_to_opt() {
  opt_is_separate || return 0
  mkdir -p /etc/systemd/system/docker.service.d
  printf '[Unit]\nRequiresMountsFor=/opt\n' >/etc/systemd/system/docker.service.d/10-ai-box-opt.conf
  systemctl daemon-reload
}

pool_setup() {
  case "$D_POOL_ACT" in format|erase|reuse) ;; *) return 0 ;; esac
  local s="$SCRIPT_DIR/setup-storage.sh"; [[ -f "$s" ]] || s="$KIT_DIR/setup-storage.sh"
  say "Building the storage pool on $D_POOL"
  bash "$s" --confirmed "$D_POOL"
}

prepare_disks() {
  say "Disks"
  apt_get install -y lvm2 rsync parted jq >/dev/null
  plan_disks
  print_disk_plan
  confirm_disk_plan
  grow_root
  setup_opt_disk
  pin_services_to_opt
  if opt_is_separate; then save_state OPT_UUID "$(findmnt -no UUID /opt)"; fi
  pool_setup
}

# ================================================================= PHASE 1 ====
# Lessons built in (the first version of this kit could leave the box with a
# black, frozen console after the reboot):
#   * The driver comes from Ubuntu's PRE-BUILT, Canonical-signed modules
#     (linux-modules-nvidia-580-*) via ubuntu-drivers: made for the exact kernel
#     Ubuntu ships, updated in lockstep with it, fine with Secure Boot on.
#     DKMS is only a fallback.
#   * NVIDIA's CUDA repo is pinned so it can never replace Ubuntu's driver (its
#     newer branches drop Pascal; its "open" module can't run Pascal at all).
#   * nvidia-drm modeset=0: the console stays on the firmware framebuffer.
#   * Before saying "reboot", it proves the kernel GRUB will boot has the
#     proprietary nvidia module. If not, it stops.
#   * GRUB menu shown for 5 s, boot messages visible: recovery is one key away.

default_kernel() {
  find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' \
    | grep -v -- '-old$' | sort -V | tail -n1
}
kernel_has_nvidia() {  # proprietary module (license "NVIDIA") for kernel $1
  [[ "$(modinfo -k "$1" -F license nvidia 2>/dev/null || true)" == "NVIDIA" ]]
}

install_driver_prebuilt() {
  apt_get install -y ubuntu-drivers-common
  say "Installing NVIDIA $NV_BRANCH with Ubuntu's pre-built, signed modules"
  ubuntu-drivers install "nvidia:$NV_BRANCH"
}

install_driver_dkms() {
  warn "Falling back to DKMS (the module is compiled on this machine)."
  if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    die "Secure Boot is ON and the driver must be compiled locally (DKMS).
    A self-built module would be refused at boot -> no GPU driver.
    Turn Secure Boot OFF in the BIOS, then re-run: sudo bash $SELF"
  fi
  local pkgs=(dkms "linux-headers-$(uname -r)")
  dpkg -s linux-image-generic-hwe-24.04 >/dev/null 2>&1 && pkgs+=(linux-headers-generic-hwe-24.04)
  dpkg -s linux-image-generic          >/dev/null 2>&1 && pkgs+=(linux-headers-generic)
  apt_get install -y "${pkgs[@]}"
  # Newer 24.04 HWE kernels are built with gcc-14; DKMS fails without it.
  apt_get install -y gcc-14 || warn "gcc-14 not installable; DKMS may fail on HWE kernels."
  apt_get install -y "nvidia-driver-$NV_BRANCH" "nvidia-dkms-$NV_BRANCH"
  dkms autoinstall -k "$(default_kernel)" || true
}

# The proof step. Used by phase 1 and by `ai-box update`.
verify_driver_for_boot() {
  local k; k="$(default_kernel)"
  if ! kernel_has_nvidia "$k"; then
    local lic; lic="$(modinfo -k "$k" -F license nvidia 2>/dev/null || echo none)"
    die "Kernel $k (the one GRUB boots next) has no usable nvidia module (found: $lic).
    DO NOT REBOOT yet.  Look at:  dkms status ;  ls /var/lib/dkms/nvidia*/*/build/make.log
    Then re-run:  sudo bash $SELF phase1"
  fi
  ok "kernel $k: proprietary nvidia module present"
  local other
  for other in $(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//'); do
    [[ "$other" == "$k" ]] && continue
    kernel_has_nvidia "$other" || echo "    (older kernel $other has no nvidia module: it still boots, just without the GPU)"
  done
}

phase1() {
  preflight
  apt_get update
  prepare_disks
  say "Updating the system (a newer kernel may arrive — that's expected)"
  apt_get -y -o Dpkg::Options::=--force-confold full-upgrade

  local ucode=intel-microcode
  grep -qi 'AuthenticAMD' /proc/cpuinfo && ucode=amd64-microcode
  apt_get install -y build-essential cmake git curl wget ca-certificates gnupg jq \
    pciutils mokutil ufw unattended-upgrades python3-venv libcurl4-openssl-dev libssl-dev \
    fail2ban fwupd ethtool lm-sensors smartmontools htop nvtop bsdextrautils "$ucode"
  # Cockpit WITHOUT its recommends: they pull in NetworkManager, which fights
  # Ubuntu Server's netplan/networkd and can stall boot.
  apt_get install -y --no-install-recommends cockpit cockpit-ws cockpit-system \
    cockpit-storaged cockpit-packagekit

  say "Refreshing firmware metadata (apply later from Cockpit, or: sudo fwupdmgr update)"
  fwupdmgr refresh --force >/dev/null 2>&1 || true

  say "Adding NVIDIA's CUDA repo (toolkit only) and locking its drivers out"
  cat >/etc/apt/preferences.d/no-nvidia-repo-drivers <<'EOF'
# ai-box: everything from NVIDIA's repo is low priority — Ubuntu's packages win.
Package: *
Pin: origin developer.download.nvidia.com
Pin-Priority: 100

# Drivers / kernel modules / driver libs from NVIDIA's repo: never.
# (Newer branches drop Pascal; its "open" kernel module can't run Pascal.)
Package: *nvidia* cuda-drivers* cuda-compat*
Pin: origin developer.download.nvidia.com
Pin-Priority: -1
EOF
  if [[ ! -f /etc/apt/sources.list.d/cuda-ubuntu2404-x86_64.list ]]; then
    local tmp; tmp="$(mktemp -d)"
    retry 3 wget -qO "$tmp/k.deb" https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb
    dpkg -i "$tmp/k.deb"; rm -rf "$tmp"
  fi
  apt_get update

  # Remove leftovers of an earlier -server / -open attempt.
  local stale
  stale="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null \
    | awk '$1 ~ /^[ih]i/ && $2 ~ /nvidia/ && $2 ~ /(-server|-open)/ {print $2}' || true)"
  if [[ -n "$stale" ]]; then
    say "Removing an earlier -server/-open NVIDIA install"
    # shellcheck disable=SC2086
    apt-get purge -y $stale || true
    apt-get autoremove -y || true
  fi
  install_driver_prebuilt || warn "Pre-built driver install failed."
  kernel_has_nvidia "$(default_kernel)" || install_driver_dkms
  apt_get install -y "nvidia-utils-$NV_BRANCH" || true

  say "Installing CUDA 12.9 toolkit"
  apt_get install -y "cuda-toolkit-${CUDA_VER}"
  echo "export PATH=$CUDA_HOME/bin:\$PATH" >/etc/profile.d/cuda.sh

  say "Console stays on the firmware framebuffer (compute-only GPU)"
  cat >/etc/modprobe.d/zz-ai-box-nvidia.conf <<'EOF'
# ai-box: compute-only GPU. Don't let nvidia-drm take over the console.
# (Sorted after Ubuntu's nvidia-graphics-drivers-kms.conf, so these win.)
options nvidia-drm modeset=0 fbdev=0
EOF
  systemctl enable nvidia-persistenced 2>/dev/null || true

  say "GRUB menu visible for 5 s, boot messages on screen"
  cat >/etc/default/grub.d/99-ai-box.cfg <<'EOF'
GRUB_TIMEOUT_STYLE=menu
GRUB_TIMEOUT=5
GRUB_RECORDFAIL_TIMEOUT=5
GRUB_CMDLINE_LINUX_DEFAULT=""
EOF
  update-initramfs -u -k all
  update-grub

  say "Installing Docker (official repo)"
  configure_docker_daemon        # before Docker's first start, so data-root is right
  if ! command -v docker >/dev/null; then
    install -m 0755 -d /etc/apt/keyrings
    retry 3 curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /tmp/docker.asc
    gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg </tmp/docker.asc; rm -f /tmp/docker.asc
    chmod a+r /etc/apt/keyrings/docker.gpg
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" \
      >/etc/apt/sources.list.d/docker.list
    apt_get update
    apt_get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi

  say "System tuning: logs capped, low swappiness"
  mkdir -p /etc/systemd/journald.conf.d
  printf '[Journal]\nSystemMaxUse=1G\n' >/etc/systemd/journald.conf.d/50-ai-box.conf
  printf 'vm.swappiness=10\n' >/etc/sysctl.d/60-ai-box.conf
  sysctl -q --system || true

  say "Enabling Cockpit web console (port 9090)"
  systemctl enable --now cockpit.socket

  configure_unattended_upgrades
  install_kit_and_cli

  say "Checking the NVIDIA module is ready for the kernel you'll boot"
  verify_driver_for_boot
  mokutil --sb-state 2>/dev/null | grep -qi enabled && ok "Secure Boot is ON — fine: Ubuntu's modules are signed."

  touch "$STATE_DIR/phase1-done"
  save_state PHASE 1
  say "Phase 1 done."
  cat <<EOF

  Next:  sudo reboot
  Then:  sudo bash $KIT_DIR/setup-server.sh       (the kit is copied there now)

  If the screen ever looks stuck after a reboot: SSH in from your LAN (the
  firewall isn't on until phase 2), or pick "Advanced options" in the GRUB
  menu to boot an older kernel / recovery mode.
EOF
  if [[ -t 0 ]]; then
    local a=""
    read -r -p "Reboot now? [Y/n] " a || true
    [[ -z "$a" || "${a,,}" == y* ]] && { sync; systemctl reboot; }
  fi
}

configure_docker_daemon() {
  # Rotate container logs (default is unbounded), keep containers running
  # across a Docker daemon restart/upgrade, and keep images/volumes on /opt
  # when /opt is its own disk.
  mkdir -p /etc/docker
  local root=""; opt_is_separate && root=/opt/docker
  local before; before="$(cat /etc/docker/daemon.json 2>/dev/null || true)"
  python3 - "$root" <<'PYJ'
import json, os, sys
p = "/etc/docker/daemon.json"
d = json.load(open(p)) if os.path.exists(p) and os.path.getsize(p) else {}
d.setdefault("log-driver", "json-file")
d.setdefault("log-opts", {"max-size": "20m", "max-file": "3"})
d.setdefault("live-restore", True)
if sys.argv[1]:
    d.setdefault("data-root", sys.argv[1])
json.dump(d, open(p, "w"), indent=2)
PYJ
  local want; want="$(jq -r '."data-root" // "/var/lib/docker"' /etc/docker/daemon.json)"
  mkdir -p "$want"
  if [[ "$before" != "$(cat /etc/docker/daemon.json)" ]] && command -v docker >/dev/null; then
    # Docker already ran with its data elsewhere: move it over once.
    if [[ "$want" != /var/lib/docker && -n "$(ls -A /var/lib/docker 2>/dev/null)" && -z "$(ls -A "$want")" ]]; then
      systemctl stop docker docker.socket containerd 2>/dev/null || true
      rsync -aHAX /var/lib/docker/ "$want/"
    fi
    systemctl restart docker || true
  fi
  return 0
}

configure_unattended_upgrades() {
  say "Automatic security updates (kernel + NVIDIA held for 'ai-box update')"
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  # Kernel and NVIDIA driver must move together and be checked before a
  # reboot, so they're left to `sudo ai-box update` (which does exactly that).
  # A downloaded kernel does nothing until a reboot anyway.
  local reboot=false time=04:30
  if [[ "${AUTO_REBOOT,,}" != no && "${AUTO_REBOOT,,}" != false ]]; then reboot=true; time="$AUTO_REBOOT"; fi
  cat >/etc/apt/apt.conf.d/52ai-box-unattended <<EOF
Unattended-Upgrade::Package-Blacklist {
    "linux-";
    "nvidia-";
    "libnvidia-";
    "xserver-xorg-video-nvidia";
    "cuda-";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "$time";
EOF
}

install_kit_and_cli() {
  say "Copying the kit to $KIT_DIR and installing the 'ai-box' command"
  mkdir -p "$KIT_DIR"
  if [[ "$(readlink -f "$SCRIPT_DIR")" != "$(readlink -f "$KIT_DIR")" ]]; then
    local f
    for f in "$SCRIPT_DIR"/*; do
      [[ -f "$f" ]] || continue
      case "$(basename "$f")" in ai-box.conf|*.zip) continue ;; esac   # live conf is in /etc
      install -m 0644 "$f" "$KIT_DIR/"
    done
    chmod 0755 "$KIT_DIR"/*.sh "$KIT_DIR/ai-box" 2>/dev/null || true
  fi
  chmod 700 "$STACK_DIR"
  [[ -f "$KIT_DIR/ai-box" ]] && install -m 0755 "$KIT_DIR/ai-box" /usr/local/sbin/ai-box
  # login banner
  cat >/etc/update-motd.d/90-ai-box <<'EOF'
#!/bin/sh
[ -x /usr/local/sbin/ai-box ] && /usr/local/sbin/ai-box motd 2>/dev/null || true
EOF
  chmod 755 /etc/update-motd.d/90-ai-box
}

# ================================================================= PHASE 2 ====
check_gpu() {
  say "Checking the GPU driver"
  if ! nvidia-smi >/dev/null 2>&1; then
    lsmod | grep -q '^nvidia ' || warn "The nvidia module isn't loaded (kernel $(uname -r))."
    journalctl -k -b --no-pager 2>/dev/null | grep -iE 'nvidia|nvrm' | tail -15 || true
    die "nvidia-smi can't reach the GPU. Did you reboot after phase 1?  (sudo ai-box doctor)"
  fi
  gpu_list | while IFS='|' read -r i _ n m c; do ok "GPU$i $n, ${m} MiB, compute ${c}"; done
  [[ -x "$CUDA_HOME/bin/nvcc" ]] || die "CUDA 12.9 missing at $CUDA_HOME. Re-run: sudo bash $SELF phase1"
}

ensure_user() {
  id "$SVC_USER" >/dev/null 2>&1 || useradd --system --create-home --home-dir /var/lib/llm \
    --shell /usr/sbin/nologin "$SVC_USER"
  usermod -aG video,render "$SVC_USER" 2>/dev/null || true
  mkdir -p "$LLAMA_DIR" "$MODELS_DIR"
  chown "$SVC_USER:$SVC_USER" "$LLAMA_DIR" "$MODELS_DIR"
}

resolve_llama_ref() {
  if [[ "$LLAMA_REF" != auto ]]; then echo "$LLAMA_REF"; return; fi
  # Keep what's built; `ai-box update llama` moves it forward deliberately.
  local built; built="$(state_get LLAMA_BUILT_REF)"
  if [[ -n "$built" ]]; then echo "$built"; return; fi
  git ls-remote --tags https://github.com/ggml-org/llama.cpp 2>/dev/null \
    | grep -oE 'refs/tags/b[0-9]+$' | sed 's#refs/tags/##' | sort -t b -k2 -n | tail -n1
}
# shellcheck disable=SC1090
state_get() { [[ -f "$STATE" ]] || return 0; (set +u; . "$STATE"; eval "echo \"\${$1:-}\""); }

build_llama() {
  local ref; ref="$(resolve_llama_ref)"
  [[ -n "$ref" ]] || die "Couldn't find a llama.cpp release tag (GitHub unreachable?)."
  local bin="$LLAMA_DIR/build/bin/llama-server"
  if [[ -x "$bin" && "$(state_get LLAMA_BUILT_REF)" == "$ref" && "${FORCE_BUILD:-0}" != 1 ]]; then
    ok "llama.cpp $ref already built"
    return
  fi
  # CUDA architectures of the GPUs in this box (61 = Pascal).
  local archs; archs="$(gpu_list | cut -d'|' -f5 | tr -d . | sort -u | paste -sd';')"
  [[ -n "$archs" ]] || archs=61
  say "Building llama.cpp $ref for CUDA arch $archs — 10-30 min"
  if [[ ! -d "$LLAMA_DIR/.git" ]]; then
    sudo -u "$SVC_USER" git clone --filter=blob:none https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
  fi
  sudo -u "$SVC_USER" git -C "$LLAMA_DIR" fetch --tags --force origin
  if [[ "$ref" == master ]]; then
    sudo -u "$SVC_USER" git -C "$LLAMA_DIR" checkout -q --force origin/master
  else
    sudo -u "$SVC_USER" git -C "$LLAMA_DIR" checkout -q --force "$ref"
  fi
  # Parallel CUDA compiles eat ~2 GB RAM each.
  local jobs; jobs="$(nproc)"; local cap=$(( $(ram_gib) / 2 )); ((cap < 1)) && cap=1; ((jobs > cap)) && jobs=$cap
  sudo -u "$SVC_USER" env PATH="$CUDA_HOME/bin:$PATH" cmake -S "$LLAMA_DIR" -B "$LLAMA_DIR/build" \
    -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES="$archs" -DCMAKE_CUDA_COMPILER="$CUDA_HOME/bin/nvcc" \
    -DCMAKE_BUILD_TYPE=Release -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF
  sudo -u "$SVC_USER" env PATH="$CUDA_HOME/bin:$PATH" cmake --build "$LLAMA_DIR/build" \
    --config Release -j "$jobs" --target llama-server
  [[ -x "$bin" ]] || die "llama-server did not build."
  sudo -u "$SVC_USER" "$bin" --version 2>&1 | head -n2 | sed 's/^/    /' || true
  save_state LLAMA_BUILT_REF "$ref"
}

ensure_hf() {
  if [[ ! -x "$HF_VENV/bin/hf" ]]; then
    python3 -m venv "$HF_VENV"
    retry 3 "$HF_VENV/bin/pip" install -q -U huggingface_hub
  fi
}

# download_model repo quant destdir  -> echoes the first .gguf (split part 1)
download_model() {
  local repo="$1" quant="$2" dest="$3"
  mkdir -p "$dest"; chown "$SVC_USER:$SVC_USER" "$dest"
  retry 3 sudo -u "$SVC_USER" env HF_HOME=/var/lib/llm/.cache/huggingface ${HF_TOKEN:+HF_TOKEN="$HF_TOKEN"} \
    "$HF_VENV/bin/hf" download "$repo" --include "*-${quant}.gguf" "*-${quant}-0*.gguf" "${quant}/*" \
    --local-dir "$dest" >&2
  find "$dest" -name '*.gguf' ! -iname '*mmproj*' \( -name '*-00001-of-*' -o ! -name '*-of-*' \) | sort | head -n1
}

download_mmproj() {  # repo destdir -> echoes path (or nothing)
  local repo="$1" dest="$2"
  mkdir -p "$dest"; chown "$SVC_USER:$SVC_USER" "$dest"
  retry 3 sudo -u "$SVC_USER" env HF_HOME=/var/lib/llm/.cache/huggingface ${HF_TOKEN:+HF_TOKEN="$HF_TOKEN"} \
    "$HF_VENV/bin/hf" download "$repo" --include "mmproj-F16.gguf" --local-dir "$dest" >&2 || true
  find "$dest" -name 'mmproj-F16.gguf' | head -n1
}

# make_llama_service name port envfile alias model "args" key cuda_visible oom_adj
make_llama_service() {
  local name="$1" port="$2" envf="$3" alias="$4" model="$5" args="$6" key="$7" cvd="$8" oom="$9"
  umask 077
  cat >"$envf" <<EOF
# llama-server ($name) — written by setup-server.sh; it is rewritten when you
# run 'sudo ai-box reconfigure'. For permanent changes use /etc/ai-box/ai-box.conf
# (BIG_EXTRA_ARGS / FAST_EXTRA_ARGS). Restart: sudo systemctl restart llama-server-$name
LLAMA_API_KEY=$key
MODEL_FILE=$model
MODEL_ALIAS=$alias
LLAMA_ARGS=$args
CUDA_DEVICE_ORDER=PCI_BUS_ID
CUDA_VISIBLE_DEVICES=$cvd
EOF
  umask 022; chmod 600 "$envf"
  # --host 0.0.0.0 is safe: UFW only lets in the Tailscale interface and the
  # Docker stack's own subnet (so LiteLLM can reach it). See configure_firewall.
  cat >"/etc/systemd/system/llama-server-$name.service" <<EOF
[Unit]
Description=llama.cpp server ($name model)
After=network-online.target nvidia-persistenced.service
Wants=network-online.target
RequiresMountsFor=/opt
StartLimitIntervalSec=900
StartLimitBurst=5

[Service]
Type=exec
User=$SVC_USER
Group=$SVC_USER
EnvironmentFile=$envf
ExecStart=$LLAMA_DIR/build/bin/llama-server -m \${MODEL_FILE} --alias \${MODEL_ALIAS} --host 0.0.0.0 --port $port \$LLAMA_ARGS
Restart=always
RestartSec=15
TimeoutStopSec=30
OOMScoreAdjust=$oom
LimitMEMLOCK=infinity
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
}

setup_models() {
  ensure_hf
  local key=""
  [[ -f "$ENV_BIG" ]] && key="$(grep -oP '^LLAMA_API_KEY=\K.*' "$ENV_BIG" || true)"
  [[ -n "$key" ]] || key="sk-local-$(rnd)"

  local free; free="$(free_gib "$MODELS_DIR")"
  ((free >= P_BIG_GB + P_FAST_NEED + 2)) || \
    [[ -n "$(find "$MODELS_DIR/$P_BIG_ALIAS/$P_BIG_QUANT" -name '*.gguf' 2>/dev/null | head -1)" ]] || \
    die "Not enough disk for the models: ${free} GiB free on $MODELS_DIR, need ~$((P_BIG_GB + P_FAST_NEED + 2)) GiB.
    Pick a smaller MODEL_PROFILE in $CONF, or free space."

  local cores; cores="$(phys_cores)"
  local gpus; mapfile -t gpus < <(gpu_list)
  local big_uuid; big_uuid="$(cut -d'|' -f2 <<<"${gpus[0]}")"
  local ram; ram="$(ram_gib)"
  local cache_ram=1024; ((ram >= 44)) && cache_ram=4096

  say "Downloading the big model: $P_BIG_REPO [$P_BIG_QUANT] (~${P_BIG_GB} GB, resumable)"
  local big_file; big_file="$(download_model "$P_BIG_REPO" "$P_BIG_QUANT" "$MODELS_DIR/$P_BIG_ALIAS/$P_BIG_QUANT")"
  [[ -n "$big_file" ]] || die "No .gguf for quant $P_BIG_QUANT in $P_BIG_REPO."
  ok "$big_file"
  local mm_args=""
  if [[ "$P_VISION" == yes ]]; then
    local mm; mm="$(download_mmproj "$P_BIG_REPO" "$MODELS_DIR/$P_BIG_ALIAS/mmproj")"
    if [[ -n "$mm" ]]; then mm_args="--mmproj $mm --no-mmproj-offload"; ok "vision: $mm"
    else warn "No vision projector in $P_BIG_REPO; vision off."; fi
  fi
  # No -ngl / --cpu-moe on purpose: llama.cpp's --fit (default on) puts as
  # much of the model on the GPU as fits, MoE experts included, and leaves the
  # rest in RAM. q8_0 KV cache halves context memory with no visible loss.
  local big_args="--jinja -c $BIG_CTX -np $BIG_PARALLEL -kvu -fa on -ctk q8_0 -ctv q8_0"
  big_args+=" -t $cores --cache-ram $cache_ram --metrics $mm_args $BIG_EXTRA_ARGS"
  make_llama_service big "$PORT_BIG" "$ENV_BIG" "$P_BIG_ALIAS" "$big_file" "$big_args" "$key" "$big_uuid" -200

  if [[ "$P_FAST" == yes ]]; then
    say "Downloading the fast model: $FAST_REPO [$FAST_QUANT]"
    local fast_file; fast_file="$(download_model "$FAST_REPO" "$FAST_QUANT" "$MODELS_DIR/$FAST_ALIAS/$FAST_QUANT")"
    [[ -n "$fast_file" ]] || die "No .gguf for quant $FAST_QUANT in $FAST_REPO."
    ok "$fast_file"
    # A 2nd NVIDIA card (e.g. a GTX 1050) gets the fast model: --fit offloads
    # what fits there. With one card it runs on the CPU and never touches VRAM.
    local fast_cvd="" where="CPU"
    if ((${#gpus[@]} > 1)); then
      fast_cvd="$(cut -d'|' -f2 <<<"${gpus[1]}")"; where="GPU $(cut -d'|' -f3 <<<"${gpus[1]}") + CPU"
    fi
    local ft=$((cores / 2)); ((ft < 2)) && ft=2
    local fast_args="--jinja -c $FAST_CTX -np $FAST_PARALLEL -kvu -fa on -t $ft --cache-ram 512 --metrics $FAST_EXTRA_ARGS"
    [[ -z "$fast_cvd" ]] && fast_args="-ngl 0 $fast_args"
    make_llama_service fast "$PORT_FAST" "$ENV_FAST" "$FAST_ALIAS" "$fast_file" "$fast_args" "$key" "$fast_cvd" 0
    ok "fast model runs on: $where"
  else
    systemctl disable --now llama-server-fast 2>/dev/null || true
    rm -f /etc/systemd/system/llama-server-fast.service "$ENV_FAST"
  fi

  systemctl daemon-reload
  systemctl enable llama-server-big
  [[ "$P_FAST" == yes ]] && systemctl enable llama-server-fast
  save_state FAST_ENABLED "$P_FAST"
  restart_models

  say "Waiting for the big model to load (a few minutes the first time)"
  if ! wait_big_healthy; then
    journalctl -u llama-server-big -n 40 --no-pager || true
    die "llama-server-big didn't come up (log above). Too little RAM/VRAM? Try a smaller MODEL_PROFILE."
  fi
  ok "big model is up"
  # Prove the Anthropic endpoint Claude Code uses answers, with the key.
  local r
  r="$(curl -s --max-time 300 -H "Authorization: Bearer $key" -H 'content-type: application/json' \
      -H 'anthropic-version: 2023-06-01' \
      -d "{\"model\":\"$P_BIG_ALIAS\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with: ok\"}]}" \
      "http://127.0.0.1:$PORT_BIG/v1/messages" || true)"
  if grep -q '"type":"message"' <<<"$r"; then ok "Anthropic /v1/messages endpoint answers (Claude Code will work)"
  else warn "The /v1/messages test didn't return a message: ${r:0:300}"; fi

  save_state LLAMA_API_KEY "$key"
  save_state BIG_ALIAS "$P_BIG_ALIAS"
  save_state BIG_FILE "$big_file"
  save_state MODEL_PROFILE "$P_PROFILE"
  save_state FAST_ENABLED "$P_FAST"
  save_state FAST_ALIAS "$FAST_ALIAS"
  save_state BIG_CTX "$BIG_CTX"
  save_state BIG_PARALLEL "$BIG_PARALLEL"
  LKEY="$key"
}

# 0 when llama-server-big answers /health; 1 if it crash-loops or 20 min pass.
wait_big_healthy() {
  local i
  for i in $(seq 1 240); do
    curl -sf "http://127.0.0.1:$PORT_BIG/health" >/dev/null && return 0
    systemctl is-failed --quiet llama-server-big && return 1
    (( $(systemctl show -p NRestarts --value llama-server-big 2>/dev/null || echo 0) >= 3 )) && return 1
    ((i % 12 == 0)) && echo "    ... $((i * 5 / 60)) min"
    sleep 5
  done
  return 1
}

restart_models() {
  systemctl reset-failed llama-server-big llama-server-fast 2>/dev/null || true
  systemctl restart llama-server-big
  [[ "$(state_get FAST_ENABLED)" == yes ]] && systemctl restart llama-server-fast
  return 0
}

# `ai-box update llama`: build the newest release; roll back if it won't serve.
update_llama() {
  local old; old="$(state_get LLAMA_BUILT_REF)"
  local want="$LLAMA_REF"
  if [[ "$want" == auto ]]; then
    want="$(git ls-remote --tags https://github.com/ggml-org/llama.cpp 2>/dev/null \
      | grep -oE 'refs/tags/b[0-9]+$' | sed 's#refs/tags/##' | sort -t b -k2 -n | tail -n1)"
  fi
  [[ -n "$want" ]] || die "Couldn't find the newest llama.cpp release (GitHub unreachable?)."
  if [[ "$want" == "$old" ]]; then ok "llama.cpp $old is already the newest"; return; fi
  say "Updating llama.cpp $old → $want"
  local bin="$LLAMA_DIR/build/bin"
  rm -rf "$bin.prev"; cp -a "$bin" "$bin.prev"
  local rc=0
  set +e
  ( set -e; LLAMA_REF="$want"; FORCE_BUILD=1; build_llama ); rc=$?
  set -e
  if ((rc == 0)); then
    restart_models
    say "Waiting for the big model on the new build"
    if wait_big_healthy; then ok "llama.cpp $want is serving"; rm -rf "$bin.prev"; return; fi
    warn "The new build didn't come up healthy."
    journalctl -u llama-server-big -n 30 --no-pager || true
  fi
  warn "Rolling back to $old"
  rm -rf "$bin"; mv "$bin.prev" "$bin"
  save_state LLAMA_BUILT_REF "$old"
  sudo -u "$SVC_USER" git -C "$LLAMA_DIR" checkout -q --force "$old" 2>/dev/null || true
  restart_models
  wait_big_healthy && ok "back on $old" || warn "Still not healthy after rollback: sudo ai-box doctor"
  die "Update to $want failed; kept $old."
}

gpu_power_limit() {
  if [[ -n "$GPU_POWER_LIMIT" ]]; then
    cat >/etc/systemd/system/ai-box-gpu-power.service <<EOF
[Unit]
Description=ai-box GPU power limit ($GPU_POWER_LIMIT W)
After=nvidia-persistenced.service
Before=llama-server-big.service llama-server-fast.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/nvidia-smi -pl $GPU_POWER_LIMIT
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable --now ai-box-gpu-power.service || warn "Power limit $GPU_POWER_LIMIT W rejected by the GPU."
  else
    systemctl disable --now ai-box-gpu-power.service 2>/dev/null || true
    rm -f /etc/systemd/system/ai-box-gpu-power.service
  fi
}

render_litellm_config() {
  local src="$KIT_DIR/litellm-config.yaml" dst="$STACK_DIR/litellm-config.yaml"
  [[ -f "$src" ]] || src="$SCRIPT_DIR/litellm-config.yaml"
  python3 - "$src" "$dst" "$P_BIG_ALIAS" "$FAST_ALIAS" "$P_FAST" <<'PY'
import sys, re
src, dst, big, fast, fast_on = sys.argv[1:]
t = open(src).read()
if fast_on != "yes":
    t = re.sub(r"[ \t]*# >>> fast.*?# <<< fast[^\n]*\n", "", t, flags=re.S)
    fast = big   # "local-fast" then just means the big model
t = t.replace("__BIG_ALIAS__", big).replace("__FAST_ALIAS__", fast)
open(dst, "w").write(t)
PY
}

setup_stack() {
  say "Deploying the Docker stack (LiteLLM, Open WebUI, n8n, Portainer)"
  mkdir -p "$STACK_DIR"; chmod 700 "$STACK_DIR"
  local src="$KIT_DIR"; [[ -f "$src/docker-compose.yml" ]] || src="$SCRIPT_DIR"
  install -m 0644 "$src/docker-compose.yml" "$STACK_DIR/docker-compose.yml"
  render_litellm_config

  local envf="$STACK_DIR/stack.env"
  if [[ ! -f "$envf" ]]; then
    umask 077
    cat >"$envf" <<EOF
# ai-box stack secrets — generated by setup. Back this file up (ai-box backup
# does). NEVER change N8N_ENCRYPTION_KEY after first start.
LLAMA_API_KEY=$LKEY
LITELLM_MASTER_KEY=sk-master-$(rnd)
LITELLM_SALT_KEY=sk-salt-$(rnd)
LITELLM_DB_PASSWORD=$(rnd)
WEBUI_SECRET_KEY=$(rnd)
N8N_ENCRYPTION_KEY=$(rnd)
N8N_HOST=$TS_HOSTNAME
N8N_WEBHOOK_URL=
TZ=$TZ
DOCKER_SUBNET=$DOCKER_SUBNET
CLOUD_API_KEY=
EOF
    umask 022
  fi
  chmod 600 "$envf"
  # keep values that setup owns in sync
  local k v
  for k in LLAMA_API_KEY TZ DOCKER_SUBNET; do
    case $k in LLAMA_API_KEY) v=$LKEY ;; TZ) v=$TZ ;; DOCKER_SUBNET) v=$DOCKER_SUBNET ;; esac
    if grep -q "^$k=" "$envf"; then sed -i "s|^$k=.*|$k=$v|" "$envf"; else echo "$k=$v" >>"$envf"; fi
  done
  grep -q '^LITELLM_SALT_KEY=' "$envf" || echo "LITELLM_SALT_KEY=sk-salt-$(rnd)" >>"$envf"

  (cd "$STACK_DIR" && retry 3 docker compose --env-file stack.env pull -q && docker compose --env-file stack.env up -d --remove-orphans)

  say "Waiting for the stack to report healthy"
  local i
  for i in $(seq 1 60); do
    curl -sf http://127.0.0.1:4000/health/liveliness >/dev/null && curl -sf http://127.0.0.1:3000/health >/dev/null && break
    sleep 5
  done
  curl -sf http://127.0.0.1:4000/health/liveliness >/dev/null && ok "LiteLLM up" || warn "LiteLLM not answering yet: sudo ai-box logs litellm"
  curl -sf http://127.0.0.1:3000/health >/dev/null && ok "Open WebUI up" || warn "Open WebUI not answering yet: sudo ai-box logs webui"
  local mkey; mkey="$(grep -oP '^LITELLM_MASTER_KEY=\K.*' "$envf")"
  if curl -sf -H "Authorization: Bearer $mkey" http://127.0.0.1:4000/v1/models | grep -q "$P_BIG_ALIAS"; then
    ok "LiteLLM sees model '$P_BIG_ALIAS'"
  else
    warn "LiteLLM doesn't list '$P_BIG_ALIAS' yet (it can take a minute): sudo ai-box doctor"
  fi
}

ts_running() { [[ "$(tailscale status --json 2>/dev/null | jq -r .BackendState 2>/dev/null)" == Running ]]; }

setup_tailscale() {
  say "Tailscale"
  if ! command -v tailscale >/dev/null; then
    retry 3 bash -c 'curl -fsSL https://tailscale.com/install.sh | sh'
  fi
  systemctl enable --now tailscaled
  if ! ts_running; then
    if [[ -n "$TS_AUTHKEY" ]]; then
      tailscale up --hostname="$TS_HOSTNAME" --auth-key="$TS_AUTHKEY"
    else
      echo "    Open the link below on any device and sign in (waits until you do):"
      tailscale up --hostname="$TS_HOSTNAME"
    fi
  fi
  ts_running || die "Tailscale is not connected. Run: sudo tailscale up --hostname=$TS_HOSTNAME"
  tailscale set --auto-update=true 2>/dev/null || true
  FQDN="$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//')"
  save_state FQDN "$FQDN"
  ok "on the tailnet as $FQDN"

  say "Publishing over HTTPS inside your tailnet"
  local serve_ok=1
  # timeout: if HTTPS is off in the admin console, serve waits for you to enable it
  timeout 60 tailscale serve --bg --https=443 http://127.0.0.1:3000 </dev/null >/dev/null || serve_ok=0
  if yesish "$EXPOSE_GATEWAY"; then
    timeout 60 tailscale serve --bg --https=8443 http://127.0.0.1:4000 </dev/null >/dev/null || serve_ok=0
  else
    tailscale serve --https=8443 off >/dev/null 2>&1 || true
  fi
  if [[ $serve_ok -eq 1 ]]; then
    ok "Open WebUI → https://$FQDN"
    yesish "$EXPOSE_GATEWAY" && ok "LiteLLM gateway → https://$FQDN:8443"
  else
    warn "tailscale serve failed. In the Tailscale admin console → DNS: enable MagicDNS
    and HTTPS Certificates, then run: sudo ai-box reconfigure"
  fi

  # Real TLS certificate for Cockpit (no browser warning), renewed monthly.
  cat >/usr/local/sbin/ai-box-cockpit-cert <<'EOF'
#!/bin/sh
# Install the tailnet TLS cert for Cockpit. Run by ai-box-cockpit-cert.timer.
set -e
fqdn="$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//')"
[ -n "$fqdn" ] || exit 0
d=/etc/cockpit/ws-certs.d
mkdir -p "$d"
tailscale cert --cert-file "$d/50-tailscale.crt" --key-file "$d/50-tailscale.key" "$fqdn"
chmod 640 "$d/50-tailscale.key"; chgrp cockpit-ws "$d/50-tailscale.key" 2>/dev/null || true
systemctl try-restart cockpit.service || true
EOF
  chmod 755 /usr/local/sbin/ai-box-cockpit-cert
  cat >/etc/systemd/system/ai-box-cockpit-cert.service <<'EOF'
[Unit]
Description=Install the Tailscale TLS certificate for Cockpit
After=tailscaled.service network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ai-box-cockpit-cert
EOF
  cat >/etc/systemd/system/ai-box-cockpit-cert.timer <<'EOF'
[Unit]
Description=Renew Cockpit's Tailscale certificate monthly
[Timer]
OnCalendar=monthly
Persistent=true
RandomizedDelaySec=6h
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now ai-box-cockpit-cert.timer
  /usr/local/sbin/ai-box-cockpit-cert >/dev/null 2>&1 && ok "Cockpit has a real certificate" \
    || warn "Couldn't get a Tailscale cert for Cockpit (needs HTTPS enabled in the admin console). It still works, with a browser warning."
}

lan_subnet() {
  local ifc; ifc="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)"
  [[ -n "$ifc" ]] && ip -o -f inet addr show "$ifc" | awk '{print $4}' | head -n1 \
    | python3 -c 'import sys,ipaddress; print(ipaddress.ip_interface(sys.stdin.read().strip()).network)' 2>/dev/null
}

configure_firewall() {
  say "Firewall: Tailscale in; everything else from outside out"
  # Idempotent: rules are added, never reset, so your own rules survive.
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow in on tailscale0 comment 'Tailscale mesh' >/dev/null
  ufw allow 41641/udp comment 'Tailscale direct connections' >/dev/null
  # LiteLLM (in Docker) must reach the llama-servers on the host.
  ufw allow from "$DOCKER_SUBNET" to any port "$PORT_BIG,$PORT_FAST" proto tcp comment 'ai-box stack -> models' >/dev/null

  local lan; lan="$(lan_subnet || true)"
  local want_lan=no
  case "${ALLOW_LAN_SSH,,}" in
    yes|on|true|1) want_lan=yes ;;
    auto)
      # Running over SSH from the LAN? Don't lock ourselves out.
      local client="${SSH_CONNECTION%% *}"
      if [[ -n "$client" && "$client" != 100.* && -n "$lan" ]] && \
         python3 -c "import ipaddress,sys; sys.exit(0 if ipaddress.ip_address('$client') in ipaddress.ip_network('$lan') else 1)" 2>/dev/null; then
        want_lan=yes; warn "You're connected over SSH from the LAN ($client): keeping SSH open to $lan.
    To close it later: set ALLOW_LAN_SSH=no in $CONF and run sudo ai-box reconfigure"
      fi ;;
  esac
  if [[ "$want_lan" == yes && -n "$lan" ]]; then
    ufw allow from "$lan" to any port 22 proto tcp comment 'SSH from LAN' >/dev/null
  else
    if [[ -n "$lan" ]] && ufw status 2>/dev/null | grep -q 'SSH from LAN'; then
      ufw delete allow from "$lan" to any port 22 proto tcp >/dev/null 2>&1 || true
    fi
  fi
  ufw --force enable >/dev/null
  ok "UFW active"
}

harden_ssh() {
  say "SSH: no root login; fail2ban on (your tailnet is trusted)"
  echo 'PermitRootLogin no' >/etc/ssh/sshd_config.d/10-ai-box.conf
  sshd -t && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true; }
  cat >/etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1 100.64.0.0/10
[sshd]
enabled = true
backend = systemd
maxretry = 5
bantime = 1h
EOF
  systemctl enable fail2ban >/dev/null 2>&1; systemctl restart fail2ban
}

setup_wol() {
  say "Wake-on-LAN on the wired NIC"
  local wol_if
  wol_if="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)"
  if [[ -n "$wol_if" ]] && ethtool "$wol_if" 2>/dev/null | grep -qi 'Supports Wake-on.*g'; then
    cat >/etc/systemd/system/wol-arm.service <<EOF
[Unit]
Description=Arm Wake-on-LAN (magic packet) on $wol_if
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/ethtool -s $wol_if wol g
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable --now wol-arm.service
    WOL_MAC="$(cat "/sys/class/net/$wol_if/address")"
    ok "armed on $wol_if ($WOL_MAC)"
  else
    warn "No wired NIC reporting magic-packet WoL (${wol_if:-none}). Use Ethernet and enable 'Wake on LAN' in the BIOS."
    WOL_MAC="(none — see README)"
  fi
  save_state WOL_MAC "$WOL_MAC"
  save_state LAN_BROADCAST "$(ip -o -f inet addr show "${wol_if:-lo}" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="brd") print $(i+1)}' | head -n1)"
}

setup_backups() {
  say "Nightly backups → $BACKUP_DIR (keep $BACKUP_KEEP)"
  mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
  cat >/etc/systemd/system/ai-box-backup.service <<'EOF'
[Unit]
Description=ai-box backup (chats, workflows, gateway keys, secrets)
After=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ai-box backup
EOF
  cat >/etc/systemd/system/ai-box-backup.timer <<EOF
[Unit]
Description=Nightly ai-box backup
[Timer]
OnCalendar=*-*-* $BACKUP_TIME:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now ai-box-backup.timer
}

print_summary() {
  local envf="$STACK_DIR/stack.env" mkey
  mkey="$(grep -oP '^LITELLM_MASTER_KEY=\K.*' "$envf")"
  local u="${SUDO_USER:-you}"
  local slot_ctx=$((BIG_CTX / BIG_PARALLEL))
  local out="/root/ai-box-access.txt"
  umask 077
  cat >"$out" <<EOF
ai-box — access details (root-only file; also: sudo ai-box info)

Chat (friends)      https://$FQDN                 Open WebUI. First signup = admin;
                                                  later signups wait for your approval.
System console      https://$FQDN:9090            Cockpit. Log in as your Ubuntu user.
$(yesish "$EXPOSE_GATEWAY" && echo "Gateway (agents)    https://$FQDN:8443/v1         LiteLLM, OpenAI-compatible. Give each
                                                  agent its own key: sudo ai-box key add <name>")
Gateway admin UI    http://127.0.0.1:4000/ui      LiteLLM (via SSH forward below). Login: admin / master key
Workflows           http://127.0.0.1:5678         n8n       (via SSH forward)
Containers          https://127.0.0.1:9443        Portainer (via SSH forward)

  ssh -L 4000:localhost:4000 -L 5678:localhost:5678 -L 9443:localhost:9443 $u@$FQDN

Claude Code (put these in claude-local.sh / .ps1 on your laptop):
  AI_BOX_URL="http://$FQDN:$PORT_BIG"
  AI_BOX_KEY="$LKEY"
  MODEL="$P_BIG_ALIAS"
  CONTEXT=$slot_ctx

Local model key      $LKEY
LiteLLM master key   $mkey
Model names via the gateway: $P_BIG_ALIAS$([[ "$P_FAST" == yes ]] && echo ", $FAST_ALIAS"), plus the stable
aliases local-big / local-fast (use those in agents: they survive model swaps).

Wake-on-LAN MAC      $WOL_MAC   (broadcast $(state_get LAN_BROADCAST))
Backups              $BACKUP_DIR (nightly $BACKUP_TIME, keep $BACKUP_KEEP) — copy them off the box too.

Everyday commands:   sudo ai-box status | doctor | logs <svc> | key add <name> | update | backup
EOF
  umask 022
  say "All done."
  cat "$out"
  echo
  echo "  (Saved to $out)"
  echo "  Tailscale admin console → Machines → $TS_HOSTNAME → 'Disable key expiry',"
  echo "  or the box drops off your tailnet in ~6 months."
}

phase2() {
  preflight
  if [[ -n "$(state_get OPT_UUID)" ]] && ! mountpoint -q /opt; then
    die "/opt (the models + Docker disk) isn't mounted. Check: lsblk ; journalctl -b | grep -i opt
    Otherwise everything would land on the system disk."
  fi
  check_gpu
  plan_models
  say "Plan"; print_plan
  install_kit_and_cli
  ensure_user
  gpu_power_limit
  build_llama
  setup_models
  setup_stack
  setup_tailscale
  configure_firewall
  harden_ssh
  setup_wol
  setup_backups
  touch "$STATE_DIR/phase2-done"
  save_state PHASE 2
  save_state SETUP_DATE "$(date -Is)"
  print_summary
}

# ------------------------------------------------------------------ main ----
load_config
case "${1:-auto}" in
  check)
    preflight
    plan_disks; say "Disk plan (nothing changed)"; print_disk_plan
    plan_models; say "Model plan"; print_plan
    echo "    Disk needed ≈ ${P_NEED_GB} GiB (models + llama.cpp build + Docker images)"
    ;;
  phase1) phase1 ;;
  phase2) [[ -f "$STATE_DIR/phase1-done" ]] || die "Run phase 1 first."; phase2 ;;
  verify-driver) verify_driver_for_boot ;;
  update-llama) update_llama ;;
  auto|"")
    if [[ ! -f "$STATE_DIR/phase1-done" ]]; then phase1; else phase2; fi ;;
  *) echo "Usage: sudo bash $0 [check|phase1|phase2]"; exit 2 ;;
esac
