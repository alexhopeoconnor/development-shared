# Development shared tooling

This repository contains small, sourceable Bash helpers, an explicit .NET
package-packing command, and a restrictive tool-container runner intended for
application-owned wrappers. It does not choose application paths, versions,
registries, destinations, or release policy.

The public API is under `tooling/bash/`. Its libraries are safe to source:
they define functions and constants but do not call Git, Docker, or `dotnet`
until a caller invokes a function. The runner takes an already-built immutable
image and a fixed container security policy; it never builds or publishes.
See [the Bash tooling guide](tooling/bash/README.md) for the supported
interfaces, including the consumer checkout-trust contract.

Released source is available under the [MIT License](LICENSE).
