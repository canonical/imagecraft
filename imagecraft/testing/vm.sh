# -*- mode: bash; sh-shell: bash -*-
# Copyright 2026 Canonical Ltd.
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License version 3 as
# published by the Free Software Foundation.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# QEMU VM testing helpers staged by `imagecraft test` ($IMAGECRAFT_VM_HELPERS).

_vm_state_dir() {
  local dir="${1:-$PWD}"
  printf '%s/.craft-vm\n' "$(cd "$dir" 2>/dev/null && pwd || printf '%s' "$dir")"
}

_vm_sock_dir() {
  local state_dir="$1"
  local hash
  hash=$(printf '%s' "$state_dir" | sha256sum | cut -c1-16)
  printf '/tmp/craft-vm-sock/%s\n' "$hash"
}

_vm_pid_alive() {
  local pid_file="$1"
  [ -f "$pid_file" ] || return 1
  local pid
  pid=$(cat "$pid_file" 2>/dev/null || true)
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

_vm_qmp() {
  local qmp_sock="$1"
  local payload="$2"
  python3 - "$qmp_sock" "$payload" <<'PYEOF'
import json
import socket
import sys

sock_path, payload = sys.argv[1], sys.argv[2]
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(5)
    s.connect(sock_path)
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    s.sendall(b'{"execute":"qmp_capabilities"}\n')
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    s.sendall(payload.encode() + b"\n")
    buf = b""
    while b"\n" not in buf:
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    resp = json.loads(buf.splitlines()[0].decode())
    if "error" in resp:
        sys.stderr.write(f"QMP error: {resp['error']}\n")
        sys.exit(1)
    print(json.dumps(resp))
PYEOF
}

_vm_detect_firmware() {
  local image="$1"
  local layout
  layout=$(sfdisk -d "$image" 2>/dev/null || true)
  if printf '%s\n' "$layout" | grep -qi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'; then
    printf 'uefi\n'
  elif printf '%s\n' "$layout" | grep -qi '21686148-6449-6E6F-744E-656564454649'; then
    printf 'bios\n'
  elif printf '%s\n' "$layout" | grep -qi '^label: dos'; then
    printf 'bios\n'
  else
    printf 'uefi\n'
  fi
}

_vm_host_deb_arch() {
  case "$(uname -m)" in
  x86_64) printf 'amd64\n' ;;
  aarch64) printf 'arm64\n' ;;
  riscv64) printf 'riscv64\n' ;;
  armv7l) printf 'armhf\n' ;;
  ppc64le) printf 'ppc64el\n' ;;
  s390x) printf 's390x\n' ;;
  *) uname -m ;;
  esac
}

_vm_net_ensure_bridge() {
  local net_dir="/run/craft-vm-net"
  mkdir -p "$net_dir"
  local bridge="craftvm-br0"
  local subnet="10.233.0"

  (
    flock -x 9
    if ! ip link show "$bridge" >/dev/null 2>&1; then
      ip link add name "$bridge" type bridge
      ip addr add "${subnet}.1/24" dev "$bridge"
      ip link set "$bridge" up
    fi

    if [ ! -f "$net_dir/dnsmasq.pid" ] || ! kill -0 "$(cat "$net_dir/dnsmasq.pid" 2>/dev/null || true)" 2>/dev/null; then
      rm -f "$net_dir/dnsmasq.pid"
      touch "$net_dir/dnsmasq.leases"
      dnsmasq \
        --interface="$bridge" \
        --bind-interfaces \
        --except-interface=lo \
        --dhcp-range="${subnet}.10,${subnet}.250,12h" \
        --dhcp-leasefile="$net_dir/dnsmasq.leases" \
        --pid-file="$net_dir/dnsmasq.pid" \
        --no-resolv \
        --no-hosts \
        --port=0
    fi

    if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || printf '0')" != "1" ]; then
      sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    fi
    if command -v iptables >/dev/null 2>&1; then
      if ! iptables -t nat -C POSTROUTING -s "${subnet}.0/24" ! -o "$bridge" -j MASQUERADE 2>/dev/null; then
        iptables -t nat -A POSTROUTING -s "${subnet}.0/24" ! -o "$bridge" -j MASQUERADE 2>/dev/null || true
      fi
    fi
  ) 9>"$net_dir/.lock"
}

_vm_net_teardown_if_unused() {
  local net_dir="/run/craft-vm-net"
  local bridge="craftvm-br0"
  local subnet="10.233.0"
  [ -d "$net_dir" ] || return 0

  (
    flock -x 9
    if ! ip link show master "$bridge" 2>/dev/null | grep -q 'craftvm-tap'; then
      if [ -f "$net_dir/dnsmasq.pid" ]; then
        kill "$(cat "$net_dir/dnsmasq.pid" 2>/dev/null || true)" 2>/dev/null || true
        rm -f "$net_dir/dnsmasq.pid"
      fi
      if command -v iptables >/dev/null 2>&1; then
        iptables -t nat -D POSTROUTING -s "${subnet}.0/24" ! -o "$bridge" -j MASQUERADE 2>/dev/null || true
      fi
      ip link delete "$bridge" 2>/dev/null || true
      rm -f "$net_dir/dnsmasq.leases"
    fi
  ) 9>"$net_dir/.lock"
}

