# Contributing

## Add an image

Add one directory under `images/` for a Wolfi image or `patched/` for an
upstream-compatible image. Include `metadata.yaml`, `tests/test.sh`, and either
`apko.yaml` plus its reviewed `apko.lock.json`, or `source.yaml`. A Wolfi image
may instead include `melange.yaml` when it needs a locally built package; its
source commit and dependency overrides must be pinned, and its ephemeral
signed-package lock, provenance, and resolved dependency metadata are uploaded
as build evidence. The smoke test must run the built image and assert real
behavior. Open a pull request; CI generates the affected matrix, builds the
image, scans it, and runs the smoke test without publishing.

Metadata uses this schema for Wolfi images:

```yaml
name: example
track: wolfi
description: Direct technical description.
upstream: https://example.com/
versions: [1.0]
owner: tektum
enabled: true
```

`name` must equal the directory under `images/` or `patched/`, and `owner` must
be `tektum`. The matrix rejects a name claimed by two directories and a tag
published by two images. An image that needs another name is listed in
`IMAGE_NAME_EXCEPTIONS` in `scripts/gen_matrix.py`.

Patched images omit `upstream` and `versions`; the matrix derives both from the
numeric version prefix in `source.yaml`'s image tag. Tags may have a leading `v`
or a suffix such as `-slim`, but must begin with a numeric version after the
optional `v`.

Optional `flavors` expand one source definition into tag variants; `plain` has
no suffix and other flavors use `-<flavor>`. Optional `major` adds a major tag.

Plain and FIPS flavors must stay in one image directory and use one upstream
version and source commit. Application package builds use one `melange.yaml`;
a FIPS-only image-local recipe may package only its activation entrypoint. A
flavor env file may change only cryptographic build selection. FIPS APKO inputs
may add provider or configuration packages and activation environment, but must
preserve UID/GID,
entrypoint, command, paths, ports, volumes, configuration schema, and persistent
data format. Image tests must cover those image-specific contracts and use
`scripts/test_fips.sh` for OpenSSL provider checks and inspect-level flavor
compatibility. The `fips` flavor is not a certification claim for the image or
application.

OpenSSL FIPS consumers use the signed Pages repository with the committed
`verity-apk-2026.rsa.pub` key and must pin the provider version in both APKO
configuration and lockfile. FIPS Go images add a tiny image-local entrypoint
which invokes `/usr/bin/openssl-fips-activate /usr/bin/go` and preserves both
the default Go command and explicit Go arguments. The generic activation helper
generates and verifies `fipsmodule.cnf` in `OPENSSL_FIPS_RUNTIME_DIR`, then
uses `exec` without writing to the image root filesystem.

Use lowercase image names and current upstream versions. Do not add private
repositories, credentials, or custom package feeds. Commit every Wolfi lockfile
update for review with its source change.

An npm dependency tree must be reproducible. Use `npm ci` against a lockfile,
or run `npm install` only after a `cp`, `install`, `mv`, `ln`, `test` or `[`
command in the same `runs:` block puts a `package-lock.json` or
`npm-shrinkwrap.json` in place. `scripts/test_npm_lockfile.py` (in `lint`)
fails any recipe (flavor recipes included) that runs a project-tree
`npm install` without that proof or with the lockfile disabled; tooling
installs (`npm install --global <pkg>@<version>`) are out of scope.

### Package names

An image-local package must not reuse a Wolfi package name. Wolfi's security
data is keyed by package name and version, so Grype would apply Wolfi's
advisories to the local build, and an epoch raised above Wolfi's fixed revision
hides Wolfi's real future fixes along with the false matches. Name the package
`verity-<name>` (as `images/vexctl` does) with an ordinary epoch, and let the
scanner see the main software natively or through `scan-identity`.
`scripts/test_package_names.py` enforces this against
`scripts/wolfi_package_names.txt`, a committed snapshot of the Wolfi index and
security database names, so lint does not change with Wolfi's state. Refresh it
with `uv run scripts/test_package_names.py --refresh` in its own pull request;
a recipe that a new Wolfi name collides with fails there. The allowlist holds
the package names that predate the rule, per image, and may only shrink.

### Scan identity

Melange stamps every binary it builds with a package note, so Syft reports the
main software of a source-built image as an apk under the local package name,
which no vulnerability feed knows. The gate and the daily monitor would then
report "0 fixable" for software they cannot see. `scripts/build_candidate.sh`
therefore runs `scripts/scan_identity.py` on each platform right after Syft, for
every image whose recipe is `melange.yaml`, and fails the build unless one of
these holds:

- `metadata.yaml` declares `scan-identity`. The script appends one SPDX package
  per entry to the platform SBOM, versioned from `package.version` (or
  `vars.upstream-version` when declared). Grype, the attested SBOM, and the
  daily monitor all see it.
- Syft natively reports a versioned main component in a file the local package
  owns: a Go main module with a real version (a `+dirty` suffix or a
  pseudo-version counts; `UNKNOWN` and `(devel)` do not), a Rust crate whose
  version equals the recipe version, or, for a Go toolchain image, the matching
  `stdlib`.
- The image has a file in `scripts/scan_identity_allowlist.d/`.

Declare each entry without a version, as a CPE vendor and product or a purl type
and name:

```yaml
scan-identity: [cpe:2.3:a:oracle:mysql, pkg:golang/github.com/coredns/coredns]
```

Use the flow list form shown: the metadata parser reads no block lists or inline
comments. A CPE entry is matched through NVD by the stock matcher; a Go purl is
matched through GHSA, and its version gets a `v` prefix. A scoped npm package
percent-encodes its scope (`pkg:npm/%40scope/name`); the injected package is
named `@scope/name`, the spelling GHSA uses.

