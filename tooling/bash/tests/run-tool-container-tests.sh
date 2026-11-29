#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
RUNNER="$REPO_ROOT/tooling/bash/run-tool-container.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

IMAGE="sha256:$(printf 'a%.0s' {1..64})"
DIGEST_IMAGE="registry.example:5000/tools/image@sha256:$(printf 'b%.0s' {1..64})"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/source" "$TEST_ROOT/fixture" "$TEST_ROOT/source with space"
ln -s "$TEST_ROOT/source" "$TEST_ROOT/source-link"
printf 'source\n' > "$TEST_ROOT/source-file"
mkdir -p "$TEST_ROOT/dir,comma" "$TEST_ROOT/dir"$'\n'"newline" "$TEST_ROOT/dir"$'\r'"carriage"

cat > "$TEST_ROOT/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u
: "${FAKE_DOCKER_ARGS:?}"
: "${FAKE_DOCKER_PID:?}"
: "${FAKE_DOCKER_PPID:?}"
printf '%s\0' "$@" > "$FAKE_DOCKER_ARGS"
printf '%s\n' "$PPID" > "$FAKE_DOCKER_PPID"
if [[ -n "${FAKE_DOCKER_SIGNAL_LOG:-}" ]]; then
  child_pid=''
  cleanup_child() {
    if [[ -n "$child_pid" ]]; then
      kill -TERM "$child_pid" 2>/dev/null || true
      wait "$child_pid" 2>/dev/null || true
    fi
  }
  trap cleanup_child EXIT
  trap 'printf "term\n" > "$FAKE_DOCKER_SIGNAL_LOG"; exit 143' TERM
  trap 'printf "int\n" > "$FAKE_DOCKER_SIGNAL_LOG"; exit 130' INT
  sleep "${FAKE_DOCKER_SLEEP:-30}" &
  child_pid=$!
  printf '%s\n' "$child_pid" > "$FAKE_DOCKER_CHILD_PID"
  # Publish readiness only after signal handling and owned-child cleanup exist.
  printf '%s\n' "$$" > "$FAKE_DOCKER_PID"
  wait "$child_pid"
else
  printf '%s\n' "$$" > "$FAKE_DOCKER_PID"
fi
exit "${FAKE_DOCKER_EXIT:-0}"
EOF
chmod +x "$TEST_ROOT/bin/docker"

# Loading the command must not execute tools or overwrite a consumer variable.
SOURCE_TOOL_LOG="$TEST_ROOT/source-tools.log"
export SOURCE_TOOL_LOG
mkdir "$TEST_ROOT/source-bin"
for tool in git docker dotnet; do
  cat > "$TEST_ROOT/source-bin/$tool" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$SOURCE_TOOL_LOG"
exit 97
EOF
  chmod +x "$TEST_ROOT/source-bin/$tool"
done
if ! (
  SCRIPT_DIR='consumer-owned-script-dir'
  # shellcheck disable=SC1090 # The tested command is selected from this repository.
  PATH="$TEST_ROOT/source-bin:$PATH" source "$RUNNER"
  [[ "$SCRIPT_DIR" == consumer-owned-script-dir ]] || fail 'sourcing the runner overwrote caller SCRIPT_DIR'
); then
  fail 'sourcing run-tool-container.sh failed'
fi
[[ ! -s "$SOURCE_TOOL_LOG" ]] || fail 'sourcing the runner invoked a tool'

last_status=0
last_args="$TEST_ROOT/last.args"
last_pid="$TEST_ROOT/last.pid"
last_ppid="$TEST_ROOT/last.ppid"

run_runner() {
  rm -f -- "$last_args" "$last_pid" "$last_ppid"
  set +e
  FAKE_DOCKER_ARGS="$last_args" \
    FAKE_DOCKER_PID="$last_pid" \
    FAKE_DOCKER_PPID="$last_ppid" \
    FAKE_DOCKER_EXIT="${FAKE_DOCKER_EXIT:-0}" \
    PATH="$TEST_ROOT/bin:$PATH" \
    "$RUNNER" "$@" >"$TEST_ROOT/stdout" 2>"$TEST_ROOT/stderr"
  last_status=$?
  set -e
}

expect_failure() {
  local expected_status="$1"
  local expected_message="$2"
  shift 2

  run_runner "$@"
  [[ "$last_status" == "$expected_status" ]] ||
    fail "expected status $expected_status, received $last_status for: $* ($(cat "$TEST_ROOT/stderr"))"
  grep -Fq -- "$expected_message" "$TEST_ROOT/stderr" ||
    fail "expected [$expected_message] in stderr: $(cat "$TEST_ROOT/stderr")"
  [[ ! -e "$last_args" ]] || fail "Docker was invoked for rejected input: $*"
}

