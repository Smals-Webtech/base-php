<!-- markdownlint-configure-file { "MD024": { "siblings_only": true } } -->
<!-- Keep a Changelog repeats "### Added" and "### Fixed" under every version, which MD024 flags by
     default. siblings_only narrows it to duplicates under the SAME parent, which is the case that
     actually signals a mistake. Scoped to this file: a .markdownlint.yml at the root would replace
     super-linter's bundled defaults wholesale and re-enable rules the other documents rely on. -->

# Changelog

All notable changes to this image are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). A version here is the
PHP version the image ships: releasing `8.4.25` means "PHP 8.4.25, with these image changes". An image
change that carries no new PHP moves the existing tag rather than creating one, so a version can be
re-published — the entry says when, and what changed.

This file is the durable copy of what a release says. The GitHub release notes are regenerated from
the previous tag by `make retag` and `make notes`, which discards anything hand-written in them; what
is written here survives.

This file is **branch-specific**, like the `php.ini` files: `main` tracks PHP 8.5, the `8.4` branch
tracks PHP 8.4, and a backport rewrites its section rather than cherry-picking it.

## [Unreleased]

### Changed

- APCu 5.2.0 replaces `apc.smart` with `apc.expunge_threshold`. When less than that share of its
  memory (0.5 % by default) is free after the expired entries are removed, APCu empties the whole
  cache. `PHP_APC_SMART` no longer configures anything: the startup log names it, and it reaches the
  application. Watch `php_apcu_expunges_total` after the upgrade.

## [8.4.29]

PHP 8.4.29, a security release. **Upgrade and restart every container that serves PHP.**

The nginx variant starts again on hosts with 16 KiB or 64 KiB memory pages, such as a Raspberry
Pi 5: the zone of `/php-metrics` was too small there, and nginx refused to start.

### Security

- **PHP 8.4.29** fixes 15 vulnerabilities, 5 of them critical. The image is not exposed to the
  critical ones by default: CVE-2026-151113 and CVE-2026-150630 need `mod_php` (the image runs
  php-fpm), CVE-2026-150691 needs the JIT (off), CVE-2026-128988 and CVE-2026-151070 need a legacy
  character set. The ones that matter most here:
  - php-fpm: temporary files left by aborted requests can fill the disk (CVE-2024-8928);
  - an XSS on the php-fpm status page (CVE-2026-150387), which the image serves as
    `/real-time-status` on its monitoring port;
  - an OPcache crash (CVE-2026-150690) and `DateTimeZone::getTransitions()` (CVE-2026-150739).

### Changed

- **`php` 8.4.29**, up from 8.4.28 (dependency update).

### Fixed

