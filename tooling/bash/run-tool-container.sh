#!/usr/bin/env bash

# Run one explicitly selected tool image with a fixed, restrictive container
# policy. The caller owns image construction and supplies an immutable identity;
# this command never builds, pulls, tags, or publishes an image.

run_tool_container_usage() {
  cat <<'EOF'
Usage: run-tool-container.sh --image IMMUTABLE_ID_OR_DIGEST_REF \
  --workdir ABSOLUTE_CONTAINER_DIR --network none \
  [--entrypoint ABSOLUTE_CONTAINER_EXECUTABLE] \
  [--read-only-bind HOST_PATH CONTAINER_PATH]... \
  [--read-write-bind HOST_PATH CONTAINER_PATH]... \
  [--env NAME VALUE]... [--label NAME VALUE]... \
  -- COMMAND_AND_ARGUMENTS...

Run a command in one existing immutable local image. The fixed policy is the
invoking non-root UID:GID, --rm --interactive --init, a read-only root, no
capabilities or privilege escalation, bounded processes and memory, a
noexec/nosuid/nodev temporary /tmp, and --network none. No other network mode
is supported.

Bind sources must exist and are canonicalized. Container targets must be
normalized absolute paths. Container root, proc/sys/dev/run/tmp paths,
overlapping targets, and paths with commas or line breaks are refused. The
helper does not pull, build, tag, publish, or inherit host environment, home,
socket, or port state.

Example:
  run-tool-container.sh \
    --image sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
    --entrypoint /usr/local/bin/node --workdir /workspace --network none \
    --read-only-bind /absolute/source /workspace \
    --read-write-bind /absolute/fixture /fixture-output \
    --env HOME /tmp --label task example -- --version
EOF
}

run_tool_container_error() {
  printf 'run-tool-container: %s\n' "$*" >&2
}

run_tool_container_usage_error() {
  run_tool_container_error "$*"
  printf 'Try --help for the supported interface.\n' >&2
  return 64
}

run_tool_container_validate_unambiguous_path() {
  local description="$1"
  local value="$2"

  case "$value" in
    *','*|*$'\n'*|*$'\r'*)
      run_tool_container_error "$description must not contain commas or line breaks: $value"
      return 64
      ;;
  esac
}

run_tool_container_validate_absolute_path() {
  local description="$1"
  local path="$2"
  local allow_root="$3"
  local remainder segment

  run_tool_container_validate_unambiguous_path "$description" "$path" || return $?
  if [[ -z "$path" || "$path" != /* ]]; then
    run_tool_container_error "$description must be an absolute container path: $path"
    return 64
  fi
  if [[ "$path" == / ]]; then
    if [[ "$allow_root" != true ]]; then
      run_tool_container_error "$description must not be the container root."
      return 64
    fi
    return 0
  fi
  if [[ "$path" == */ ]]; then
    run_tool_container_error "$description must not end with a slash: $path"
    return 64
  fi

  remainder="${path#/}"
  while :; do
    segment="${remainder%%/*}"
    case "$segment" in
      ''|.|..)
        run_tool_container_error "$description must be a normalized absolute path: $path"
        return 64
        ;;
    esac
    [[ "$remainder" == */* ]] || break
    remainder="${remainder#*/}"
  done
}

