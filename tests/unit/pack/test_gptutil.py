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

from subprocess import CompletedProcess

import pytest
from craft_cli.errors import CraftError
from craft_cli.pytest_plugin import raises_craft_error
from imagecraft.models import GPTVolume
from imagecraft.pack import diskutil, gptutil


@pytest.fixture
def volume():
    return GPTVolume.unmarshal(
        {
            "schema": "gpt",
            "structure": [
                {
                    "name": "efi",
                    "role": "system-boot",
                    "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
                    "filesystem": "vfat",
                    "size": "6G",
                    "filesystem-label": "",
                },
                {
                    "name": "boot",
                    "role": "system-boot",
                    "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
                    "filesystem": "fat16",
                    "size": "20M",
                },
                {
                    "name": "rootfs",
                    "role": "system-data",
                    "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
                    "id": "6fa819a0-a35a-487a-82d4-a86d1a46b2bb",
                    "filesystem": "ext4",
                    "size": "0",
                    "filesystem-label": "writable",
                },
            ],
        }
    )


@pytest.mark.parametrize(
    ("header", "partitions", "expected"),
    [
        pytest.param(
            {
                "label": "gpt",
                "unit": "sectors",
                "sector-size": "512",
            },
            [
                {
                    "name": "efi",
                    "size": 524288,
                    "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
                    "bootable": None,
                },
                {
                    "name": "rootfs",
                    "size": 2097152,
                    "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
                    "uuid": "6fa819a0-a35a-487a-82d4-a86d1a46b2bb",
                },
            ],
            [
                "label: gpt",
                "unit: sectors",
                "sector-size: 512",
                "name=efi, size=524288, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, bootable",
                "name=rootfs, size=2097152, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=6fa819a0-a35a-487a-82d4-a86d1a46b2bb",
                "write",
            ],
            id="simple",
        ),
        pytest.param(
            {
                "label": "gpt",
                "unit": "sectors",
                "sector-size": "512",
            },
            [
                {
                    "name": "efi",
                    "size": 524288,
                    "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
                    "bootable": None,
                    "number": 13,
                },
                {
                    "name": "rootfs",
                    "size": 2097152,
                    "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
                    "uuid": "6fa819a0-a35a-487a-82d4-a86d1a46b2bb",
                    "number": 3,
                },
            ],
            [
                "label: gpt",
                "unit: sectors",
                "sector-size: 512",
                "13 : name=efi, size=524288, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, bootable",
                "3 : name=rootfs, size=2097152, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=6fa819a0-a35a-487a-82d4-a86d1a46b2bb",
                "write",
            ],
            id="non-sequential-partitions",
        ),
    ],
)
def test_create_sfdisk_lines(header, partitions, expected):
    actual = gptutil._create_sfdisk_lines(header, partitions)
    assert actual == expected


def test_create_gpt_layout_unsupported_sector_size(tmp_path, volume):
    with raises_craft_error(CraftError, match=r"^Unsupported disk sector size: 1024$"):
        gptutil._create_gpt_layout(
            imagepath=tmp_path,
            sector_size=1024,
            layout=volume,
        )


def test_create_empty_gpt_image(mocker, volume, tmp_path):
    imagepath = tmp_path / "image.img"
    create_gpt_layout = mocker.patch(
        "imagecraft.pack.gptutil._create_gpt_layout", autospec=True
    )
    create_zero_image = mocker.patch(
        "imagecraft.pack.diskutil.create_zero_image", autospec=True
    )

    gptutil.create_empty_gpt_image(imagepath, 512, volume)

    create_gpt_layout.assert_called_with(
        imagepath=imagepath,
        sector_size=512,
        layout=volume,
    )
    bytesize = 2048 * 512 + 34 * 512 + 6 * 1024**3 + 20 * 1024**2
    # partition reserved size +
    # partition table size +
    # partition 1 size +
    # partition 2 size
    create_zero_image.assert_called_with(
        imagepath=imagepath,
        disk_size=diskutil.DiskSize(bytesize=bytesize, sector_size=512),
    )