A bundled component whose version differs from the recipe version appends
`@vars.<name>` to its entry, naming the melange var that holds its release
version. Each entry is then versioned from its own var:

```yaml
scan-identity: [cpe:2.3:a:getambassador:emissary-ingress, cpe:2.3:a:envoyproxy:envoy@vars.envoy-version]
```

Only the `@vars.<name>` form is accepted; a literal version is still rejected.
Keep the var's `# renovate:` annotation so a bump moves the scanned version with
no second version string to keep in sync. A missing var, or one whose value is
not a release version, fails the build rather than scanning the wrong version.
The suffix needs a melange recipe: a pure APKO identity is versioned by its
`scan-package`.

An asserted identity must be correct. A wrong vendor, product, or module path
scans nothing and silently blinds the gate again, because nothing checks the
declaration against the software. Take the CPE from the NVD CPE dictionary and
the module path from the `module` line of the upstream `go.mod`, then confirm
with a scan of the built SBOM at an older, known-vulnerable version that findings
appear. Declare the main software only, not its bundled dependencies, and expect
NVD ranges to be coarse. The field needs an image-local `melange.yaml`, or a pure
APKO image with `scan-package` (below); patched images are scanned from their
real package databases. A CPE entry
is matched through NVD only. A Go purl is matched through GHSA only, so declare
both when the software has CPE-only advisories. A `metadata.yaml` edit that declares
`scan-identity` selects its image for a build and is part of the image's input
fingerprint; other metadata edits stay catalog-only. An edit to
`scripts/scan_identity.py` or `scripts/trim_sbom.py` builds one sample melange
image and the first pure APKO image that declares an identity, as shared
pipeline changes do.

The allowlist is a temporary exception for images that predate the rule, except
for the permanent `no-feed` kind described below. It is one file per image in
`scripts/scan_identity_allowlist.d/`, named after the context with `/` written as
`__` (`images__elixir__1.17`). The first line is the follow-up: `identity`,
`go-version`, `unverified`, or `no-feed`; the rest is the reason. Except for
`no-feed`, it may only shrink. The image-local pull request that declares
`scan-identity` or stamps the Go main module version deletes its image's file in
the same change and nothing else: it does not edit another allowlist file or
`scripts/test_scan_identity.py`, so follow-up pull requests never conflict with
each other. `scripts/check_scan_identity_allowlist.py` (in `lint`) fails a change
that adds a file there, comparing against the pull request or merge group base;
the only exception is a file whose first line is `no-feed`, which `FROZEN_NO_FEED`
bounds instead. `scripts/test_scan_identity.py` rejects a `no-feed` entry outside
its immutable `FROZEN_NO_FEED`, any other entry outside its immutable
`FROZEN_BASELINE`, an entry for an image that declares an identity, and an entry
for a missing or disabled image. Native coverage of an allowlisted image logs
"stale allowlist entry".

`no-feed` marks an image whose main software has no CPE (NVD), GHSA or OSV
record, so no identity can be declared without inventing one. It is not a pending
follow-up. For these images the gate covers dependencies and OS packages only,
not the main software. Currently `cassandra-reaper`, `jupyterhub-k8s-hub`, `keycloak-config-cli`,
`kubernetes-reflector`, `linkerd-proxy`, `opensearch-dashboards` and `sonar-scanner-cli`.
Adding another needs a deliberate edit of the immutable `FROZEN_NO_FEED` set in
`scripts/test_scan_identity.py`, in a prerequisite pull request with the evidence
that no feed exists; `FROZEN_BASELINE` is not touched. The allowlist file itself
then follows:

- For an image already on the allowlist (for example `unverified`), change the
  first line of its existing file to `no-feed` in the image's pull request; do not
  add a second file.
- For an image that does not exist yet, add its `no-feed` allowlist file in the
  pull request that adds the image, since the test rejects an entry for a missing
  image.

#### Pure APKO images

A pure APKO image (an `apko.yaml` and no `*melange.yaml`) is scanned from its
real Wolfi package database. Grype matches each apk through the Wolfi secdb,
which reports fixable findings, and through CPEs Syft guesses from the apk name,
which never carry a fix version. When Wolfi has no secdb entry for an upstream
CVE and the guess names the wrong vendor or product (`mosquitto:mosquitto`
instead of `eclipse:mosquitto`), the gate cannot see the main software. Such an
image may opt in by declaring the upstream identity and the Wolfi package that
ships it:

```yaml
scan-identity: [cpe:2.3:a:eclipse:mosquitto]
scan-package: mosquitto
```

The entries follow the rules above. There is no version to declare: before the
gate scans and attests each platform SBOM, `scripts/trim_sbom.py` calls
`scan_identity.apply_apko()`. It finds the pure APKO image built under that
build name (`dist/NAME`, or `NAME-FLAVOR`) from a committed lock byte-identical
to the lock the build used, and versions the identity from the `scan-package`
apk in that SBOM. An undeclared image with the same build name and lock makes the
build ambiguous and fails it, so an image never inherits another image's
declaration. The `-rN` epoch is dropped, and a
`_gitYYYYMMDD` snapshot suffix is versioned as the release it was cut after, so
`3.12.16_git20261030-r0` scans as `3.12.16`. The identity therefore always
matches the shipped package and moves with every lock refresh. `gen_matrix.py`
rejects `scan-package` without `scan-identity`, on a melange image, when any
committed `*apko.lock.json` of the image does not install it on every
architecture it locks, or when its locked
version has another suffix (`_p1`, `_rc1`), which has no reliable upstream
spelling. The build fails closed when the SBOM lists the package at a version the
lock does not hold.

Opting in is image-local: other images' input fingerprints and SBOMs do not
change. Expect the declared identity to surface CVEs that the Wolfi secdb does
not list. Each one is real until shown otherwise: bump the Wolfi package if a
fixed build exists, build the fixed release in the image otherwise, and use a
version-pinned `.grype.yaml` ignore with a sourced reason only for a proven
Wolfi backport or a wrong match.

