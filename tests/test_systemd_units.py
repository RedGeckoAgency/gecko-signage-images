"""Declarative validation for all systemd unit files across gecko-signage-images and gecko/."""
from __future__ import annotations

import configparser
import re
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
GECKO_DIR = REPO_ROOT / "gecko"
GECKO_SYSTEMD_DIR = GECKO_DIR / "systemd"
BOOTSTRAP_UNIT = (
    REPO_ROOT
    / "stages"
    / "99-gecko"
    / "files"
    / "etc"
    / "systemd"
    / "system"
    / "gecko-bootstrap.service"
)
INSTALL_SYSTEMD_SH = GECKO_DIR / "tools" / "install_systemd.sh"
DEBIAN_POSTINST = REPO_ROOT / "packaging" / "DEBIAN" / "postinst"

ALL_SERVICE_UNITS: list[Path] = [
    BOOTSTRAP_UNIT,
    GECKO_SYSTEMD_DIR / "gecko-agent.service",
    GECKO_SYSTEMD_DIR / "gecko-web.service",
    GECKO_SYSTEMD_DIR / "gecko-kiosk@.service",
    GECKO_SYSTEMD_DIR / "gecko-browser.service",
    GECKO_SYSTEMD_DIR / "gecko-log-uploader.service",
]

# Units that are expected to pass strict systemd verification without known pre-existing bugs.
HEALTHY_UNITS: list[Path] = [
    GECKO_SYSTEMD_DIR / "gecko-agent.service",
    GECKO_SYSTEMD_DIR / "gecko-web.service",
    GECKO_SYSTEMD_DIR / "gecko-kiosk@.service",
    GECKO_SYSTEMD_DIR / "gecko-browser.service",
]


def _parse_unit(path: Path) -> configparser.ConfigParser:
    parser = configparser.ConfigParser(interpolation=None, strict=False)
    parser.optionxform = str  # type: ignore[assignment]
    parser.read(path, encoding="utf-8")
    return parser


def _unit_id(path: Path) -> str:
    return str(path.relative_to(REPO_ROOT))


@pytest.mark.parametrize("unit_path", ALL_SERVICE_UNITS, ids=_unit_id)
def test_systemd_unit_exists_and_has_required_sections(unit_path: Path) -> None:
    assert unit_path.exists(), f"Missing systemd unit: {unit_path}"
    raw = unit_path.read_bytes()
    assert b"\r\n" not in raw, f"CRLF line endings in {unit_path}"

    unit = _parse_unit(unit_path)
    for section in ("Unit", "Service", "Install"):
        assert unit.has_section(section), f"{unit_path.name} missing [{section}]"

    assert unit.get("Unit", "Description", fallback="").strip(), f"{unit_path.name} missing Description"
    assert unit.get("Service", "ExecStart", fallback="").strip(), f"{unit_path.name} missing ExecStart"
    assert unit.get("Install", "WantedBy", fallback="").strip(), f"{unit_path.name} missing WantedBy"


@pytest.mark.parametrize(
    ("unit_name", "expected_script"),
    [
        ("gecko-agent.service", "agent_main.py"),
        ("gecko-web.service", "app.py"),
        ("gecko-browser.service", "browser_launcher.py"),
    ],
)
def test_python_service_execstart_targets_exist_in_gecko_repo(
    unit_name: str, expected_script: str
) -> None:
    unit_path = GECKO_SYSTEMD_DIR / unit_name
    unit = _parse_unit(unit_path)

    exec_start = unit.get("Service", "ExecStart")
    working_dir = unit.get("Service", "WorkingDirectory")
    assert working_dir == "/opt/gecko"
    assert f"/opt/gecko/{expected_script}" in exec_start
    assert (GECKO_DIR / expected_script).is_file(), (
        f"{unit_name} references /opt/gecko/{expected_script}, which does not exist in gecko/"
    )


def test_kiosk_template_unit_specifies_tty1_and_openbox() -> None:
    unit = _parse_unit(GECKO_SYSTEMD_DIR / "gecko-kiosk@.service")
    assert unit.get("Service", "User") == "%i"
    assert unit.get("Service", "TTYPath") == "/dev/tty1"
    assert unit.get("Service", "Environment") == "DISPLAY=:0"
    exec_start = unit.get("Service", "ExecStart")
    assert "/usr/bin/xinit" in exec_start
    assert "openbox-session" in exec_start
    assert "gecko-web.service" in unit.get("Unit", "After")


