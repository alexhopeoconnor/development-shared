#!/usr/bin/env bash

# Source-only Git checks for callers that choose to enforce release-source
# integrity. They do not infer a version, tag, remote, registry, or policy.

require_clean_release_source() {
  local source_path="${1-}"
  local repository status submodules

  repository="$(git -C "$source_path" rev-parse --show-toplevel 2>/dev/null)" || {
    printf 'Release source must belong to a Git checkout: %s\n' "$source_path" >&2
    return 1
  }
  status="$(git -C "$repository" status --porcelain --untracked-files=normal --ignore-submodules=none)" || return 1
  submodules="$(git -C "$repository" submodule status --recursive)" || return 1
  if [[ -n "$status" || "$submodules" =~ (^|$'\n')[-+U] ]]; then
    printf 'Release source is dirty or has incomplete submodules: %s\n' "$repository" >&2
    return 1
  fi
}

require_same_release_repository() {
  local repository="${1-}"
  local path="${2-}"
  local actual

  [[ -d "$path" ]] || path="$(dirname "$path")"
  actual="$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)" || return 1
  if [[ "$actual" != "$repository" ]]; then
    printf 'Release build inputs must belong to the project repository: %s\n' "$path" >&2
    return 1
  fi
}

# Compare a candidate's numeric core with a completed stable release. Decimal
# strings are compared by length first; large components cannot overflow Bash.
release_version_is_newer() {
  local candidate="${1%%-*}" released="$2" index
  local -a candidate_parts released_parts
  IFS=. read -r -a candidate_parts <<<"$candidate"
  IFS=. read -r -a released_parts <<<"$released"
  for index in 0 1 2; do
    if (( ${#candidate_parts[index]} != ${#released_parts[index]} )); then
      (( ${#candidate_parts[index]} > ${#released_parts[index]} ))
      return
    fi
    if [[ "${candidate_parts[index]}" != "${released_parts[index]}" ]]; then
      local LC_ALL=C
      [[ "${candidate_parts[index]}" > "${released_parts[index]}" ]]
      return
    fi
  done
  return 1
}

# The caller selects its own committed history. Only an explicit --first-release
# accepts a history with no completed releases; it cannot bypass existing ones.
# This does not check registry availability or grant publication authorization.
require_new_release_version() {
  local history="${1-}" version="${2-}" policy="${3-}" line released latest=""
  local candidate_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
  local release_heading='^## (0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*) — [0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]*$'
  if [[ ! "$version" =~ $candidate_pattern || ( -n "$policy" && "$policy" != --first-release ) || $# -gt 3 ]]; then
    printf 'Expected release history, Docker-compatible SemVer, and optional --first-release.\n' >&2
    return 1
  fi
  if [[ ! -f "$history" || ! -r "$history" || -L "$history" ]]; then
    printf 'Release history must be a readable regular file, not a symlink: %s\n' "$history" >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ ! "$line" =~ ^[[:space:]]*##([[:space:]]|$) || "$line" == '## Unreleased' ]] && continue
    if [[ ! "$line" =~ $release_heading ]]; then
      printf 'Invalid release history heading in %s. Use ## Unreleased or ## X.Y.Z — YYYY-MM-DD.\n' "$history" >&2
      return 1
    fi
    released="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]}"
    if [[ -z "$latest" ]] || release_version_is_newer "$released" "$latest"; then
      latest="$released"
    fi
  done < "$history"
  if [[ -z "$latest" ]]; then
    [[ "$policy" == --first-release ]] && return 0
    printf 'Release history contains no completed stable release: %s. Select --first-release explicitly for the first publication.\n' "$history" >&2
    return 1
  fi
  if [[ "$policy" == --first-release ]]; then
    printf 'First-release policy requires a history with no completed stable releases: %s\n' "$history" >&2
    return 1
  fi
  if ! release_version_is_newer "$version" "$latest"; then
    printf 'Refusing to publish version %s: release history already records %s. Commit a newer version; deleting registry tags does not free released versions.\n' "$version" "$latest" >&2
    return 1
  fi
}
