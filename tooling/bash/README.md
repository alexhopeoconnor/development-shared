# Bash tooling

The libraries take explicit inputs and leave release policy to the application
wrapper. Source exactly the library needed by a script:

```bash
source "$COMMON_ROOT/tooling/bash/lib/versioning.sh"
source "$COMMON_ROOT/tooling/bash/lib/release-source.sh"
source "$COMMON_ROOT/tooling/bash/lib/docker-image.sh"
```

`versioning.sh` provides `require_option_value`, SemVer validation, and narrow
project metadata readers:

```bash
validate_package_version "$VERSION"
package_id="$(read_csproj_package_id "$PROJECT_FILE")"
```

`release-source.sh` provides optional clean-source and same-repository checks:

```bash
require_clean_release_source "$PROJECT_ROOT"
require_same_release_repository "$PROJECT_ROOT" "$PROJECT_FILE"
require_new_release_version "$RELEASE_HISTORY" "$VERSION"
# Only for a history containing no completed stable releases:
require_new_release_version "$RELEASE_HISTORY" "$VERSION" --first-release
```

Release histories use `## Unreleased` and dated `## X.Y.Z — YYYY-MM-DD`
headings. The default rejects an empty history; `--first-release` rejects a
history with any completed stable release. The application owns the history,
its committed status and publication authorization. A registry deletion never
makes an already recorded version reusable.

`docker-image.sh` only performs explicit operations. Callers supply the build
context, Dockerfile, tags, labels, optional configuration file, and all source
metadata. `build_docker_image` stores the verified immutable result in
`DEVELOPMENT_SHARED_BUILT_DOCKER_IMAGE_ID`; pass that value to
`push_existing_docker_image` if the caller's own policy permits publication.

For versioned release tags, call `publish_existing_release_image IMAGE_ID
DESTINATION VERSION REVISION CREATED SOURCE`. It requires all four nonempty
OCI labels, a matching version tag and an explicitly absent registry manifest;
authentication, network and ambiguous failures reject publication. It tags and
pushes the same immutable image ID and never builds. Push failures have an
uncertain remote outcome and require inspection before retrying. Registry-side
immutability or exclusive publication ownership is required to exclude a race
with another writer. The application owns platform checks, source/evidence
binding, destination authorization and registry readback receipts. The lower
level `push_existing_docker_image` remains available for explicitly mutable
tags and does not enforce release-tag policy.

`pack-nuget-package.sh` packs one selected project without computing or
changing its version and never publishes. It requires `--project` and
`--output-dir`; configuration and build/restore choices are explicit:

```bash
tooling/bash/pack-nuget-package.sh \
  --project "$PROJECT_FILE" \
  --output-dir "$PACKAGE_OUTPUT" \
  --configuration Release \
  --no-build \
  --no-restore \
  --source-revision "$SOURCE_REVISION"
```

The optional source revision is passed to the package as source metadata. The
command does not inspect Git or derive it.

## Running a tool container

`run-tool-container.sh` runs one command in an **existing** image. The caller
builds, tags, and resolves the image; the runner never builds, pulls, tags, or
publishes anything. It accepts only an immutable `sha256:` image ID or a
`name@sha256:` digest reference, and passes `--pull never` so a missing local
image fails instead of being downloaded implicitly.

```bash
tooling/bash/run-tool-container.sh \
  --image "$IMAGE_ID" \
  --entrypoint /usr/local/bin/node \
  --workdir /workspace \
  --network none \
  --read-only-bind "$SOURCE_DIR" /workspace \
  --read-write-bind "$FIXTURE_DIR" /fixture-output \
  --env HOME /tmp \
  --label task example \
  -- --version
```

`--entrypoint` is optional and preserves the image entrypoint when omitted.
`--network none` is required; no other network mode is supported. Bind sources
must already exist and are canonicalized with `realpath -e`. Container targets
must be normalized absolute paths. The runner refuses the container root,
`proc`, `sys`, `dev`, `run`, `var/run`, and `tmp`, overlapping bind targets,
and paths containing commas or line breaks. `--env` and `--label` are explicit
name/value pairs; the runner does not inherit host environment variables, home
directories, sockets, ports, or other host state.

The fixed policy is the invoking non-root UID:GID, `--rm --interactive --init`,
a read-only root filesystem, `--cap-drop ALL`,
`--security-opt no-new-privileges:true`, `--pids-limit 128`, `--memory 1g`, and
a `rw,nosuid,nodev,noexec,size=268435456` temporary `/tmp`. The runner replaces
itself with `docker run`, so exit status and signals go directly to that one
Docker invocation; `--rm` bounds cleanup to the container it created. A caller
that needs `HOME`, a language cache directory, or another runtime setting must
pass it explicitly with `--env`.

## Consumer checkout trust

A consumer must verify its recorded shared checkout **before it executes any
code from that checkout**, including a shared runner or library. That
verification belongs in consumer-owned Python or Bash, not in this repository:
code from an unverified checkout cannot establish its own trust. There is no
skip flag or environment-variable bypass.

The consumer contract is:

1. Read the named submodule from the consumer index with
   `git ls-files --stage`. It must have exactly one entry, mode `160000`,
   stage `0`, and a valid Git object ID for the recorded pin.
2. Read the tracked `.gitmodules`, confirm its working-tree copy is unchanged
   relative to the index, and confirm the named section records the
   consumer's canonical path and URL. Do not accept a rewritten or untracked
   `.gitmodules`.
3. Require the checkout path to be an existing directory, not a symbolic
   link, and its own repository root rather than a directory inside the parent
   repository.
4. Require the checkout `HEAD` to equal the recorded pin exactly.
5. Require `git status --porcelain --untracked-files=all` to be empty before
   executing anything from the checkout.

A pin whose commit has not been published is usable only where the commit
object is already available locally. Publishing the shared revision and
installing or updating the recorded pin remain consumer/coordinator release
decisions; this repository does not infer or mutate them.

## Tests

Run the focused shell checks from the repository root:

```bash
bash tooling/bash/tests/release-guards-tests.sh
bash tooling/bash/tests/pack-nuget-package-tests.sh
bash tooling/bash/tests/run-tool-container-tests.sh
```

The runner tests use a fake Docker executable. They assert the complete Docker
argument contract, rejection before Docker is invoked, exit and signal
propagation, and that sourcing the command performs no work.
