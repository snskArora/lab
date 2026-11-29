#!/usr/bin/env bash
# Run on msi. Mounts the media disks Jellyfin serves. Prints the plan by default; --apply makes the changes.
set -euo pipefail
[[ $EUID -eq 0 ]] && { echo "Run as your normal user; it will sudo where needed." >&2; exit 1; }

APPLY=false
case "${1:-}" in
  "") ;;
  --apply) APPLY=true ;;
  *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

ROOT=/srv/media
# <name>=<filesystem UUID>; each disk mounts at $ROOT/<name>.
DISKS=(
  "hdd1=CAFC773BFC7720BD"
)
# Folders Jellyfin serves on each disk, relative to the disk, separated by |.
# Keep in sync with the hostPath volumes in apps/homelab/media/helmrelease.yaml.
declare -A SERVED=(
  [hdd1]="mvs|wbs|videos|prog/PageMaker 7.0/Locker"
)
# Owned by msi (1000:1000) so rsync as msi can copy in; files 644, directories 755.
OPTS="rw,noatime,uid=1000,gid=1000,fmask=133,dmask=022,windows_names,nofail,x-systemd.device-timeout=30s"
# ntfs3 refuses read-write on a dirty volume; this service then mounts it read-only so Jellyfin keeps serving.
FALLBACK=/etc/systemd/system/media-mount-fallback@.service
FALLBACK_UNIT="[Unit]
Description=Mount media disk %i read-only after the read-write mount failed

[Service]
Type=oneshot
ExecStart=/usr/bin/mount -o ro $ROOT/%i
ExecStartPost=/usr/bin/logger -p user.warning -t media-disks \"%i mounted READ-ONLY: the NTFS volume is dirty; fix in apps/homelab/media/README.md\""

die() { echo "ERROR: $*" >&2; exit 1; }
run() { if $APPLY; then "$@"; else printf '    would run: %s\n' "$*"; fi; }

check_folders() {
  local name=$1 dir=$2 folder
  local -a folders
  IFS='|' read -ra folders <<< "${SERVED[$name]}"
  for folder in "${folders[@]}"; do
    if [[ -d $dir/$folder ]]; then
      echo "    serves $folder"
    else
      echo "    WARNING: $dir/$folder does not exist; Jellyfin will not start until it does"
    fi
  done
}

install_fallback() {
  echo "==> Read-only fallback service"
  if [[ $(cat "$FALLBACK" 2>/dev/null) == "$FALLBACK_UNIT" ]]; then
    echo "    present"
  elif $APPLY; then
    printf '%s\n' "$FALLBACK_UNIT" | sudo tee "$FALLBACK" >/dev/null
  else
    echo "    would write $FALLBACK"
  fi
}

setup_disk() {
  local name=$1 uuid=$2 mnt="$ROOT/$1" dev fstype current seen="" unit dropin hook
  echo "==> $name: UUID $uuid at $mnt"
  dev=$(sudo blkid -U "$uuid" || true)
  [[ -n $dev ]] || { echo "    not plugged in; skipped"; return 0; }
  fstype=$(sudo blkid -o value -s TYPE "$dev")
  [[ $fstype == ntfs ]] || die "$dev holds $fstype, expected ntfs"
  echo "    device $dev"
  unit=$(systemd-escape -p --suffix=mount "$mnt")
  dropin=/etc/systemd/system/$unit.d/ro-fallback.conf
  hook="[Unit]
OnFailure=media-mount-fallback@$name.service"

  while read -r current; do
    [[ $current == "$mnt" ]] && continue
    seen=$current
    echo "    also mounted at $current (by hand); unmounting it there"
    run sudo umount "$current"
  done < <(findmnt -rn -S "$dev" -o TARGET)

  if mountpoint -q "$mnt"; then
    echo "    already mounted"
  else
    if [[ -d $mnt && -n $(sudo find "$mnt" -mindepth 1 -print -quit) ]]; then
      die "$mnt already has files; refusing to mount over them"
    fi
    run sudo mkdir -p "$mnt"
    run sudo chattr +i "$mnt"
  fi

  if awk -v m="$mnt" '$1 !~ /^#/ && $2 == m { f = 1 } END { exit !f }' /etc/fstab; then
    echo "    fstab entry present"
  elif $APPLY; then
    sudo cp /etc/fstab /etc/fstab.pre-media
    echo "UUID=$uuid $mnt ntfs3 $OPTS 0 0" | sudo tee -a /etc/fstab >/dev/null
    if ! sudo findmnt --verify --tab-file /etc/fstab >/dev/null; then
      sudo cp /etc/fstab.pre-media /etc/fstab
      die "fstab check failed; restored /etc/fstab"
    fi
  else
    echo "    would add to /etc/fstab: UUID=$uuid $mnt ntfs3 $OPTS 0 0"
  fi

  if [[ $(cat "$dropin" 2>/dev/null) == "$hook" ]]; then
    echo "    read-only fallback hooked to $unit"
  elif $APPLY; then
    sudo mkdir -p "${dropin%/*}"
    printf '%s\n' "$hook" | sudo tee "$dropin" >/dev/null
  else
    echo "    would hook the read-only fallback to $unit ($dropin)"
  fi

  if ! $APPLY; then
    if mountpoint -q "$mnt"; then
      check_folders "$name" "$mnt"
    elif [[ -n $seen ]]; then
      check_folders "$name" "$seen"
    else
      echo "    folders are checked once the disk is mounted"
    fi
    return 0
  fi

  sudo systemctl daemon-reload
  if ! mountpoint -q "$mnt"; then
    sudo systemctl start "$unit" || echo "    read-write mount failed (sudo dmesg | grep -i ntfs3); waiting for the read-only fallback"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      mountpoint -q "$mnt" && break
      sleep 1
    done
  fi
  mountpoint -q "$mnt" || die "$mnt did not mount; see sudo dmesg | grep -i ntfs3 and journalctl -u $unit -u media-mount-fallback@$name"
  if ! findmnt -rn -o OPTIONS "$mnt" | grep -q '^rw'; then
    echo "    WARNING: mounted READ-ONLY: the NTFS volume is dirty. Jellyfin still serves; copying in fails (runbook: apps/homelab/media/README.md)"
  fi
  check_folders "$name" "$mnt"
}

[[ $(hostname -s) == msi ]] || die "run this on msi; the media disks are attached there"
modinfo ntfs3 >/dev/null 2>&1 || die "the ntfs3 kernel module is missing"
sudo -v
$APPLY && echo "APPLYING changes on msi" || echo "PLAN ONLY on msi; nothing will change. Re-run with --apply."
install_fallback
for entry in "${DISKS[@]}"; do
  setup_disk "${entry%%=*}" "${entry#*=}"
done
$APPLY && findmnt -t ntfs,ntfs3 | sed 's/^/    /'
echo "Done."
