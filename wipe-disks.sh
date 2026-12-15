#!/usr/bin/env bash
# Wipes /dev/sda and /dev/sdb (all partitions) so setup-server.sh can use them whole.
# Refuses to touch a disk that holds the running system. Asks for WIPE first.
DISKS="/dev/sda /dev/sdb"
for d in $DISKS; do
  if lsblk -no MOUNTPOINTS "$d" | grep -qxE '/|/boot|/boot/efi'; then
    echo "STOP: $d holds the running system. Nothing was wiped."; exit 1
  fi
done
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL,MOUNTPOINTS $DISKS
read -r -p "Everything above will be erased. Type WIPE to continue: " a </dev/tty
[ "$a" = WIPE ] || { echo "Cancelled. Nothing was wiped."; exit 1; }
for d in $DISKS; do
  for p in $(lsblk -lnpo NAME "$d" | tac); do umount -q "$p" 2>/dev/null; swapoff "$p" 2>/dev/null; done
  for p in $(lsblk -lnpo NAME "$d"); do
    vg=$(pvs --noheadings -o vg_name "$p" 2>/dev/null | tr -d ' ')
    [ -n "$vg" ] && vgchange -an "$vg"
  done
  for p in $(lsblk -lnpo NAME,TYPE "$d" | awk '$2=="part"{print $1}'); do wipefs -aq "$p"; done
  wipefs -aq "$d" && echo "wiped $d"
done
udevadm settle
sed -i.bak '\#[[:space:]]/opt[[:space:]]#d' /etc/fstab
lsblk -o NAME,SIZE,MODEL,FSTYPE $DISKS
