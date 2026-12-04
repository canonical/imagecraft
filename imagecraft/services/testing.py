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

"""Testing service for Imagecraft."""

from __future__ import annotations

import os
import pathlib
import shutil
import tempfile
from typing import TYPE_CHECKING

from craft_application import models, util
from craft_application.services import testing
from craft_cli import emit
from typing_extensions import override

if TYPE_CHECKING:
    from collections.abc import Iterable

_VM_HELPERS_FILENAME = "vm.sh"
_TEST_SUPPORT_DIR = pathlib.Path(__file__).resolve().parent.parent / "testing"


class ImagecraftTestingService(testing.TestingService):
    """Imagecraft specialization of the TestingService."""

    @override
    def test(
        self,
        project_path: pathlib.Path,
        pack_state: models.PackState,
        *,
        test_expressions: Iterable[str] = (),
        shell: bool = False,
        shell_after: bool = False,
        debug: bool = False,
    ) -> None:
        """Run spread tests with staged Imagecraft VM helpers."""
        with tempfile.TemporaryDirectory(
            prefix=".craft-spread-",
            dir=project_path,
        ) as temp_dir:
            temp_dir_path = pathlib.Path(temp_dir)
            emit.trace(f"Temporary spread directory: {temp_dir_path}")
            self._stage_vm_helpers(temp_dir_path)
            temp_spread_file = temp_dir_path / "spread.yaml"
            self.process_spread_yaml(temp_spread_file, pack_state)
            emit.trace(f"Temporary spread file:\n{temp_spread_file.read_text()}")
            self.run_spread(
                temp_dir_path,
                test_expressions=test_expressions,
                shell=shell,
                shell_after=shell_after,
                debug=debug,
            )

    @override
    def process_spread_yaml(
        self, dest: pathlib.Path, pack_state: models.PackState
    ) -> None:
        """Process the test config file and inject Imagecraft environment metadata."""
        super().process_spread_yaml(dest, pack_state)

        spread_data = util.safe_yaml_load(dest.read_text())
        if not isinstance(spread_data, dict):
            return
        env = spread_data.setdefault("environment", {})
        if isinstance(env, dict):
            env.update(self._build_imagecraft_environment(dest.parent, pack_state))
        dest.write_text(util.dump_yaml(spread_data))

    def _stage_vm_helpers(self, spread_dir: pathlib.Path) -> pathlib.Path:
        """Copy the VM helper script into the temporary spread directory."""
        source = _TEST_SUPPORT_DIR / _VM_HELPERS_FILENAME
        staged = spread_dir / _VM_HELPERS_FILENAME
        shutil.copyfile(source, staged)
        staged.chmod(0o755)
        return staged

    def _build_imagecraft_environment(
        self,
        spread_dir: pathlib.Path,
        pack_state: models.PackState,
    ) -> dict[str, str]:
        """Build Imagecraft-specific environment variables for spread runners."""
        project_root = pathlib.Path.cwd()
        try:
            rel_dir = spread_dir.relative_to(project_root)
            runner_helpers = (
                pathlib.PurePosixPath("$PROJECT_PATH") / rel_dir / _VM_HELPERS_FILENAME
            )
        except ValueError:
            runner_helpers = (
                pathlib.PurePosixPath("$PROJECT_PATH")
                / spread_dir.name
                / _VM_HELPERS_FILENAME
            )

        env: dict[str, str] = {
            "IMAGECRAFT_VM_HELPERS": str(runner_helpers),
            "CRAFT_ARTIFACT_FORMAT": self._resolve_artifact_format(pack_state),
        }

        if arch := self._resolve_artifact_arch():
            env["CRAFT_ARTIFACT_ARCH"] = arch

        if platform_name := self._resolve_artifact_platform():
            env["CRAFT_ARTIFACT_PLATFORM"] = platform_name

        return env

    def _resolve_artifact_arch(self) -> str | None:
        """Determine the target Debian architecture for the packed artifact."""
        build_planner = self._services.get("build_plan")
        try:
            plan = build_planner.plan()
        except Exception:  # noqa: BLE001
            plan = ()

        if len(plan) == 1:
            return str(plan[0].build_for)

        project_service = self._services.get("project")
        if getattr(project_service, "is_configured", False):
            arch = getattr(project_service, "_build_for", None)
            if arch:
                return str(arch)

        return None

    def _resolve_artifact_platform(self) -> str | None:
        """Determine the platform name for the packed artifact."""
        if env_platform := os.getenv("CRAFT_PLATFORM"):
            return env_platform

        build_planner = self._services.get("build_plan")
        try:
            plan = build_planner.plan()
        except Exception:  # noqa: BLE001
            plan = ()

        if len(plan) == 1:
            return str(plan[0].platform)

        project_service = self._services.get("project")
        if getattr(project_service, "is_configured", False):
            platform_name = getattr(project_service, "_platform", None)
            if platform_name:
                return str(platform_name)

        return None

    @staticmethod
    def _resolve_artifact_format(pack_state: models.PackState) -> str:
        """Determine the image format from the primary packed artifact."""
        artifact = pack_state.artifact
        if artifact is None:
            return "raw"
        suffix = artifact.suffix.lower()
        if suffix == ".img":
            return "raw"
        return suffix.removeprefix(".") or "raw"