def test_get_partition_sector_offset(mocker, tmp_path):
    fake_result = CompletedProcess(
        args=[],
        returncode=0,
        stdout="""
{
   "partitiontable": {
      "label": "gpt",
      "id": "F6A132C0-C3D2-4B91-AAB1-02219B9C01BE",
      "device": "example/packt/pc.img",
      "unit": "sectors",
      "firstlba": 2048,
      "lastlba": 13111262,
      "sectorsize": 512,
      "partitions": [
         {
            "node": "example/packt/pc.img1",
            "start": 2048,
            "size": 524288,
            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
            "uuid": "62D4F0BD-753E-46D0-A74A-38A843AC6105",
            "name": "efi"
         },{
            "node": "example/packt/pc.img2",
            "start": 526336,
            "size": 12582912,
            "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
            "uuid": "56788A40-9BAC-410D-863F-97A66797AD49",
            "name": "rootfs"
         }
      ]
   }
}
        """,
    )
    mocker.patch(
        "imagecraft.pack.gptutil.subprocess.run",
        autospec=True,
        side_effect=[fake_result],
    )

    assert gptutil.get_partition_sector_offset(tmp_path, "rootfs") == 526336


_TWO_PARTITION_SFDISK_JSON = """
{
   "partitiontable": {
      "label": "gpt",
      "device": "example/packt/pc.img",
      "unit": "sectors",
      "sectorsize": 512,
      "partitions": [
         {
            "node": "example/packt/pc.img1",
            "start": 2048,
            "size": 524288,
            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
            "name": "efi"
         },{
            "node": "example/packt/pc.img2",
            "start": 526336,
            "size": 12582912,
            "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
            "name": "rootfs"
         }
      ]
   }
}
"""


@pytest.fixture
def fake_sfdisk(mocker):
    """Patch sfdisk to report a two-partition (efi, rootfs) GPT layout."""
    return mocker.patch(
        "imagecraft.pack.gptutil.subprocess.run",
        autospec=True,
        side_effect=[
            CompletedProcess(args=[], returncode=0, stdout=_TWO_PARTITION_SFDISK_JSON)
        ],
    )


@pytest.mark.usefixtures("fake_sfdisk")
@pytest.mark.parametrize(
    ("partname", "expected"), [("efi", 524288), ("rootfs", 12582912)]
)
def test_get_partition_size_sectors(tmp_path, partname, expected):
    assert gptutil.get_partition_size_sectors(tmp_path, partname) == expected


@pytest.mark.usefixtures("fake_sfdisk")
def test_get_partition_size_sectors_unknown_name(tmp_path):
    with raises_craft_error(CraftError, match="No partition named nope"):
        gptutil.get_partition_size_sectors(tmp_path, "nope")


@pytest.mark.usefixtures("fake_sfdisk")
@pytest.mark.parametrize(("partnum", "expected"), [(1, 2048), (2, 526336)])
def test_get_partition_sector_offset_by_number(tmp_path, partnum, expected):
    assert gptutil.get_partition_sector_offset_by_number(tmp_path, partnum) == expected


@pytest.mark.usefixtures("fake_sfdisk")
@pytest.mark.parametrize(("partnum", "expected"), [(1, 524288), (2, 12582912)])
def test_get_partition_size_sectors_by_number(tmp_path, partnum, expected):
    assert gptutil.get_partition_size_sectors_by_number(tmp_path, partnum) == expected


@pytest.mark.usefixtures("fake_sfdisk")
@pytest.mark.parametrize("partnum", [0, 3, -1])
def test_get_partition_info_by_number_out_of_range(tmp_path, partnum):
    """Partition numbers are 1-based, so 0 and len+1 are both out of range."""
    with raises_craft_error(CraftError, match=f"No partition number {partnum}"):
        gptutil.get_partition_sector_offset_by_number(tmp_path, partnum)


_EMPTY_SFDISK_JSON = """
{
   "partitiontable": {
      "label": "dos",
      "device": "example/packt/pc.img",
      "unit": "sectors",
      "sectorsize": 512
   }
}
"""


@pytest.fixture
def fake_sfdisk_empty(mocker):
    """Patch sfdisk to report a partition table with no partitions at all."""
    return mocker.patch(
        "imagecraft.pack.gptutil.subprocess.run",
        autospec=True,
        side_effect=[
            CompletedProcess(args=[], returncode=0, stdout=_EMPTY_SFDISK_JSON)
        ],
    )


@pytest.mark.usefixtures("fake_sfdisk_empty")
def test_get_partition_size_sectors_empty_table(tmp_path):
    with raises_craft_error(CraftError, match="No partition named rootfs"):
        gptutil.get_partition_size_sectors(tmp_path, "rootfs")


@pytest.mark.usefixtures("fake_sfdisk_empty")
def test_get_partition_size_sectors_by_number_empty_table(tmp_path):
    with raises_craft_error(CraftError, match="No partition number 1"):
        gptutil.get_partition_size_sectors_by_number(tmp_path, 1)


