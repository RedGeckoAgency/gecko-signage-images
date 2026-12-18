#!/usr/bin/env bats

load '../helpers/mock_bin'

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export REPO_ROOT
  mock_bin_setup
}

teardown() {
  mock_bin_teardown
}

@test "mock_bin intercepts commands and records call arguments" {
  mock_cmd fake_tool 0 "hello-from-mock"

  run fake_tool --flag value
  [ "$status" -eq 0 ]
  [ "$output" = "hello-from-mock" ]
  [ "$(mock_call_count fake_tool)" -eq 1 ]
  assert_cmd_called fake_tool "--flag value"
}

@test "sourcing scripts/build-local.sh defines functions without side effects" {
  mock_cmd sudo 99
  mock_cmd apt-get 99
  mock_cmd docker 99
  mock_cmd git 99

  run bash -c "source '$REPO_ROOT/scripts/build-local.sh' && declare -F ensure_cfg && declare -F build_one && declare -F main"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ensure_cfg"* ]]
  [[ "$output" == *"build_one"* ]]
  [[ "$output" == *"main"* ]]

  assert_cmd_not_called sudo
  assert_cmd_not_called apt-get
  assert_cmd_not_called docker
  assert_cmd_not_called git
}
