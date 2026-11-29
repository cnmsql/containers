# 002 — ProxySQL image

Status: proposed (2026-11-29)

The image a cnmsql `Pooler` runs: `ghcr.io/cnmsql/cnmsql-proxysql`. It follows
the instance images' supply chain ([001](001-image-supply-chain.md)); this
note covers only what differs and the contract with the operator (cnmsql
`design/046-pooler.md` sections 3 and 7).

## Why a separate image

- **The pod only needs ProxySQL.** The operator injects its own static
  `manager` binary, which supervises ProxySQL and speaks to its admin
  interface over its own MySQL driver. A pooler built on an instance image
  would ship `mysqld` and XtraBackup for nothing; one built on upstream
  `proxysql/proxysql` would be unpinned, unsigned, without SBOM or
  provenance, and not rebuilt when Debian ships a fix.
- **It moves on its own schedule.** A ProxySQL release must not rebuild the
  instance images, and a Percona release must not roll every pooler. Separate
  bake targets with their own input fingerprints (S6) give that.

## Decisions

| # | Decision | Why |
|---|---|---|
| P1 | One bake target per ProxySQL tier and distro, `proxysql-<series>-<distro>` (today `proxysql-3-0-bookworm`), in the same `docker-bake.hcl`, `default` group, plan, build, publish and signing as the instance images | One pipeline: S1, S5, S6 and S7 apply unchanged |
| P2 | Base: the instance images' pinned `debian:bookworm-slim` (`BASE_BOOKWORM`) | The Debian 12 package links `libgnutls30`, `libstdc++` and a few libraries the slim base already ships, so the install pulls nothing else; a base digest bump refreshes every image of the distro at once |
| P3 | The upstream Debian 12 `.deb` from the sysown/proxysql GitHub release, pinned per architecture by release tag **and sha256**, downloaded with `ADD --checksum` | Content-addressed: a replaced asset fails the build. Nothing is fetched and trusted at build time (the intent of S3), with no keyring to manage |
| P4 | Renovate bumps tag and checksum together (`github-release-attachments`), restricted to `v3.0.x` | ProxySQL ships three series from one repo (3.0.x Stable, 3.1.x Innovative, 4.0.x built on 3.1); the operator supports the stable tier only |
| P5 | Runs as uid `999` (`proxysql`), `/var/lib/proxysql` owned `999:0`, mode `0770` | uid 999 is what the operator runs the pod as (`poolerUID`), so a local `docker run` behaves like the pod; gid 0 + group-writable as for the instance images (arbitrary-uid platforms) |
| P6 | Not in any `ClusterImageCatalog` (S8) | Catalogs map a database series to an instance image; the operator picks the pooler image by `--pooler-image` or `spec.imageName` |

## Pins (P3)

```hcl
# renovate: datasource=github-release-attachments depName=proxysql-3.0-amd64 packageName=sysown/proxysql
amd64 = { tag = "v3.0.13", sha256 = "05b3c859…" }
# renovate: datasource=github-release-attachments depName=proxysql-3.0-arm64 packageName=sysown/proxysql
arm64 = { tag = "v3.0.13", sha256 = "5debf5c4…" }
```

`Dockerfile.proxysql` has one `FROM scratch` stage per architecture that
`ADD`s `proxysql_<version>-debian12_<arch>.deb` from the release with
`--checksum=sha256:<pin>`; the runtime stage bind-mounts the stage for the
target architecture and installs it, so the `.deb` never lands in a layer.
The version in the tags and labels comes from the amd64 tag (`v3.0.13` →
`3.0.13`). The build checks that each platform's `proxysql --version` and the
smoke test's `admin-version` report it, so an arm64 pin left behind fails on
the arm64 runner.

For 3.0.13 the pinned checksums agree with the GitHub release asset digests,
the release's `SHA256SUMS`, and the `Packages` index of ProxySQL's apt repo
(`repo.proxysql.com/ProxySQL/proxysql-3.0.x/bookworm`).

Why not ProxySQL's signed apt repo, like Percona and MariaDB (S3)? It is a
flat repo (`./proxysql_….deb`, no `dists/`), which Renovate's `deb` datasource
does not read, so the pin could not be bumped automatically; and an exact
checksum pins the bytes more tightly than a signature over a mutable index.
The release also publishes `.asc` signatures, but only for the tarballs, not
for the `.deb` packages.

## Upstream updates (P4)

