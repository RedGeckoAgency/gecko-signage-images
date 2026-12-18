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

# Build an isolated workspace copy with scripts/build-deb.sh, packaging/, and a representative gecko/
_prepare_deb_workspace() {
  DEB_WS="$TEST_TMP/ws"
  DEB_OUT="$TEST_TMP/out"
  STAGED_SNAPSHOT="$TEST_TMP/staged"
  export DEB_WS DEB_OUT STAGED_SNAPSHOT

  mkdir -p "$DEB_WS/scripts" "$DEB_WS/gecko/agent_core/__pycache__" \
    "$DEB_WS/gecko/tools" "$DEB_WS/gecko/static" "$DEB_WS/gecko/templates" \
    "$DEB_WS/gecko/systemd" "$DEB_WS/gecko/tests" "$DEB_OUT"

  cp -a "$REPO_ROOT/scripts/build-deb.sh" "$DEB_WS/scripts/build-deb.sh"
  cp -a "$REPO_ROOT/packaging" "$DEB_WS/packaging"

  # Representative agent files + junk that must be excluded
  echo "# main" > "$DEB_WS/gecko/agent_main.py"
  echo "# app" > "$DEB_WS/gecko/app.py"
  echo "flask==3.0.0" > "$DEB_WS/gecko/requirements.txt"
  echo "# core" > "$DEB_WS/gecko/agent_core/config.py"
  echo "junk" > "$DEB_WS/gecko/agent_core/__pycache__/config.cpython-311.pyc"
  echo "junk" > "$DEB_WS/gecko/stray.pyc"
  echo "# test" > "$DEB_WS/gecko/tests/test_smoke.py"
  echo "#!/bin/bash" > "$DEB_WS/gecko/tools/bootstrap_gecko.sh"
  echo "body {}" > "$DEB_WS/gecko/static/style.css"
  echo "<html></html>" > "$DEB_WS/gecko/templates/player.html"
  cp -a "$REPO_ROOT/gecko/systemd/gecko-agent.service" "$DEB_WS/gecko/systemd/gecko-agent.service"
}

@test "build-deb.sh fails when --version is omitted" {
  run bash "$REPO_ROOT/scripts/build-deb.sh" --arch arm64 --out "$TEST_TMP/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--version is required"* ]]
}

@test "build-deb.sh fails on unknown CLI flag" {
  run bash "$REPO_ROOT/scripts/build-deb.sh" --version 1.0.0 --unknown-flag
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option: --unknown-flag"* ]]
}

@test "build-deb.sh stages DEBIAN metadata, agent payload, exclusions, manifest, and .sha256" {
  _prepare_deb_workspace

  # Intercept dpkg-deb so we can inspect the exact staged tree before cleanup AND
  # delegate to real dpkg-deb if installed on Linux CI.
  local real_dpkg_deb=""
  real_dpkg_deb="$(PATH="$MOCK_ORIG_PATH" command -v dpkg-deb || true)"

  mock_cmd_script dpkg-deb <<EOF
src_dir="\${@: -2:1}"
out_deb="\${@: -1}"
cp -a "\$src_dir" "$STAGED_SNAPSHOT"
if [[ -n "$real_dpkg_deb" ]]; then
  "$real_dpkg_deb" "\$@"
else
  printf 'FAKE-DEB-ARCHIVE\n' > "\$out_deb"
fi
EOF

  run bash "$DEB_WS/scripts/build-deb.sh" --arch arm64 --version 9.8.7 --out "$DEB_OUT"
  [ "$status" -eq 0 ]

  local expected_deb="$DEB_OUT/gecko-agent_9.8.7-1_arm64.deb"
  local expected_sha="$DEB_OUT/gecko-agent_9.8.7-1_arm64.sha256"
  [ -f "$expected_deb" ]
  [ -f "$expected_sha" ]

  # Verify .sha256 checksum matches the produced .deb
  ( cd "$DEB_OUT" && sha256sum -c "gecko-agent_9.8.7-1_arm64.sha256" )

  # Verify staged DEBIAN/control substitutions
  grep -q '^Package: gecko-agent$' "$STAGED_SNAPSHOT/DEBIAN/control"
  grep -q '^Version: 9.8.7-1$' "$STAGED_SNAPSHOT/DEBIAN/control"
  grep -q '^Architecture: arm64$' "$STAGED_SNAPSHOT/DEBIAN/control"
  [ -x "$STAGED_SNAPSHOT/DEBIAN/postinst" ]
  [ -x "$STAGED_SNAPSHOT/DEBIAN/prerm" ]

  # Verify required payload files included
  [ -f "$STAGED_SNAPSHOT/opt/gecko/agent_main.py" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/app.py" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/requirements.txt" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/agent_core/config.py" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/tools/bootstrap_gecko.sh" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/static/style.css" ]
  [ -f "$STAGED_SNAPSHOT/opt/gecko/templates/player.html" ]
  [ -f "$STAGED_SNAPSHOT/etc/systemd/system/gecko-agent.service" ]
  [ "$(cat "$STAGED_SNAPSHOT/opt/gecko/VERSION")" = "9.8.7" ]
  [ -s "$STAGED_SNAPSHOT/opt/gecko/.deb-manifest" ]

  # Verify excluded artifacts were stripped
  [ ! -d "$STAGED_SNAPSHOT/opt/gecko/agent_core/__pycache__" ]
  [ ! -f "$STAGED_SNAPSHOT/opt/gecko/stray.pyc" ]
  [ ! -d "$STAGED_SNAPSHOT/opt/gecko/tests" ]

  # If real dpkg-deb ran (e.g. Linux CI), also verify package metadata directly
  if [[ -n "$real_dpkg_deb" ]]; then
    [ "$("$real_dpkg_deb" -f "$expected_deb" Package)" = "gecko-agent" ]
    [ "$("$real_dpkg_deb" -f "$expected_deb" Version)" = "9.8.7-1" ]
    [ "$("$real_dpkg_deb" -f "$expected_deb" Architecture)" = "arm64" ]
  fi
}