_vm_net_alloc_tap() {
  local state_dir="$1"
  _vm_net_ensure_bridge

  local tap
  tap=$(
    flock -x 9
    local idx=0
    while ip link show "craftvm-tap${idx}" >/dev/null 2>&1; do
      idx=$((idx + 1))
    done
    local dev="craftvm-tap${idx}"
    ip tuntap add dev "$dev" mode tap
    ip link set "$dev" master craftvm-br0
    ip link set "$dev" up
    printf '%s\n' "$dev"
  ) 9>"/run/craft-vm-net/.lock"

  local mac
  mac=$(python3 -c 'import secrets; b=secrets.token_bytes(3); print(f"52:54:00:{b[0]:02x}:{b[1]:02x}:{b[2]:02x}")')
  printf '%s\n' "$tap" >"$state_dir/tap.name"
  printf '%s\n' "$mac" >"$state_dir/mac.addr"
}

_vm_start_serial_daemon() {
  local state_dir="$1"
  local serial_sock="$2"
  local serial_log="$3"
  local pid_file="$state_dir/serial.pid"

  if _vm_pid_alive "$pid_file"; then
    return 0
  fi

  python3 - "$serial_sock" "$serial_log" "$pid_file" <<'PYEOF' &
import os
import select
import socket
import sys
import time

sock_path, log_path, pid_file = sys.argv[1:4]
with open(pid_file, "w") as pf:
    pf.write(str(os.getpid()))

for _ in range(100):
    if os.path.exists(sock_path):
        break
    time.sleep(0.05)

while os.path.exists(sock_path):
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sock_path)
        with open(log_path, "ab", buffering=0) as logf:
            while True:
                r, _, _ = select.select([s], [], [], 1.0)
                if not r:
                    continue
                data = s.recv(4096)
                if not data:
                    break
                logf.write(data)
    except OSError:
        time.sleep(0.1)
    finally:
        try:
            s.close()
        except Exception:
            pass
    break
PYEOF
  disown 2>/dev/null || true
}

