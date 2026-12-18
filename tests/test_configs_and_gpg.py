"""Declarative tests for pi-gen configs, Debian control metadata, APT GPG keyring, and auth files."""
from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
ROOT_CONFIG = REPO_ROOT / "config"
PRIVATE_CONFIG = REPO_ROOT / "gecko" / "image" / "config"
CONTROL_TEMPLATE = REPO_ROOT / "packaging" / "DEBIAN" / "control.template"
GPG_KEYRING = REPO_ROOT / "stages" / "99-gecko" / "files" / "usr" / "share" / "keyrings" / "gecko-repo.gpg"
APT_AUTH_CONF = REPO_ROOT / "stages" / "99-gecko" / "files" / "etc" / "apt" / "auth.conf.d" / "gecko.conf"
STAGE_99_RUN = REPO_ROOT / "stages" / "99-gecko" / "00-run.sh"


def _parse_shell_kv(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        assert "=" in line, f"Malformed config line in {path.name}: {line!r}"
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
            val = val[1:-1]
        result[key] = val
    return result


@pytest.mark.parametrize(
    ("cfg_path", "expected_stages"),
    [
        (ROOT_CONFIG, ["stage0", "stage1", "stage2"]),
        (PRIVATE_CONFIG, ["stage0", "stage1", "stage2", "stage3"]),
    ],
    ids=["root-config", "private-gecko-image-config"],
)
def test_pigen_configs_define_required_keys_and_ordered_stages(
    cfg_path: Path, expected_stages: list[str]
) -> None:
    assert cfg_path.is_file(), f"Missing pi-gen config: {cfg_path}"
    cfg = _parse_shell_kv(cfg_path)

    assert cfg.get("IMG_NAME") == "geckos"
    assert cfg.get("RELEASE") == "bookworm"
    assert cfg.get("ENABLE_SSH") in {"0", "1"}
    assert cfg.get("DISABLE_FIRST_BOOT_USER_RENAME") == "1"
    assert cfg.get("LOCALE_DEFAULT") == "en_US.UTF-8"
    assert cfg.get("KEYBOARD_LAYOUT") == "us"
    assert cfg.get("KEYBOARD_KEYMAP") == "us"
    assert cfg.get("TIMEZONE_DEFAULT") == "America/New_York"
    assert cfg.get("COMPRESSION_LEVEL") == "6"

    stages = cfg.get("STAGE_LIST", "").split()
    assert stages == expected_stages
    # Ensure stage numbers are strictly ascending
    stage_nums = [int(s.replace("stage", "")) for s in stages]
    assert stage_nums == sorted(stage_nums)


def test_pigen_configs_document_unused_compression_key() -> None:
    """Option A documentation guard: both configs set COMPRESSION=xz while pi-gen reads DEPLOY_COMPRESSION."""
    for cfg_path in (ROOT_CONFIG, PRIVATE_CONFIG):
        cfg = _parse_shell_kv(cfg_path)
        assert cfg.get("COMPRESSION") == "xz"
        assert "DEPLOY_COMPRESSION" not in cfg

    build_local = (REPO_ROOT / "scripts" / "build-local.sh").read_text(encoding="utf-8")
    assert "DEPLOY_COMPRESSION" in build_local


def test_debian_control_template_has_valid_deb822_fields() -> None:
    assert CONTROL_TEMPLATE.is_file()
    text = CONTROL_TEMPLATE.read_text(encoding="utf-8")

    fields: dict[str, str] = {}
    current_key = ""
    for line in text.splitlines():
        if line.startswith(" ") and current_key:
            fields[current_key] += "\n" + line.strip()
        elif ":" in line:
            key, val = line.split(":", 1)
            current_key = key.strip()
            fields[current_key] = val.strip()

    assert fields.get("Package") == "gecko-agent"
    assert fields.get("Version") == "{{VERSION}}"
    assert fields.get("Architecture") in {"armhf", "arm64", "all"}
    assert "python3" in fields.get("Depends", "")
    assert "python3-venv" in fields.get("Depends", "")
    assert fields.get("Maintainer"), "Maintainer field must be non-empty"
    assert fields.get("Description"), "Description field must be non-empty"
    assert fields.get("Section") == "misc"
    assert fields.get("Priority") == "optional"


def test_gpg_keyring_contains_valid_armored_public_key_blocks() -> None:
    assert GPG_KEYRING.is_file(), "Missing APT GPG keyring file"
    text = GPG_KEYRING.read_text(encoding="utf-8")

    assert "-----BEGIN PGP PUBLIC KEY BLOCK-----" in text
    assert "-----END PGP PUBLIC KEY BLOCK-----" in text
    assert "PRIVATE KEY" not in text, "Private key material must NEVER be committed to gecko-repo.gpg!"

    begin_count = text.count("-----BEGIN PGP PUBLIC KEY BLOCK-----")
    end_count = text.count("-----END PGP PUBLIC KEY BLOCK-----")
    assert begin_count >= 1
    assert begin_count == end_count


def test_gpg_keyring_dearmors_and_contains_non_expired_keys_when_gpg_available(
    tmp_path: Path,
) -> None:
    gpg = shutil.which("gpg")
    if not gpg:
        pytest.skip("gpg binary is not installed on this host")

    # Verify dearmoring produces a non-empty binary keyring (mirrors stages/99-gecko/00-run.sh)
    out_gpg = tmp_path / "gecko-repo.gpg"
    dearmor = subprocess.run(
        [gpg, "--batch", "--yes", "--dearmor", "-o", str(out_gpg), str(GPG_KEYRING)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert dearmor.returncode == 0, f"gpg --dearmor failed: {dearmor.stderr}"
    assert out_gpg.is_file() and out_gpg.stat().st_size > 100

    # Verify key listing shows at least one non-expired RSA public key for Gecko APT Repo
    show = subprocess.run(
        [gpg, "--batch", "--show-keys", "--with-colons", str(GPG_KEYRING)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert show.returncode == 0, f"gpg --show-keys failed: {show.stderr}"

    pub_lines = [line for line in show.stdout.splitlines() if line.startswith("pub:")]
    uid_lines = [line for line in show.stdout.splitlines() if line.startswith("uid:")]
    assert pub_lines, "Expected at least one public key in gecko-repo.gpg"
    assert any("Gecko APT Repo" in line for line in uid_lines)

    # Field 2 in --with-colons output is validity/status ('e' = expired, 'r' = revoked)
    active_keys = [line for line in pub_lines if line.split(":")[1] not in {"e", "r"}]
    assert active_keys, f"All keys in gecko-repo.gpg are expired or revoked:\n{show.stdout}"


def test_ssh_hardening_config_enforces_secure_defaults() -> None:
    text = STAGE_99_RUN.read_text(encoding="utf-8")
    assert "sshd_config.d/99-gecko.conf" in text
    assert "PasswordAuthentication no" in text
    assert "KbdInteractiveAuthentication no" in text
    assert "ChallengeResponseAuthentication no" in text
    assert "UsePAM yes" in text


def test_sec_01_apt_auth_conf_format_without_exposing_secret() -> None:
    """Option A security audit guard (SEC-01).

    Validates APT auth.conf syntax (`machine ... login ... password ...`) without ever
    logging or printing the credential value. Notes that a non-placeholder file is currently
    committed in the public repo (tracked in security_and_bugs_audit.local.md as SEC-01).
    """
    assert APT_AUTH_CONF.is_file()
    text = APT_AUTH_CONF.read_text(encoding="utf-8").strip()
    assert re.search(r"\bmachine\s+\S+", text), "APT auth.conf missing machine directive"
    assert re.search(r"\blogin\s+\S+", text), "APT auth.conf missing login directive"
    assert re.search(r"\bpassword\s+\S+", text), "APT auth.conf missing password directive"
