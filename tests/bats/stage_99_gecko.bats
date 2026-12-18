#!/usr/bin/env bats

load '../helpers/mock_bin'

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export REPO_ROOT
  mock_bin_setup

  TEST_TMP="$(mktemp -d)"
  export TEST_TMP
}

teardown() {
  mock_bin_teardown
  if [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]]; then
    rm -rf "$TEST_TMP"
  fi
}

# Prepare an isolated copy of stages/99-gecko + ROOTFS_DIR + stubbed on_chroot & gpg
_prepare_stage99_sandbox() {
  STAGE_COPY="$TEST_TMP/99-gecko"
  ROOTFS_DIR="$TEST_TMP/rootfs"
  CHROOT_LOG="$TEST_TMP/chroot_calls.log"
  export STAGE_COPY ROOTFS_DIR CHROOT_LOG

  cp -a "$REPO_ROOT/stages/99-gecko" "$STAGE_COPY"
  mkdir -p "$ROOTFS_DIR/etc/apt/apt.conf.d" "$ROOTFS_DIR/etc/apt/sources.list.d"
  mkdir -p "$STAGE_COPY/files/opt/gecko/tools" "$STAGE_COPY/files/etc/default"

  # Seed staged gecko files + legacy auth file to confirm removal
  echo "# agent" > "$STAGE_COPY/files/opt/gecko/agent_main.py"
  printf '#!/bin/bash\r\necho boot\r\n' > "$STAGE_COPY/files/opt/gecko/tools/bootstrap_gecko.sh"
  echo "2.4.6" > "$STAGE_COPY/files/opt/gecko/VERSION"
  echo "GECKO_ENV=staging" > "$STAGE_COPY/files/etc/default/gecko-agent"
  echo "legacy-auth" > "$ROOTFS_DIR/etc/apt/apt.conf.d/99-gecko-auth"

  # Stub on_chroot as a command on PATH so 00-run.sh records each chroot heredoc
  mock_cmd_script on_chroot <<EOF
{
  echo "=== ON_CHROOT_CALL ==="
  cat
} >> "$CHROOT_LOG"
EOF

  # Stub gpg --dearmor (00-run.sh pipes stdin -> stdout)
  mock_cmd_script gpg <<'EOF'
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then
    out="$2"
    shift 2
  else
    shift
  fi
done
if [[ -n "$out" ]]; then
  printf 'DEARMORED-GPG-KEYRING\n' > "$out"
else
  printf 'DEARMORED-GPG-KEYRING\n'
fi
EOF
}

@test "stage 99-gecko installs payload, bootstrap unit/symlink, APT config, SSH hardening, and runs 3 chroot blocks" {
  _prepare_stage99_sandbox

  run bash -c "cd '$STAGE_COPY' && ROOTFS_DIR='$ROOTFS_DIR' bash ./00-run.sh"
  [ "$status" -eq 0 ]

  # Stage marker & payload
  [ -f "$ROOTFS_DIR/etc/gecko-image-stage99.txt" ]
  [ -f "$ROOTFS_DIR/opt/gecko/agent_main.py" ]
  # Pre-staged VERSION preserved
  [ "$(cat "$ROOTFS_DIR/opt/gecko/VERSION")" = "2.4.6" ]
  # CRLF stripped & executable bit set on tools/*.sh
  ! grep -q $'\r' "$ROOTFS_DIR/opt/gecko/tools/bootstrap_gecko.sh"
  [ -x "$ROOTFS_DIR/opt/gecko/tools/bootstrap_gecko.sh" ]

  # Bootstrap launcher, systemd service, and wants link
  [ -x "$ROOTFS_DIR/usr/local/sbin/gecko-bootstrap-once" ]
  [ -f "$ROOTFS_DIR/etc/systemd/system/gecko-bootstrap.service" ]
  [ -e "$ROOTFS_DIR/etc/systemd/system/multi-user.target.wants/gecko-bootstrap.service" ]
  if [ -L "$ROOTFS_DIR/etc/systemd/system/multi-user.target.wants/gecko-bootstrap.service" ]; then
    [ "$(readlink "$ROOTFS_DIR/etc/systemd/system/multi-user.target.wants/gecko-bootstrap.service")" = "../gecko-bootstrap.service" ]
  fi

  # Environment file
  [ "$(cat "$ROOTFS_DIR/etc/default/gecko-agent")" = "GECKO_ENV=staging" ]

  # APT keyring, source list, auth.conf, and legacy 99-gecko-auth cleanup
  [ -s "$ROOTFS_DIR/usr/share/keyrings/gecko-repo.gpg" ]
  grep -q 'signed-by=/usr/share/keyrings/gecko-repo.gpg' "$ROOTFS_DIR/etc/apt/sources.list.d/gecko.list"
  [ -f "$ROOTFS_DIR/etc/apt/auth.conf.d/gecko.conf" ]
  [ ! -e "$ROOTFS_DIR/etc/apt/apt.conf.d/99-gecko-auth" ]

  # SSH hardening config
  [ -f "$ROOTFS_DIR/etc/ssh/sshd_config.d/99-gecko.conf" ]
  grep -q '^PasswordAuthentication no$' "$ROOTFS_DIR/etc/ssh/sshd_config.d/99-gecko.conf"
  grep -q '^UsePAM yes$' "$ROOTFS_DIR/etc/ssh/sshd_config.d/99-gecko.conf"

  # Exactly 3 on_chroot invocations (packages+wifi, venv pre-bake, ssh enable)
  [ "$(mock_call_count on_chroot)" -eq 3 ]
  grep -q 'systemctl enable gecko-bootstrap.service' "$CHROOT_LOG"
  grep -q 'wifi.powersave = 2' "$CHROOT_LOG"
  grep -q 'python3 -m venv /opt/gecko/.venv' "$CHROOT_LOG"
  grep -q 'systemctl enable ssh' "$CHROOT_LOG"
}

