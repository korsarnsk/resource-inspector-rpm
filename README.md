# Resource Inspector — RPM repository

Public **dnf/yum** repository of **Resource Inspector**, a WHM plugin for
per-user resource monitoring (CPU, memory, disk I/O, HTTP) on cPanel/WHM
servers and on stock AlmaLinux / RHEL 8 and 9 (x86_64) hosts.

- Package name: `resource-inspector` — binary RPMs only, no source RPMs are published.
- Every package is GPG-signed; the repository enforces `gpgcheck=1`.
- Each channel (`el8`/`el9` × `cpanel`/`stock`) keeps the current release plus
  the two previous ones. Older builds stay available under
  [Releases](https://github.com/korsarnsk/resource-inspector-rpm/releases).
- [manifest.json](https://korsarnsk.github.io/resource-inspector-rpm/manifest.json)
  lists the published releases, their channels, sizes and SHA-256 checksums.

## Install — cPanel / WHM host

```bash
curl -fsSL https://korsarnsk.github.io/resource-inspector-rpm/resource-inspector-cpanel.repo \
    -o /etc/yum.repos.d/resource-inspector.repo
dnf install resource-inspector
```

## Install — stock AlmaLinux / RHEL (no cPanel)

```bash
curl -fsSL https://korsarnsk.github.io/resource-inspector-rpm/resource-inspector-stock.repo \
    -o /etc/yum.repos.d/resource-inspector.repo
dnf download resource-inspector
rpm -ivh --nodeps ./resource-inspector-*.rpm
```

Both `.repo` files install to the same path, so only one variant can be
active on a host — pick the one that matches the server. The stock package
still carries an automatic `Requires` on the cPanel Perl interpreter (until
2.0.0-17), which a stock host cannot satisfy; dnf's dependency solver will
reject it regardless of `tsflags`, so download the RPM and install it with
`rpm -ivh --nodeps` for the stock variant only.

## Update

```bash
dnf update resource-inspector
```

## Rollback

```bash
dnf downgrade resource-inspector-<NVR>
```

for example `dnf downgrade resource-inspector-2.0.0-16.el9`. Rollback works
inside the publication window (the last 3 releases); older builds are
available under [Releases](https://github.com/korsarnsk/resource-inspector-rpm/releases)
for a manual `rpm -Uvh`.

## Before the first install: clean install only

Resource Inspector does not upgrade the previously shipped package. On a
host that still has it, remove it first:

```bash
rpm -e panellium-resource-observability
rm -rf /opt/panellium-resource-observability
rm -rf /var/lib/panellium-resource-observability
```

This is a clean install: the collected history, the API token and the
license activation are **not** carried over. The plugin starts with an empty
database and the license has to be activated again.

## Signing key

- Key file: [RPM-GPG-KEY-resource-inspector](https://korsarnsk.github.io/resource-inspector-rpm/RPM-GPG-KEY-resource-inspector)
- Fingerprint: `87C3F9537E51E6DAC9D1E25EDA6C511D6A91B817`

To verify a manually downloaded package:

```bash
rpm --import https://korsarnsk.github.io/resource-inspector-rpm/RPM-GPG-KEY-resource-inspector
rpm --checksig resource-inspector-<NVR>.rpm
```

`resource-inspector-<NVR>.rpm: digests signatures OK` means the package is
intact and signed by the key above.

The `.repo` files use `gpgcheck=1` (every package is verified against the
key) and `repo_gpgcheck=0`: the repository metadata itself is not signed
separately — it is served over HTTPS only.

## Troubleshooting

- Metadata is refreshed hourly (`metadata_expire=3600`); to force a refresh
  run `dnf clean all` followed by `dnf makecache --disablerepo='*' --enablerepo='resource-inspector*'`.
- The repository is marked `skip_if_unavailable=True`: a GitHub outage never
  breaks `dnf update` on the host — the plugin repository is skipped with a
  warning until it is reachable again.
- `dnf repolist -v resource-inspector*` shows the repository IDs in use;
  exactly one of `resource-inspector-cpanel` / `resource-inspector-stock`
  must be enabled.
