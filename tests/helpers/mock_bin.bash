#!/usr/bin/env bash
# Reusable mock binary helper for bats-core tests in gecko-signage-images.
#
# Usage in a .bats test:
#   load '../helpers/mock_bin'
#   setup() { mock_bin_setup; }
#   teardown() { mock_bin_teardown; }

mock_bin_setup() {
  MOCK_BIN_ROOT="$(mktemp -d)"
  export MOCK_BIN_ROOT
  export MOCK_BIN="$MOCK_BIN_ROOT/bin"
  export MOCK_LOG_DIR="$MOCK_BIN_ROOT/logs"
  mkdir -p "$MOCK_BIN" "$MOCK_LOG_DIR"
  MOCK_ORIG_PATH="$PATH"
  export MOCK_ORIG_PATH
  export PATH="$MOCK_BIN:$PATH"
}

mock_bin_teardown() {
  if [[ -n "${MOCK_ORIG_PATH:-}" ]]; then
    export PATH="$MOCK_ORIG_PATH"
  fi
  if [[ -n "${MOCK_BIN_ROOT:-}" && -d "$MOCK_BIN_ROOT" ]]; then
    rm -rf "$MOCK_BIN_ROOT"
  fi
}

# Create a simple mock command returning fixed exit code and optional stdout.
#   mock_cmd <name> [exit_code] [stdout]
mock_cmd() {
  local name="$1"
  local exit_code="${2:-0}"
  local stdout_text="${3:-}"
  local target="$MOCK_BIN/$name"

  cat > "$target" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${MOCK_LOG_DIR}/${name}.log"
EOF
  if [[ -n "$stdout_text" ]]; then
    printf 'printf "%%s\\n" %q\n' "$stdout_text" >> "$target"
  fi
  printf 'exit %s\n' "$exit_code" >> "$target"
  chmod +x "$target"
}

# Create a mock command with custom bash body read from stdin.
#   mock_cmd_script <name> <<'EOF'
#     ...
#   EOF
mock_cmd_script() {
  local name="$1"
  local target="$MOCK_BIN/$name"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf "printf '%%s\\\\n' \"\$*\" >> \"%s/%s.log\"\n" "${MOCK_LOG_DIR}" "${name}"
    cat
  } > "$target"
  chmod +x "$target"
}

mock_call_count() {
  local name="$1"
  local log_file="$MOCK_LOG_DIR/${name}.log"
  if [[ ! -f "$log_file" ]]; then
    echo 0
    return 0
  fi
  wc -l < "$log_file" | tr -d '[:space:]'
}

assert_cmd_called() {
  local name="$1"
  local pattern="${2:-}"
  local log_file="$MOCK_LOG_DIR/${name}.log"
  if [[ ! -f "$log_file" ]]; then
    echo "Expected mock command '$name' to be called, but it was never invoked." >&2
    return 1
  fi
  if [[ -n "$pattern" ]] && ! grep -qE -- "$pattern" "$log_file"; then
    echo "Expected '$name' calls to match /$pattern/, actual calls:" >&2
    cat "$log_file" >&2
    return 1
  fi
}

assert_cmd_not_called() {
  local name="$1"
  local log_file="$MOCK_LOG_DIR/${name}.log"
  if [[ -f "$log_file" ]]; then
    echo "Expected mock command '$name' NOT to be called, actual calls:" >&2
    cat "$log_file" >&2
    return 1
  fi
}
