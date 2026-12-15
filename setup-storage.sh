#!/usr/bin/env bash
# setup-storage.sh — give ai-box dynamic SSD+HDD storage.
#
# WHAT IT BUILDS
#   /mnt/hdd       the HDD, mounted on its own.
#   /srv/data      a mergerfs pool of an SSD branch (/srv/.ssd) + the HDD.
#                  New files land on the SSD; a nightly mover ages cold files
#                  down to the HDD when the SSD gets full. Reads are transparent.
#   OS, /opt/models, databases and Docker volumes STAY on the SSD (not pooled),
#   because they need guaranteed SSD speed.
#
# Put your bulk/project data under /srv/data (gallery photos, datasets, n8n
# files, archived models, backups). Point a container at it with a bind mount,
# e.g. in docker-compose.yml:   volumes: ["/srv/data:/data"]
#
# USAGE (DESTRUCTIVE — it formats the HDD you name):
#   sudo bash setup-storage.sh            # lists disks, does nothing else
#   sudo bash setup-storage.sh /dev/sdX   # format that HDD and build the pool
#
# setup-server.sh runs this for you in phase 1 when it finds an empty HDD
# (POOL_DISK in ai-box.conf), after you confirm its disk plan.
#
# Run it AFTER setup-server.sh. Safe to re-run with the same disk: a disk this
# script already formatted (label aibox-hdd) is re-used, never re-formatted.
# ai-box backups move to /srv/data/backups automatically once the pool exists.

set -euo pipefail
say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mXX  %s\033[0m\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run with sudo:  sudo bash $0 /dev/sdX"

echo "Disks on this machine:"
lsblk -o NAME,SIZE,TYPE,ROTA,MOUNTPOINTS,MODEL | grep -E 'disk|part|NAME'
echo
echo "ROTA=1 is a spinning HDD, ROTA=0 is an SSD/NVMe."

CONFIRMED=0
if [[ "${1:-}" == --confirmed ]]; then CONFIRMED=1; shift; fi   # setup-server.sh already asked
HDD="${1:-}"
if [[ -z "$HDD" ]]; then
  cat <<EOF

No disk given — nothing changed. Re-run with the HDD device to format, e.g.:
    sudo bash $0 /dev/sdb
EOF
  exit 0
fi

# ---- safety checks before we touch anything ----
HDD="$(readlink -f "$HDD")"
[[ -b "$HDD" ]] || die "$HDD is not a block device."
[[ "$(lsblk -ndo TYPE "$HDD")" == disk ]] || die "$HDD is not a whole disk (give /dev/sdX, not a partition)."

# Disks holding the running system: walk / , /boot and /boot/efi down
# through LVM / RAID / LUKS to the physical disks.
sys_disks="$(for m in / /boot /boot/efi; do
  src="$(findmnt -no SOURCE "$m" 2>/dev/null)" || continue
  lsblk -nrso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}'
done | sort -u)"
grep -qx "$HDD" <<<"$sys_disks" && die "$HDD holds your operating system. Refusing. Pick the HDD."
# Already formatted by this script? Re-use it — never erase data on a re-run.
existing="$(lsblk -nrpo NAME,LABEL "$HDD" | awk '$2=="aibox-hdd"{print $1}' | head -n1)"
if [[ -z "$existing" ]] && lsblk -nro MOUNTPOINT "$HDD" | grep -q .; then
  die "$HDD (or a partition on it) is mounted. Unmount it first, or pick another disk."
fi
if lsblk -nro FSTYPE "$HDD" | grep -qE 'LVM2_member|linux_raid_member|crypto_LUKS|zfs_member'; then
  die "$HDD is part of an LVM / RAID / encrypted / ZFS volume. Refusing."
fi
[[ -n "$(swapon --noheadings --show=NAME | grep "^$HDD")" ]] && die "$HDD is in use as swap."

say "Installing tools"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y mergerfs rsync parted >/dev/null

if [[ -n "$existing" ]]; then
  part="$existing"
  say "$HDD already has the ai-box pool partition ($part) — keeping its data"