run_tool_container_validate_image() {
  local image="$1"

  if [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    [[ "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*@sha256:[0-9a-f]{64}$ ]]; then
    return 0
  fi
  run_tool_container_error "image must be an immutable sha256 image ID or a name@sha256 digest reference: $image"
  return 64
}

run_tool_container_validate_name() {
  local kind="$1"
  local name="$2"

  case "$kind" in
    env)
      if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        run_tool_container_error "environment variable name is invalid: $name"
        return 64
      fi
      ;;
    label)
      if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
        run_tool_container_error "label name is invalid: $name"
        return 64
      fi
      ;;
  esac
}

run_tool_container_canonical_host_path() {
  local description="$1"
  local path="$2"
  local canonical

  run_tool_container_validate_unambiguous_path "$description" "$path" || return $?
  if [[ ! -e "$path" ]]; then
    run_tool_container_error "$description does not exist: $path"
    return 64
  fi
  if ! canonical="$(realpath -e -- "$path")"; then
    run_tool_container_error "$description could not be canonicalized: $path"
    return 64
  fi
  run_tool_container_validate_unambiguous_path "$description" "$canonical" || return $?
  if [[ "$canonical" != /* ]]; then
    run_tool_container_error "$description did not canonicalize to an absolute path: $path"
    return 64
  fi
  printf '%s\n' "$canonical"
}

run_tool_container_add_mount() {
  local mode="$1"
  local source="$2"
  local target="$3"
  local canonical_source option existing

  canonical_source="$(run_tool_container_canonical_host_path 'bind source' "$source")" || return 64
  run_tool_container_validate_absolute_path 'bind target' "$target" false || return 64
  case "$target" in
    /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/run|/run/*|/var/run|/var/run/*|/tmp|/tmp/*)
      run_tool_container_error "container path is reserved by the runtime: $target"
      return 64
      ;;
  esac
  for existing in "${run_tool_container_mount_targets[@]}"; do
    if [[ "$target" == "$existing" || "$target" == "$existing"/* || "$existing" == "$target"/* ]]; then
      run_tool_container_error "bind target overlaps an earlier bind: $target (existing: $existing)"
      return 64
    fi
  done

  run_tool_container_mount_targets+=("$target")
  option="type=bind,src=$canonical_source,dst=$target"
  [[ "$mode" != readonly ]] || option+=',readonly'
  run_tool_container_mount_arguments+=(--mount "$option")
}

run_tool_container_main() {
  local image="" entrypoint="" workdir="" option value kind name existing
  local image_set=false entrypoint_set=false workdir_set=false network_seen=false
  local separator_seen=false
  local -a run_tool_container_mount_targets=()
  local -a run_tool_container_mount_arguments=()
  local -a environment_names=()
  local -a label_names=()
  local -a runtime_arguments=()
  local -a command=()
  local -a docker_command=()

  while (($#)); do
    case "$1" in
      --image|--entrypoint|--workdir|--network)
        option="$1"
        (($# >= 2)) || {
          run_tool_container_usage_error "$option requires a value."
          return $?
        }
        value="$2"
        case "$option" in
          --image)
            [[ "$image_set" == false ]] || {
              run_tool_container_usage_error '--image may be specified only once.'
              return $?
            }
            image="$value"
            image_set=true
            ;;
          --entrypoint)
            [[ "$entrypoint_set" == false ]] || {
              run_tool_container_usage_error '--entrypoint may be specified only once.'
              return $?
            }
            entrypoint="$value"
            entrypoint_set=true
            ;;
          --workdir)
            [[ "$workdir_set" == false ]] || {
              run_tool_container_usage_error '--workdir may be specified only once.'
              return $?
            }
            workdir="$value"
            workdir_set=true
            ;;
          --network)
            [[ "$network_seen" == false ]] || {
              run_tool_container_usage_error '--network may be specified only once.'
              return $?
            }
            [[ "$value" == none ]] || {
              run_tool_container_usage_error "only --network none is supported; received: $value"
              return $?
            }
            network_seen=true
            ;;
        esac
        shift 2
        ;;
      --read-only-bind|--read-write-bind)
        (($# >= 3)) || {
          run_tool_container_usage_error "$1 requires a host path and a container path."
          return $?
        }
        if [[ "$1" == --read-only-bind ]]; then
          kind='readonly'
        else
          kind=read-write
        fi
        run_tool_container_add_mount "$kind" "$2" "$3" || return $?
        shift 3
        ;;
      --env|--label)
        kind="${1#--}"
        (($# >= 3)) || {
          run_tool_container_usage_error "--$kind requires a name and a value."
          return $?
        }
        name="$2"
        value="$3"
        run_tool_container_validate_name "$kind" "$name" || return $?
        if [[ "$kind" == env ]]; then
          for existing in "${environment_names[@]}"; do
            [[ "$existing" != "$name" ]] || {
              run_tool_container_error "environment variable is specified more than once: $name"
              return 64
            }
          done
          environment_names+=("$name")
          runtime_arguments+=(--env "$name=$value")
        else
          case "$value" in
            *$'\n'*|*$'\r'*)
              run_tool_container_error 'label value must not contain line breaks.'
              return 64
              ;;
          esac
          for existing in "${label_names[@]}"; do
            [[ "$existing" != "$name" ]] || {
              run_tool_container_error "label is specified more than once: $name"
              return 64
            }
          done
          label_names+=("$name")
          runtime_arguments+=(--label "$name=$value")
        fi
        shift 3
        ;;
      --)
        separator_seen=true
        shift
        command=("$@")
        break
        ;;
      -h|--help)
        run_tool_container_usage
        return 0
        ;;
      *)
        run_tool_container_usage_error "unknown option: $1"
        return $?
        ;;
    esac
  done

  [[ "$separator_seen" == true ]] || {
    run_tool_container_usage_error 'a -- separator is required before the command.'
    return $?
  }
  ((${#command[@]})) || {
    run_tool_container_usage_error 'a command is required after --.'
    return $?
  }
  [[ "$image_set" == true ]] || {
    run_tool_container_usage_error '--image is required.'
    return $?
  }
  [[ "$workdir_set" == true ]] || {
    run_tool_container_usage_error '--workdir is required.'
    return $?
  }
  [[ "$network_seen" == true ]] || {
    run_tool_container_usage_error '--network none is required.'
    return $?
  }
  run_tool_container_validate_image "$image" || return $?
  run_tool_container_validate_absolute_path 'workdir' "$workdir" true || return $?
  if [[ "$entrypoint_set" == true ]]; then
    run_tool_container_validate_absolute_path 'entrypoint' "$entrypoint" false || return $?
  fi

  [[ "$(id -u)" != 0 ]] || {
    run_tool_container_error 'run the tool container as a non-root development user.'
    return 1
  }
  command -v docker >/dev/null 2>&1 || {
    run_tool_container_error 'Docker is required to run the selected tool image.'
    return 127
  }

  docker_command=(
    docker run
    --rm
    --interactive
    --init
    --pull never
    --user "$(id -u):$(id -g)"
    --read-only
    --cap-drop ALL
    --security-opt no-new-privileges:true
    --pids-limit 128
    --memory 1g
    --tmpfs '/tmp:rw,nosuid,nodev,noexec,size=268435456'
    --network none
    --workdir "$workdir"
  )
  if [[ "$entrypoint_set" == true ]]; then
    docker_command+=(--entrypoint "$entrypoint")
  fi
  ((${#run_tool_container_mount_arguments[@]} == 0)) || docker_command+=("${run_tool_container_mount_arguments[@]}")
  ((${#runtime_arguments[@]} == 0)) || docker_command+=("${runtime_arguments[@]}")
  docker_command+=("$image" "${command[@]}")

  # Replacing this shell forwards signals directly to the one Docker invocation.
  # --rm limits cleanup to the container created by that invocation.
  exec "${docker_command[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  run_tool_container_main "$@"
fi
