# Copyright 2025 Canonical Ltd.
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

import multiprocessing
import re
import subprocess
from pathlib import Path
from unittest.mock import ANY, call

import pytest
from craft_cli.pytest_plugin import raises_craft_error
from imagecraft import errors
from imagecraft.pack.chroot import Chroot, Mount, _runner, build_prime_chroot


def target_func(content: str) -> str:
    Path("foo.txt").write_text(content)
    return "1337"


@pytest.mark.usefixtures("new_dir")
class TestChroot:
    """Fork process and execute in chroot."""

    def test_chroot(self, mocker, new_dir, mock_chroot):
        mock_mount = mocker.patch("imagecraft.pack.chroot.os_utils.mount")
        mock_umount = mocker.patch("imagecraft.pack.chroot.os_utils.umount")

        spy_process = mocker.spy(multiprocessing, "Process")
        new_root = Path(new_dir, "dir1")

        new_root.mkdir()
        for subdir in ["etc", "proc", "sys", "dev"]:
            Path(new_root, subdir).mkdir()

        mounts: list[Mount] = [
            Mount(fstype="proc", src="proc-build", relative_mountpoint="proc"),
        ]

        chroot = Chroot(path=new_root, mounts=mounts)

        chroot.execute(
            target=target_func,
            content="content",
        )

        assert (new_root / Path("foo.txt")).read_text() == "content"
        assert spy_process.mock_calls == [
            call(
                target=_runner,
                args=(new_root, ANY, target_func, (), {"content": "content"}),
            )
        ]
        assert mock_mount.mock_calls == [
            call("proc-build", new_root / "proc", "-tproc"),
            call(new_root / "proc", None, "--make-rprivate"),
        ]
        assert mock_umount.mock_calls == [
            call(f"{new_root}/proc", "--recursive"),
        ]

    def test_chroot_missing_mountpoint(self, mocker, new_dir, mock_chroot):
        mock_mount = mocker.patch("imagecraft.pack.chroot.os_utils.mount")
        mock_umount = mocker.patch("imagecraft.pack.chroot.os_utils.umount")

        mock_process = mocker.patch("imagecraft.pack.chroot.multiprocessing.Process")
        new_root = Path(new_dir, "dir1")

        new_root.mkdir()
        Path(new_root, "existent").mkdir()

        mounts: list[Mount] = [
            Mount(fstype="sys", src="sys-build", relative_mountpoint="existent"),
            Mount(fstype="proc", src="proc-build", relative_mountpoint="inexistent"),
        ]

        chroot = Chroot(path=new_root, mounts=mounts)

        with raises_craft_error(
            errors.ChrootMountError,
            match="^"
            + re.escape(
                f"Failed to mount on {new_dir}/dir1/inexistent: mountpoint does not exist."
            )
            + "$",
        ):
            chroot.execute(
                target=target_func,
                content="content",
            )

        assert mock_process.mock_calls == [
            call(
                target=_runner,
                args=(new_root, ANY, target_func, (), {"content": "content"}),
            )
        ]
        mock_process.start.assert_not_called()

        assert mock_mount.mock_calls == [
            call("sys-build", new_root / "existent", "-tsys"),
            call(new_root / "existent", None, "--make-rprivate"),
        ]
        assert mock_umount.mock_calls == [
            call(f"{new_root}/existent", "--recursive"),
        ]

    def test_chroot_cleanup_exception(self, mocker, new_dir, mock_chroot):
        mock_mount = mocker.patch("imagecraft.pack.chroot.os_utils.mount")
        mock_umount = mocker.patch(
            "imagecraft.pack.chroot.os_utils.umount",
            side_effect=subprocess.CalledProcessError(
                cmd=["some", "command"], returncode=42, stderr="unable to umount"
            ),
        )

        mock_process = mocker.patch("imagecraft.pack.chroot.multiprocessing.Process")
        new_root = Path(new_dir, "dir1")

        new_root.mkdir()
        Path(new_root, "existent").mkdir()
        Path(new_root, "existent2").mkdir()

        mounts: list[Mount] = [
            Mount(fstype="sys", src="sys-build", relative_mountpoint="existent"),
            Mount(fstype="sys", src="test-build", relative_mountpoint="existent2"),
            Mount(fstype="proc", src="proc-build", relative_mountpoint="inexistent"),
        ]

        chroot = Chroot(path=new_root, mounts=mounts)

        # Both valid mount points fail to unmount, so both attempts are reported.
        umount_failure = (
            "Command '['some', 'command']' returned non-zero exit status 42. "
            "(unable to umount)"
        )
        with raises_craft_error(
            errors.ChrootExecutionError,
            match=r"^Failed to clean chroot$",
            details="^" + re.escape(f"{umount_failure}\n{umount_failure}") + "$",
        ):
            chroot.execute(
                target=target_func,
                content="content",
            )

        assert mock_process.mock_calls == [
            call(
                target=_runner,
                args=(new_root, ANY, target_func, (), {"content": "content"}),
            )
        ]
        mock_process.start.assert_not_called()

        assert mock_mount.mock_calls == [
            call("sys-build", new_root / "existent", "-tsys"),
            call("test-build", new_root / "existent2", "-tsys"),
            call(new_root / "existent2", None, "--make-rprivate"),
            call(new_root / "existent", None, "--make-rprivate"),
        ]
        assert mock_umount.mock_calls == [
            call(f"{new_root}/existent2", "--recursive"),
            call(f"{new_root}/existent", "--recursive"),
        ]

    def test_chroot_cleanup_removes_only_created_paths(self, new_dir):
        new_root = Path(new_dir)
        existing_path = new_root / "existing"
        created_path = new_root / "created"
        existing_path.touch()
        created_path.touch()

        chroot = Chroot(
            path=new_root,
            mounts=[],
            created_paths=[created_path],
        )

        chroot._cleanup()

        assert existing_path.exists()
        assert not created_path.exists()


