#!/usr/bin/env bash
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
log="$fixture/commands"
: > "$log"
# Real remote/build commands cannot be reached, even by the source-safety test.
git() { printf 'unexpected git\n' >> "$log"; return 93; }
dotnet() { printf 'unexpected dotnet\n' >> "$log"; return 93; }
docker() {
  printf '%s\n' "$*" >> "$log"
  case "$1 $2" in
    'manifest inspect')
      case "${manifest_mode:-absent}" in
        present) return 0 ;;
        absent) printf 'manifest unknown\n' >&2 ;;
        auth) printf 'unauthorized\n' >&2 ;;
        ambiguous) printf 'unauthorized: manifest not found\n' >&2 ;;
        permission) printf 'permission denied; manifest not found\n' >&2 ;;
        http) printf 'HTTP 401: manifest not found\n' >&2 ;;
        offline) printf 'connection refused\n' >&2 ;;
      esac
      return 1 ;;
    'image inspect')
      if [[ "$4" == '{{.Id}}' ]]; then printf '%s\n' "${tag_identity:-$identity}"; return; fi
      local label="${4#*org.opencontainers.image.}"
      label="${label%%\"*}"
      if [[ "${bad_label:-}" == "$label" ]]; then printf 'wrong\n'; return; fi
      case "$label" in
        version) printf '%s\n' "$version" ;;
        revision) printf '%s\n' "$revision" ;;
        created) printf '%s\n' "$created" ;;
        source) printf '%s\n' "$source" ;;
        *) return 92 ;;
      esac ;;
    'tag '*) [[ "$3" == "$destination" ]] ;;
    'push '*) [[ "${push_failure:-false}" != true ]] ;;
    *) return 91 ;;
  esac
}
source "$root/tooling/bash/lib/release-source.sh"
source "$root/tooling/bash/lib/docker-image.sh"
[[ ! -s "$log" ]] || { printf 'Sourcing a library performed work\n' >&2; exit 1; }
fail() { printf 'Test failure: %s\n' "$1" >&2; exit 1; }
reject() { if "$@" > "$fixture/output" 2>&1; then fail 'expected rejection'; fi; }
no_push() { ! grep -q '^push ' "$log" || fail 'invalid release reached push'; }
version=1.2.3
revision=0123456789abcdef0123456789abcdef01234567
created=2026-01-01T00:00:00Z
source=https://example.invalid/app
identity="sha256:$(printf '%064d' 1)"
destination=registry.example.invalid/team/app:$version
history="$fixture/history.md"
printf '# Release history\n\n## Unreleased\n' > "$history"
reject require_new_release_version "$history" "$version"
require_new_release_version "$history" "$version" --first-release
reject require_new_release_version "$history" "$version" --allow-empty
reject require_new_release_version "$history" latest --first-release
printf '## 1.2.2 — 2026-01-01\n## 1.0.0 — 2025-01-01\n' >> "$history"
require_new_release_version "$history" "$version"
reject require_new_release_version "$history" "$version" --first-release
for version in 1.2.2 1.2.2-rc.1 1.0.1; do reject require_new_release_version "$history" "$version"; done
version=1.2.3
printf '## 999999999999999999999999999.0.0 — 2026-01-01\n' > "$history"
require_new_release_version "$history" 1000000000000000000000000000.0.0
reject require_new_release_version "$history" 999999999999999999999999998.0.0
printf '## not a release\n' > "$history"
reject require_new_release_version "$history" "$version" --first-release
ln -s "$history" "$fixture/link"
reject require_new_release_version "$fixture/link" "$version" --first-release
for manifest_mode in present auth ambiguous permission http offline; do
  : > "$log"
  reject publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" "$source"
  no_push
done
manifest_mode=absent
for bad_label in version revision created source; do
  : > "$log"
  reject publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" "$source"
  no_push
done
unset bad_label
: > "$log"
reject publish_existing_release_image app:mutable "$destination" "$version" "$revision" "$created" "$source"
reject publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" ''
reject publish_existing_release_image "$identity" registry.example.invalid/app:1.2.4 "$version" "$revision" "$created" "$source"
no_push
: > "$log"
tag_identity="sha256:$(printf '%064d' 2)"
reject publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" "$source"
no_push
unset tag_identity
: > "$log"
publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" "$source"
grep -Fxq "tag $identity $destination" "$log" || fail 'tested image was not tagged'
grep -Fxq "push $destination" "$log" || fail 'release was not pushed'
! grep -Eq '^build(x)? ' "$log" || fail 'publication rebuilt the image'
: > "$log"
push_failure=true
reject publish_existing_release_image "$identity" "$destination" "$version" "$revision" "$created" "$source"
grep -q 'remote completion is uncertain' "$fixture/output" || fail 'push uncertainty diagnostic missing'
printf 'release guard tests passed\n'