else
  if [[ "$(lsblk -ndo ROTA "$HDD")" != "1" ]]; then
    echo "!! $HDD reports as non-rotational (SSD/NVMe), not a HDD. Continue only if you're sure."
  fi
  if [[ $CONFIRMED -ne 1 ]]; then
    echo
    echo "About to ERASE EVERYTHING on $HDD:"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS,MODEL "$HDD"
    read -r -p "Type exactly 'ERASE $HDD' to proceed: " confirm
    [[ "$confirm" == "ERASE $HDD" ]] || die "Not confirmed. Nothing changed."
  fi

  say "Partitioning and formatting $HDD (ext4)"
  wipefs -a "$HDD"
  parted -s -a optimal "$HDD" mklabel gpt
  parted -s -a optimal "$HDD" mkpart aibox-hdd ext4 0% 100%
  partprobe "$HDD"; udevadm settle
  part="$(lsblk -nrpo NAME,TYPE "$HDD" | awk '$2=="part"{print $1}' | head -n1)"
  [[ -b "$part" ]] || die "The new partition didn't appear."
  # -m 0: no root reserve on a pure data disk
  mkfs.ext4 -F -m 0 -L aibox-hdd "$part"
fi
uuid="$(blkid -s UUID -o value "$part")"
[[ -n "$uuid" ]] || die "Could not read the partition UUID."

say "Mounting the HDD at /mnt/hdd"
mkdir -p /mnt/hdd
grep -q "$uuid" /etc/fstab || echo "UUID=$uuid /mnt/hdd ext4 defaults,noatime,nofail 0 2" >>/etc/fstab
systemctl daemon-reload
mountpoint -q /mnt/hdd || mount /mnt/hdd

say "Building the dynamic pool /srv/data (SSD first, then HDD)"
mkdir -p /srv/.ssd /srv/data
pool_opts="allow_other,use_ino,cache.files=partial,category.create=ff,moveonenospc=true,minfreespace=20G,fsname=mergerfs,nofail,x-systemd.requires=/mnt/hdd"
if ! grep -q '/srv/data fuse.mergerfs' /etc/fstab; then
  echo "/srv/.ssd:/mnt/hdd /srv/data fuse.mergerfs $pool_opts 0 0" >>/etc/fstab
fi
systemctl daemon-reload
mountpoint -q /srv/data || mount /srv/data
mountpoint -q /srv/data || die "/srv/data didn't mount. Check: journalctl -b | grep -i mergerfs"
# Shared bulk-data area (1777 = anyone can add files, only owners delete them).
chmod 1777 /srv/data /srv/.ssd /mnt/hdd
mkdir -p /srv/data/backups; chmod 700 /srv/data/backups

say "Installing the nightly tiering mover"
cat >/usr/local/sbin/ai-box-tier-mover <<'MOVER'
#!/usr/bin/env bash
# Age cold files off the SSD branch down to the HDD, only when the SSD is busy,
# oldest first, and only until the SSD is back under the target.
set -euo pipefail
SSD=/srv/.ssd ; HDD=/mnt/hdd ; DAYS="${TIER_DAYS:-7}" ; THRESH="${TIER_FULL_PCT:-80}"
TARGET=$((THRESH - 10))
mountpoint -q "$HDD" || { echo "HDD not mounted; nothing moved."; exit 0; }
pct() { df --output=pcent "$SSD" | tail -1 | tr -dc '0-9'; }
[[ "$(pct)" -ge "$THRESH" ]] || exit 0
cd "$SSD"
moved=0
# oldest access time first; skip files changed in the last hour (likely open)
while IFS= read -r -d '' f; do
  [[ "$(pct)" -lt "$TARGET" ]] && break
  mkdir -p "$HDD/$(dirname "$f")"
  if rsync -a --remove-source-files "$SSD/$f" "$HDD/$f"; then moved=$((moved + 1)); fi
done < <(find . -type f -atime +"$DAYS" -mmin +60 -printf '%A@ %P\0' | sort -z -n | cut -z -d' ' -f2-)
find "$SSD" -mindepth 1 -type d -empty -delete 2>/dev/null || true
echo "Moved $moved file(s) to the HDD; SSD now $(pct)% full."
MOVER
chmod +x /usr/local/sbin/ai-box-tier-mover
cat >/etc/systemd/system/ai-box-tier-mover.service <<'EOF'
[Unit]
Description=ai-box SSD->HDD tiering mover
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ai-box-tier-mover
EOF
cat >/etc/systemd/system/ai-box-tier-mover.timer <<'EOF'
[Unit]
Description=Run the ai-box tiering mover nightly
[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ai-box-tier-mover.timer

say "Done"
cat <<EOF

  HDD mounted:        /mnt/hdd        ($(lsblk -ndo SIZE "$HDD"))
  Dynamic pool:       /srv/data       (new files -> SSD, cold files -> HDD nightly)
  Tiering mover:      runs 03:30 daily; tune with TIER_DAYS / TIER_FULL_PCT
  Put project data in /srv/data. Bind it into a container with  /srv/data:/data

  Check the pool:     df -h /srv/data /mnt/hdd ; mount | grep mergerfs
  Run the mover now:  sudo /usr/local/sbin/ai-box-tier-mover
EOF
