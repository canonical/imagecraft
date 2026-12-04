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
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.

"""Integration tests for imagecraft/testing/vm.sh with real QEMU."""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess

import pytest


def _has_tools(*names: str) -> bool:
    return all(shutil.which(n) is not None for n in names)


@pytest.mark.skipif(
    not _has_tools("qemu-system-x86_64", "qemu-img", "python3"),
    reason="QEMU tools not available",
)
def test_vm_helpers_qmp_screenshot_record_poweroff_and_reuse(tmp_path: pathlib.Path):
    vm_sh = (
        pathlib.Path(__file__).resolve().parents[2] / "imagecraft" / "testing" / "vm.sh"
    )
    img = tmp_path / "disk.img"
    subprocess.check_call(["qemu-img", "create", "-f", "raw", str(img), "16M"])

    work = tmp_path / "task"
    work.mkdir()
    shot = work / "shot.png"
    rec = work / "boot.mp4"
    has_ffmpeg = shutil.which("ffmpeg") is not None
    rec_flag = f'--record "{rec}" --record-fps 5' if has_ffmpeg else ""

    script = f"""
set -euo pipefail
. "{vm_sh}"
cd "{work}"
export CRAFT_ARTIFACT="{img}"
export CRAFT_ARTIFACT_ARCH="amd64"
export CRAFT_ARTIFACT_FORMAT="raw"

vm.start --firmware bios --memory 128M --cpus 1 {rec_flag}
test -d .craft-vm
test -f .craft-vm/qemu.pid
vm.screenshot "{shot}"
test -s "{shot}"

# Verify --replace guard fails while running
if vm.start --firmware bios --memory 128M --cpus 1 2>/dev/null; then
  echo "expected vm.start to fail when already running" >&2
  exit 1
fi

vm.poweroff --hard
test -d .craft-vm
test ! -f .craft-vm/qemu.pid

# Restart reuses stopped .craft-vm/ by default
vm.start --firmware bios --memory 128M --cpus 1
logs_out=$(vm.logs)
grep -q "craft-vm logs" <<< "$logs_out"
vm.purge --force
test ! -d .craft-vm
# Idempotent second purge
vm.purge
"""
    subprocess.run(
        ["bash", "-c", script],
        check=True,
        env={**os.environ, "HOME": str(tmp_path)},
    )
    assert shot.is_file()
    assert shot.stat().st_size > 0
    if has_ffmpeg:
        assert rec.is_file()
        assert rec.stat().st_size > 0
