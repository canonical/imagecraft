#!/bin/sh
# Shim answering grub-mkrelpath queries inside the chroot. Without this,
# grub-mkrelpath inspects /proc/self/mountinfo and leaks the host-side path
# of bind-mounted partitions (such as a dedicated /boot prime directory).
#
# Set IMAGECRAFT_DEDICATED_BOOT=1 to strip the /boot prefix for a dedicated
# /boot partition.

path=""
while [ $# -gt 0 ]; do
  case "$1" in
  --*) shift ;;
  -?) shift ;;
  *)
    path="$1"
    shift
    ;;
  esac
done

[ -n "$path" ] || exit 0
resolved=$(readlink -m "$path" 2>/dev/null || readlink -f "$path" 2>/dev/null || echo "$path")

if [ "${IMAGECRAFT_DEDICATED_BOOT:-0}" = "1" ]; then
  case "$resolved" in
  /boot | /boot/) echo "" ;;
  /boot/*) echo "${resolved#/boot}" ;;
  /) echo "" ;;
  *) echo "$resolved" ;;
  esac
else
  case "$resolved" in
  /) echo "" ;;
  *) echo "$resolved" ;;
  esac
fi
exit 0
