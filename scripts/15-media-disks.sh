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
# <name>=<ext4|ntfs>:<filesystem UUID>; each disk mounts at $ROOT/<name>.
DISKS=(
  "t7=ext4:29cb6230-3f75-42dd-9e3b-20f6bfa2e04a"
)
# Folders Jellyfin serves on each disk, relative to the disk, separated by |.
# Keep in sync with the hostPath volumes in apps/homelab/media/helmrelease.yaml.
declare -A SERVED=(
  [t7]="mvs|wbs|videos|prog/PageMaker 7.0/Locker"
)
# ext4 is checked before mounting (fsck pass 2) and turns read-only on file system errors.
EXT4_OPTS="rw,noatime,nosuid,nodev,errors=remount-ro,nofail,x-systemd.device-timeout=30s"
# NTFS stores no Linux owner: everything belongs to msi (1000:1000); files 644, directories 755.
NTFS_OPTS="rw,noatime,uid=1000,gid=1000,fmask=133,dmask=022,windows_names,nofail,x-systemd.device-timeout=30s"
# NTFS only: ntfs3 refuses read-write on a dirty volume; this service then mounts it read-only so Jellyfin keeps serving.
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
  echo "==> Read-only fallback service (NTFS disks)"
  if [[ $(cat "$FALLBACK" 2>/dev/null) == "$FALLBACK_UNIT" ]]; then
    echo "    present"
  elif $APPLY; then
    printf '%s\n' "$FALLBACK_UNIT" | sudo tee "$FALLBACK" >/dev/null
  else
    echo "    would write $FALLBACK"
  fi
}

setup_disk() {
  local name=$1 want=${2%%:*} uuid=${2#*:} mnt="$ROOT/$1" dev fstype current seen="" unit dropin hook line
  echo "==> $name: $want, UUID $uuid at $mnt"
  case "$want" in
    ext4) line="UUID=$uuid $mnt ext4 $EXT4_OPTS 0 2" ;;
    ntfs)
      modinfo ntfs3 >/dev/null 2>&1 || die "the ntfs3 kernel module is missing"
      line="UUID=$uuid $mnt ntfs3 $NTFS_OPTS 0 0"
      ;;
    *) die "$name: unknown type $want" ;;
  esac
  dev=$(sudo blkid -U "$uuid" || true)
  [[ -n $dev ]] || { echo "    not plugged in; skipped"; return 0; }
  fstype=$(sudo blkid -o value -s TYPE "$dev")
  [[ $fstype == "$want" ]] || die "$dev holds $fstype, expected $want"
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
    echo "$line" | sudo tee -a /etc/fstab >/dev/null
    if ! sudo findmnt --verify --tab-file /etc/fstab >/dev/null; then
      sudo cp /etc/fstab.pre-media /etc/fstab
      die "fstab check failed; restored /etc/fstab"
    fi
  else
    echo "    would add to /etc/fstab: $line"
  fi

  if [[ $want != ntfs ]]; then
    :
  elif [[ $(cat "$dropin" 2>/dev/null) == "$hook" ]]; then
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
    if ! sudo systemctl start "$unit" && [[ $want == ntfs ]]; then
      echo "    read-write mount failed (sudo dmesg | grep -i ntfs3); waiting for the read-only fallback"
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        mountpoint -q "$mnt" && break
        sleep 1
      done
    fi
  fi
  mountpoint -q "$mnt" || die "$mnt did not mount; see sudo dmesg -T | tail -40 and journalctl -b -u $unit (runbook: apps/homelab/media/README.md)"
  if ! findmnt -rn -o OPTIONS "$mnt" | grep -q '^rw'; then
    echo "    WARNING: mounted READ-ONLY. Jellyfin still serves; copying in fails (runbook: apps/homelab/media/README.md)"
  fi
  findmnt "$mnt" | sed 's/^/    /'
  check_folders "$name" "$mnt"
}

[[ $(hostname -s) == msi ]] || die "run this on msi; the media disks are attached there"
sudo -v
$APPLY && echo "APPLYING changes on msi" || echo "PLAN ONLY on msi; nothing will change. Re-run with --apply."
install_fallback
for entry in "${DISKS[@]}"; do
  setup_disk "${entry%%=*}" "${entry#*=}"
done
echo "Done."
