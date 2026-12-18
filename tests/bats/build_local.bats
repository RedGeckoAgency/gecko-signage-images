#!/usr/bin/env bats

load '../helpers/mock_bin'

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export REPO_ROOT
  mock_bin_setup

  TEST_TMP="$(mktemp -d)"
  export TEST_TMP

  # Source build-local.sh without executing main()
  # shellcheck source=../../scripts/build-local.sh
  source "$REPO_ROOT/scripts/build-local.sh"
}

teardown() {
  mock_bin_teardown
  if [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]]; then
    rm -rf "$TEST_TMP"
  fi
}

_run_build_one() {
  bash -euo pipefail -c 'source "$REPO_ROOT/scripts/build-local.sh"; build_one "$1" "$2"' _ "$@"
}

# Helper to build an isolated fake workspace + mock docker/git/sleep/sudo binaries
# so build_one() executes completely offline in milliseconds.
_setup_fake_build_env() {
  WORKDIR="$TEST_TMP/work"
  OUTDIR="$TEST_TMP/out"
  TEMPLATE_CONFIG_DIR="$WORKDIR/config"
  export WORKDIR OUTDIR TEMPLATE_CONFIG_DIR
  mkdir -p "$WORKDIR/stages/99-gecko/files" "$WORKDIR/gecko/tools" "$OUTDIR"

  cat > "$WORKDIR/stages/99-gecko/00-run.sh" <<'EOF'
#!/bin/bash -e
echo "[99-gecko] stub"
EOF
  chmod +x "$WORKDIR/stages/99-gecko/00-run.sh"
  echo "# agent" > "$WORKDIR/gecko/agent_main.py"
  cat > "$WORKDIR/gecko/tools/bootstrap_gecko.sh" <<'EOF'
#!/bin/bash -e
echo "bootstrap"
EOF

  # Fast no-op stubs for system commands
  mock_cmd docker 0
  mock_cmd sleep 0
  mock_cmd sudo 1
  mock_cmd dos2unix 0

  # Default git mock: supports clone, fetch, checkout, describe, rev-parse
  mock_cmd_script git <<'EOF'
if [[ "$*" == *"clone"* ]]; then
  target="${@: -1}"
  mkdir -p "$target/.git" "$target/export-image/05-finalise"
  cat > "$target/export-image/05-finalise/01-run.sh" <<'FIN'
#!/bin/bash
cp "$BMAP_FILE" "$DEPLOY_DIR/"
FIN
  cat > "$target/build-docker.sh" <<'BD'
#!/usr/bin/env bash
set -euo pipefail
attempt_file="./.attempt_count"
count=0
[[ -f "$attempt_file" ]] && count="$(cat "$attempt_file")"
count=$((count + 1))
echo "$count" > "$attempt_file"

if [[ -n "${FAKE_FAIL_UNTIL:-}" && "$count" -lt "$FAKE_FAIL_UNTIL" ]]; then
  exit 1
fi
if [[ "${FAKE_ALWAYS_FAIL:-0}" == "1" ]]; then
  exit 1
fi

mkdir -p deploy
if [[ "${FAKE_OMIT_MARKER:-0}" != "1" ]]; then
  echo "[99-gecko] Installing Gecko payload" > deploy/build.log
else
  echo "build finished without marker" > deploy/build.log
fi

if [[ "${FAKE_CREATE_ROOTFS:-1}" == "1" ]]; then
  stage_dir="stage3"
  grep -q "stage3" config || stage_dir="stage2"
  mkdir -p "work/${stage_dir}/rootfs/opt/gecko" "work/${stage_dir}/rootfs/etc/systemd/system"
  [[ "${FAKE_MISSING_AGENT:-0}" != "1" ]] && echo "# ok" > "work/${stage_dir}/rootfs/opt/gecko/agent_main.py"
  [[ "${FAKE_MISSING_UNIT:-0}" != "1" ]] && echo "[Unit]" > "work/${stage_dir}/rootfs/etc/systemd/system/gecko-bootstrap.service"
fi

if [[ "${FAKE_COLLISION:-0}" == "1" ]]; then
  echo "img-a" > "deploy/image_2025-05-13-geckos-test.img.xz"
  echo "img-b" > "deploy/image-geckos-test.img.xz"
else
  echo "fake-img-data" > "deploy/image_2025-05-13-geckos-test.img.xz"
fi
BD
  chmod +x "$target/build-docker.sh"
  exit 0
fi

if [[ "$*" == *"describe --tags --abbrev=0"* ]]; then
  echo "${FAKE_GIT_TAG:-v1.2.3}"
  exit 0
fi

if [[ "$*" == *"describe --tags --always"* ]]; then
  echo "${FAKE_CACHED_REF:-2025-05-13-raspios-bookworm-arm64}"
  exit 0
fi

if [[ "$*" == *"rev-parse --abbrev-ref HEAD"* ]]; then
  echo "${FAKE_GIT_BRANCH:-main}"
  exit 0
fi

if [[ "$*" == *"rev-parse --short HEAD"* ]]; then
  echo "abc1234"
  exit 0
fi

exit 0
EOF
}

