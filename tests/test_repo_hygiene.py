"""Repository hygiene and shell script baseline checks for gecko-signage-images."""
from __future__ import annotations

from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent

ROOT_SHELL_SCRIPTS = [
    REPO_ROOT / "scripts" / "build-local.sh",
    REPO_ROOT / "scripts" / "build-deb.sh",
    REPO_ROOT / "stages" / "99-gecko" / "00-run.sh",
    REPO_ROOT / "stages" / "99-gecko" / "files" / "usr" / "local" / "sbin" / "gecko-bootstrap-once",
    REPO_ROOT / "packaging" / "DEBIAN" / "postinst",
    REPO_ROOT / "packaging" / "DEBIAN" / "prerm",
    REPO_ROOT / "tests" / "helpers" / "mock_bin.bash",
]

ROOT_TEXT_CONFIGS = [
    REPO_ROOT / "config",
    REPO_ROOT / ".gitattributes",
    REPO_ROOT / ".gitignore",
    REPO_ROOT / ".gitmodules",
    REPO_ROOT / ".shellcheckrc",
    REPO_ROOT / "stages" / "EXPORT_IMAGE",
    REPO_ROOT / "packaging" / "DEBIAN" / "control.template",
    REPO_ROOT / "stages" / "99-gecko" / "files" / "etc" / "systemd" / "system" / "gecko-bootstrap.service",
    REPO_ROOT / ".github" / "workflows" / "build.yml",
    REPO_ROOT / ".github" / "workflows" / "ci.yml",
    REPO_ROOT / ".github" / "workflows" / "publish-deb.yml",
]


@pytest.mark.parametrize("path", ROOT_SHELL_SCRIPTS, ids=lambda p: str(p.relative_to(REPO_ROOT)))
def test_root_shell_scripts_use_lf_and_valid_shebang(path: Path) -> None:
    assert path.exists(), f"Missing expected script: {path}"
    raw = path.read_bytes()
    assert b"\r\n" not in raw, f"CRLF line endings found in {path.relative_to(REPO_ROOT)}"
    first_line = raw.splitlines()[0].decode("utf-8")
    assert first_line.startswith("#!/"), f"Missing shebang in {path.relative_to(REPO_ROOT)}: {first_line!r}"


@pytest.mark.parametrize("path", ROOT_TEXT_CONFIGS, ids=lambda p: str(p.relative_to(REPO_ROOT)))
def test_root_configs_and_workflows_use_lf_utf8(path: Path) -> None:
    assert path.exists(), f"Missing expected config/workflow: {path}"
    raw = path.read_bytes()
    assert b"\r\n" not in raw, f"CRLF line endings found in {path.relative_to(REPO_ROOT)}"
    raw.decode("utf-8")


def test_workflow_yaml_files_have_no_tab_indentation() -> None:
    workflows_dir = REPO_ROOT / ".github" / "workflows"
    yml_files = sorted(workflows_dir.glob("*.yml"))
    assert yml_files, "Expected at least one workflow file"
    for wf in yml_files:
        text = wf.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), start=1):
            assert not line.startswith("\t"), f"Tab indentation in {wf.name}:{lineno}"


def test_no_stray_ds_store_files_in_gecko_static() -> None:
    ds_store = REPO_ROOT / "gecko" / "static" / ".DS_Store"
    assert not ds_store.exists(), "Stray .DS_Store should not exist in gecko/static/"
