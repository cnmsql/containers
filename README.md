# cnmsql / containers

Container images for [cnmsql](https://github.com/cnmsql),
a Kubernetes operator for running Percona Server for MySQL.

This repository builds the **instance image**, which is the MySQL pod the
operator runs. It is a slim, multi-version Percona Server image built from a
minimal Debian base. Rather than layering on top of the large upstream
`percona/percona-server` image, it installs only what the instance manager needs
to run: `mysqld`, XtraBackup, and a few client tools used for debugging,
replication and logical backups. Docs, man pages, locales, the `mysql-test` suite, debug builds, and
the telemetry agent are removed.

It also builds the **ProxySQL image** (`cnmsql-proxysql`), which the operator
runs for a `Pooler`. See [ProxySQL image](#proxysql-image).

## Layout

| Path | Purpose |
| --- | --- |
| [`docker-bake.hcl`](docker-bake.hcl) | The build definition and single source of truth: base image digests, exact server and backup package versions, platforms, tags and labels for every image. |
| [`Dockerfile.instance`](Dockerfile.instance) | The Percona Server instance image. |
| [`Dockerfile.mariadb-instance`](Dockerfile.mariadb-instance) | The MariaDB instance image. |
| [`Dockerfile.proxysql`](Dockerfile.proxysql) | The ProxySQL image the operator runs for a `Pooler`. |
| [`build/distroless-rootfs.sh`](build/distroless-rootfs.sh) | Collects the files the distroless Percona image adds to its base: the pinned packages and the libraries they load. |
| [`keys/`](keys) | The Percona and MariaDB apt signing keyrings. Package sources are verified against these; nothing is downloaded and trusted at build time. |
| [`images/build.sh`](images/build.sh) | Builds images for one platform and runs the tools, version and smoke checks; with `--push`, pushes them by digest with an SBOM and provenance. |
| [`images/smoke.sh`](images/smoke.sh) | Instance images: initializes a data dir, takes a physical backup, prepares and restores it, and checks the data survived. ProxySQL: starts it as the operator does and reads `admin-version` from the admin interface. |
| [`images/check-tools.sh`](images/check-tools.sh) | Fails if a binary from a tools list is missing or broken. |
| [`images/common.sh`](images/common.sh) | Helpers shared by the scripts, and the pinned BusyBox the checks mount into images that have no shell. |
| [`images/required-tools.txt`](images/required-tools.txt), [`images/mariadb-required-tools.txt`](images/mariadb-required-tools.txt), [`images/proxysql-required-tools.txt`](images/proxysql-required-tools.txt) | The binaries the manager runs in each image. |
| [`images/plan.sh`](images/plan.sh) | Works out which images need building: those whose inputs changed since they were published. |
| [`images/publish.sh`](images/publish.sh) | Tags the multi-platform image and signs it with cosign. |
| [`images/catalog.sh`](images/catalog.sh) | Regenerates the `ClusterImageCatalog` manifests in [`catalogs/`](catalogs) (instance images only). |
| [`renovate.json`](renovate.json) | Renovate configuration: bumps every pin in `docker-bake.hcl` and the workflow actions. |
| [`.github/workflows/build.yml`](.github/workflows/build.yml) | CI: build and check on pull requests; build, publish, sign and update the catalogs on `main`. |
| [`design/001-image-supply-chain.md`](design/001-image-supply-chain.md) | Design of the whole supply chain. |
| [`design/002-proxysql-image.md`](design/002-proxysql-image.md) | Design of the ProxySQL image. |

## Image design

The image stays small because it starts from `debian:bookworm-slim`, installs
only the runtime packages, and deletes everything non-essential in the same
layer.

It runs unprivileged, as uid `1001` in group `mysql` with gid `0` (the root
group). The data directories are group-writable, so the image also works on
platforms that assign an arbitrary uid, such as OpenShift, without granting real
privilege. `mysqld` never needs root and binds only ports above 1024.

The build keeps `mysql` and `mysqladmin` (for operator debugging, liveness
pings, PITR replay and loading dumps), `mysqlbinlog` (for binlog streaming and
PITR), `mysqldump` (for logical backups), and the XtraBackup suite. Everything
else is dropped, including `mysqlpump`, which is deprecated in 8.0 and removed
in 8.4.

### Required tools

The instance manager runs some binaries from the image directly: the server,
the backup and stream tools, the binlog client, the SQL client and the dump
tool. They are listed in [`images/required-tools.txt`](images/required-tools.txt)
and [`images/mariadb-required-tools.txt`](images/mariadb-required-tools.txt).
After each build, [`images/check-tools.sh`](images/check-tools.sh) runs the new
image and checks that every listed binary is on `PATH` and starts (most with
`--version`). If one fails, the build stops before the image is tagged or
pushed.

When you remove a binary from an image, check the list first. When the operator
starts running a new binary, add it to the list in the same change that adds it
to the image.

Images published before logical backup support strip the dump tool, so
`cnmsql` logical backups fail on them with `LogicalToolUnavailable`. Use a
newer patch tag of the same series.

### Distroless variant

Every Percona Server image is also published as a distroless image
(`8.4-distroless`, …), built from the same pinned packages. It starts from
`gcr.io/distroless/cc-debian12` and adds only the Percona packages and the
shared libraries their binaries and plugins load, found by following `ldd`
(see [`build/distroless-rootfs.sh`](build/distroless-rootfs.sh)). It has no
shell, package manager, coreutils or perl. The installed packages are still
recorded in `/var/lib/dpkg/status.d`, so SBOMs and scanners list them.

For 8.4.11 on amd64 it is 403 MB instead of 549 MB, and Trivy reports 114
findings (1 critical) instead of 427 (13 critical). The operator runs the same
way on both, since it only executes the binaries listed in the tools file. To
debug a running instance, use `kubectl debug` with an ephemeral container
instead of `kubectl exec … sh`.

MariaDB has no distroless variant yet: its data directory is initialized by a
shell script (`mariadb-install-db`).

The image has no `percona-release`: the build writes the Percona apt sources
itself, signed by the committed keyring. `percona-server-server` still pulls in
`percona-telemetry-agent`, whose binary is deleted during the build.

## MariaDB image

[`Dockerfile.mariadb-instance`](Dockerfile.mariadb-instance) builds the MariaDB
counterpart to the Percona image, following the same principles: a
`debian:bookworm-slim` base, only the runtime packages (`mariadb-server` and
`mariadb-backup`, the latter providing `mariabackup`), the same unprivileged
uid `1001` / gid `0` identity, and the same aggressive stripping of docs, man
pages, locales and static libraries. MariaDB has no telemetry agent to remove.
It keeps `mariadb-dump` for logical backups. The legacy `mysqldump` alias is
removed, since the operator calls `mariadb-dump`.

The instance manager is shared with the Percona image and drives the server by
its MySQL names (`mysqld`, `mysqladmin`, `mysqlbinlog`, `mysql_install_db`).
Older MariaDB series (10.x) ship those names directly; newer ones (11.x/12.x)
ship them only in the `mariadb-server-compat` / `mariadb-client-compat`
packages, which the build installs when the enabled repo provides them. MariaDB
also has no `mysqld --initialize`, so `mysql_install_db` / `mariadb-install-db`
(and the `resolveip` helper it needs) are kept for data-dir bootstrap.

## ProxySQL image

[`Dockerfile.proxysql`](Dockerfile.proxysql) builds `cnmsql-proxysql`, the
image a cnmsql `Pooler` runs. It holds ProxySQL and nothing the operator does
not use: the upstream Debian 12 package from the
[sysown/proxysql](https://github.com/sysown/proxysql) GitHub release, installed
on the same pinned `debian:bookworm-slim` base as the instance images, with the
docs, the sample `/etc/proxysql.cnf`, the systemd units and the Galera helper
scripts removed.

The operator copies its own `manager` binary into the pod and runs
`/controller/manager pooler run`, which writes the ProxySQL config and starts
`proxysql --foreground --exit-on-error -c <config> -D /var/lib/proxysql` from
`PATH`. The manager talks to the admin interface itself, so the image has no
MySQL client, and nothing in the pod runs a shell. The image runs as uid `999`
(user `proxysql`), the uid the operator runs the pooler pod with;
`/var/lib/proxysql` is owned by it, group `0`, group-writable.

The package is pinned per architecture by release tag and sha256 in
[`docker-bake.hcl`](docker-bake.hcl), and the build fails if the download does
not match. Renovate bumps both in one PR and stays on the stable 3.0.x tier.
The smoke test starts ProxySQL with the same flags as the operator, reads
`admin-version` on `127.0.0.1:6032` with a pinned MySQL client from a second
container, and checks it is the pinned version.

The ProxySQL image is in no `ClusterImageCatalog`: the operator picks it by
its `--pooler-image` flag or a Pooler's `spec.imageName`. See
[the design](design/002-proxysql-image.md).

## Versions

Every image is pinned in [`docker-bake.hcl`](docker-bake.hcl) to exact package
versions. [Renovate](renovate.json) opens a PR when Percona, MariaDB or
ProxySQL (3.0.x) ships a new release, or when the Debian base image is
refreshed.

| Flavor | Series | Notes |
| --- | --- | --- |
| Percona Server | `8.0` | `ps-80` / `pxb-80` |
| Percona Server | `8.4` | LTS, `ps-84-lts` / `pxb-84-lts` |
| Percona Server | `9.7` | LTS, `ps-97-lts` / `pxb-97-lts` (XtraBackup 9.7 is still a release candidate upstream) |
| MariaDB | `10.11`, `11.4`, `11.8`, `12.3` | LTS; 11.x and later ship the `mysql*` names in `mariadb-*-compat` |
| MariaDB | `11.5`, `11.6`, `11.7`, `12.0`, `12.1`, `12.2`, `13.0`, `13.1` | Rolling (not LTS): upstream fixes each only until the next series ships, so all but the newest are frozen at their last release |
| ProxySQL | `3.0` | Stable tier, upstream Debian 12 `.deb` from the GitHub release |

Every image is built for `linux/amd64` and `linux/arm64`.

To bump a version by hand, edit its pin in `docker-bake.hcl` (for ProxySQL,
both architectures' tag and sha256, from the release's `SHA256SUMS`). To add a
series, add an entry to the `MYSQL`, `MARIADB` or `PROXYSQL` list, with its
`# renovate:` comments.

## Tags

For Percona Server 8.4.11 built at 2026-10-01 12:00 UTC on Debian bookworm:

| Tag | Moves? | Points to |
| --- | --- | --- |
| `8.4.11-202610011200-bookworm` | never | this build |
| `8.4.11-bookworm`, `8.4.11` | yes | newest build of 8.4.11 |
| `8.4-bookworm`, `8.4` | yes | newest build of the newest 8.4 patch |

The distroless variant has the same tags with `distroless` in place of
`bookworm` (`8.4.11-202610011200-distroless`, `8.4.11-distroless`,
`8.4-distroless`). The tags without a distro are the bookworm images.

ProxySQL follows the same scheme with the ProxySQL version:
`ghcr.io/cnmsql/cnmsql-proxysql:3.0.13-202612011200-bookworm` (immutable),
`3.0.13-bookworm`, `3.0.13`, `3.0-bookworm` and `3.0`.

An image is rebuilt when its inputs change: a new package version, a new base
image digest, or a Dockerfile change. Rebuilding an image whose inputs did not
change is skipped, so the moving tags only move for a real change.

Older tags (`8.4-5`, `8.4-<sha>`) stay published but are no longer produced.

## Catalogs

[`catalogs/`](catalogs) holds a `ClusterImageCatalog` per instance flavor and
distro, regenerated after every publish. Each entry pins the newest image of a series by
immutable tag and digest:

```bash
kubectl apply -f https://raw.githubusercontent.com/cnmsql/containers/main/catalogs/catalog-mysql-bookworm.yaml
# or catalogs/catalog-mysql-distroless.yaml for the distroless images
```

## Verifying images

Images are signed with [cosign](https://github.com/sigstore/cosign), keyless,
by this repository's build workflow, and carry an SPDX SBOM and SLSA provenance:

```bash
cosign verify ghcr.io/cnmsql/cnmsql-instance:8.4 \
  --certificate-identity-regexp '^https://github.com/cnmsql/containers/\.github/workflows/build\.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com

docker buildx imagetools inspect ghcr.io/cnmsql/cnmsql-instance:8.4 --format '{{ json .SBOM }}'
docker buildx imagetools inspect ghcr.io/cnmsql/cnmsql-instance:8.4 --format '{{ json .Provenance }}'
```

## Building locally

Needs Docker with buildx, `jq` and `skopeo`.

```bash
docker buildx bake --print                 # every image, fully resolved
images/build.sh mysql-8-4-bookworm         # build + check + smoke test one image
images/build.sh mysql-8-4-distroless       # the same server, distroless
images/build.sh mariadb                    # every MariaDB image
images/build.sh proxysql-3-0-bookworm      # the ProxySQL image
images/build.sh --platform linux/arm64 mysql-8-4-bookworm   # needs arm64 or QEMU
```

Target names are `<flavor>-<series with dashes>-<distro>`. Locally built images
are tagged `cnmsql-build/<target>:<os>-<arch>`.

## CI

[`.github/workflows/build.yml`](.github/workflows/build.yml):

- **Pull requests and branches** build every image on native amd64 and arm64
  runners, run the tools, version and smoke checks and a Trivy scan, and push
  nothing.
- **`main`** rebuilds only the images whose inputs changed, pushes them to
  `ghcr.io/<owner>/cnmsql-instance`, `ghcr.io/<owner>/cnmsql-mariadb-instance`
  and `ghcr.io/<owner>/cnmsql-proxysql`, signs them, and commits the
  regenerated catalogs.
- **`workflow_dispatch`** with `force` rebuilds and republishes everything.

See [the design](design/001-image-supply-chain.md) for the details.

## License

Apache License 2.0. See [LICENSE](LICENSE).