class TestBuildPrimeChroot:
    def test_tracks_only_missing_bind_targets(self, tmp_path):
        root_dir = tmp_path / "root"
        (root_dir / "dev").mkdir(parents=True)
        (root_dir / "dev" / "null").touch()

        chroot = build_prime_chroot(root_dir)

        assert chroot.created_paths == [
            root_dir / "dev" / "zero",
            root_dir / "dev" / "urandom",
        ]

    def test_mounts_extra_partition_mounts_in_depth_order(self, tmp_path):
        root_dir = tmp_path / "root"
        usr_dir = tmp_path / "usr"
        usr_local_dir = tmp_path / "usr_local"
        usr_dir.mkdir()
        usr_local_dir.mkdir()

        chroot = build_prime_chroot(
            root_dir,
            extra_partition_mounts=[
                ("/usr/local", usr_local_dir),
                ("/usr", usr_dir),
            ],
        )

        mount_points = [m._relative_mountpoint for m in chroot.mounts]
        assert "/usr" in mount_points
        assert "/usr/local" in mount_points
        assert mount_points.index("/usr") < mount_points.index("/usr/local")


@pytest.fixture
def relative_path():
    return "relative"


@pytest.fixture
def mount_call_test1(request, new_dir, relative_path):
    return (
        Mount(
            fstype=None,
            src="/test",
            relative_mountpoint=request.getfixturevalue("relative_path"),
        ),
        call(
            "/test",
            request.getfixturevalue("new_dir")
            / request.getfixturevalue("relative_path"),
        ),
    )


@pytest.fixture
def mount_call_test2(request, new_dir, relative_path):
    return (
        Mount(
            fstype="proc",
            src="/test",
            relative_mountpoint=request.getfixturevalue("relative_path"),
        ),
        call(
            "/test",
            request.getfixturevalue("new_dir")
            / request.getfixturevalue("relative_path"),
            "-tproc",
        ),
    )


@pytest.fixture
def mount_call_test3(request, new_dir, relative_path):
    return (
        Mount(
            fstype="devpts",
            src="devpts-build",
            relative_mountpoint=request.getfixturevalue("relative_path"),
            options=["-o", "nodev,nosuid"],
        ),
        call(
            "devpts-build",
            request.getfixturevalue("new_dir")
            / request.getfixturevalue("relative_path"),
            "-o",
            "nodev,nosuid",
            "-tdevpts",
        ),
    )


@pytest.mark.usefixtures("new_dir")
class TestMount:
    """Handle a mounting/umounting of a directory."""

    @pytest.mark.parametrize(
        ("mount_call"),
        [
            "mount_call_test1",
            "mount_call_test2",
            "mount_call_test3",
        ],
    )
    def test_mount(self, mocker, request, new_dir, relative_path, mount_call):
        (new_dir / relative_path).mkdir()
        mock_mount = mocker.patch("imagecraft.pack.chroot.os_utils.mount")
        mount, received_call = request.getfixturevalue(mount_call)
        mount.mount(base_path=new_dir)
        assert mock_mount.mock_calls == [received_call]

    def test_mount_missing_dir(self, mocker, new_dir):
        mocker.patch("imagecraft.pack.chroot.os_utils.mount")

        mount = Mount(fstype=None, src="source", relative_mountpoint="/destination")

        with raises_craft_error(
            errors.ChrootMountError,
            match="^"
            + re.escape(
                f"Failed to mount on {new_dir}/inexistent/destination: mountpoint does not exist."
            )
            + "$",
        ):
            mount.mount(base_path=new_dir / "inexistent")