read_docker_args() {
  docker_args=()
  [[ -e "$last_args" ]] || fail 'Docker was not invoked'
  mapfile -d '' -t docker_args < "$last_args"
}

assert_contains_arg() {
  local expected="$1"
  local argument

  for argument in "${docker_args[@]}"; do
    [[ "$argument" == "$expected" ]] && return 0
  done
  fail "expected Docker argument [$expected] in: ${docker_args[*]}"
}

assert_contains_pair() {
  local first="$1"
  local second="$2"
  local index

  for ((index = 0; index < ${#docker_args[@]} - 1; index++)); do
    if [[ "${docker_args[$index]}" == "$first" && "${docker_args[$((index + 1))]}" == "$second" ]]; then
      return 0
    fi
  done
  fail "expected Docker argument pair [$first] [$second] in: ${docker_args[*]}"
}

assert_absent_arg() {
  local unexpected="$1"
  local argument

  for argument in "${docker_args[@]}"; do
    [[ "$argument" != "$unexpected" ]] || fail "unexpected Docker argument [$unexpected]"
  done
}

assert_tail() {
  local index offset
  local -a expected=("$@")

  ((${#docker_args[@]} >= ${#expected[@]})) || fail 'Docker argument list is too short'
  offset=$((${#docker_args[@]} - ${#expected[@]}))
  for index in "${!expected[@]}"; do
    [[ "${docker_args[$((offset + index))]}" == "${expected[$index]}" ]] ||
      fail "expected tail argument [${expected[$index]}], received [${docker_args[$((offset + index))]}]"
  done
}

[[ "$(PATH="$TEST_ROOT/bin:$PATH" "$RUNNER" --help)" == *'Usage: run-tool-container.sh'* ]] ||
  fail 'help did not describe the command'

expect_failure 64 'a -- separator is required' \
  --image "$IMAGE" --workdir /workspace --network none
expect_failure 64 'a command is required after --' \
  --image "$IMAGE" --workdir /workspace --network none --
expect_failure 64 '--image is required' \
  --workdir /workspace --network none -- true
expect_failure 64 '--workdir is required' \
  --image "$IMAGE" --network none -- true
expect_failure 64 '--network none is required' \
  --image "$IMAGE" --workdir /workspace -- true
expect_failure 64 'only --network none is supported' \
  --image "$IMAGE" --workdir /workspace --network host -- true
expect_failure 64 '--network may be specified only once' \
  --image "$IMAGE" --workdir /workspace --network none --network none -- true
expect_failure 64 'unknown option' \
  --image "$IMAGE" --workdir /workspace --network none --unknown -- true
expect_failure 64 '--image requires a value' \
  --image
expect_failure 64 '--read-only-bind requires a host path and a container path' \
  --image "$IMAGE" --workdir /workspace --network none --read-only-bind "$TEST_ROOT/source"
expect_failure 64 '--env requires a name and a value' \
  --image "$IMAGE" --workdir /workspace --network none --env NAME
expect_failure 64 '--label requires a name and a value' \
  --image "$IMAGE" --workdir /workspace --network none --label NAME

expect_failure 64 'immutable sha256 image ID' \
  --image example:latest --workdir /workspace --network none -- true
expect_failure 64 'immutable sha256 image ID' \
  --image sha256:abc --workdir /workspace --network none -- true

expect_failure 64 'entrypoint must be an absolute container path' \
  --image "$IMAGE" --entrypoint bin/tool --workdir /workspace --network none -- true
expect_failure 64 'entrypoint must not be the container root' \
  --image "$IMAGE" --entrypoint / --workdir /workspace --network none -- true
expect_failure 64 'entrypoint must be a normalized absolute path' \
  --image "$IMAGE" --entrypoint /usr/../bin/tool --workdir /workspace --network none -- true
expect_failure 64 'workdir must be an absolute container path' \
  --image "$IMAGE" --workdir workspace --network none -- true
expect_failure 64 'workdir must not end with a slash' \
  --image "$IMAGE" --workdir /workspace/ --network none -- true
expect_failure 64 'workdir must be a normalized absolute path' \
  --image "$IMAGE" --workdir /workspace//sub --network none -- true

expect_failure 64 'bind source does not exist' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/missing" /workspace -- true
expect_failure 64 'must not contain commas or line breaks' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/dir,comma" /workspace -- true
expect_failure 64 'must not contain commas or line breaks' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/dir"$'\n'"newline" /workspace -- true
expect_failure 64 'must not contain commas or line breaks' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/dir"$'\r'"carriage" /workspace -- true
expect_failure 64 'bind target must be an absolute container path' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" workspace -- true
expect_failure 64 'bind target must not be the container root' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" / -- true
expect_failure 64 'container path is reserved by the runtime' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /proc/self -- true
expect_failure 64 'container path is reserved by the runtime' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /tmp/fixture -- true
expect_failure 64 'must not contain commas or line breaks' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" '/work,space' -- true
expect_failure 64 'bind target must not end with a slash' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /workspace/ -- true
expect_failure 64 'bind target must be a normalized absolute path' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /workspace/../workspace -- true

expect_failure 64 'bind target overlaps an earlier bind' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /workspace \
  --read-write-bind "$TEST_ROOT/fixture" /workspace -- true
expect_failure 64 'bind target overlaps an earlier bind' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /workspace \
  --read-write-bind "$TEST_ROOT/fixture" /workspace/sub -- true
expect_failure 64 'bind target overlaps an earlier bind' \
  --image "$IMAGE" --workdir /workspace --network none \
  --read-only-bind "$TEST_ROOT/source" /workspace/sub \
  --read-write-bind "$TEST_ROOT/fixture" /workspace -- true

expect_failure 64 'environment variable name is invalid' \
  --image "$IMAGE" --workdir /workspace --network none --env 1BAD value -- true
expect_failure 64 'environment variable name is invalid' \
  --image "$IMAGE" --workdir /workspace --network none --env 'BAD NAME' value -- true
expect_failure 64 'environment variable is specified more than once' \
  --image "$IMAGE" --workdir /workspace --network none --env NAME one --env NAME two -- true
expect_failure 64 'label name is invalid' \
  --image "$IMAGE" --workdir /workspace --network none --label 'bad label' value -- true
expect_failure 64 'label is specified more than once' \
  --image "$IMAGE" --workdir /workspace --network none --label task one --label task two -- true
expect_failure 64 'label value must not contain line breaks' \
  --image "$IMAGE" --workdir /workspace --network none --label task $'one\ntwo' -- true

# shellcheck disable=SC2016 # Literal shell syntax is part of the argument-preservation check.
run_runner \
  --image "$DIGEST_IMAGE" \
  --entrypoint /usr/local/bin/node \
  --workdir /workspace \
  --network none \
  --read-only-bind "$TEST_ROOT/source-link" /workspace \
  --read-only-bind "$TEST_ROOT/source-file" /input/file \
  --read-only-bind "$TEST_ROOT/source with space" "/space input" \
  --read-write-bind "$TEST_ROOT/fixture" /fixture-output \
  --env HOME /tmp \
  --env 'VALUE' 'spaces --flag value=with=equals' \
  --label example.task node-tests \
  --label 'org.example/task' 'value with spaces, and a comma' \
  -- /usr/local/bin/node --input-type=module -e 'console.log("hello")' \
  'literal * glob' '$(not-a-command)' '' 'line
break'

[[ "$last_status" == 0 ]] || fail "valid invocation failed: $(cat "$TEST_ROOT/stderr")"
read_docker_args

assert_contains_arg 'run'
assert_contains_arg '--rm'
assert_contains_arg '--interactive'
assert_contains_arg '--init'
assert_contains_pair '--pull' 'never'
assert_contains_pair '--user' "$(id -u):$(id -g)"
assert_contains_arg '--read-only'
assert_contains_pair '--cap-drop' 'ALL'
assert_contains_pair '--security-opt' 'no-new-privileges:true'
assert_contains_pair '--pids-limit' '128'
assert_contains_pair '--memory' '1g'
assert_contains_pair '--tmpfs' '/tmp:rw,nosuid,nodev,noexec,size=268435456'
assert_contains_pair '--network' 'none'
assert_contains_pair '--workdir' '/workspace'
assert_contains_pair '--entrypoint' '/usr/local/bin/node'
assert_contains_pair '--mount' "type=bind,src=$TEST_ROOT/source,dst=/workspace,readonly"
assert_contains_pair '--mount' "type=bind,src=$TEST_ROOT/source-file,dst=/input/file,readonly"
assert_contains_pair '--mount' "type=bind,src=$TEST_ROOT/source with space,dst=/space input,readonly"
assert_contains_pair '--mount' "type=bind,src=$TEST_ROOT/fixture,dst=/fixture-output"
assert_contains_pair '--env' 'HOME=/tmp'
assert_contains_pair '--env' 'VALUE=spaces --flag value=with=equals'
assert_contains_pair '--label' 'example.task=node-tests'
assert_contains_pair '--label' 'org.example/task=value with spaces, and a comma'
# shellcheck disable=SC2016 # Literal shell syntax is part of the argument-preservation check.
assert_tail "$DIGEST_IMAGE" /usr/local/bin/node --input-type=module -e 'console.log("hello")' \
  'literal * glob' '$(not-a-command)' '' 'line
break'

for unexpected in --volume --publish --env-file --privileged --device --ipc --pid --userns --group-add --hostname --add-host; do
  assert_absent_arg "$unexpected"
done
export UNREQUESTED_HOST_VALUE='must-not-appear'
run_runner --image "$IMAGE" --workdir / --network none -- true
read_docker_args
for argument in "${docker_args[@]}"; do
  [[ "$argument" != *must-not-appear* ]] || fail 'an unrequested host environment value was passed to Docker'
done
assert_contains_pair '--workdir' '/'
unset UNREQUESTED_HOST_VALUE

# shellcheck disable=SC2016 # Literal shell syntax is part of the argument-preservation check.
run_runner --image "$IMAGE" --workdir /workspace --network none -- --help
[[ "$last_status" == 0 ]] || fail 'help after the separator was not treated as a command'
read_docker_args
assert_tail "$IMAGE" --help
assert_absent_arg '--entrypoint'

FAKE_DOCKER_EXIT=37 run_runner --image "$IMAGE" --workdir /workspace --network none -- false
[[ "$last_status" == 37 ]] || fail "runner did not propagate the Docker exit status: $last_status"

# exec replaces the shell, so the process that receives a signal is the Docker
# invocation itself. The fake records both its PID and parent to prove this.
rm -f -- "$last_args" "$last_pid" "$last_ppid" "$TEST_ROOT/signal.log"
FAKE_DOCKER_ARGS="$last_args" \
  FAKE_DOCKER_PID="$last_pid" \
  FAKE_DOCKER_PPID="$last_ppid" \
  FAKE_DOCKER_SIGNAL_LOG="$TEST_ROOT/signal.log" \
  FAKE_DOCKER_CHILD_PID="$TEST_ROOT/signal-child.pid" \
  FAKE_DOCKER_SLEEP=10 \
  PATH="$TEST_ROOT/bin:$PATH" \
  "$RUNNER" --image "$IMAGE" --workdir /workspace --network none -- sleep 10 &
runner_pid=$!
for _ in {1..100}; do
  [[ -e "$last_pid" ]] && break
  sleep 0.05
done
[[ -e "$last_pid" ]] || fail 'fake Docker did not start'
[[ "$(<"$last_pid")" == "$runner_pid" ]] || fail 'the runner did not replace itself with Docker'
[[ "$(<"$last_ppid")" == "$$" ]] || fail 'the Docker invocation was not the direct child of the caller'
kill -TERM "$runner_pid"
set +e
wait "$runner_pid"
signal_status=$?
set -e
[[ "$signal_status" == 143 ]] || fail "runner did not propagate the termination status: $signal_status"
[[ "$(<"$TEST_ROOT/signal.log")" == term ]] || fail 'runner did not deliver the termination signal to Docker'
if kill -0 "$(<"$TEST_ROOT/signal-child.pid")" 2>/dev/null; then
  fail 'the signal fixture left its owned child running'
fi

mkdir -p "$TEST_ROOT/no-docker" "$TEST_ROOT/root-bin"
ln -s "$(command -v id)" "$TEST_ROOT/no-docker/id"
ln -s "$(command -v realpath)" "$TEST_ROOT/no-docker/realpath"
cat > "$TEST_ROOT/root-bin/id" <<'EOF'
#!/bin/sh
printf '0\n'
EOF
chmod +x "$TEST_ROOT/root-bin/id"
ln -s "$(command -v realpath)" "$TEST_ROOT/root-bin/realpath"
set +e
PATH="$TEST_ROOT/no-docker" /bin/bash "$RUNNER" \
  --image "$IMAGE" --workdir /workspace --network none -- true \
  >"$TEST_ROOT/missing.stdout" 2>"$TEST_ROOT/missing.stderr"
missing_status=$?
PATH="$TEST_ROOT/root-bin" /bin/bash "$RUNNER" \
  --image "$IMAGE" --workdir /workspace --network none -- true \
  >"$TEST_ROOT/root.stdout" 2>"$TEST_ROOT/root.stderr"
root_status=$?
set -e
[[ "$missing_status" == 127 ]] || fail "missing Docker status was $missing_status"
grep -Fq 'Docker is required' "$TEST_ROOT/missing.stderr" || fail 'missing Docker was not reported'
[[ "$root_status" == 1 ]] || fail "root execution status was $root_status"
grep -Fq 'non-root development user' "$TEST_ROOT/root.stderr" || fail 'root execution was not reported'

printf 'run-tool-container tests passed.\n'