_vm_start_recorder() {
  local state_dir="$1"
  local vnc_sock="$2"
  local qmp_sock="$3"
  local out_path="$4"
  local fps="$5"

  printf '%s\n' "$out_path" >"$state_dir/record.path"
  printf '%s\n' "$fps" >"$state_dir/record.fps"
  local seg_idx=0
  if [ -f "$state_dir/record.seg" ]; then
    seg_idx=$(($(cat "$state_dir/record.seg") + 1))
  fi
  printf '%s\n' "$seg_idx" >"$state_dir/record.seg"

  local ext="${out_path##*.}"
  [ "$ext" = "$out_path" ] && ext="mp4"
  local seg_path="$state_dir/record-seg-${seg_idx}.${ext}"
  local ready_file="$state_dir/record.ready"
  rm -f "$ready_file"

  python3 - "$qmp_sock" "$seg_path" "$fps" "$ready_file" "$state_dir/record.stop" "$state_dir/record.pid" <<'PYEOF' &
import json
import os
import socket
import subprocess
import sys
import time

qmp_sock, out_path, fps, ready_file, stop_file, pid_file = sys.argv[1:7]
with open(pid_file, "w") as pf:
    pf.write(str(os.getpid()))

fps_val = float(fps)
interval = 1.0 / max(fps_val, 1.0)
frame_path = os.path.join(os.path.dirname(pid_file), ".rec-frame.ppm")

os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
ffmpeg = subprocess.Popen(
    [
        "ffmpeg",
        "-y",
        "-loglevel",
        "error",
        "-f",
        "image2pipe",
        "-vcodec",
        "ppm",
        "-framerate",
        str(fps_val),
        "-i",
        "-",
        "-vf",
        "pad=ceil(iw/2)*2:ceil(ih/2)*2",
        "-pix_fmt",
        "yuv420p",
        out_path,
    ],
    stdin=subprocess.PIPE,
)

for _ in range(100):
    if os.path.exists(qmp_sock):
        break
    time.sleep(0.05)

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(5)
sock.connect(qmp_sock)
sock.recv(4096)
sock.sendall(b'{"execute":"qmp_capabilities"}\n')
sock.recv(4096)

with open(ready_file, "w") as rf:
    rf.write("ready\n")

try:
    while not os.path.exists(stop_file):
        t0 = time.monotonic()
        try:
            cmd = json.dumps(
                {"execute": "screendump", "arguments": {"filename": frame_path, "format": "ppm"}}
            )
            sock.sendall(cmd.encode() + b"\n")
            resp = b""
            while b"\n" not in resp:
                chunk = sock.recv(4096)
                if not chunk:
                    raise OSError("QMP closed")
                resp += chunk
            if os.path.exists(frame_path) and ffmpeg.stdin:
                with open(frame_path, "rb") as ff:
                    ffmpeg.stdin.write(ff.read())
                ffmpeg.stdin.flush()
        except OSError:
            break
        elapsed = time.monotonic() - t0
        if elapsed < interval:
            time.sleep(interval - elapsed)
finally:
    try:
        sock.close()
    except Exception:
        pass
    if ffmpeg.stdin:
        try:
            ffmpeg.stdin.close()
        except Exception:
            pass
    ffmpeg.wait(timeout=30)
    try:
        os.remove(frame_path)
    except OSError:
        pass
PYEOF
  disown 2>/dev/null || true

  local i=0
  while [ ! -f "$ready_file" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
}

_vm_finalize_recording() {
  local state_dir="$1"
  if [ -f "$state_dir/record.pid" ]; then
    touch "$state_dir/record.stop"
    local rdeadline=$((SECONDS + 30))
    while _vm_pid_alive "$state_dir/record.pid" && [ "$SECONDS" -lt "$rdeadline" ]; do
      sleep 0.1
    done
    rm -f "$state_dir/record.pid" "$state_dir/record.stop"
  fi

  [ -f "$state_dir/record.path" ] || return 0
  local out_path
  out_path=$(cat "$state_dir/record.path")
  local -a segs=()
  local saved_nullglob
  saved_nullglob=$(shopt -p nullglob || true)
  shopt -s nullglob
  for seg in "$state_dir"/record-seg-*; do
    [ -s "$seg" ] && segs+=("$seg")
  done
  eval "$saved_nullglob"

  if [ "${#segs[@]}" -eq 1 ]; then
    mkdir -p "$(dirname "$out_path")"
    cp "${segs[0]}" "$out_path"
  elif [ "${#segs[@]}" -gt 1 ]; then
    local list_file="$state_dir/.concat.txt"
    : >"$list_file"
    for seg in "${segs[@]}"; do
      printf "file '%s'\n" "$seg" >>"$list_file"
    done
    mkdir -p "$(dirname "$out_path")"
    ffmpeg -y -loglevel error -f concat -safe 0 -i "$list_file" -c copy "$out_path"
    rm -f "$list_file"
  fi
}

vm.start() {
  local dir="$PWD"
  local image="${CRAFT_ARTIFACT:-}"
  local arch="${CRAFT_ARTIFACT_ARCH:-}"
  local firmware="auto"
  local machine=""
  local cpu=""
  local cpus=""
  local memory="1G"
  local accel="auto"
  local kernel=""
  local initrd=""
  local dtb=""
  local kernel_args=""
  local overlay=1
  local disk_size=""
  local network=0
  local cloud_init=""
  local cloud_init_meta=""
  local cloud_init_net=""
  local display="none"
  local record_path=""
  local record_fps="10"
  local wait_ip=0
  local wait_port=""
  local wait_serial=""
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  local replace=0
  local -a extra_drives=()
  local -a extra_args=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --image)
      image="$2"
      shift 2
      ;;
    --arch)
      arch="$2"
      shift 2
      ;;
    --firmware)
      firmware="$2"
      shift 2
      ;;
    --machine)
      machine="$2"
      shift 2
      ;;
    --cpu)
      cpu="$2"
      shift 2
      ;;
    --cpus)
      cpus="$2"
      shift 2
      ;;
    --memory)
      memory="$2"
      shift 2
      ;;
    --accel)
      accel="$2"
      shift 2
      ;;
    --kernel)
      kernel="$2"
      shift 2
      ;;
    --initrd)
      initrd="$2"
      shift 2
      ;;
    --dtb)
      dtb="$2"
      shift 2
      ;;
    --kernel-args)
      kernel_args="$2"
      shift 2
      ;;
    --no-overlay)
      overlay=0
      shift
      ;;
    --disk-size)
      disk_size="$2"
      shift 2
      ;;
    --network)
      network=1
      shift
      ;;
    --no-network)
      network=0
      shift
      ;;
    --cloud-init)
      cloud_init="$2"
      shift 2
      ;;
    --cloud-init-meta)
      cloud_init_meta="$2"
      shift 2
      ;;
    --cloud-init-net)
      cloud_init_net="$2"
      shift 2
      ;;
    --drive)
      extra_drives+=("$2")
      shift 2
      ;;
    --display)
      display="$2"
      shift 2
      ;;
    --record)
      record_path="$2"
      shift 2
      ;;
    --record-fps)
      record_fps="$2"
      shift 2
      ;;
    --extra-arg)
      extra_args+=("$2")
      shift 2
      ;;
    --wait-ip)
      wait_ip=1
      shift
      ;;
    --wait-port)
      wait_port="$2"
      shift 2
      ;;
    --wait-serial)
      wait_serial="$2"
      shift 2
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    --replace)
      replace=1
      shift
      ;;
    *)
      echo "vm.start: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  mkdir -p "$dir"
  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local sock_dir
  sock_dir=$(_vm_sock_dir "$state_dir")

  if _vm_pid_alive "$state_dir/qemu.pid"; then
    if [ "$replace" -eq 1 ]; then
      vm.purge --dir "$dir" --force
    else
      echo "vm.start: VM already running in $state_dir (use --replace or vm.purge)" >&2
      return 1
    fi
  fi

  local reusing=0
  if [ -d "$state_dir" ] && [ -f "$state_dir/disk.path" ]; then
    reusing=1
  fi

  mkdir -p "$state_dir" "$sock_dir"
  rm -f "$state_dir/record.stop"

  if [ -z "$arch" ]; then
    arch=$(_vm_host_deb_arch)
  fi

  local qemu_bin="qemu-system-x86_64"
  case "$arch" in
  amd64) qemu_bin="qemu-system-x86_64" ;;
  arm64) qemu_bin="qemu-system-aarch64" ;;
  riscv64) qemu_bin="qemu-system-riscv64" ;;
  armhf) qemu_bin="qemu-system-arm" ;;
  *)
    echo "vm.start: unsupported arch '$arch'" >&2
    return 1
    ;;
  esac

  local disk_file disk_format
  if [ "$reusing" -eq 1 ]; then
    disk_file=$(cat "$state_dir/disk.path")
    disk_format=$(cat "$state_dir/disk.format")
  else
    if [ -z "$image" ]; then
      echo "vm.start: no image supplied and CRAFT_ARTIFACT is unset" >&2
      return 1
    fi
    local backing_fmt="${CRAFT_ARTIFACT_FORMAT:-raw}"
    if [ "$overlay" -eq 1 ]; then
      disk_file="$state_dir/disk.qcow2"
      qemu-img create -q -f qcow2 -F "$backing_fmt" -b "$(realpath "$image")" "$disk_file"
      disk_format="qcow2"
    else
      disk_file="$(realpath "$image")"
      disk_format="$backing_fmt"
    fi
    if [ -n "$disk_size" ]; then
      qemu-img resize -q "$disk_file" "$disk_size"
    fi
    printf '%s\n' "$disk_file" >"$state_dir/disk.path"
    printf '%s\n' "$disk_format" >"$state_dir/disk.format"
  fi

  if [ -n "$kernel" ] && [ "$firmware" = "auto" ]; then
    firmware="direct"
  elif [ "$firmware" = "auto" ]; then
    if [ "$reusing" -eq 1 ] && [ -f "$state_dir/firmware" ]; then
      firmware=$(cat "$state_dir/firmware")
    else
      firmware=$(_vm_detect_firmware "${image:-$disk_file}")
    fi
  fi
  printf '%s\n' "$firmware" >"$state_dir/firmware"

  local -a cmd=("$qemu_bin" -m "$memory")
  if [ -n "$cpus" ]; then
    cmd+=(-smp "$cpus")
  else
    cmd+=(-smp "$(nproc)")
  fi

  local host_arch
  host_arch=$(_vm_host_deb_arch)
  if [ "$accel" = "kvm" ]; then
    cmd+=(-accel kvm)
  elif [ "$accel" = "tcg" ]; then
    cmd+=(-accel tcg,thread=multi)
  else
    if [ "$arch" = "$host_arch" ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
      cmd+=(-accel kvm -accel tcg,thread=multi)
    else
      cmd+=(-accel tcg,thread=multi)
    fi
  fi

  if [ -n "$machine" ]; then
    cmd+=(-machine "$machine")
  elif [ "$arch" = "amd64" ]; then
    cmd+=(-machine q35)
  elif [ "$arch" = "arm64" ] || [ "$arch" = "riscv64" ]; then
    cmd+=(-machine virt)
  fi

  if [ -n "$cpu" ]; then
    cmd+=(-cpu "$cpu")
  elif [ "$arch" = "arm64" ] && [ "${machine:-virt}" = "virt" ]; then
    if [ "$host_arch" = "arm64" ] && [ -w /dev/kvm ]; then
      cmd+=(-cpu host)
    else
      cmd+=(-cpu neoverse-n1)
    fi
  fi

  if [ "$firmware" = "uefi" ]; then
    local code_fd="" vars_src=""
    if [ "$arch" = "amd64" ]; then
      code_fd="/usr/share/OVMF/OVMF_CODE_4M.fd"
      vars_src="/usr/share/OVMF/OVMF_VARS_4M.fd"
    elif [ "$arch" = "arm64" ]; then
      code_fd="/usr/share/AAVMF/AAVMF_CODE.fd"
      vars_src="/usr/share/AAVMF/AAVMF_VARS.fd"
    elif [ "$arch" = "riscv64" ]; then
      code_fd="/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd"
      vars_src="/usr/share/qemu-efi-riscv64/RISCV_VIRT_VARS.fd"
    fi
    if [ -n "$code_fd" ]; then
      if [ ! -f "$state_dir/uefi_vars.fd" ]; then
        cp "$vars_src" "$state_dir/uefi_vars.fd"
      fi
      cmd+=(-drive "if=pflash,format=raw,readonly=on,file=$code_fd")
      cmd+=(-drive "if=pflash,format=raw,file=$state_dir/uefi_vars.fd")
    fi
  elif [ "$firmware" = "direct" ]; then
    [ -n "$kernel" ] && cmd+=(-kernel "$kernel")
    [ -n "$initrd" ] && cmd+=(-initrd "$initrd")
    [ -n "$dtb" ] && cmd+=(-dtb "$dtb")
    [ -n "$kernel_args" ] && cmd+=(-append "$kernel_args")
  fi

  local drive_if="virtio"
  if [ "$machine" = "raspi3b" ]; then
    drive_if="sd"
  fi
  cmd+=(-drive "file=$disk_file,format=$disk_format,index=0,if=$drive_if")

  for drv in "${extra_drives[@]}"; do
    cmd+=(-drive "$drv")
  done

  if [ -n "$cloud_init" ]; then
    local cidata="$state_dir/cidata.img"
    local cidata_tmp="$state_dir/.cidata"
    rm -rf "$cidata_tmp" "$cidata"
    mkdir -p "$cidata_tmp"
    cp "$cloud_init" "$cidata_tmp/user-data"
    if [ -n "$cloud_init_meta" ]; then
      cp "$cloud_init_meta" "$cidata_tmp/meta-data"
    else
      printf 'instance-id: craft-vm-%s\nlocal-hostname: craft-vm\n' "$(date +%s)" >"$cidata_tmp/meta-data"
    fi
    if [ -n "$cloud_init_net" ]; then
      cp "$cloud_init_net" "$cidata_tmp/network-config"
    fi
    if command -v xorriso >/dev/null 2>&1; then
      xorriso -as genisoimage -output "$cidata" -volid CIDATA -joliet -rock "$cidata_tmp" >/dev/null 2>&1
    else
      truncate -s 4M "$cidata"
      mkfs.vfat -n CIDATA "$cidata" >/dev/null
      mcopy -i "$cidata" "$cidata_tmp"/* ::
    fi
    rm -rf "$cidata_tmp"
    cmd+=(-drive "file=$cidata,format=raw,readonly=on,if=virtio")
  fi

  if [ "$network" -eq 1 ]; then
    _vm_net_alloc_tap "$state_dir"
    local tap mac
    tap=$(cat "$state_dir/tap.name")
    mac=$(cat "$state_dir/mac.addr")
    cmd+=(-netdev "tap,id=net0,ifname=$tap,script=no,downscript=no" -device "virtio-net-pci,netdev=net0,mac=$mac")
  else
    cmd+=(-nic none)
  fi

  if [ "$reusing" -eq 1 ] && [ -z "$record_path" ] && [ -f "$state_dir/record.path" ]; then
    record_path=$(cat "$state_dir/record.path")
    record_fps=$(cat "$state_dir/record.fps" 2>/dev/null || printf '10')
  fi

  local qmp_sock="$sock_dir/qmp.sock"
  local qmp_rec_sock="$sock_dir/qmp-rec.sock"
  local qmp_wait_sock="$sock_dir/qmp-wait.sock"
  local serial_sock="$sock_dir/serial.sock"
  local vnc_sock="$sock_dir/vnc.sock"
  rm -f "$qmp_sock" "$qmp_rec_sock" "$qmp_wait_sock" "$serial_sock" "$vnc_sock"
  ln -sfn "$qmp_sock" "$state_dir/qmp.sock"
  ln -sfn "$qmp_rec_sock" "$state_dir/qmp-rec.sock"
  ln -sfn "$qmp_wait_sock" "$state_dir/qmp-wait.sock"
  ln -sfn "$serial_sock" "$state_dir/serial.sock"
  ln -sfn "$vnc_sock" "$state_dir/vnc.sock"

  if [ "$arch" = "arm64" ] || [ "$arch" = "riscv64" ]; then
    if [ "${machine:-virt}" = "virt" ]; then
      cmd+=(-device virtio-gpu-pci)
    fi
  fi

  if [ "$display" = "vnc" ]; then
    cmd+=(-vnc "unix:$vnc_sock")
  else
    cmd+=(-display none)
  fi

  cmd+=(-qmp "unix:$qmp_sock,server=on,wait=off")
  cmd+=(-qmp "unix:$qmp_wait_sock,server=on,wait=off")
  if [ -n "$record_path" ]; then
    cmd+=(-qmp "unix:$qmp_rec_sock,server=on,wait=off")
  fi
  cmd+=(-chardev "socket,id=char0,path=$serial_sock,server=on,wait=off")
  if [ "$machine" = "raspi3b" ]; then
    cmd+=(-serial null -serial chardev:char0)
  else
    cmd+=(-serial chardev:char0)
  fi

  if [ -n "$record_path" ]; then
    cmd+=(-S)
  fi

  for extra in "${extra_args[@]}"; do
    cmd+=("$extra")
  done

  printf '%s\n' "${cmd[*]}" >"$state_dir/qemu.cmd"
  "${cmd[@]}" </dev/null >"$state_dir/qemu.stdout" 2>"$state_dir/qemu.stderr" &
  local qemu_pid=$!
  printf '%s\n' "$qemu_pid" >"$state_dir/qemu.pid"
  disown "$qemu_pid" 2>/dev/null || true

  local i=0
  while [ ! -S "$qmp_sock" ] && [ "$i" -lt 100 ]; do
    if ! kill -0 "$qemu_pid" 2>/dev/null; then
      echo "vm.start: QEMU exited prematurely" >&2
      cat "$state_dir/qemu.stderr" >&2 || true
      return 1
    fi
    sleep 0.05
    i=$((i + 1))
  done

  _vm_start_serial_daemon "$state_dir" "$serial_sock" "$state_dir/serial.log"

  if [ -n "$record_path" ]; then
    _vm_start_recorder "$state_dir" "$vnc_sock" "$qmp_rec_sock" "$record_path" "$record_fps"
    _vm_qmp "$qmp_sock" '{"execute":"cont"}' >/dev/null
  fi

  if [ "$wait_ip" -eq 1 ]; then
    vm.wait --dir "$dir" --ip --timeout "$timeout" >/dev/null
  fi
  if [ -n "$wait_port" ]; then
    vm.wait --dir "$dir" --port "$wait_port" --timeout "$timeout"
  fi
  if [ -n "$wait_serial" ]; then
    vm.wait --dir "$dir" --serial "$wait_serial" --timeout "$timeout"
  fi
}

vm.poweroff() {
  local dir="$PWD"
  local hard=0
  local timeout=30
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --hard)
      hard=1
      shift
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *)
      echo "vm.poweroff: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  [ -d "$state_dir" ] || return 0

  if _vm_pid_alive "$state_dir/qemu.pid"; then
    local qmp_sock
    qmp_sock=$(readlink -f "$state_dir/qmp.sock" 2>/dev/null || printf '%s/qmp.sock' "$state_dir")
    if [ "$hard" -eq 0 ] && [ -S "$qmp_sock" ]; then
      _vm_qmp "$qmp_sock" '{"execute":"system_powerdown"}' >/dev/null 2>&1 || true
      local deadline=$((SECONDS + timeout))
      while _vm_pid_alive "$state_dir/qemu.pid" && [ "$SECONDS" -lt "$deadline" ]; do
        sleep 0.2
      done
    fi
    if _vm_pid_alive "$state_dir/qemu.pid"; then
      [ -S "$qmp_sock" ] && _vm_qmp "$qmp_sock" '{"execute":"quit"}' >/dev/null 2>&1 || true
      sleep 0.2
      _vm_pid_alive "$state_dir/qemu.pid" && kill -9 "$(cat "$state_dir/qemu.pid")" 2>/dev/null || true
    fi
  fi

  _vm_finalize_recording "$state_dir"
  rm -f "$state_dir/qemu.pid"
}

vm.stop() {
  local dir="$PWD"
  local force=0
  local timeout=30
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --force)
      force=1
      shift
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *)
      echo "vm.stop: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  [ -d "$state_dir" ] || return 0

  if [ "$force" -eq 1 ]; then
    vm.poweroff --dir "$dir" --hard --timeout "$timeout" || true
  else
    vm.poweroff --dir "$dir" --timeout "$timeout" || true
  fi

  if _vm_pid_alive "$state_dir/serial.pid"; then
    kill "$(cat "$state_dir/serial.pid")" 2>/dev/null || true
  fi

  if [ -f "$state_dir/tap.name" ]; then
    local tap
    tap=$(cat "$state_dir/tap.name")
    ip link delete "$tap" 2>/dev/null || true
    _vm_net_teardown_if_unused
  fi

  local sock_dir
  sock_dir=$(_vm_sock_dir "$state_dir")
  rm -rf "$sock_dir" "$state_dir"
}

vm.purge() {
  local dir="$PWD"
  local force=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --force)
      force=1
      shift
      ;;
    *)
      echo "vm.purge: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  if [ ! -d "$state_dir" ]; then
    return 0
  fi

  if [ "$force" -eq 1 ]; then
    vm.stop --dir "$dir" --force || true
  else
    vm.stop --dir "$dir" || true
  fi
  rm -rf "$state_dir"
}

vm.reboot() {
  local dir="$PWD"
  local hard=0
  local wait_ip=0
  local wait_port=""
  local wait_serial=""
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --hard)
      hard=1
      shift
      ;;
    --wait-ip)
      wait_ip=1
      shift
      ;;
    --wait-port)
      wait_port="$2"
      shift 2
      ;;
    --wait-serial)
      wait_serial="$2"
      shift 2
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *)
      echo "vm.reboot: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local qmp_sock
  qmp_sock=$(readlink -f "$state_dir/qmp.sock")

  if [ "$hard" -eq 1 ]; then
    _vm_qmp "$qmp_sock" '{"execute":"system_reset"}' >/dev/null
  else
    vm.serial_send --dir "$dir" $'reboot\n' || _vm_qmp "$qmp_sock" '{"execute":"system_reset"}' >/dev/null
  fi

  if [ "$wait_ip" -eq 1 ]; then
    vm.wait --dir "$dir" --ip --timeout "$timeout" >/dev/null
  fi
  if [ -n "$wait_port" ]; then
    vm.wait --dir "$dir" --port "$wait_port" --timeout "$timeout"
  fi
  if [ -n "$wait_serial" ]; then
    vm.wait --dir "$dir" --serial "$wait_serial" --timeout "$timeout"
  fi
}

vm.ip() {
  local dir="$PWD"
  local wait=0
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --wait)
      wait=1
      shift
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *)
      echo "vm.ip: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  [ -f "$state_dir/mac.addr" ] || {
    echo "vm.ip: VM in $dir has no network configured" >&2
    return 1
  }
  local mac
  mac=$(cat "$state_dir/mac.addr")
  local leases="/run/craft-vm-net/dnsmasq.leases"

  local deadline=$((SECONDS + timeout))
  while true; do
    if [ -f "$leases" ]; then
      local ip
      ip=$(awk -v m="$mac" 'tolower($2) == tolower(m) {print $3; exit}' "$leases")
      if [ -n "$ip" ]; then
        printf '%s\n' "$ip"
        return 0
      fi
    fi
    if [ "$wait" -eq 0 ] || [ "$SECONDS" -ge "$deadline" ]; then
      echo "vm.ip: timed out or no lease for $mac" >&2
      return 1
    fi
    sleep 0.2
  done
}

vm.wait() {
  local dir="$PWD"
  local mode=""
  local pattern=""
  local port=""
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  local from_start=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --poweroff)
      mode="poweroff"
      shift
      ;;
    --reboot)
      mode="reboot"
      shift
      ;;
    --ip)
      mode="ip"
      shift
      ;;
    --port)
      mode="port"
      port="$2"
      shift 2
      ;;
    --serial)
      mode="serial"
      pattern="$2"
      shift 2
      ;;
    --from-start)
      from_start=1
      shift
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *)
      echo "vm.wait: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")

  case "$mode" in
  poweroff)
    local deadline=$((SECONDS + timeout))
    while _vm_pid_alive "$state_dir/qemu.pid"; do
      [ "$SECONDS" -ge "$deadline" ] && {
        echo "vm.wait: timed out waiting for poweroff" >&2
        return 1
      }
      sleep 0.2
    done
    _vm_finalize_recording "$state_dir"
    rm -f "$state_dir/qemu.pid"
    ;;
  reboot)
    local qmp_wait_sock
    qmp_wait_sock=$(readlink -f "$state_dir/qmp-wait.sock")
    python3 - "$qmp_wait_sock" "$timeout" <<'PYEOF'
import json, socket, sys, time
qmp_sock, timeout = sys.argv[1], float(sys.argv[2])
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(timeout)
s.connect(qmp_sock)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)
deadline = time.monotonic() + timeout
while time.monotonic() < deadline:
    s.settimeout(max(deadline - time.monotonic(), 0.1))
    data = s.recv(4096)
    if not data:
        sys.exit(1)
    for line in data.splitlines():
        try:
            ev = json.loads(line.decode())
            if ev.get("event") == "RESET":
                sys.exit(0)
        except Exception:
            pass
sys.exit(1)
PYEOF
    ;;
  ip)
    vm.ip --dir "$dir" --wait --timeout "$timeout"
    ;;
  port)
    local ip
    ip=$(vm.ip --dir "$dir" --wait --timeout "$timeout")
    local deadline=$((SECONDS + timeout))
    while ! python3 -c "import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 2).close()" "$ip" "$port" 2>/dev/null; do
      [ "$SECONDS" -ge "$deadline" ] && {
        echo "vm.wait: timed out waiting for ${ip}:${port}" >&2
        return 1
      }
      sleep 0.5
    done
    ;;
  serial)
    local args=(--dir "$dir" "$pattern" --timeout "$timeout")
    [ "$from_start" -eq 1 ] && args+=(--from-start)
    vm.serial_wait "${args[@]}"
    ;;
  *)
    echo "vm.wait: specify one of --poweroff, --reboot, --ip, --port, --serial" >&2
    return 2
    ;;
  esac
}

vm.serial_wait() {
  local dir="$PWD"
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  local from_start=0
  local pattern=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    --from-start)
      from_start=1
      shift
      ;;
    *)
      if [ -z "$pattern" ]; then
        pattern="$1"
        shift
      else
        echo "vm.serial_wait: unexpected argument: $1" >&2
        return 2
      fi
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local log_file="$state_dir/serial.log"
  local deadline=$((SECONDS + timeout))

  while [ ! -f "$log_file" ]; do
    [ "$SECONDS" -ge "$deadline" ] && {
      echo "vm.serial_wait: no serial.log in $state_dir" >&2
      return 1
    }
    sleep 0.1
  done

  python3 - "$log_file" "$pattern" "$timeout" "$from_start" <<'PYEOF'
import re, sys, time
log_file, pattern, timeout, from_start = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
rx = re.compile(pattern)
deadline = time.monotonic() + timeout
pos = 0
with open(log_file, "r", errors="replace") as f:
    if not from_start:
        # Still inspect from start of file so early-boot markers before wait call are caught.
        f.seek(0)
    while time.monotonic() < deadline:
        line = f.readline()
        if line:
            if rx.search(line):
                sys.exit(0)
            pos = f.tell()
        else:
            f.seek(pos)
            time.sleep(0.1)
sys.stderr.write(f"vm.serial_wait: timed out matching {pattern!r}\n")
sys.exit(1)
PYEOF
}

vm.serial_send() {
  local dir="$PWD"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    *) break ;;
    esac
  done
  local text="$*"
  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local sock
  sock=$(readlink -f "$state_dir/serial.sock")
  python3 - "$sock" "$text" <<'PYEOF'
import socket, sys
sock_path, text = sys.argv[1], sys.argv[2]
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(5)
    s.connect(sock_path)
    s.sendall(text.encode())
PYEOF
}

vm.serial_cmd() {
  local dir="$PWD"
  local timeout="${CRAFT_VM_TIMEOUT:-300}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    --timeout)
      timeout="$2"
      shift 2
      ;;
    *) break ;;
    esac
  done
  local cmd="$*"
  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local log_file="$state_dir/serial.log"
  local token="CRAFT_${RANDOM}_$$_$(date +%s%N)"
  local start_marker="__START_${token}__"
  local end_prefix="__END_${token}:"

  local offset=0
  [ -f "$log_file" ] && offset=$(wc -c <"$log_file")

  vm.serial_send --dir "$dir" "printf '%s\n' '${start_marker}'; ${cmd}; printf '%s%d__\n' '${end_prefix}' \$?"$'\n'

  python3 - "$log_file" "$offset" "$start_marker" "$end_prefix" "$timeout" <<'PYEOF'
import re, sys, time
log_file, offset, start_marker, end_prefix, timeout = (
    sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], float(sys.argv[5])
)
end_re = re.compile(re.escape(end_prefix) + r"(\d+)__")
deadline = time.monotonic() + timeout
buf = ""
pos = offset

while time.monotonic() < deadline:
    if not sys.argv[1]:
        break
    with open(log_file, "r", errors="replace") as f:
        f.seek(pos)
        chunk = f.read()
        pos = f.tell()
    if chunk:
        buf += chunk.replace("\r\n", "\n")
        start_idx = buf.find(start_marker + "\n")
        if start_idx != -1:
            after_start = buf[start_idx + len(start_marker) + 1 :]
            m = end_re.search(after_start)
            if m:
                output = after_start[: m.start()]
                sys.stdout.write(output)
                sys.stdout.flush()
                sys.exit(int(m.group(1)))
    time.sleep(0.1)
sys.stderr.write("vm.serial_cmd: timed out waiting for command completion\n")
sys.exit(124)
PYEOF
}

vm.serial_socket() {
  local dir="$PWD"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    *)
      echo "vm.serial_socket: unknown option: $1" >&2
      return 2
      ;;
    esac
  done
  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  readlink -f "$state_dir/serial.sock"
}

vm.screenshot() {
  local dir="$PWD"
  local out_path=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    *)
      if [ -z "$out_path" ]; then
        out_path="$1"
        shift
      else
        echo "vm.screenshot: unexpected argument: $1" >&2
        return 2
      fi
      ;;
    esac
  done

  if [ -z "$out_path" ]; then
    echo "vm.screenshot: output path required" >&2
    return 2
  fi

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  local qmp_sock
  qmp_sock=$(readlink -f "$state_dir/qmp.sock")
  local abs_out
  abs_out=$(realpath -m "$out_path")
  mkdir -p "$(dirname "$abs_out")"
  _vm_qmp "$qmp_sock" "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$abs_out\",\"format\":\"png\"}}" >/dev/null
}

vm.logs() {
  local dir="$PWD"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dir)
      dir="$2"
      shift 2
      ;;
    *)
      echo "vm.logs: unknown option: $1" >&2
      return 2
      ;;
    esac
  done

  local state_dir
  state_dir=$(_vm_state_dir "$dir")
  [ -d "$state_dir" ] || return 0

  echo "=== craft-vm logs ($state_dir) ==="
  [ -f "$state_dir/qemu.cmd" ] && {
    echo "--- qemu command ---"
    cat "$state_dir/qemu.cmd"
  }
  [ -f "$state_dir/qemu.stderr" ] && [ -s "$state_dir/qemu.stderr" ] && {
    echo "--- qemu stderr ---"
    cat "$state_dir/qemu.stderr"
  }
  [ -f "$state_dir/serial.log" ] && {
    echo "--- serial log ---"
    cat "$state_dir/serial.log"
  }
  [ -f "$state_dir/record.path" ] && echo "recording: $(cat "$state_dir/record.path")"
}