### Published version authority

A build artifact owns the version it publishes; metadata never carries a second
editable copy of it.

- A source-built Wolfi image derives its published version from `melange.yaml`
  `package.version`. Its `versions` entry declares only channel granularity:
  one component publishes a major channel, two publish `major.minor`, and three
  publish the exact version. An etcd bump from `3.6.14` to `3.7.1` therefore
  publishes `3.7` with no metadata edit.
- A non-numeric entry such as `latest` or `wolfi` is a literal channel and
  publishes verbatim.
- A pure APKO image has no `melange.yaml`, so its `versions` entry stays the
  authoritative channel or version. A directory whose only recipe is a flavor
  helper such as `fips.melange.yaml` is treated the same way, because that
  recipe packages activation glue rather than the runtime source.
- `major` opts in to a floating major tag. Its value is derived from the
  published version, and a declared value that names a different major fails
  `lint`, so the floating tag can never point at another major. A cross-major
  transition therefore updates `major` in the same reviewed pull request; it
  never automerges.
- A source-built image whose APK version syntax differs from upstream syntax
  declares `vars.upstream-version` in `melange.yaml`. That marker is the only
  documented exception: the `versions` entry stays authoritative and nothing is
  derived. Today only the quarantined `enabled: false` tidb definition uses it,
  where `package.version` is `9.0.0_beta1`, the checkout tag reads
  `vars.upstream-version`, and `versions` states the upstream spelling. Renovate
  updates `vars.upstream-version` with `expected-commit` for that layout, so
  reconcile all three fields in one reviewed pull request before enabling such
  an image. Without the marker, an APK-only version syntax fails `lint`.
- A nested `images/<name>/<stream>/` directory owns its stream. The derived
  version must stay inside it, so a minor or major transition renames the
  directory in a reviewed pull request instead of silently republishing another
  stream from the same path.

Transitional contract: existing numeric `versions` entries stay exactly as
written, because only their component count is load-bearing for a source-built
image. The numeric text is transition support, not the final shape: it still
reads like a version while only its granularity is used. Removing it is a
single mechanical migration that replaces each source-built entry with an
explicit granularity token and updates `parse_metadata`; land it as its own
reviewed change once no image needs the numeric form. Final contract: metadata
states granularity or a literal channel and never restates a version that
`melange.yaml` or `source.yaml` already declares. Numeric melange package names
and their APKO references remain stable legacy identities and are not part of a
version transition.

A version-authority change moves a published identity, so `main` regenerates
its matrix with `--published catalog.json` and rebuilds any image whose current
identity the published catalog does not carry yet. Until that replacement is
published, `scripts/build_catalog.py` keeps the superseded catalog entry instead
of pruning it, and prunes it only once the replacement is present.

### Preflight

Before creating parallel image branches:

- Identify shared matrix, catalog, scanner, flavor, or build changes. Land those
  in one prerequisite pull request first.
- Choose `wolfi` for a new runtime and `patched` when the image must preserve
  load-bearing upstream behavior. For a Wolfi image, use Melange to rebuild
  components that package-manager patching cannot fix.
- Resolve both target architectures and inspect current vulnerability evidence
  before writing the image definition. CI performs the authoritative amd64 and
  arm64 scans, and `build-gate` aggregates their results.
- Use the registry family in `metadata.name`; keep versions and variants in
  `versions`, `flavors`, and the directory name.
- Mark FIPS as required, not applicable, vendor-specific, or blocked before
  implementation. When both plain and FIPS flavors are supported, they must use
  the same source version and preserve the same user-facing runtime contract.

Do not publish or waive a fixable finding. The one owner-approved exception is
the version-pinned `.grype.yaml` ignores for the `tar` 7.5.21 that npm bundles in
`nodejs` 22 and `node-22-slim`, until npm supports `tar` 8. New advisories for that
version rated low or moderate may join it; high or critical ones, and any other
exception, need the owner's decision. The gate proves only that the pinned
Grype run reported zero findings with an available fix for the candidate digest
and platforms; it is not a zero-CVE claim.

- A candidate is admissible only with a remediation hypothesis and preflight
  evidence for license and redistribution, an allowed registry, an immutable
  source bound to the canonical publisher or verified upstream signatures and
  checksums, exact amd64 and arm64 child manifests, likely zero-fixable
  feasibility, a runtime contract with a negative test, and an expected
  build-duration class.
- Patched sources are currently limited by `scripts/gen_matrix.py` to `docker.io`,
  `registry.k8s.io`, `docker.elastic.co`, and `ghcr.io`. Land any allowlist change
  as a reviewed prerequisite before admitting a candidate.
- Treat runner allocation and execution as separate budgets. Queue starvation is
  not fixed by increasing build retries or execution timeouts.

### Runtime tests

The smoke test must verify the behavior the image promises, including applicable
OCI user, command, signal, paths, ports, volumes, and working directory.

- Wait for real readiness and assert response or protocol content.
- Exercise persistence and upgrades for stateful images.
- Test native extensions or plugins when the image promises them.
- Include negative cases for invalid metadata, unsupported paths, or unsupported
  architectures when the build has those boundaries.
- Make failures identify the broken assertion; avoid silent `&&` chains.
- Keep scripts executable and APKO configs, metadata, `source.yaml`,
  `melange.yaml`, and lockfiles mode `100644`.

Run native-architecture runtime checks locally. Leave non-native builds and smoke
tests to CI; do not use local emulation.

An `enabled: false` definition is quarantined work, not supported catalog
coverage. Record its blocker and unblock condition in the pull request and
revalidate it before enabling.

### Native arm64 compile