@test "ensure_cfg appends missing keys and preserves existing keys" {
  local cfg="$TEST_TMP/cfg"
  printf 'IMG_NAME=geckos\nENABLE_SSH=1\n' > "$cfg"

  ensure_cfg "$cfg" "DEPLOY_COMPRESSION" '"xz"'

  grep -q '^IMG_NAME=geckos$' "$cfg"
  grep -q '^ENABLE_SSH=1$' "$cfg"
  grep -q '^DEPLOY_COMPRESSION="xz"$' "$cfg"
}

@test "ensure_cfg replaces existing keys including leading whitespace" {
  local cfg="$TEST_TMP/cfg"
  printf '  RELEASE="bullseye"\nKEEP=yes\n' > "$cfg"

  ensure_cfg "$cfg" "RELEASE" '"bookworm"'

  grep -q '^RELEASE="bookworm"$' "$cfg"
  grep -q '^KEEP=yes$' "$cfg"
  ! grep -q 'bullseye' "$cfg"
}

@test "ensure_cfg safely escapes backslash, ampersand, and pipe characters" {
  local cfg="$TEST_TMP/cfg"
  printf 'CUSTOM="old"\n' > "$cfg"

  ensure_cfg "$cfg" "CUSTOM" '"a&b|c\d"'

  grep -Fq 'CUSTOM="a&b|c\d"' "$cfg"
}

@test "build_one prefers private gecko/image/config and targets stage3" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF
  mkdir -p "$WORKDIR/gecko/image"
  printf 'IMG_NAME=geckos\r\nSTAGE_LIST="stage0 stage1 stage2 stage3"\r\n' > "$WORKDIR/gecko/image/config"

  run build_one "2025-05-13-raspios-bookworm-arm64" "arm64"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Using private config from gecko/image/config"* ]]
  [[ "$output" == *"Injecting Gecko payload into stage3"* ]]

  local eff="$WORKDIR/.cache/pi-gen-arm64/config"
  grep -q '^DEPLOY_COMPRESSION="xz"$' "$eff"
  grep -q '^RELEASE="bookworm"$' "$eff"
  grep -q '^IMG_NAME="geckos-2025-05-13-raspios-bookworm-arm64"$' "$eff"
  # CRLF must be stripped
  ! grep -q $'\r' "$eff"
  # Stage3 payload injected
  [ -f "$WORKDIR/.cache/pi-gen-arm64/stage3/99-gecko/files/opt/gecko/VERSION" ]
  [ "$(cat "$WORKDIR/.cache/pi-gen-arm64/stage3/99-gecko/files/opt/gecko/VERSION")" = "1.2.3" ]
  # Logs copied to OUTDIR
  [ -f "$OUTDIR/logs-arm64/build.log" ]
}

@test "build_one falls back to public config (stage2) and inline minimal config" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  run build_one "2025-05-13-raspios-bookworm-armhf" "armhf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Using public template config"* ]]
  [[ "$output" == *"Injecting Gecko payload into stage2 (Lite mode: yes)"* ]]

  # Now remove public config too -> minimal fallback heredoc includes stage3
  rm -f "$WORKDIR/config"
  CLEAN_BUILD=1 run build_one "2025-05-13-raspios-bookworm-armhf" "armhf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Creating minimal config"* ]]
  [[ "$output" == *"Injecting Gecko payload into stage3"* ]]
}

@test "build_one resolves GECKO_ENV from explicit override, staging branch, rc tag, or production default" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  # 1. Explicit override wins even on staging branch
  GECKO_ENV="production" FAKE_GIT_BRANCH="staging" run build_one "ref-1" "arm64"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORKDIR/.cache/pi-gen-arm64/stage2/99-gecko/files/etc/default/gecko-agent")" = "GECKO_ENV=production" ]

  # 2. Staging branch auto-detects staging
  GECKO_ENV="" FAKE_GIT_BRANCH="staging" FAKE_GIT_TAG="v1.0.0" run build_one "ref-1" "arm64"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORKDIR/.cache/pi-gen-arm64/stage2/99-gecko/files/etc/default/gecko-agent")" = "GECKO_ENV=staging" ]

  # 3. RC tag on main detects staging
  GECKO_ENV="" FAKE_GIT_BRANCH="main" FAKE_GIT_TAG="v1.0.0-rc1" run build_one "ref-1" "arm64"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORKDIR/.cache/pi-gen-arm64/stage2/99-gecko/files/etc/default/gecko-agent")" = "GECKO_ENV=staging" ]

  # 4. Main branch + stable tag detects production
  GECKO_ENV="" FAKE_GIT_BRANCH="main" FAKE_GIT_TAG="v1.0.0" run build_one "ref-1" "arm64"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORKDIR/.cache/pi-gen-arm64/stage2/99-gecko/files/etc/default/gecko-agent")" = "GECKO_ENV=production" ]
}