- `nginx`: start on hosts with 16 KiB memory pages (#298).
- `php`: 8.4.29 (security release) (#300).

## [8.4.28]

PHP 8.4.28, a security release. **Upgrade and restart every container that serves PHP.**

### Re-published on 2026-12-14

Apache 2.4.72 fixes 14 CVEs, among them the critical CVE-2026-137827 in mod_http2 and use-after-free
defects in mod_ssl; nginx 1.30.9 fixes 6, among them CVE-2026-141133, a worker memory disclosure
through `$document_root`, which the image uses in `SCRIPT_FILENAME`. **Rebuild and restart the
apache and nginx containers.** PHP is unchanged.

- **`alpine_3_24/apache2` 2.4.72**, up from 2.4.71 (dependency update).
- **`alpine_3_24/nginx` 1.30.9**, up from 1.30.8 (dependency update).
- `web`: Apache 2.4.72 and nginx 1.30.9 (security) (#292).

### Re-published on 2026-12-09

Composer 2.11.4 fixes about ten security issues in the `-dev` images, which children build with.
A new `/php-metrics` endpoint, on by default, exposes OPcache, APCu, the php-fpm pools and the
container's cgroup CPU and memory to Prometheus, from a dedicated pool that does not take a
worker from the application; see `docs/php-cache-sizing.md`. `PHP_METRICS_ENABLED=false` turns it
off. PHP is unchanged.

- **`composer/composer` 2.11.4**, up from 2.11.3 (dependency update).
- `monitoring`: OPcache and APCu metrics on /php-metrics (#269) (#271).
- `monitoring`: php-fpm pools and cgroup CPU and memory on /php-metrics (#273) (#275).
- `apache`: pin the Apache version and let Renovate follow it (#278).

### Re-published on 2026-11-28

nginx 1.30.8 fixes CVE-2026-132779, excessive CPU use with `ssl_early_data` on TLS 1.3. The image
terminates no TLS, so it was not exposed; Alpine 3.24 no longer ships 1.30.7, which broke the build of
the nginx variant. PHP and the other images are unchanged.

- **`alpine_3_24/nginx` 1.30.8**, up from 1.30.7 (dependency update).
- `nginx`: 1.30.8 (CVE-2026-132779) (#266).

### Re-published on 2026-11-25

- **`mlocati/php-extension-installer` 2.13.4**, up from 2.13.2 (dependency update).
- **`composer/composer` 2.11.3**, up from 2.11.2 (dependency update): fixes GHSA-374h-4mh9-7rpm.
- no default passwords, no writable code, two boot-time traps (#249).
- **Child images:** the supervisor TCP listener (`SUPERVISOR_XMLRPC_INET_ENABLED`) and nginx basic
  auth (`NGINX_BASIC_AUTH_ENABLED`) now refuse to start without a password of their own: the former
  default `pa55w0rd` is refused too. `/opt/config` is now root's and not group-writable: write your
  templates there at build time, as root.

### Security

- **PHP 8.4.28** fixes 14 advisories. The ones that matter most here:
  - remote code execution through sessions: CVE-2026-115560 (serializer mismatch with
    `session.upload_progress`), CVE-2026-126714 (partially overwritten session files) and
    CVE-2026-129481;
  - a timezone cache use-after-free that can lead to remote code execution (CVE-2026-129496);
  - php-fpm, which serves PHP in the `fpm`, `nginx` and `apache` variants: request smuggling
    through an unread body
    (CVE-2026-129289), an epoll use-after-free allowing local privilege escalation (CVE-2026-129291),
    and an XSS on the status page (CVE-2026-129292), which the image serves only behind its
    monitoring ACL;
  - a Phar signature bypass (CVE-2026-128090), SOAP (CVE-2026-15353, CVE-2026-129506), DOM
    (CVE-2026-129501) and HTTP streams (CVE-2026-128064, CVE-2026-127960).

## [8.4.27]

PHP 8.4.27, a security release. **Upgrade and restart every container that serves PHP.**

First published on 2026-10-21 with PHP 8.4.27 alone, then re-published on 2026-10-23 with nginx
1.30.6 and this entry, and twice on 2026-11-06, with the `curl` fix below and everything merged since. Each
re-publish moved the `8.4.27` tag to a newer commit. PHP itself is unchanged.

Re-published on 2026-11-11 on the upstream rebuild with Alpine 3.24.4, with Composer 2.11.2 and the
Dockerfile frontend 1.28 (see _Security_ and _Changed_). PHP itself is unchanged.

Re-published on 2026-11-16, built from scratch: PostgreSQL client 18.7 and apache 2.4.71, the license,
and the fixes merged since (see _Security_, _Added_, _Changed_ and _Fixed_). PHP itself is unchanged.
**Read _Changed_ before upgrading:** the entrypoint now writes to stderr, and `DEBUG=true` no longer
traces the startup.

Re-published on 2026-11-19 with nginx 1.30.7 (see _Security_), opentelemetry 1.5.0 and the
Dockerfile frontend 1.29 (see _Changed_). PHP itself is unchanged.

### Security

- **nginx 1.30.7**, up from 1.30.6: fixes CVE-2026-123007 and CVE-2026-123633 in the HTTP/2 module. The
  image does not enable HTTP/2, so it was not exposed; Alpine 3.24 no longer ships 1.30.6, which broke
  the build of the nginx variant.
- **PostgreSQL client 18.7.** `libpq`, `libecpg` and `postgresql18-client` move from 18.6-r0 to 18.7-r0, a
  PostgreSQL security release with several HIGH fixes, among them code execution through a crafted
  archive in `pg_restore` and privilege escalation through an untrusted search path in `vacuumdb`. The
  packages come from this image's own installation, not from the upstream `php` image.
- **apache 2.4.71**, up from 2.4.69, for CVE-2026-119618 (CRITICAL, mod_http2), CVE-2026-106023 (mod_md)
  and CVE-2026-109163 (mod_vhost_alias). The image was not exposed to the first two, which concern modules
  it does not install, and loads no `mod_vhost_alias`; the update clears the findings.
- **Alpine 3.24.4.** The upstream `php` images were rebuilt on 2026-11-10 on this Alpine security release,
  which fixes among others a crash in apk-tools.
- **PHP2Shell (CVE-2026-109618, CVE-2026-109619), CVSS 9.2.** Two flaws in PHP itself let a single
  unauthenticated HTTP request execute code, before any application code runs: request state left
  half-built when memory runs out during request start-up, and request state that outlives its memory
  and is reused by the next request on the same worker. Every SAPI that serves the web is affected —
  php-fpm, which serves PHP in the `fpm`, `nginx` and `apache` variants. No `php.ini` setting
  mitigates it.
  Exploitation was reported in the wild before the coordinated release. A running container keeps
  the vulnerable PHP until it is recreated from the new image, and a child image pinned by digest
  keeps it until the pin is bumped.
- **nginx 1.30.6.** Alpine 3.24 replaced 1.30.4, which no longer installs, and the update clears
  three HIGH findings Trivy reported against the nginx packages (CVE-2026-15176, CVE-2026-93479,
  CVE-2026-97205).
- **`curl` 8.23.0**, up from 8.22.0, for CVE-2026-92392 (HIGH). The fix came with the rebuild of the
  upstream `php:*-alpine` images, so a rebuild of this image picks it up.
- **go-jose CVE-2026-116587 is covered by a VEX statement.** Trivy reports it in `/usr/bin/gomplate`,
  which links the module only for the `vault:` datasource and the SPIFFE bundles of its cloud
  datasources, and this image uses neither. See [.vex/README.md](.vex/README.md).

### Fixed

- **A failed install in the dev images went unnoticed.** The step that installs Composer, Git and
  the other dev tools chained its commands with `;` and no `set -e`, so a failure was masked by the
  commands after it and the build still produced an image. It now stops the build. A test asserts
  the pinned Composer version in every dev image.
- **`8-<variant>` pointed to this line.** Every release build published the major tag, on both lines,
  so the line released or re-published last owned it: after the 8.4.27 re-publication of 2026-11-11,
  `8-nginx` was an 8.4 image. The 8.4 line no longer publishes `8-<variant>`, nor the unversioned
  `<variant>`: both follow the 8.5 line. Pin `8.4-<variant>` (or a digest) to stay on PHP 8.4.
- **The `apache` and `nginx` variants refused to start again on the same `/app/var` with a read-only root
  filesystem.** The re-publication of 2026-11-06 stopped such a restart on
  `/app/var/www/html is not writable`: the boot checked a link to a directory of the image. An `emptyDir`
  survives a container restart, so a pod restarted in place stayed down. Symbolic links are no longer
  checked, and a test covers the restart.

### Added

- **A license.** The repository is now under `LGPL-3.0-or-later`, in `LICENSE` and in `README.md`, and the
  images carry the `org.opencontainers.image.licenses` label.
- **`memory_hard_limit_percent`.** This PHP release adds the directive, so the image configures it
  like any other through `PHP_MEMORY_HARD_LIMIT_PERCENT`, which is then removed from the
  environment the application sees.
- **`/opt/config/nginx/http.d`** for `http`-level directives of your own: a `map`, a `limit_req_zone`,
  an `upstream`. Templates there are rendered at every start to `/opt/etc/nginx/http.d` and included
  in the `http` block, before the vhosts, so a vhost of yours can use them without overriding
  `nginx.conf`. `conf.d` stays the image's own: its files are rendered one by one and included by
  name. See [docs/child-vhosts-and-pools.md](docs/child-vhosts-and-pools.md). (#148)

### Changed

- **`opentelemetry` 1.5.0**, up from 1.4.2 (dependency update).
- **`docker/dockerfile` 1.29**, up from 1.28 (dependency update).
- **The entrypoint writes to stderr.** Its log lines, the banner, and the `log` helper that hooks
  use went to stdout, so on the `cli` variant `$(docker run ... php script.php)` or a pipe received
  them along with the script's output. stdout now carries the command's output alone. A log
  collector that keeps both streams sees the same lines, now marked as stderr; a tool that read the
  entrypoint's lines from stdout has to read stderr.
- **`DEBUG=true` no longer turns on `set -x`.** The trace printed every value the entrypoint handles
  into the container log, the AWS keys and every password included, and the cleanup logged each
  value it removed. `DEBUG` now raises the log levels only, and names the variables it removes
  without their value. The trace is `DEBUG_XTRACE=true`, which warns that it prints credentials.
- **`composer/composer` 2.11.2**, up from 2.11.1 (dependency update).
- **`docker/dockerfile` 1.28**, up from 1.15 (dependency update).
- **Composer 2.11.1** in the `dev` variants, up from 2.10.3. Composer 2.11 fixes several security issues
  (package names escaping `vendor/` through `installed.json`, repository HTTP headers written into
  `composer.lock`, unescaped `@composer` script arguments, bin proxies) and rejects the distrusted eMudhra
  intermediate certificates. Its one break: the `source-fallback` option, added in 2.10 as a stopgap, is
  gone.
- **install-php-extensions 2.13.2**, up from 2.11.12. Mostly support for other extensions and PHP 8.6; of note
  for this image, an implicit function declaration is now a build error rather than a warning, and the
  libraries some extensions build from source were updated. The extensions and their versions are
  unchanged.
- **The PECL extensions are pinned.** `apcu` 5.1.28, `opentelemetry` 1.4.2, `redis` 6.3.0 and `xdebug` 3.5.3,
  the versions the image already shipped. Named without a version, each build took whatever PECL offered
  that day, so a rebuild could change them silently. The versions live in `docker-bake.hcl` and the
  `Dockerfile` ARG defaults, and a test checks that the image loads exactly those.
- **gomplate 5.3.1.** A bugfix and performance release, with no advisory behind it. The fixes do not
  touch what the templates use: the datasource cache mixed up two reads only when alias and
  argument, joined, spelled the same key, and the templates read their `env:` datasources by alias
  alone, without an argument. An output file over 4 KiB whose content is unchanged is no longer
  rewritten, so a re-render on a persistent `/opt/etc` keeps its modification time. The VEX
  statement still holds: the build links `x/crypto` v0.58.0, as 5.3.0 did.
- **A file mounted into `/opt/etc` is refused with its cause.** To mount a single file (a Kubernetes
  `subPath`, a bind mount), the runtime creates its missing parent directories as root. An arbitrary
  uid could then not create the nginx or apache directories rendered next to them, and the boot
  stopped on a bare `mkdir: … Permission denied`. It now says that a file mounted under `/opt/etc`
  made its parents root-owned, and points to `/opt/config`. The `README.md` no longer suggests mounting
  configuration into `/opt/etc`, and [docs/child-vhosts-and-pools.md](docs/child-vhosts-and-pools.md)
  shows how to mount a vhost and snippets from a ConfigMap. (#148)

## [8.4.26]

PHP 8.4.26. Most of the image changes below first reached users by moving the `8.4.25` tag, before
this PHP release gave them a version of their own.

Re-published twice on 2026-09-28 — boot hooks and the late-hook fingerprint, then the throttling
include for child vhosts and its documentation — and twice on 2026-10-12: first for
`update-ini-directives` (a child image's own extensions), the OCI labels and the pidfile no longer
baked in, then for the `cli` variant running a child image's early hooks — and once on 2026-10-19,
for gomplate 5.3.0. Each moved the `8.4.26` tag to a newer commit, so an image pulled before one of
those dates differs from one pulled after. **A persistent `/app/var` re-runs its late hooks once**
after the 2026-09-28 upgrade; see _Changed_ below.

### Added

- **OCI labels.** The images carry the standard `org.opencontainers.image.*` keys — `created`,
  `title`, `description`, `url`, `source`, `revision`, `version`, `vendor` — next to the
  `be.smals.webtech.base.*` ones, which stay. Registries, scanners and Renovate read these to link an
  image back to this repository and its exact commit.
- **`update-ini-directives`, for a child image's own extensions.** The list of `php.ini` directives
  the entrypoint knows is enumerated when this image is built, so the directives of an extension a
  child image installed later were silently ignored — and, being unknown, their `PHP_*` variable
  reached the application. A child image now runs `update-ini-directives` after its install; the
  image builds its own list with the same script. Measured on a child installing `sqlsrv`:
  `PHP_SQLSRV_LOGSEVERITY=4` was ignored before, applied and cleaned after.

- **A child image's vhost can be throttled.** The soft-throttling zones were declared for the whole
  of nginx but enforced in the image's default server only, so a vhost added by a child image was
  never throttled, whatever `NGINX_SOFT_THROTTLE_ENABLED` said (measured on elasticms: 0 of 30
  requests rejected, against 27 on the default server). A server block now opts in with
  `include /opt/etc/nginx/conf.d/throttling-server.conf;`, the file the default server uses too. It
  always exists and is empty of directives while throttling is off. Nothing changes for a vhost that
  does not include it.
- **What a child image's own vhost and pool must repeat.** `docs/child-vhosts-and-pools.md` lists what
  the image's settings reach on their own (nginx's `http` level, php-fpm's `[global]` section) and
  what they do not (the default server, the `[www]` pool), with a vhost and a pool to start from.
  Found through elasticms, whose pools had no `request_terminate_timeout` and whose vhosts were
  never throttled.

- **Boot hooks: `/opt/bin/container-entrypoint.d/boot.d/`.** A child image had nowhere to run code
  at every start after the image's own rendering: late hooks run once per `/app/var` volume, so a
  configuration a child rendered from one was lost whenever `/opt/etc` was emptied and `/app/var`
  was not, and the container served without it. Boot hooks run at every start, after the image's
  rendering and before the late hooks, exactly like late hooks otherwise, without their lock. An
  image with no `boot.d` directory starts exactly as before.
- **The image builds behind a corporate proxy and a TLS-inspecting CA.** `HTTP_PROXY`, `HTTPS_PROXY`
  and `NO_PROXY` (either case) are passed to the build as BuildKit arguments, and `CUSTOM_CA_BUNDLE`
  names a PEM file that is **added** to the trust store of the steps that download — mounted as a
  build secret, never written into a published layer. `CA_BUNDLE_SHA` ties the cached layer to the
  CA's content, `NO_CACHE=true` forces a cache-less build, and `ENABLE_ATTESTATIONS=false` skips the
  provenance and SBOM attestations a local registry may refuse. Without these variables the build is
  unchanged.
- **Late init hooks are told what the application will not see.** They receive `CLEANUP_VAR_LIST`,
  the colon-separated names the image unsets before the application starts — its ini directives,
  pool settings, extension switches, AWS settings and every `<NAME>_WCMTECH_DEFAULT` a child image
  declared. A hook that hands variables to the application on its own (php-fpm `env[]` entries, a
  dotenv file) leaves those out. The variable lives in the hook's environment only.

- **Findings the image cannot reach are declared, not hidden.** `.vex/gomplate.openvex.json` is an
  OpenVEX document stating, per advisory, that the ten `go-git`, `x/crypto` and `grpc` findings in
  `/usr/bin/gomplate` are `not_affected`: those modules arrive behind the `git://`, `gs://` and SSH
  datasource schemes, and this image invokes gomplate with `env:` datasources only. Trivy filters
  them out of the SARIF and prints what it suppressed in the build log. Measured on
  `8.4.25-fpm`: 5 HIGH before, 0 after, with the OS-package findings untouched. `.vex/README.md`
  carries the reasoning and the conditions that invalidate it.
- **The published `prd` images are scanned for vulnerabilities** on every push that publishes, and
  the results land in the repository's Security tab — one category per variant, so `cli`, `fpm`,
  `apache` and `nginx` do not overwrite each other. `CRITICAL` and `HIGH` only, unfixed advisories
  filtered out. Nine findings on the `cli` image the day it was switched on, all in the bundled
  tooling rather than in PHP.
- **This file.** The GitHub release notes are regenerated from the previous tag by `make retag` and
  `make notes`, which discards anything written into them by hand; what is written here survives.

### Changed

- **gomplate 5.3.0, built with Go 1.27.** gomplate 5.2.0 carried dependency advisories published
  after the VEX document was written — two HIGH (`golang.org/x/text` CVE-2026-56851,
  `golang.org/x/net` CVE-2026-78669) and five lower — that the scan reported against
  `/usr/bin/gomplate`. 5.3.0 ships fixed modules, and the builder follows upstream's move to
  `golang:1.27-alpine`. Rendered configuration is byte-identical: the templates use none of what
  5.3.0 changed (configuration-file merging, the TOML parser, new functions).

- **The VEX document is down to one statement.** The go-git, gRPC and `x/crypto/ssh` findings are
  fixed upstream, so their nine statements are gone; the `x/crypto/openpgp` one (GO-2026-5932, no
  fix exists) still holds and now names `x/crypto` v0.58.0.

- **The late hooks' fingerprint covers their subdirectories.** A late hook commonly sources its
  steps from a directory of its own (`limesurvey.d/`, `drupal.d/`, `elasticms.d/`), and only the
  top-level files were hashed: an image that changed a step and nothing else never ran it on a
  volume that had already run the hooks. Every file under a subdirectory now counts, except
  `entrypoint.d/` and `boot.d/`. **On upgrade, a persistent `/app/var` re-runs its late hooks once**,
  since the fingerprint changes; they are expected to be re-runnable. On an ephemeral `/app/var`
  (`emptyDir`, `tmpfs`) they already run at every start, and nothing changes.

### Removed

- **The empty `/app/var/run/supervisord.pid` shipped in the image.** supervisord creates and
  rewrites its pidfile at every start; the copy baked into the image was never read.

### Fixed

- **The `cli` variant runs a child image's early hooks.** `entrypoint.d/*.sh` under
  `/opt/bin/container-entrypoint.d` was sourced by the web entrypoint only, so in a `cli` child a
  `<VARIABLE>_WCMTECH_DEFAULT` did nothing, silently. The two known `cli` children worked around it by
  sourcing this image's internal scripts by path, which is what stopped them when two of those
  scripts were removed. The early hooks now run at the same point as in the web variants.

- **Any uid can write `HOME`.** `/home/default` was `2755` to uid 1001, so an arbitrary OpenShift
  uid, a bare `-u 1000` or a `--user uid:gid` pair could not create `~/.npm`, `~/.cache` or
  `~/.config`: npm failed on its cache before doing anything. It is now world-writable and sticky,
  like the runtime directories, and keeps its setgid bit (`3777`).
- **The OpenSSL the image reports is the one it runs.** Node was brought in by copying the node
  image's `/usr/lib` over the Alpine one, which silently downgraded OpenSSL 3.5.8 to 3.5.7 and left
  the apk database describing packages that were no longer there, so a scanner reading it reported
  the wrong versions. Only the Node runtime is copied now, and its two runtime libraries come from apk.
- **The `cli` base layer stops on a failing command.** Its `RUN` read `set eux;` without the dash,
  which sets the positional parameters and no option.
- **The image scan uploads only the severities it says it does.** `aquasecurity/trivy-action`
  ignores its `severity` input when the output format is SARIF unless
  `limit-severities-for-sarif` is set, so the Security tab was filling with `MEDIUM` and `UNKNOWN`
  findings that the job's own table step never showed. Measured on `8.4.25-fpm`: the declared filter
  allows 5 findings; every severity was being uploaded.
- **`make release` no longer tags a tree that has no release commit.** `git commit ... || echo "No
  changes to commit."` swallowed every failure, not just an empty tree: a locked GPG agent made the
  signature fail, the target printed that message and carried on to tag. Measured: the old form exits
  `0` on a signing failure, the new one `128`.
- **`make release` refuses to start with untracked files present.** `git commit -a` stages tracked
  files only, so a file that was never added would be released without being committed.

## [8.4.25]

Re-published three times after the initial release: 2026-09-09 (late-hook helpers, startup banner),
2026-09-10 (request time limits), 2026-09-11 (the ini machinery). Each moved the `8.4.25` tag to a
newer commit, so an image pulled before those dates differs from one pulled after.

### Fixed

- **`memory_limit` is no longer capped at 16M.** A `php_admin_value` in the pool file pinned every
  request at 16M whatever `PHP_MEMORY_LIMIT` asked for — measured on the previous image: an
  application setting `512M` still saw `16M`, and so did one setting nothing at all. An application
  that configures nothing goes from **16M to 128M**, and `PHP_MEMORY_LIMIT` is honoured.
  **Check your pods' memory limits**: PHP can now legitimately use more than it did, and a limit sized
  around the capped behaviour may start triggering OOM kills.
  `PHP_FPM_REQUEST_MAX_MEMORY_IN_MEGABYTES` is unaffected — it still feeds `PHP_MEMORY_LIMIT`.
- **A web request is bounded in time again.** `max_execution_time` was rendered as `0` — the CLI
  SAPI's own value, picked up by the startup probe — and `request_terminate_timeout` was `0`, so
  nothing stopped a runaway or a blocked request. Measured: with a 5s limit set, a script in
  `sleep(20)` still answered `200` after 20.04s, and php-fpm still reported the worker as active 25s
  after the caller had been interrupted. They are now the `php.ini` values (30s, 60s) and 75s, above
  nginx's 65s and apache's 60s.
- **Late hooks get the entrypoint helper functions back.** A hook calling `log` failed with
  `log: command not found` and the boot was refused. `log`, `require-writable`, `require-executable`,
  `apply-template`, `create-symlink` and `print-banner` are supported: their names and argument order
  will not change.
- **The startup banner survives a web console that collapses runs of spaces**, and moved to
  `/opt/config/motd` — mount your own file there to replace it, an empty one to turn it off. A banner
  path that is a directory, which is what a bind mount leaves when its source is missing, is now an
  error that names the path instead of a silent no-op.
- **A reused `/opt/etc` no longer poisons the configuration.** The startup probe read back the
  previous run's rendered files, so a removed override kept applying and every extension symlink was
  recreated pointing at itself.
- **The php-fpm slowlog is `php-fpm-slow.log`**, no longer `php-fpm.log.slow`, which fell outside the
  `*.log` rotation glob and was never rotated.

### Changed

- **php.ini supplies the defaults.** The image used to render 190 directives at startup, most of them
  restating the value `php.ini` already had; it now renders **only what the operator sets** and lets
  `php.ini-production` / `php.ini-development` supply the rest. Two consequences: a `PHP_*` variable
  now carries what you asked for rather than the value in force — a hook or template reading
  `PHP_MEMORY_LIMIT` finds nothing unless someone set it, so ask PHP for the effective value — and
  `extension_dir` is PHP's own directory again, the `/opt/etc/php/extensions` symlink farm being gone.
  159 directives became settable that were not, and the list the image accepts ships at
  `/usr/local/share/base-php/ini-directives.list`.
- **Two defaults line up with what `8.5` already publishes**, because the old mechanism read them from
  the running PHP and the two versions answered differently: `opcache.max_accelerated_files` goes from
  **4000 to 10000**, PHP's own default, which sizes the opcache hash table for more scripts at a little
  more shared memory; and `register_argc_argv` goes from **On to Off** outside the CLI, so a script
  reading `$argv` while served by php-fpm has to set `PHP_REGISTER_ARGC_ARGV=1`.
- **A `PHP_*` variable that matches no directive is named at `INFO`** on startup. A typo used to
  configure nothing _and_ reach the application, in silence.
- **`docker run --read-only` without mounts refuses to start.** The image no longer declares `VOLUME`,
  so `/opt/etc`, `/opt/sbin`, `/app/tmp` and `/app/var` are yours to provide; the entrypoint names each
  unusable path and prints the `--tmpfs` line to add. On Kubernetes, mount an `emptyDir` at each.
- **Monitoring endpoints moved off the application port.** Apache serves `/server-status`, `/status`
  and `/real-time-status` on `9090`, as nginx already did; anything scraping `:9000/server-status` has
  to move.
- **A variable set by a late init hook no longer reaches the application.** Late hooks run as child
  processes, so a hook ending in `exit 0` no longer kills the container silently and a failing one is
  reported with its name. Use an early hook to inject a variable — those are still sourced.
- **php-fpm drains in-flight requests on shutdown**, waiting up to 15s. Kubernetes and OpenShift need
  nothing; a plain `docker stop` wants `-t 30` and compose wants `stop_grace_period: 30s`.
- **Any exit of nginx, php-fpm or apache stops the container**, including exit code 0.

[Unreleased]: https://github.com/Smals-Webtech/base-php/compare/8.4.26...8.4
[8.4.26]: https://github.com/Smals-Webtech/base-php/compare/8.4.25...8.4.26
[8.4.25]: https://github.com/Smals-Webtech/base-php/compare/8.4.24...8.4.25