Source-built Wolfi images (any variant with `melange.yaml` or `<flavor>.melange.yaml`)
compile each architecture on a native runner. Emulated compiles took hours: before
this change influxdb needed about 2h46m, deno 2h51m, and vector 1h38m for one run;
their rows now finish in about 9 to 16 minutes.

- `scripts/gen_matrix.py` marks every such row `source_built`. The `matrix` job
  derives a second matrix from those rows, and the `native-arm64` job runs
  `scripts/build_candidate.sh` with `NATIVE_ARM64_ONLY=true` on an arm64 runner.
  It compiles arm64 only, with a job-local ephemeral key, and uploads
  `dist/<build>/packages` as `native-arm64-<name>-<tag_version>`. It has
  `contents: read` only and no QEMU.
- `validate` and `publish` download that artifact, set `PREBUILT_ARM64`, compile
  amd64 only, merge the arm64 tree into `dist/<build>/packages`, and pass the arm64
  public key to `apko lock` and `apko build` with `--keyring-append`. apko assembly,
  SBOMs, scans, smoke tests, signing, provenance, and tag promotion are unchanged.
- A recipe needs no change. It must build natively on both architectures, so do not
  hard-code a host architecture or rely on running the other one. Pure APKO and
  patched rows have no native job.
- Failures stay per image. A failed or cancelled native row leaves its own image
  row to fail on the missing artifact; unrelated images in the same run still build
  and publish. `publish` starts after every native row in the run has finished, so
  one slow compile delays the others.
- QEMU remains in `validate` and `publish` only to execute arm64 smoke tests. The
  patched track still patches arm64 under QEMU.
- `scripts/cancel_stalled_jobs.sh` cancels the whole run (GitHub has no job-level
  cancel) once a `validate`, `publish`, or `native-arm64` row has had no runner for
  20 minutes, then fails `stall-guard`. Rows still executing are cancelled with the
  run, and catalog catch-up then dispatches automatically (see "Automatic catch-up" in
  `docs/CATALOG_RECOVERY.md`). It stays pending until a `validate` or `publish` row
  exists. Its job timeout must stay above every job it watches: `native-arm64` and
  `validate` are capped at 60 minutes, `publish` (main only) at 300, and `stall-guard`
  at 310. A hung `validate` row therefore ties up the run's concurrency group for one
  hour, not five.

Do not give the arm64 key the amd64 key's file name. An APKINDEX signature embeds the
signing key's file name and apk resolves the key by that name, so the native job
generates `melange-arm64.rsa` and the image job trusts `melange-arm64.rsa.pub`.
Copying the public key under another name does not work.

To debug a native failure, open the `native-arm64 (<image>, ...)` job: its
`Build arm64 packages` step is the same `build_candidate.sh` melange build that the
image job runs for amd64. If the image row reports `Download native arm64 packages`
failing, the native row for that image did not produce its artifact.

### Renovate coverage

Renovate runs from two configurations. The Renovate GitHub app reads
`renovate.json`. The hourly self-hosted workflow
(`.github/workflows/renovate.yaml`) reads only `.github/renovate-apk.json`
through `.github/renovate-global.json`.

Image security floors and other pins are not advanced merely because newer
versions exist, but source-built images follow their published stream (see
`docs/POLICY.md`). `renovate.json` therefore disables every ordinary update
type under `images/**`, `packages/**`, and `patched/**` except melange source
dependencies (dependency type `source`) and smoke-test peer digests (dependency
type `test-peer`, digest updates only). Renovate opens two kinds of pull
requests for those paths: OSV vulnerability alerts on annotated security floors
(Go, npm, crate, Maven, and similar pins), and source version bumps, one recipe
per pull request. Minor and patch source bumps automerge after the required
checks and review, even when they move the published stream; major bumps wait
for a reviewer to merge them.
Keep external sources in these layouts:

- A patched image must declare adjacent `image:` and `digest:` lines in
  `patched/<name>/source.yaml`. Keep the intended major version in the image
  tag. No Renovate manager reads this file; a new upstream digest is an
  image-local pull request. This file is authoritative for the upstream image
  and published version; do not duplicate either field in `metadata.yaml`.
  An optional `patched/<name>/trivy-library.yaml` is a Trivy config for the
  library scan that feeds Copa. Use its `scan.skip-files` to keep a library
  version that `post-patch.Dockerfile` pins on purpose. It does not affect the
  image gate, which scans with Grype.
- A source-built Wolfi image keeps `package.version` with an inline
  `# renovate: datasource=... depName=...` annotation, and exactly one
  `git-checkout` step consumes that version: an HTTPS `repository:`, then a
  `tag:` built from `${{package.version}}` (or from a var-transform of it), then
  the full peeled commit in one of two forms:
  `expected-commit: <40 hex>`, or `expected-commit: ${{vars.source-commit}}`
  with `source-commit: <40 hex>` under `vars:`. The melange source manager in
  `renovate.json` reads the version and commit as one dependency. It resolves
  both from the checked-out repository's git tags, using the annotation's
  `versioning=` and `extractVersion=`; without `extractVersion=` it derives one
  from the literal text around `${{package.version}}` in the tag. Its single
  replacement rewrites the version and every copy of the commit below the
  version line, so an ldflags stamp of the same commit moves with it. If the new
  tag's commit cannot be resolved, the branch fails rather than producing a
  version-only change that `expected-commit` would reject.
  `scripts/test_melange_source_pins.py` rejects a recipe that breaks this
  layout. A var-transform tag, or a tag prefix or suffix with regex
  metacharacters, needs an explicit `extractVersion=` on the annotation. When
  you bump a source version by hand, change the commit in the same edit; read
  the peeled commit with
  `git ls-remote <repository> 'refs/tags/<tag>' 'refs/tags/<tag>^{}'` (the
  `^{}` line wins for an annotated tag). For this layout `metadata.yaml`,
  melange package names, and APKO package references must not need an edit in
  the same pull request. A smoke test needs no edit when it derives its expected
  primary version from the image or the recipe; a test that hardcodes that
  version, or asserts a bundled tool version, still changes with the bump.