A regex manager in `renovate.json` reads both `# renovate:` comments above.
`github-release-attachments` finds the asset whose checksum is the current
pin in the current release's `SHA256SUMS`, and the same-named asset of the new
release, and rewrites the tag and the checksum. A package rule groups the two
architectures into one PR (`renovate/proxysql-3.0`), allows only
`/^v?3\.0\.[0-9]+$/`, and, like every image pin, never automerges.

3.1.x and 4.0.x are published as GitHub pre-releases today, which Renovate
skips anyway; the allowed-versions rule keeps the image on 3.0.x when they
become regular releases. Moving to another tier is a new `PROXYSQL` entry
(and a new series tag), after the operator has been checked against it.

## Contents

From the package, the image keeps `/usr/bin/proxysql` only. Removed: docs and
man pages, the sample `/etc/proxysql.cnf` (`admin:admin` on `0.0.0.0:6032`; a
`proxysql` started without `-c` must not come up with default credentials),
the systemd units and logrotate config, and `/usr/share/proxysql/tools` (the
Galera checker scripts, shell and perl). The package's postinst reuses the
`proxysql` user created before it runs.

`images/proxysql-required-tools.txt` lists `proxysql`; `check-tools.sh` fails
the build if it is missing or `proxysql --version` fails.

## Smoke test

`images/smoke.sh <image> proxysql`:

1. checks the image user is `999`;
2. starts the image, with no network and as its own user, running
   `proxysql --foreground --exit-on-error -c <cfg> -D /var/lib/proxysql` with a
   config shaped like the one the manager writes (admin on `127.0.0.1:6032`,
   frontends on 6033/6034, REST API on 6070, `have_ssl`, monitor off);
3. from a second container in its network namespace, with the pinned
   `TEST_CLIENT_IMAGE` (`mariadb`, `images/common.sh`), waits for the admin
   interface and reads `admin-version` from `global_variables`, which must be
   the pinned version; then runs `PROXYSQL PAUSE`, `PROXYSQL RESUME` and the
   `stats_mysql_connection_pool` read the manager's preStop drain uses;
4. stops the container with SIGTERM and fails if ProxySQL had to be killed.

The client image is a test input only, like the BusyBox the checks mount; it
is pinned by digest and bumped with the base images.

## Tags

`tags()` from `docker-bake.hcl`, with the ProxySQL version as the server
version:

| Tag | Moves? | Points to |
|---|---|---|
| `3.0.13-202612011200-bookworm` | never | this build |
| `3.0.13-bookworm`, `3.0.13` | yes | newest build of 3.0.13 |
| `3.0-bookworm`, `3.0` | yes | newest build of the newest 3.0 patch |

Labels are the instance images' set with `co.cnmsql.image.flavor=proxysql`,
`co.cnmsql.image.series=3.0` and `co.cnmsql.image.server-version=3.0.13`.

## Contract with the operator

What the image guarantees, and all the operator may assume:

- `proxysql` is on `PATH`, at least 3.0, and accepts
  `--foreground --exit-on-error -c <config> -D <datadir>`;
- the image's user is uid `999`, and `/var/lib/proxysql` exists and is
  writable by it (the pod mounts an emptyDir there anyway);
- nothing else: the operator relies on no shell, client or entrypoint (the
  Debian base has a shell; a distroless variant would not). It sets the command (`/controller/manager pooler run`, after its
  init container copied the manager to `/controller`), runs its preStop hook
  through the same binary, and serves health from it. `CMD` is
  `proxysql --version`, so a bare `docker run` prints the version instead of
  starting ProxySQL without a config;
- the exact version is in the tag, the labels and, authoritatively,
  `admin-version`, which the manager checks before going ready.

The operator's default (`defaultPoolerImage`) should be the moving patch tag,
`ghcr.io/cnmsql/cnmsql-proxysql:3.0.13`, bumped by Renovate, the way design
046 section 7 pins a ProxySQL version.

## Non-goals

- A distroless variant. ProxySQL needs `libgnutls30` and its dependencies,
  which `cc-debian12` does not ship; `build/distroless-rootfs.sh` could
  collect them, as it does for Percona. Worth doing once the image is in use.
- A trixie (Debian 13) build. Upstream ships `debian13` packages; it is a new
  `PROXYSQL_DEB_DISTROS` entry once the instance images move.
- The 3.1.x or 4.0.x tiers, and the clang or debug package builds.
- A MySQL client or shell in the image for debugging. Use `kubectl debug`
  with an ephemeral container, as for the distroless instance images.
- Verifying upstream's GPG signatures: the checksum pin covers integrity, and
  upstream does not sign the `.deb` packages.
