#!/bin/sh
# Mounts every machine listed in /etc/rclone/mounts at /mnt/hosts/<name>.
# Each mount runs in its own retry loop, so a machine that is off (or reboots)
# only empties its own folder until it comes back.
set -u

stop() {
  for d in /mnt/hosts/*; do
    fusermount3 -uz "$d" 2>/dev/null || umount -l "$d" 2>/dev/null
  done
  exit 0
}
trap stop TERM INT

grep -vE '^[[:space:]]*(#|$)' /etc/rclone/mounts | while read -r name path; do
  mkdir -p "/mnt/hosts/$name" "/cache/$name"
  (
    while true; do
      fusermount3 -uz "/mnt/hosts/$name" 2>/dev/null
      rclone mount "$name:$path" "/mnt/hosts/$name" \
        --config /etc/rclone/rclone.conf \
        --allow-other \
        --vfs-cache-mode writes \
        --vfs-cache-max-size 5G \
        --vfs-write-back 1s \
        --cache-dir "/cache/$name" \
        --dir-cache-time 10s \
        --attr-timeout 1s \
        --log-level NOTICE
      echo "$name: mount ended, retrying in 30s"
      sleep 30
    done
  ) &
done

touch /tmp/started
# `wait` returns when a signal arrives, so the trap can unmount.
while true; do sleep 3600 & wait $!; done