_SPARSE_SFDISK_JSON = """
{
   "partitiontable": {
      "label": "gpt",
      "device": "example/packt/pc.img",
      "unit": "sectors",
      "sectorsize": 512,
      "partitions": [
         {
            "node": "example/packt/pc.img2",
            "start": 2048,
            "size": 524288,
            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
            "name": "efi"
         },{
            "node": "example/packt/pc.img5",
            "start": 526336,
            "size": 12582912,
            "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
            "name": "rootfs"
         }
      ]
   }
}
"""


@pytest.fixture
def fake_sfdisk_sparse(mocker):
    """Patch sfdisk to report a table numbered 2 and 5, with 1, 3 and 4 unused."""
    return mocker.patch(
        "imagecraft.pack.gptutil.subprocess.run",
        autospec=True,
        side_effect=[
            CompletedProcess(args=[], returncode=0, stdout=_SPARSE_SFDISK_JSON)
        ],
    )


@pytest.mark.usefixtures("fake_sfdisk_sparse")
@pytest.mark.parametrize(("partnum", "expected"), [(2, 2048), (5, 526336)])
def test_get_partition_sector_offset_by_number_sparse(tmp_path, partnum, expected):
    """sfdisk omits unused slots, so numbers can't be treated as list positions."""
    assert gptutil.get_partition_sector_offset_by_number(tmp_path, partnum) == expected


@pytest.mark.usefixtures("fake_sfdisk_sparse")
@pytest.mark.parametrize("partnum", [1, 3, 4])
def test_get_partition_info_by_number_sparse_unused(tmp_path, partnum):
    with raises_craft_error(CraftError, match=f"No partition number {partnum}"):
        gptutil.get_partition_size_sectors_by_number(tmp_path, partnum)


def test_verify_partition_tables(mocker, tmp_path):
    fake_result = CompletedProcess(
        args=[],
        returncode=0,
        stdout="",
        stderr="The backup GPT table is corrupt, but the primary appears OK, so that will be used.",
    )
    mocker.patch(
        "imagecraft.pack.gptutil.subprocess.run",
        autospec=True,
        side_effect=[fake_result],
    )
    with raises_craft_error(
        CraftError,
        match=r"^There may be a problem with the partition table of the generated disk image\.$",
        details=(
            r"^The backup GPT table is corrupt, but the primary appears OK, "
            r"so that will be used\.$"
        ),
    ):
        gptutil.verify_partition_tables(tmp_path)


_SECTOR = gptutil.SECTOR_SIZE_512

# Implicitly numbered, matching _TWO_PART_SFDISK_JSON (slots 1 and 2).
_TWO_PART_GPT = {
    "schema": "gpt",
    "structure": [
        {
            "name": "efi",
            "role": "system-boot",
            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
            "filesystem": "vfat",
            "size": "256M",
        },
        {
            "name": "rootfs",
            "role": "system-data",
            "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
            "filesystem": "ext4",
            "size": "6G",
        },
    ],
}

# Explicitly numbered, matching _SPARSE_SFDISK_JSON (slots 2 and 5).
_SPARSE_NUMBERED_GPT = {
    "schema": "gpt",
    "structure": [
        {
            "name": "efi",
            "role": "system-boot",
            "type": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
            "filesystem": "vfat",
            "size": "256M",
            "number": 2,
        },
        {
            "name": "rootfs",
            "role": "system-data",
            "type": "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
            "filesystem": "ext4",
            "size": "6G",
            "number": 5,
        },
    ],
}


@pytest.mark.parametrize(
    ("fixture_name", "raw_layout"),
    [
        pytest.param("fake_sfdisk", _TWO_PART_GPT, id="implicit_numbers"),
        pytest.param("fake_sfdisk_sparse", _SPARSE_NUMBERED_GPT, id="explicit_numbers"),
    ],
)
def test_get_partition_slices_gpt(request, tmp_path, fixture_name, raw_layout):
    """Slices are reported in bytes, converted from sfdisk's sector units."""
    request.getfixturevalue(fixture_name)
    layout = GPTVolume.unmarshal(raw_layout)
    assert gptutil.get_partition_slices(tmp_path, layout) == {
        "efi": (2048 * _SECTOR, 524288 * _SECTOR),
        "rootfs": (526336 * _SECTOR, 12582912 * _SECTOR),
    }


@pytest.mark.parametrize("fixture_name", ["fake_sfdisk_sparse", "fake_sfdisk_empty"])
def test_get_partition_slices_unnumbered_partition_absent(
    request, tmp_path, fixture_name
):
    """A partition slot not present in the table raises CraftError."""
    request.getfixturevalue(fixture_name)
    layout = GPTVolume.unmarshal(_TWO_PART_GPT)
    with raises_craft_error(CraftError, match="No partition number 1 in"):
        gptutil.get_partition_slices(tmp_path, layout)
