# pgvillage.linux role API

This document describes all variables that can be used to configure the `pgvillage.linux` role.
All defaults are defined in [defaults/main.yml](../defaults/main.yml); the internal variables (prefixed with `_`) that
some of them are built from are in [vars/main.yml](../vars/main.yml).

The role:

- creates OS groups and users ([tasks/users.yml](../tasks/users.yml))
- configures package repositories and installs packages for the package manager of the host
  (`apt`, `dnf` or `zypper`), including one or more PostgreSQL versions side by side (`linux_pg_versions`)
- applies OS family specific tasks (if available)
- installs sysstat
- optionally reserves huge pages for PostgreSQL shared memory and sets transparent huge pages
- optionally limits the memory the kernel promises, so PostgreSQL gets an error instead of the OOM killer
- optionally adds all inventory hosts to `/etc/hosts` (poor man's DNS)

## Group based variables

Several variables (`linux_users`, `linux_groups` and `linux_packages`) are hashes keyed by inventory group name.
The custom `bygroup` filter ([filter_plugins/core.py](../filter_plugins/core.py)) flattens such a hash into a
single list, containing only the items of the groups that the current host is a member of (`group_names`).
Items keep their order (by inventory group as listed in the hash, then by position in each list), so packages are
installed, and users and groups created, in the same order on every run.
Package names in `linux_packages` are deduplicated, keeping the first occurrence. User and group definitions in
`linux_users` and `linux_groups` are dictionaries, so they are returned without deduplication; definitions repeated
across matching inventory groups remain in the list.

The default PgVillage groups are:

| Group        | Purpose                                                        |
|--------------|----------------------------------------------------------------|
| `hacluster`  | PostgreSQL database servers (Stolon, etcd, WAL-G, pgbouncer, ...) |
| `backup`     | Backup servers (RustFS)                                        |
| `router`     | Routers (HAProxy, keepalived, pgroute66)                       |
| `localhosts` | The Ansible controller (chainsmith)                            |

Example:

```yaml
linux_users:
  hacluster:
    - name: postgres
      system: true
  backup:
    - name: rustfs
      system: true
```

A host in the `hacluster` group gets the `postgres` user, a host in the `backup` group gets the `rustfs` user,
and a host in both groups gets both.

## Version specific variables

The custom `pg_versioned` filter ([filter_plugins/core.py](../filter_plugins/core.py)) renders a list of templates
once for every PostgreSQL version in a list of versions, and returns all results as a single list.
In strings `{version}` is replaced by the version (e.g. `17` or `9.6`) and `{short}` by the version without dots
(e.g. `17` or `96`). Dicts and lists are rendered recursively, so it works for package names as well as repository
definitions. The role uses it to derive `linux_packages` from `_linux_pg_packages` and `linux_public_repos` from
`_linux_pg_repos`.

When overriding `linux_packages` or `linux_public_repos`, the filter can be used to keep installing all versions in
`linux_pg_versions`. Example:

```yaml
linux_pg_versions: ["16", "17"]
linux_packages:
  hacluster: "{{ ['postgresql{short}-server', 'postgresql{short}-contrib'] | pg_versioned(linux_pg_versions) }}"
```

Results in `postgresql16-server`, `postgresql16-contrib`, `postgresql17-server` and `postgresql17-contrib`
for hosts in the `hacluster` group.

## Variables

### General

#### `linux_pg_version`

- **Type:** string
- **Default:** `"17"`

The primary PostgreSQL major version (e.g. `"16"`, `"17"`), kept for backwards compatibility and for roles that
need a single version. Within this role it is only used as the default for `linux_pg_versions`.

#### `linux_pg_versions`

- **Type:** list of strings
- **Default:** `["{{ linux_pg_version }}"]`

All PostgreSQL major versions to install side by side (e.g. `["16", "17"]` during a major upgrade).
Used to derive the PostgreSQL package names (see `_linux_pg_packages`) and the version specific PGDG repositories
(see `_linux_pg_repos`) to configure. Must be a non-empty list; the role fails otherwise.

### Bootstrap

Ansible needs Python 3.9 or newer on the host (ansible-core 2.19 and newer). EL8 ships Python 3.6 as
`/usr/bin/python3`, so the role (and fact gathering) fails there until a newer Python is installed.
[tasks/bootstrap.yml](../tasks/bootstrap.yml) installs `linux_bootstrap_python_package` with `raw` when no Python 3.9
or newer is found, and does nothing otherwise. Run it before the role, in a play without fact gathering:

```yaml
- hosts: servers
  gather_facts: false
  tasks:
    - name: Install a Python that Ansible supports
      ansible.builtin.include_role:
        name: pgvillage.linux
        tasks_from: bootstrap

- hosts: servers
  roles:
    - pgvillage.linux
```

Ansible discovers `python3.9` up to `python3.14` before `/usr/bin/python3`, so the second play uses the installed
Python without setting `ansible_python_interpreter`.

#### `linux_bootstrap_python_package`

- **Type:** string
- **Default:** `python3.12`

Python package that `tasks/bootstrap.yml` installs with dnf on hosts without Python 3.9 or newer.
Only dnf based hosts are supported; on other hosts without a suitable Python the bootstrap fails.

### Users and groups

#### `linux_users`

- **Type:** dict of lists (keyed by inventory group)
- **Default:**

| Group       | Users                                                                       |
|-------------|-----------------------------------------------------------------------------|
| `hacluster` | `postgres` (bash), `pgbouncer` (bash), `avchecker`, `pgquartz`, `pgfga`, `pgroute66` |
| `backup`    | `rustfs`                                                                    |
| `router`    | `haproxy`, `keepalived`, `pgroute66`                                        |

All default users are system users.

OS users to create, per inventory group.
Every item sets the options of
[`ansible.builtin.user`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/user_module.html)
that apply to Linux: `append`, `comment`, `create_home`, `expires`, `force`, `generate_ssh_key`, `group`, `groups`, `home`, `local`, `move_home`, `name`, `non_unique`, `password`, `password_expire_account_disable`, `password_expire_max`, `password_expire_min`, `password_expire_warn`, `password_lock`, `remove`, `seuser`, `shell`, `skeleton`, `ssh_key_bits`, `ssh_key_comment`, `ssh_key_file`, `ssh_key_passphrase`, `ssh_key_type`, `state`, `system`, `uid`, `uid_max`, `uid_min`, `umask`, `update_password`.
`name` is required. The role fails on items with other keys.

#### `linux_groups`

- **Type:** dict of lists (keyed by inventory group)
- **Default:**

| Group       | Groups      |
|-------------|-------------|
| `hacluster` | `postgres`  |
| `backup`    | `rustfs`    |
| `router`    | `pgroute66` |

All default groups are system groups.

OS groups to create, per inventory group. Groups are created before users.
Every item sets the options of
[`ansible.builtin.group`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/group_module.html):
`force`, `gid`, `gid_max`, `gid_min`, `local`, `name`, `non_unique`, `state`, `system`. `name` is required. The role fails on items with other keys.

### Packages

#### `linux_needrestart_exclude`

- **Type:** list of strings (regular expressions)
- **Default:** `^stolon-(keeper|sentinel|proxy)(@.+)?\.service$`, `^etcd\.service$`,
  `^(pgroute66|haproxy|keepalived)\.service$`, `^pgbouncer(@.+)?\.service$`

apt hosts only: systemd units that needrestart must not restart after a package upgrade. needrestart (Ubuntu) restarts
the services of replaced binaries and libraries after every apt run, on all hosts at once; the PgVillage roles restart
their services one host at a time instead. The role writes them to `/etc/needrestart/conf.d/pgvillage.conf`
(`$nrconf{override_rc}`) before it installs or upgrades packages. An empty list removes that file.

#### `linux_apt_cache_valid_time`

- **Type:** integer (seconds)
- **Default:** `600`

apt hosts only: the role refreshes the package lists once per run, before it upgrades or installs packages, and skips
that when they are younger than this. `0` refreshes them on every run. The packages are installed in one apt call.

#### `linux_package_state`

- **Type:** string (`present` or `latest`)
- **Default:** `present`

State of the packages to install. When set to `latest`, all packages on the system are upgraded as well.

#### `linux_packages`

- **Type:** dict of lists (keyed by inventory group)
- **Default:** `_linux_packages.default` with `_linux_packages[ansible_facts.pkg_mgr]`, the PostgreSQL packages
  from `_linux_pg_packages` and `linux_extra_packages` appended

Packages to install, per inventory group.
By default it is built from `_linux_packages` and `_linux_pg_packages` in [vars/main.yml](../vars/main.yml): the
`default` set of `_linux_packages`, with the set for the package manager of the host
(`apt`, `dnf` or `zypper`) appended per group, plus the PostgreSQL packages (`_linux_pg_packages`) for every version
in `linux_pg_versions` appended to the `hacluster` group, plus `linux_extra_packages`.

Setting `linux_packages` in the inventory replaces all of this (Ansible does not merge variables). To add packages
to the defaults, set `linux_extra_packages` instead.

#### `linux_extra_packages`

- **Type:** dict of lists (keyed by inventory group)
- **Default:** `{}`

Extra packages to install, per inventory group, appended to `linux_packages`, for example PostgreSQL extensions.
Package names are rendered with the [`pg_versioned`](#version-specific-variables) filter: `{version}` and `{short}`
are replaced for every version in `linux_pg_versions`, so an extension is installed for all versions side by side
(as `pg_upgrade` needs during a major upgrade). Names without placeholders are installed once.

Example, PostGIS on dnf and zypper (PGDG) hosts, with `linux_pg_versions: ["17", "18"]`:

```yaml
linux_extra_packages:
  hacluster:
    - "postgis37_{short}"
```

Installs `postgis37_17` and `postgis37_18` on hosts in the `hacluster` group. Package names differ per package
manager (on apt hosts e.g. `postgresql-{version}-postgis-3`); check them with `zypper search`, `dnf search` or
`apt-cache search`.

#### `_linux_packages` (internal)

- **Type:** dict (package manager → inventory group → list of packages)

Package lists per package manager and per inventory group, used to derive `linux_packages`.
Defined in [vars/main.yml](../vars/main.yml). As a role variable it takes precedence over the inventory, so it can't be
overridden there: set `linux_extra_packages` or `linux_packages` instead.

| Package manager | Group        | Packages |
|-----------------|--------------|----------|
| `default`       | `hacluster`  | `stolon`, `wal-g-pg`, `etcd` |
| `default`       | `backup`     | `rustfs`, `rustfs-cli` |
| `default`       | `router`     | `keepalived`, `haproxy`, `pgroute66` |
| `default`       | `localhosts` | `chainsmith` |
| `apt`           | `hacluster`  | `acl` |
| `apt`           | `backup`     | `acl` |
| `dnf`           | `hacluster`  | `glibc-all-langpacks`, `langpacks-en` |
| `zypper`        | `hacluster`  | `glibc-locale`, `glibc-locale-base`, `openssl` |

On Debian based systems, the role prevents the packaging system from automatically starting services and creating
a default PostgreSQL cluster. `postgresql.service` stays enabled but starts nothing, since there are no clusters.

#### `_linux_pg_packages` (internal)

- **Type:** dict (package manager → list of package name templates)

PostgreSQL packages per package manager, added to the `hacluster` group of `linux_packages` once for every version
in `linux_pg_versions`. Package managers without an entry use the `default` list.
`{version}` is replaced by the version (e.g. `9.6`) and `{short}` by the version without dots (e.g. `96`).
Defined in [vars/main.yml](../vars/main.yml). As a role variable it takes precedence over the inventory, so it can't be
overridden there: set `linux_extra_packages` or `linux_packages` instead.

| Package manager | Packages |
|-----------------|----------|
| `default`       | `postgresql{short}`, `postgresql{short}-server`, `-contrib`, `-devel`, `-plpython3` |
| `apt`           | `postgresql-{version}` |

### Repositories

#### `linux_pgvillage_channel`

- **Type:** string (`stable` or `latest`)
- **Default:** `stable`

Release channel of the PgVillage repositories (`repo.pgvillage.org`), used in the repository URL for dnf
(`yum/<channel>`), zypper (`zypp/<channel>`) and apt (`apt/<channel>`).

#### `linux_dnf_crb_repo`

- **Type:** string
- **Default:** `codeready-builder-for-rhel-<major>-<arch>-rpms` on RHEL, `powertools` on other EL8 distributions,
  `crb` otherwise

dnf repository to enable on dnf based systems. It provides build dependencies of the PGDG `-devel` packages, such
as `perl(IPC::Run)` for `postgresql<version>-devel`. Set to an empty string to leave it alone.

#### `linux_public_repos`

- **Type:** list of dicts
- **Default:** `_linux_public_repos[ansible_facts.pkg_mgr]` plus `_linux_pg_repos[ansible_facts.pkg_mgr]` for every
  version in `linux_pg_versions`

Package repositories to configure. By default built from `_linux_public_repos` and `_linux_pg_repos` in
[vars/main.yml](../vars/main.yml): the repositories of `_linux_public_repos` for the package manager of the host.
Every item sets the options of
[`ansible.builtin.yum_repository`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/yum_repository_module.html) (dnf) or
[`community.general.zypper_repository`](https://docs.ansible.com/ansible/latest/collections/community/general/zypper_repository_module.html) (zypper).
`name` is required, and the role fails on items with other keys than these:

- dnf: `baseurl`, `cost`, `description`, `enabled`, `exclude`, `file`, `gpgcakey`, `gpgcheck`, `gpgkey`, `includepkgs`, `metadata_expire`, `metalink`, `mirrorlist`, `module_hotfixes`, `name`, `password`, `priority`, `proxy`, `proxy_password`, `proxy_username`, `repo_gpgcheck`, `skip_if_unavailable`, `sslcacert`, `sslclientcert`, `sslclientkey`, `sslverify`, `state`, `timeout`, `username`
- zypper: `auto_import_keys`, `autorefresh`, `description`, `disable_gpg_check`, `enabled`, `name`, `overwrite_multiple`, `priority`, `repo`, `runrefresh`, `state`

For apt only the `repo` field is used (prefixed with `deb `) by
[`ansible.builtin.apt_repository`](https://docs.ansible.com/ansible/latest/collections/ansible/builtin/apt_repository_module.html).
The version specific PGDG repositories from `_linux_pg_repos` are appended for every version in `linux_pg_versions`.

#### `_linux_public_repos` (internal)

- **Type:** dict (package manager → list of repository definitions)

Repository definitions per package manager.
Defined in [vars/main.yml](../vars/main.yml). As a role variable it takes precedence over the inventory, so it can't be
overridden there: set `linux_public_repos` instead.

| Package manager | Repositories |
|-----------------|--------------|
| `dnf`           | PgVillage, `pgdg-common`, `pgdg-rhel-extras`, `epel` |
| `zypper`        | PgVillage, `pgdg-common`, `pgdg-opensuse-extras` |
| `apt`           | PgVillage, `pgdg` (serves all PostgreSQL versions) |

#### `_linux_pg_repos` (internal)

- **Type:** dict (package manager → list of repository definition templates)

Version specific PGDG repositories per package manager, added to `linux_public_repos` once for every version in
`linux_pg_versions`. `{version}` is replaced by the version (e.g. `17`).
Defined in [vars/main.yml](../vars/main.yml). As a role variable it takes precedence over the inventory, so it can't be
overridden there: set `linux_public_repos` instead.

| Package manager | Repositories |
|-----------------|--------------|
| `dnf`           | `pgdg{version}` |
| `zypper`        | `pgdg{version}` |

apt has no entry, because apt.postgresql.org serves all versions from one repository.

#### `linux_architecture`

- **Type:** string
- **Default:** `"{{ linux_architectures[ansible_facts.architecture] }}"`

Debian style architecture name (`amd64` / `arm64`) of the host, derived from `ansible_facts.architecture`
using the `linux_architectures` mapping in [vars/main.yml](../vars/main.yml). Used in the apt repository definitions.

#### `linux_disable_gpg_check`

- **Type:** boolean (as string)
- **Default:** `"false"`

Disable GPG signature checking when installing packages (dnf and zypper only).

#### `linux_gpg_keys`

- **Type:** dict (package manager → key name → url)

GPG keys per package manager:

- `dnf`: PGDG keys per architecture (`x86_64`, `aarch64`, as reported by `ansible_facts.architecture`) and the
  `epel` key, referenced by the dnf repositories in `_linux_public_repos`
- `zypper`: PGDG keys per SLES version (`sles15`, `sles16`), referenced by `linux_zypper_gpg_keys`
- `apt`: all keys (`postgresql`, `pgvillage`) are downloaded to `/etc/apt/keyrings/<key>.asc` and referenced with
  `signed-by` in the apt repositories

#### `linux_zypper_gpg_keys`

- **Type:** list of strings
- **Default:** `["{{ linux_gpg_keys.zypper.sles16 }}"]`

List of GPG keys (urls or paths) to import into the rpm keyring on zypper based systems.

### Red Hat subscription management

#### `linux_rh_subscription`

- **Type:** dict
- **Default:** `{}`

Red Hat subscription (Satellite) configuration for dnf based systems.
When set, the system is registered with
[`community.general.redhat_subscription`](https://docs.ansible.com/ansible/latest/collections/community/general/redhat_subscription_module.html)
using `activationkey`, `org_id` and `pool_ids`, `linux_rh_misc_repo` is configured (if set) and subscriptions are
(auto-)attached. Leave empty (`{}`) to skip Red Hat subscription management.

Example:

```yaml
linux_rh_subscription:
  activationkey: "ORG1"
  org_id: "ORG1"
  pool_ids: []
```

#### `linux_rh_misc_repo`

- **Type:** dict
- **Default:** `{}`

Additional (Satellite hosted) yum repository to configure when `linux_rh_subscription` is set.
All keys in the example below are required. Leave empty (`{}`) to skip.

Example:

```yaml
linux_rh_misc_repo:
  name: "Rhel_Misc"
  description: "Rhel Misc repository"
  baseurl: "http://satellite.example.org/pulp/content/ORG1/Library/custom/rhel_misc/rhel_misc/"
  enabled: "true"
  gpgcheck: "true"
  gpgkey: file:///etc/pki/rpm-gpg/RPM-GPG-KEY-redhat-release
  sslverify: "true"
  sslcacert: /etc/rhsm/ca/katello-server-ca.pem
  sslclientkey: /etc/pki/entitlement/8675925567367701300-key.pem
  sslclientcert: /etc/pki/entitlement/8675925567367701300.pem
  priority: "20"
```

### Huge pages

Huge pages (usually 2 MB instead of 4 kB) for PostgreSQL shared memory: fewer page table entries per backend, so
less kernel memory, which `vm.overcommit_memory=2` doesn't cover. PostgreSQL uses them with `huge_pages = on`
(the stolon role). The number of pages has to cover the shared memory of all PostgreSQL clusters on the host; it is
calculated elsewhere (the stolon role), this role applies it.

#### `linux_hugepages_enabled`

- **Type:** boolean
- **Default:** `false`

When enabled, the role:

- writes `vm.nr_hugepages` to `/etc/sysctl.d/pgvillage-hugepages.conf`, which is applied at boot, when memory isn't
  fragmented yet;
- installs and enables `pgvillage-transparent-hugepages.service`, which sets transparent huge pages at boot;
- with `linux_hugepages_apply`, applies both to the running kernel, and fails when the kernel reserved fewer huge
  pages than requested (memory is fragmented: reboot, or set `hugepages=` on the kernel command line).

When disabled, the role removes the file and the unit, but leaves the running kernel alone: the huge pages reserved
now stay until the next reboot. Switch PostgreSQL to `huge_pages = off` (and restart it) before that reboot, or it
won't start.

#### `linux_nr_hugepages`

- **Type:** integer
- **Default:** `0`

The number of huge pages of the default size (`Hugepagesize` in `/proc/meminfo`) to reserve. Must be above 0 when
`linux_hugepages_enabled` is set.

#### `linux_transparent_hugepages`

- **Type:** string (`always`, `madvise` or `never`)
- **Default:** `never`

Transparent huge pages setting (`enabled` and `defrag`). `never` is recommended for PostgreSQL. Only set when
`linux_hugepages_enabled` is set.

#### `linux_hugepages_apply`

- **Type:** boolean
- **Default:** `true`

Apply the huge pages settings to the running kernel right away. Set to `false` where kernel parameters can't be set,
such as containers (the Molecule tests): the role then only writes the config.

### Commit limit

By default, Linux promises more memory than it has. When the memory runs out, the OOM killer can kill a PostgreSQL
backend; PostgreSQL then ends all connections and runs crash recovery. With `vm.overcommit_memory=2` the kernel promises
no more than a limit: an allocation above it fails, and only that query gets an "out of memory" error.

The role calculates the limit and writes it to `/etc/sysctl.d/pgvillage-overcommit.conf`:

```
vm.overcommit_kbytes = RAM - huge pages (linux_nr_hugepages) - reserve
```

- **It applies to every program on the host**, also etcd, stolon and monitoring agents. Monitor `Committed_AS` and
  `CommitLimit` in `/proc/meminfo`.
- **The kernel adds swap to the limit.** On a host with a lot of swap the limit can be above the RAM; use a larger
  reserve there.
- Huge pages that this role doesn't configure aren't subtracted. Add them to the reserve.

#### `linux_overcommit_enabled`

- **Type:** boolean
- **Default:** `false`

When enabled, the role sets the limit at boot and, with `linux_overcommit_apply`, on the running kernel. It stops without
changing the limit when the reserve leaves no memory to use, or when the kernel has already promised more than the new
limit.

When disabled, the role removes the file, but leaves the running kernel alone: the limit stays until the next reboot. To
remove it right away, run `sysctl -w vm.overcommit_memory=0`.

#### `linux_overcommit_reserve_mb`

- **Type:** integer
- **Default:** 10% of the RAM, and at least `1024`

Memory (MB) kept free for the kernel: page tables, slab and page cache. Too small brings the OOM killer back; too large
gives programs errors while there is still free memory.

#### `linux_overcommit_apply`

- **Type:** boolean
- **Default:** `true`

Apply the limit to the running kernel right away. Set to `false` where kernel parameters can't be set, such as containers
(the Molecule tests): the role then only writes the config.

### Name resolution

#### `linux_poor_mans_dns`

- **Type:** boolean
- **Default:** `false`

When enabled, an entry (ip, fqdn and hostname) is added to `/etc/hosts` for all hosts in the inventory, except the
hosts in the `localhosts` group.
Note that the task is delegated to localhost, so the entries are added to `/etc/hosts` on the Ansible controller.
