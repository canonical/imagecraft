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

"""Unit tests for the ImagecraftTestingService."""

from __future__ import annotations

import pathlib
from typing import cast

import pytest
from craft_application import models, util
from imagecraft.services.testing import ImagecraftTestingService


def _write_test_yaml(project_dir: pathlib.Path) -> None:
    (project_dir / "imagecraft-test.yaml").write_text(
        """\
backends:
  craft:
    type: craft
    systems:
      - ubuntu-24.04
suites:
  spread/general/:
    summary: test suite
"""
    )


def test_testing_service_process_spread_yaml_stages_env(
    default_factory,
    default_project_file: pathlib.Path,
    mocker,
    tmp_path: pathlib.Path,
):
    project_dir = default_project_file.parent
    _write_test_yaml(project_dir)

    testing_service = cast(ImagecraftTestingService, default_factory.get("testing"))
    pack_state = models.PackState.unmarshal(
        {"artifacts": [{"name": None, "path": "pc.img"}]}
    )

    spread_dir = project_dir / ".craft-spread-1234"
    spread_dir.mkdir()
    dest = spread_dir / "spread.yaml"

    mocker.patch.object(
        testing_service,
        "_resolve_test_config_path",
        return_value=project_dir / "imagecraft-test.yaml",
    )
    mocker.patch("os.getcwd", return_value=str(project_dir))
    mocker.patch.object(pathlib.Path, "cwd", return_value=project_dir)

    testing_service.process_spread_yaml(dest, pack_state)

    data = util.safe_yaml_load(dest.read_text())
    env = data["environment"]
    assert env["CRAFT_ARTIFACT"] == "$PROJECT_PATH/pc.img"
    assert env["IMAGECRAFT_VM_HELPERS"] == "$PROJECT_PATH/.craft-spread-1234/vm.sh"
    assert env["CRAFT_ARTIFACT_FORMAT"] == "raw"
    assert env["CRAFT_ARTIFACT_ARCH"] == "amd64"
    assert env["CRAFT_ARTIFACT_PLATFORM"] == "amd64"


def test_testing_service_test_stages_vm_helpers(
    default_factory,
    default_project_file: pathlib.Path,
    mocker,
):
    project_dir = default_project_file.parent
    _write_test_yaml(project_dir)

    testing_service = cast(ImagecraftTestingService, default_factory.get("testing"))
    pack_state = models.PackState.unmarshal(
        {"artifacts": [{"name": None, "path": "pc.img"}]}
    )

    staged_files: list[tuple[pathlib.Path, bool]] = []

    def fake_run_spread(spread_dir: pathlib.Path, **kwargs):
        vm_sh = spread_dir / "vm.sh"
        staged_files.append((vm_sh, vm_sh.is_file()))

    mocker.patch.object(testing_service, "run_spread", side_effect=fake_run_spread)
    mocker.patch.object(pathlib.Path, "cwd", return_value=project_dir)

    testing_service.test(project_dir, pack_state=pack_state)

    assert len(staged_files) == 1
    assert staged_files[0][0].name == "vm.sh"
    assert staged_files[0][1] is True


@pytest.mark.parametrize(
    ("artifact_name", "expected_format"),
    [
        ("pc.img", "raw"),
        ("pc.qcow2", "qcow2"),
        ("pc", "raw"),
    ],
)
def test_resolve_artifact_format(artifact_name: str, expected_format: str):
    pack_state = models.PackState.unmarshal(
        {"artifacts": [{"name": None, "path": artifact_name}]}
    )
    assert (
        ImagecraftTestingService._resolve_artifact_format(pack_state) == expected_format
    )