@test "stage 99-gecko writes DUMMY_TOKEN fallback when gecko.conf is absent" {
  _prepare_stage99_sandbox
  rm -f "$STAGE_COPY/files/etc/apt/auth.conf.d/gecko.conf"

  run bash -c "cd '$STAGE_COPY' && ROOTFS_DIR='$ROOTFS_DIR' bash ./00-run.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARNING: files/etc/apt/auth.conf.d/gecko.conf missing"* ]]
  grep -q 'password DUMMY_TOKEN' "$ROOTFS_DIR/etc/apt/auth.conf.d/gecko.conf"
}

# Helper to produce a sandboxed copy of gecko-bootstrap-once pointing at temp paths
_make_sandboxed_bootstrap_once() {
  BOOTSTRAP_ONCE_SCRIPT="$TEST_TMP/gecko-bootstrap-once"
  SANDBOX_ROOT="$TEST_TMP/bootroot"
  export BOOTSTRAP_ONCE_SCRIPT SANDBOX_ROOT
  mkdir -p "$SANDBOX_ROOT/var/lib" "$SANDBOX_ROOT/opt/gecko/tools" "$SANDBOX_ROOT/etc/systemd/system"

  sed \
    -e "s|/var/lib/gecko-bootstrap.done|${SANDBOX_ROOT}/var/lib/gecko-bootstrap.done|g" \
    -e "s|/opt/gecko/tools/bootstrap_gecko.sh|${SANDBOX_ROOT}/opt/gecko/tools/bootstrap_gecko.sh|g" \
    -e "s|/etc/systemd/system/gecko-bootstrap.service|${SANDBOX_ROOT}/etc/systemd/system/gecko-bootstrap.service|g" \
    "$REPO_ROOT/stages/99-gecko/files/usr/local/sbin/gecko-bootstrap-once" > "$BOOTSTRAP_ONCE_SCRIPT"
  chmod +x "$BOOTSTRAP_ONCE_SCRIPT"

  mock_cmd systemctl 0
  mock_cmd reboot 0
  mock_cmd sleep 0
}

@test "gecko-bootstrap-once exits 0 immediately when stamp file exists" {
  _make_sandboxed_bootstrap_once
  touch "$SANDBOX_ROOT/var/lib/gecko-bootstrap.done"

  run "$BOOTSTRAP_ONCE_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already completed"* ]]
  assert_cmd_not_called systemctl
  assert_cmd_not_called reboot
}

@test "gecko-bootstrap-once exits 1 when bootstrap_gecko.sh is missing" {
  _make_sandboxed_bootstrap_once

  run "$BOOTSTRAP_ONCE_SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found or not executable"* ]]
  [ ! -f "$SANDBOX_ROOT/var/lib/gecko-bootstrap.done" ]
  assert_cmd_not_called reboot
}

@test "gecko-bootstrap-once runs bootstrap, writes stamp, cleans unit, and respects GECKO_NO_REBOOT=1" {
  _make_sandboxed_bootstrap_once
  cat > "$SANDBOX_ROOT/opt/gecko/tools/bootstrap_gecko.sh" <<EOF
#!/usr/bin/env bash
echo "ran" > "$SANDBOX_ROOT/bootstrap.ran"
EOF
  chmod +x "$SANDBOX_ROOT/opt/gecko/tools/bootstrap_gecko.sh"
  touch "$SANDBOX_ROOT/etc/systemd/system/gecko-bootstrap.service"

  GECKO_NO_REBOOT=1 run "$BOOTSTRAP_ONCE_SCRIPT"
  [ "$status" -eq 0 ]
  [ -f "$SANDBOX_ROOT/bootstrap.ran" ]
  [ -f "$SANDBOX_ROOT/var/lib/gecko-bootstrap.done" ]
  [ ! -f "$SANDBOX_ROOT/etc/systemd/system/gecko-bootstrap.service" ]
  assert_cmd_called systemctl "disable gecko-bootstrap.service"
  assert_cmd_called systemctl "daemon-reload"
  assert_cmd_not_called reboot
}

@test "gecko-bootstrap-once calls reboot when GECKO_NO_REBOOT is not set" {
  _make_sandboxed_bootstrap_once
  cat > "$SANDBOX_ROOT/opt/gecko/tools/bootstrap_gecko.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$SANDBOX_ROOT/opt/gecko/tools/bootstrap_gecko.sh"

  GECKO_NO_REBOOT=0 run "$BOOTSTRAP_ONCE_SCRIPT"
  [ "$status" -eq 0 ]
  [ -f "$SANDBOX_ROOT/var/lib/gecko-bootstrap.done" ]
  assert_cmd_called systemctl "reboot"
}