def test_install_systemd_sh_installs_every_gecko_service_unit() -> None:
    assert INSTALL_SYSTEMD_SH.is_file()
    script_text = INSTALL_SYSTEMD_SH.read_text(encoding="utf-8")

    actual_units = {p.name for p in GECKO_SYSTEMD_DIR.glob("*.service")}
    assert actual_units == {
        "gecko-agent.service",
        "gecko-browser.service",
        "gecko-kiosk@.service",
        "gecko-log-uploader.service",
        "gecko-web.service",
    }

    for unit_name in actual_units:
        assert unit_name in script_text, f"{unit_name} not referenced by gecko/tools/install_systemd.sh"

    # Legacy browser service must be explicitly disabled in favor of gecko-kiosk@.service
    assert "systemctl disable gecko-browser.service" in script_text
    assert 'systemctl enable "gecko-kiosk@${UI_USER}.service"' in script_text


def test_debian_postinst_restarts_valid_services() -> None:
    text = DEBIAN_POSTINST.read_text(encoding="utf-8")
    restarted = re.findall(r"systemctl\s+restart\s+([A-Za-z0-9@._-]+)", text)
    assert "gecko-agent" in restarted
    assert "gecko-web" in restarted

    for svc in restarted:
        svc_file = svc if svc.endswith(".service") else f"{svc}.service"
        assert (GECKO_SYSTEMD_DIR / svc_file).is_file(), (
            f"packaging/DEBIAN/postinst restarts unknown service {svc!r}"
        )


def test_bug_03_bootstrap_unit_documents_oneshot_restart_and_target_cycle() -> None:
    """Option A regression guard (BUG-03): documents pre-existing systemd incompatibilities.

    `gecko-bootstrap.service` currently combines `Type=oneshot` with `Restart=on-failure`
    (rejected by systemd 252) and orders `After=multi-user.target` while also declaring
    `WantedBy=multi-user.target` (ordering cycle). When BUG-03 is fixed, flip these assertions.
    """
    unit = _parse_unit(BOOTSTRAP_UNIT)
    assert unit.get("Service", "Type") == "oneshot"
    assert unit.get("Service", "Restart") == "on-failure"
    assert "multi-user.target" in unit.get("Unit", "After")
    assert unit.get("Install", "WantedBy") == "multi-user.target"
    assert unit.get("Service", "ExecStart") == "/usr/local/sbin/gecko-bootstrap-once"


def test_bug_04_log_uploader_unit_documents_broken_module_path() -> None:
    """Option A regression guard (BUG-04): documents broken Python module path.

    Under `WorkingDirectory=/opt/gecko`, `agent_core/` sits directly in `/opt/gecko/agent_core`,
    so `-m gecko.agent_core.log_uploader` raises ModuleNotFoundError unless changed to
    `-m agent_core.log_uploader`. When BUG-04 is fixed, update this assertion.
    """
    unit = _parse_unit(GECKO_SYSTEMD_DIR / "gecko-log-uploader.service")
    assert unit.get("Service", "WorkingDirectory") == "/opt/gecko"
    assert unit.get("Service", "ExecStart").endswith("-m gecko.agent_core.log_uploader")
    assert (GECKO_DIR / "agent_core" / "log_uploader.py").is_file()
    assert not (GECKO_DIR / "gecko").exists()


@pytest.mark.parametrize("unit_path", HEALTHY_UNITS, ids=_unit_id)
def test_systemd_analyze_verify_when_available_on_linux(unit_path: Path) -> None:
    """Run real `systemd-analyze verify` on Linux CI hosts when the tool is installed."""
    analyzer = shutil.which("systemd-analyze")
    if not analyzer:
        pytest.skip("systemd-analyze is not installed on this host")

    # Template units (`foo@.service`) require an instantiated name for systemd-analyze.
    target = str(unit_path)
    if "@" in unit_path.name:
        target = str(unit_path).replace("@.service", "@gecko.service")

    proc = subprocess.run(
        [analyzer, "verify", "--recursive-errors=no", target],
        capture_output=True,
        text=True,
        check=False,
    )
    combined = f"{proc.stdout}\n{proc.stderr}"
    # Filter out expected missing-binary warnings in minimal CI containers (e.g. /opt/gecko/.venv/bin/python)
    fatal_lines: list[str] = [
        line
        for line in combined.splitlines()
        if any(
            err in line
            for err in (
                "Failed to parse",
                "Unknown section",
                "Unknown key",
                "Service has Restart= setting other than no",
                "ordering cycle",
            )
        )
    ]
    assert not fatal_lines, f"systemd-analyze reported syntax/semantic errors:\n{combined}"


def test_all_unit_directives_have_non_empty_values() -> None:
    checked: dict[str, int] = {}
    for unit_path in ALL_SERVICE_UNITS:
        unit = _parse_unit(unit_path)
        count = 0
        for section in unit.sections():
            for key, val in unit.items(section):
                assert val.strip() != "", f"Empty directive {key} in {unit_path.name} [{section}]"
                count += 1
        checked[unit_path.name] = count
    assert len(checked) == len(ALL_SERVICE_UNITS)