- A second source checked out next to the main one (for example envoy in
  `images/emissary`, step-cli in `images/step-ca`, jellyfin-web and FFmpeg in
  `images/jellyfin`) keeps `<name>-version` (or `<name>-tag`) with an inline
  annotation and `<name>-commit: <40 hex>` after it under `vars:` (comment lines
  may sit between them), and its `git-checkout` uses
  `tag: ...${{vars.<name>-version}}...` and `expected-commit: ${{vars.<name>-commit}}`.
  The secondary source manager in `renovate.json` lists each recipe and var name
  explicitly (Renovate's regex engine has no backreferences to pair them) and
  rewrites the version and commit together, as a `source` dependency. Add the
  recipe and name there when you add such a pin; `scripts/test_melange_source_pins.py`
  fails a recipe with an uncovered secondary pin, and a covered recipe whose
  secondary pins and match strings disagree.
- An `apko.yaml` value that must equal a secondary pin (for example
  `TRIVY_VERSION` in `images/harbor-scanner-trivy`, which the adapter reports
  as the scanner version) carries the pin's annotation verbatim. The companion
  manager in `renovate.json` lists each such `apko.yaml` and resolves the value
  as a `source` dependency of the same GitHub repository, so it gets the pin's
  update and branch and both files change in one pull request.
  `scripts/test_melange_source_pins.py` fails an annotated `apko.yaml` value
  that the manager does not cover, or one whose annotation, value, or
  repository differs from its pin.
- A smoke-test peer image in `images/datadog-cluster-agent/tests/test.sh` uses
  `registry/repository:tag@sha256:...`. The tag names the stream; Renovate
  moves only the digest within it, weekly, as a review-required pull request
  that never automerges. Extend the manager's file pattern to
  cover another test script.
- A workflow helper image must use `image: registry/repository:tag@sha256:...`
  in `.github/workflows/*.yaml`. A tagless digest is treated as the registry's
  `latest` tag.

If an external source cannot use one of these layouts, extend `renovate.json`
in the same pull request. Pure APKO images have no upstream OCI image version;
their reviewed `apko.lock.json` remains the update boundary, refreshed by
`.github/workflows/apko-lock-refresh.yaml`.

- Exact Wolfi package pins in a pure image's `apko.yaml` use the APK datasource.
  The hourly Squawk-authenticated workflow loads `.github/renovate-apk.json`,
  groups non-major updates per image, and regenerates the adjacent
  `apko.lock.json` on the same branch before opening the review-required pull
  request. Major updates stay disabled because they also require coordinated
  metadata or directory changes. Use the manual APKO lock refresh workflow for
  unpinned package drift.

Update policy lives in `renovate.json`, not in a second copy of a version
string. A hard stream boundary lives in the annotation's `versioning=` regex
(for example `regex:^(?<major>2)\.(?<minor>\d+)\.(?<patch>\d+)$`), not in
duplicated `allowedVersions` strings; Renovate never sees releases outside it.
A nested `images/<name>/<stream>/` directory is the structural signal for a
parallel stream.

Melange source dependencies carry the dependency type `source` and their own
package rules, which keep them off the security-floor path. The published stream
is the width of `versions:` in `metadata.yaml`, and it decides what may
automerge:

- `versions: [X.Y]` (the default) or `versions: [X.Y.Z]`: patch and minor bumps
  automerge, including the ones that move the published stream; major bumps
  open a pull request without automerge. Minor and patch are separate pull
  requests so a patch is never held behind a stream change.
- `versions: [X]`: patch and minor bumps automerge; major bumps open a pull
  request without automerge. The recipe must be listed in the major-stream
  rule of `renovate.json`.
- A literal or `vars.upstream-version` channel, or `enabled: false`: no bump
  automerges. The recipe must be excluded by name from the automerge rule.

`scripts/test_melange_source_pins.py` derives both lists from `metadata.yaml`
and fails lint when `renovate.json` disagrees, so a new image, a changed
`versions:` width, or a disabled image needs the matching `renovate.json` edit
in the same pull request. Automerge means GitHub auto-merge through the merge
queue: the `lint`, `build-gate` (build, smoke test, zero-fixable scan), and
`apk-gate` checks and an approving review still apply. To protect the runner
pool, source pull requests are capped at 5 open and 2 created per hour, are
created only between 19:00 and 07:00 UTC, and are rebased only on conflict.

A pure APKO image publishes the stream in `versions:` but installs a Wolfi
package, so Wolfi decides when that stream ends. When a lock refresh or pin bump
moves the package past the published `X.Y`, roll the stream forward in one
image-local pull request: set `versions:` to the new stream, update the test's
version expectation, and regenerate the lock. The previous tag stops updating.
Do not hold it on a frozen pin: Wolfi publishes no further builds for a
superseded minor line, so a frozen pin goes stale against the zero-fixable gate.
Keep a parallel stream only when Wolfi ships a separate package line for it,
such as a versioned `<name>-<X.Y>` package, and add it as its own
`images/<name>/<stream>/` directory.

A source-built image rolls forward the same way. When its findings are fixed
only in a later upstream line and the published line gets no fix release, move
the recipe, `versions:`, the Renovate annotation, and the tests to the fixed
line in one image-local pull request. The previous tag stops updating. For a
nested `images/<name>/<stream>/` image, rename the directory to the new stream,
or, when a sibling directory for that stream already exists, disable the old
one in its favor. Either way, update the `renovate.json` entries for that path
and every other reference to the old directory, such as a sample in
`scripts/gen_matrix.py`, in the same pull request; these companion edits are
not an owner decision. Do not ask first and do not start carrying backports to
hold the old line. A stream whose description already promises security
patches, such as `images/python/3.11`, keeps them.

A `needs-owner` issue is assigned to the owner named in the `AUTOMATION_OWNER`
repository variable, which is how they are notified.

A roll needs an owner decision only when it does one of these. Label the issue
or pull request `needs-owner`, state the options and a recommendation, and
continue with other work:

- it crosses a major version;
- it removes something the image description or test promises;
- it needs a new APK repository release;
- it needs a shared pipeline, script, or workflow change.

Every pure APKO image must assert its published stream in its test: read the
locked package version from `apko.lock.json`, read the stream from
`metadata.yaml`, and fail when the locked version is not inside that stream. The
tag is taken from `metadata.versions[0]`, so this is the assertion that catches
a crossing: comparing the lock with the installed binary cannot, because both
move together. `images/conda/tests/test.sh` is the reference. Without it a lock
that crosses a minor line passes CI silently and the published tag changes
version under its users. `images/nginx` (`versions: [1.31]`) and
`images/memcached` (`versions: [1.6]`) currently have no such check and should
gain one before their next refresh. Do not rely on a `--version` flag either: it
is not universal (`nginx` uses `-v`/`-V`), and it reports the binary, not the
stream.

Versioned `go get` overrides are compatibility constraints rather than upstream
image versions. A Go module major upgrade changes its import path and requires a
source migration, so Renovate only updates these overrides within their current
major version.

### Vulnerability remediation rebuild

The Image Dashboard reports exact image streams as `NAME@VERSION`. When the
committed inputs can already consume the listed fix, rebuild only that stream
from `main` through the normal publication workflow:

```sh
gh workflow run build.yaml --ref main -f image=nats@2
```

The target is exact and cannot be combined with `base-sha` recovery. An unknown,
disabled, or ambiguous stream fails during matrix generation. The selected
stream alone bypasses a recent receipt; it still must pass its build, smoke test,
and zero-fixable scan before any tag moves. If source, recipe, dependency, or
lock inputs must change first, open one image-local pull request instead.

The daily monitor (`.github/workflows/monitor.yaml`) classifies every consolidated
finding from repository metadata and the exact build inputs before acting. It fails
closed for unknown, disabled, ambiguous, or unsupported inputs and records those
findings in its summary without hiding them. Patched streams preserve the exact
`build.yaml` rebuild route; if that cannot consume an operating-system fix, the
adjacent upstream digest remains Renovate's separate remediation path. A Go module
finding in a Wolfi recipe receives the same exact rebuild route only when that exact
recipe invokes `go/remediate`; other language-package findings remain blocked rather
than causing speculative source edits.

The daily scan must complete all shards, not only report successful ones. After
every run, `scripts/monitor_health_alerts.py` reconciles one `main-failure` issue
for scan failures: it creates or reopens it on failure and closes it when every
shard succeeds. The issue links directly to the failed monitor so interrupted
attestation or Grype scans cannot silently leave unrelated streams stale.

Before dispatching any Wolfi APK route, the classifier verifies the configured Wolfi
signing key against the signed `APKINDEX.tar.gz` for both `x86_64` and `aarch64`. It
loads each architecture index once and groups exact package/version lookups across
findings, streams, and flavors. A finding proceeds only when at least one exact fixed
version advertised by the scanner is present in both indexes. An unavailable version
is reported with its package, required fixed version, and missing architectures, and
suppresses every action sharing that recipe or pure-APKO input set. It does not
suppress an independent flavor with different build inputs. A failed download,
malformed index, or invalid signature blocks Wolfi APK remediation; it never
suppresses patched-image routing.

Pure APKO findings are deduplicated by their selected config and committed lock while
retaining every exact stream and flavor in the controller summary. The monitor queues
one serialized APKO refresh controller run for its selected input list, never one
workflow run per finding or image. A local Melange package can instead receive an
image-local review pull request only when the finding is for that exact local package
identity and it names exactly one higher APK epoch of the same package version. Wolfi
need not publish that APK, because the recipe is built here, but the signed index query
must still succeed. That proposal changes only `package.epoch`; it never guesses an
upstream version. One proposal supersedes an otherwise redundant exact rebuild for the
same stream. Every other local-package shape remains blocked and loud.

### Pure APKO lock refresh

`.github/workflows/apko-lock-refresh.yaml` keeps committed pure APKO locks current from
`main`, never from a pull request event. Monitor requests supply a validated JSON list
of exact config and lock inputs; its daily schedule discovers every pure APKO input.
Each controller run processes image contexts serially.

- `scripts/gen_apko_lock_targets.py` discovers every enabled Wolfi variant whose
  build consumes a committed lock: no `melange.yaml` and no
  `<flavor>.melange.yaml`, because a recipe-backed variant resolves its lock
  during the build from an ephemerally signed local package. A pure APKO variant
  missing its committed lock, or holding a config that still needs build-time
  substitution, fails `lint`.
- `scripts/refresh_apko_locks.sh` regenerates each lock with the pinned apko from
  `scripts/install_image_tools.sh` against the signed repositories the config
  declares, and proposes it only when the regenerated bytes differ. Locks stay
  committed and reviewed; publication never resolves packages dynamically.
- One image gets one branch, `apko-lock/` plus its context with `/` replaced by
  `-`, such as `apko-lock/images-go-1.26`, and one pull request. Images are never
  combined and the automation never writes to `main`. Review the package delta like
  any other image pull request; merging rebuilds and republishes only that image.
- A refresh is a no-op only when the branch diff against `main` holds exactly the
  current lock paths with exactly the current contents and one open pull request
  exists, so an unchanged image is not rebuilt. Any other branch state, including a
  stale extra path left by an earlier delta, is reset by one fresh commit on the
  current base. An identical branch whose pull request was closed gets a new pull
  request without rewriting the branch, and more than one open pull request for the
  branch fails the run instead of passing as a no-op.
- An image whose lock cannot be resolved, such as a pin Wolfi no longer publishes, gets
  one `main-failure` issue titled `Lock refresh failing: <image>`, opened or updated with
  the apko error and dispatched to the maintenance agent. It is reopened if the failure
  returns, and closed when a full refresh (no `targets` input) next locks it successfully. The title differs from
  `Main build failing:`, so the daily build-failure job leaves these issues alone.
- The workflow mints a short-lived GitHub App token with `contents: write` and
  `pull-requests: write`. The default workflow token is refused because a pull request
  it opens never starts the required `lint`, `build-gate`, and `apk-gate` checks. Without
  the App credentials the refresh fails closed and proposes nothing.

### Rust vulnerability remediation

A Cargo image resolves fixable crate advisories with the shared
`cargo/remediate` pipeline instead of handwritten `cargo update` pins.

- The pipeline installs the pinned `cargo-audit` crate version into a temporary
  tool root and uses `cargo audit --json` only to discover advisories. Omnibump
  is the only dependency graph mutation engine; `cargo audit fix` and raw
  `cargo update` are not remediation paths.
- The checkout is untrusted input, so the audit runs from a controlled directory
  outside it with its own `HOME` and `CARGO_HOME`, an explicit advisory database
  path and URL, and an absolute lockfile path. A repository-local
  `.cargo/audit.toml` therefore cannot ignore advisories, lower the severity
  threshold, or redirect the database, and the reported `settings` are validated
  so any override fails the build. Yanked-crate checking is off because it is a
  diagnostic that would reintroduce a registry trust surface.
- Audit exit status 0 means clean and 1 means valid findings. Any other status,
  a missing or malformed report, or an output that contradicts the status is a
  scanner failure and surfaces the audit's stderr.
- Only `vulnerabilities.list` drives mutation. Before selecting fixes, the
  pipeline asks locked `cargo metadata` for the configured target and feature
  selection, then follows normal and build edges from `resolve.root` for a
  package manifest or `workspace_default_members` for a virtual workspace.
  Dev-only, target-inactive, and unselected optional dependencies stay audit
  diagnostics and are never sent to omnibump.
  Unmaintained, unsound, and yanked warnings are also printed once as
  diagnostics.
- Each finding contributes the lowest exact version satisfying the advisory's
  patched requirements, including across a SemVer boundary, honoring bare,
  caret, tilde, and exact upper bounds plus disjoint ranges. An `unaffected`
  floor is only a fallback when no patched release is reachable upward, because
  an unaffected range often names releases years older than the fix.
- Candidates are requested as explicit `crate@current=fixed` pins per vulnerable
  locked version. This keeps duplicate compatibility lines distinct while all
  pins for a pass reach omnibump in one coordinated invocation with
  `--fail-on-unapplied-pins`; the audit then reruns to a bounded fixed point.
- Only a finding with no fixed or newer-unaffected release is reported as
  non-blocking. These all fail loudly: a fix that requires a downgrade, a fix
  behind a strict `>` bound that names no exact release, any move from a stable
  release to a prerelease, a prerelease move outside its existing major/minor
  train, an unsupported or unsatisfiable requirement, a known fix that omnibump
  cannot land, a downgraded locked instance, a pass with no lock progress, and
  pass-limit exhaustion. A strict bound means a fix demonstrably exists that
  this pipeline will not guess at, so the recipe owns that decision.
- Crate identity carries its lock source. Cargo metadata packages and audit
  findings must correlate exactly to `Cargo.lock` by name, version, and source.
  Malformed graphs, missing roots, unknown targets, uncorrelated package
  identities, replaced entries, and shipped pins ambiguous across several
  sources fail instead of claiming remediation.
- The recipe passes `features`, `default-features`, and `target` matching its
  subsequent build. The target defaults to Cargo's `host-tuple`, and default
  features remain enabled unless explicitly disabled. The same selection is
  enforced for Cargo metadata and omnibump's internal metadata/tree queries.
  Remediation ends with locked metadata using that selection plus locked
  `cargo fetch`; the recipe still owns its `--locked` build.
- The recipe environment provides the Rust toolchain, and the pipeline declares
  its own omnibump and Python runtime. Editing the shared implementation
  invalidates every consuming image fingerprint and validates against one
  consuming image. The final `fixable=0` image gate is unchanged and remediation
  records no extra evidence artifact.
- `scripts/test_cargo_omnibump_contract.py` proves the real omnibump Rust CLI
  contract in a digest-pinned ephemeral container: flag support, a direct
  SemVer-boundary update, a transitive update, a pin the graph refuses, and two
  unsatisfied compatibility lines for one crate landing from explicit pins in
  one invocation. It reports SKIPPED when no container runtime or registry is
  reachable locally, and fails instead of skipping under `CI`.

## Style

- Use keyboard-only ASCII characters in prose, comments, and documentation.
- Pin every third-party GitHub Action to a full commit SHA with a version
  comment.
- Keep job permissions empty by default and opt in per job.
- Use shell scripts compatible with POSIX `sh`.
- Run `./check` before requesting review. It bootstraps the pinned Devbox
  toolchain and runs the same lint suite as CI.

## Review and merge

- Keep image pull requests image-local. A shared-file change needs a prerequisite
  pull request with one owner.
- Reply to every review thread before resolving it. Add a regression test for a
  review-caught behavior bug.
- After the final push, wait for automated reviews and perform a paginated scan
  that confirms zero unresolved threads.
- On pull requests, require `lint`, every affected image and APK validation,
  `build-gate`, and `apk-gate` to pass.
- Classify auxiliary checks from branch protection. Do not treat every red check
  as a required check.
- If `main` advances during a long PR build and up-to-date protection requires a
  new head, cancel the obsolete run, rebase once, and validate only the current
  head.
- The merge queue reruns `lint` and validates the changed-image and APK
  matrices, but intentionally skips artifact builds. `main` rebuilds and
  publishes affected images after merge.
- Merge prerequisite pull requests before dependent image pull requests.
- Completion requires the GHCR digest, signature, SBOM, and provenance, plus a
  public catalog entry with the matching source SHA and `fixable=0`. For a stale
  catalog, first rely on the automatic catch-up dispatched from the validated
  live catalog source SHA after a failed `main` build. Catalog source-run failure
  must remain loud. Use the documented manual delta recovery only when the
  automatic path cannot complete.
- `build-gate` only warns when a `main` run publishes some images but not others, so
  `.github/workflows/main-failures.yaml` checks trusted `main` Build runs daily and
  after every `main` Build run, from
  their `native-arm64` and `publish` job conclusions. An image that failed three
  consecutive runs, or has failed for more than 24 hours without a later success,
  gets one `main-failure` issue, reopened or updated instead of duplicated. The issue
  closes on that image's next successful `main` build. Pull request and merge queue
  runs never count, and a cancelled or timed out job is a failure. Any other workflow
  failing on `main` (push, schedule, dispatch or workflow_run runs, by the same three runs or 24
  hours rule) gets one `Main workflow failing: <name>` issue with run links, closed
  on its next success; per-issue or per-pull-request workflows, the monitor and lock refresh are
  skipped. Each open CodeQL code scanning alert gets one `code-scanning` issue,
  closed when the alert is fixed or dismissed. All three start the maintenance agent.
- `.github/workflows/agent.yaml` starts the maintenance agent on an issue. Open an
  issue to ask for an image change: when its author has write access the agent
  starts on it with no label, and answers with a pull request or a comment that
  says what an owner has to decide. A comment that starts with `/agent` from a
  person with write access is the owner's decision: the agent runs again and
  carries it out, also on an issue labelled `needs-owner`. Changes outside
  `images/`, `packages/` and `patched/` are still refused, except new
  `.grype.yaml` ignores: `scripts/check_grype_additions.py` admits only added
  entries pinned to one package version with a reason that cites an https link
  or a full commit id, and an agent pull request that removes a `.grype.yaml`
  line needs a reviewer.
- `.github/workflows/bot-pr-failures.yaml` sweeps every six hours, oldest first, for red bot pull requests
  (`renovate/`, `renovate-apk/`, `apko-lock/`, `local-package-revision/`) that a known
  bot opened, whose commits are all GitHub-signed bot commits, that are at least six
  hours old, and whose head failed `lint`, `build-gate` or `apk-gate` (or never got
  one of them) with no check pending. Only a pull request on which a bot enabled
  auto-merge is handed over: Renovate leaves a major, literal-stream or
  disabled-image bump without auto-merge, so it stays red for a person. Each gets
  one `Bot pull request failing: #N` issue labelled `bot-pr-failure`, which pins the
  head it checked, and one maintenance agent run; the agent fixes on `main` or opens
  a replacement pull request built on that pinned head, and never pushes to the bot
  branch. The agent gate and the publish step refuse a bot pull request that moved
  or lost its auto-merge. The issue closes when the bot pull request closes, merges
  or turns green; a new head that still fails (the daily lock refresh) keeps the
  issue and is pinned instead. A merged replacement whose body says `Supersedes #N` closes
  the bot pull request, and any other merged agent fix labels a Renovate pull
  request `rebase`. A pull request that a person with write access opened, not a
  draft, whose gates failed a day ago with nothing pending, gets one
  `Pull request failing: #N` issue labelled `pr-failure` and one agent run. The
  agent works on its pinned head and proposes an image-local fix as a pull request
  into that branch, linked on the person's pull request; it never pushes to,
  merges into or closes their branch. Anything else goes to an owner. The issue
  closes when their pull request turns green, merges or closes. The same sweep restarts the agent on open bot-opened
  `main-failure` and `code-scanning` issues, `blocked-upstream` issues labelled `recheck-due`, and
  `bot-pr-failure` and `pr-failure` issues the agent never answered, that had no agent run in 24
  hours, unless the latest answer names a `blocked-upstream` issue that is not due.
  An issue whose agent pull request has been open for 24 hours, or with three agent
  answers and no merged fix, goes to an owner (`needs-owner`) instead. At most
  five agent runs start per sweep for new issues, and five more for these
  restarts, so new red pull requests cannot starve an older issue.
- `.github/workflows/campaigns.yaml` applies one change, already merged for one
  image, to many. Open an issue labelled `campaign` with one `Exemplar: #N` line
  naming the merged pull request and a checklist of image directories
  (`- [ ] images/nginx`). The daily sweep opens one `campaign-task` issue per
  image and starts the agent on it, at most five per sweep, and ticks the box
  when the agent's pull request merges. A task still open after three days goes
  to an owner, and three tasks waiting for an owner pause the campaign. Closing a
  task by hand ticks its box.
- A review of an agent pull request by Shuni, Baz or a person with write access
  that leaves unresolved threads one of them opened starts a review revision: the
  agent fixes each thread in the image directory or explains why it does not
  apply, and the publish step adds at most one commit, then replies to and
  resolves only those threads. A fourth review that still leaves such threads
  closes the pull request and hands the issue to an owner (`needs-owner`).

## Recommended branch protection

Protect `main` in repository settings. Require pull requests, one approving
review, resolved conversations, the `lint`, `build-gate`, and `apk-gate` checks,
and the merge queue. Block force pushes and branch deletion. Repository
administrators must configure these settings because workflows cannot safely
protect their own branch.