@test "build_one reuses cache on matching ref and preserves work dir across ref changes" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  # First build seeds cache
  FAKE_CACHED_REF="ref-v1" run build_one "ref-v1" "arm64"
  [ "$status" -eq 0 ]
  echo "sentinel" > "$WORKDIR/.cache/pi-gen-arm64/work/sentinel.txt"

  # Same ref -> reuses cache without re-cloning
  FAKE_CACHED_REF="ref-v1" run build_one "ref-v1" "arm64"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Reusing cached pi-gen clone (ref: ref-v1)"* ]]
  [ -f "$WORKDIR/.cache/pi-gen-arm64/work/sentinel.txt" ]

  # Different ref -> preserves work dir via work.bak
  FAKE_CACHED_REF="ref-v1" run build_one "ref-v2" "arm64"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Pi-gen ref changed (ref-v1 -> ref-v2)"* ]]
  [[ "$output" == *"Restored cached work directory for incremental rebuild"* ]]
  [ -f "$WORKDIR/.cache/pi-gen-arm64/work/sentinel.txt" ]
}

@test "build_one retries failed docker build up to MAX_RETRIES and fails after exhaustion" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  # Succeed on 2nd attempt
  MAX_RETRIES=2 FAKE_FAIL_UNTIL=2 run build_one "ref-retry" "arm64"
  [ "$status" -eq 0 ]
  [[ "$output" == *"attempt 1 failed; sleeping then retrying"* ]]
  [[ "$output" == *"build attempt 2/2"* ]]

  # Fail all attempts
  CLEAN_BUILD=1 MAX_RETRIES=2 FAKE_ALWAYS_FAIL=1 run build_one "ref-retry" "arm64"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Build failed after 2 attempts"* ]]
}

@test "build_one fails post-build verification when marker, agent_main.py, or bootstrap unit is missing" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  FAKE_OMIT_MARKER=1 run build_one "ref-check" "arm64"
  [ "$status" -eq 1 ]
  [[ "$output" == *"99-gecko stage marker was not found"* ]]

  CLEAN_BUILD=1 FAKE_MISSING_AGENT=1 run build_one "ref-check" "arm64"
  [ "$status" -eq 1 ]
  [[ "$output" == *"/opt/gecko/agent_main.py missing"* ]]

  CLEAN_BUILD=1 FAKE_MISSING_UNIT=1 run build_one "ref-check" "arm64"
  [ "$status" -eq 1 ]
  [[ "$output" == *"gecko-bootstrap.service missing"* ]]
}

@test "build_one renames image artifacts with stable tag, generates SHA256SUMS, and guards BUG-11 prerelease + collision" {
  _setup_fake_build_env
  cat > "$WORKDIR/config" <<'EOF'
IMG_NAME=geckos
STAGE_LIST="stage0 stage1 stage2"
EOF

  # Stable semver tag gets injected into renamed artifact
  GITHUB_REF_NAME="v1.2.3" run build_one "ref-tag" "arm64"
  [ "$status" -eq 0 ]
  [ -f "$OUTDIR/arm64/image-geckos-v1.2.3-test.img.xz" ]
  [ -f "$OUTDIR/arm64/SHA256SUMS" ]
  ( cd "$OUTDIR/arm64" && sha256sum -c SHA256SUMS )

  # Option A regression guard (BUG-11): prerelease tags are NOT injected by ^v[0-9]+\.[0-9]+\.[0-9]+$
  rm -rf "$OUTDIR/arm64"
  CLEAN_BUILD=1 GITHUB_REF_NAME="v1.2.3-staging.1" run build_one "ref-tag" "arm64"
  [ "$status" -eq 0 ]
  [ -f "$OUTDIR/arm64/image-geckos-test.img.xz" ]
  [ ! -f "$OUTDIR/arm64/image-geckos-v1.2.3-staging.1-test.img.xz" ]

  # Collision error fails the build
  rm -rf "$OUTDIR/arm64"
  run env CLEAN_BUILD=1 GITHUB_REF_NAME="" FAKE_COLLISION=1 \
    bash -euo pipefail -c 'source "$REPO_ROOT/scripts/build-local.sh"; build_one "$1" "$2"' _ "ref-tag" "arm64"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: rename collision"* ]]
}
