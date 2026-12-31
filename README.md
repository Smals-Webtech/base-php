# 🐘 PHP Base Image – smalswebtech/base-php

This repository provides a **production-ready, multi-variant PHP base image** built on Alpine and PHP 8.4.x, ideal for extending with any PHP application or framework (Laravel, Symfony, WordPress, etc.).

✅ Hosted on Docker Hub: [smalswebtech/base-php](https://hub.docker.com/r/smalswebtech/base-php)

## ✨ Features

- ✅ PHP 8 – consistent and up-to-date
- 📦 Multiple runtime variants: `cli`, `fpm`, `nginx`, `apache`
- ⚡ Lightweight Alpine Linux base
- 📂 Composer pre-installed
- 🚀 Multi-platform builds (`linux/amd64`, `linux/arm64`)
- 🔁 Advanced build tool using `docker buildx bake`
- ⚙️ Mature Container startup design

Building an image on top of this one? [docs/child-images.md](docs/child-images.md) lists what you can
rely on, where your configuration goes, and what to leave alone.

## 🧱 Filesystem layout and read-only design

The container is designed to run safely in **read-only mode**.
All immutable application code and static assets are baked into the image at build time, while writable paths are isolated into dedicated runtime volumes.

```text
/app        → Symfony application (build-time)
/opt/bin    → Entrypoint & setup scripts (build-time)
/opt/config → Static configuration templates (build-time)
```

Runtime-writable directories, which **the caller must provide**:

```text
/app/var    → Application runtime data (cache, logs, sessions, PIDs)
/app/tmp    → Temporary files
/opt/sbin   → Executable scripts rendered at startup (must be mounted `exec`)
/opt/etc    → Middleware configuration (Apache, PHP-FPM, Supervisor, etc.)
```

The image declares no `VOLUME` for them. A `VOLUME` is inherited by every child image and cannot be
removed, and anything a child image writes to such a path **during its build is silently discarded** —
a `RUN php bin/console cache:warmup` under `/app/var` would lose its files without an error. Dropping
the declarations means an image built on this one is free to write there at build time.

Those four directories are world-writable with the sticky bit, `/tmp` style: any uid may create
files there, only the owner may remove them. That is what lets the container run under **any**
`uid:gid` — including a build invoked as `--user $(id -u):$(id -g)`, so that its output belongs to
the person who started it, which puts the process in its own group rather than in group 0. Nothing
else is world-writable: the configuration templates under `/opt/config` are not.

In exchange the paths are yours to mount. The entrypoint checks them before rendering anything and
refuses to start, naming each unusable path, rather than failing halfway through:

```bash
docker run --read-only \
  --tmpfs /opt/etc --tmpfs /opt/sbin:exec --tmpfs /app/var --tmpfs /app/tmp \
  smalswebtech/base-php:8.4-nginx
```

On Kubernetes and OpenShift, mount an `emptyDir` at each path — `VOLUME` was never honoured there in
any case. The `cli` variant runs no supervisor and needs only `/opt/etc` and `/app/tmp`. Without
`--read-only` nothing has to be mounted at all: the writes land in the container layer.

Nothing in the image needs root, a capability or a setuid binary: every variant runs under an arbitrary
uid with `--cap-drop=ALL` and `--security-opt no-new-privileges`, which is what OpenShift's
`restricted-v2` SCC and the Pod Security `restricted` profile impose. The test suites assert it.

### Adding your own startup scripts

`/opt/config/sbin` is the extension point. Mount a `.tmpl` there and the entrypoint renders it with
the resolved environment and makes it executable in `/opt/sbin`:

```text
/opt/config/sbin/my-job.sh.tmpl   →   /opt/sbin/my-job.sh   (executable)
```

That is how the image renders its own supervised scripts, so anything you add is treated identically.
This is also why `/opt/sbin` must be mounted `exec`: a `noexec` mount makes `execve` fail with
`EACCES`, and a shell then quietly falls through to the next `PATH` entry rather than reporting an
error. The entrypoint refuses such a mount at startup.

Scripts that must exist in **every** variant — the `aws` wrapper, which shadows `/usr/bin/aws` on
`PATH` — are baked into `/usr/local/bin` instead, since the `cli` variant has no reason to mount
`/opt/sbin` at all. The rule: `/opt/sbin` carries what supervisor runs, `/usr/local/bin` carries the
`PATH` shims.

`/opt/etc` is regenerated from the templates on every start, so any file the image owns there is
replaced. Mount your own configuration as a template under `/opt/config` instead, and it is rendered
next to the image's files. Do not mount a single file into `/opt/etc`: the runtime creates its parent
directories as root, and an arbitrary uid can then no longer render the rest. See
[Mounting them from a ConfigMap](docs/child-vhosts-and-pools.md#mounting-them-from-a-configmap).

### Replacing the startup banner

The ASCII art printed at startup is data, not code: `/opt/config/motd`. Mount your own file there to
replace it, or an empty one to turn it off — no variable to set.

It is printed through the `print-banner` helper, which breaks up every run of spaces with a no-break
space. A web console that renders container logs into HTML collapses runs of ordinary spaces and
turns ASCII art into a single line of debris; this survives that. The substitution fires on runs of
two spaces and never on a single one, so words keep ordinary spaces between them and the lines stay
greppable in a log file. Write your banner with plain spaces — the protection is applied at startup,
to a mounted file exactly as to the image's own.

This layout cleanly separates static and dynamic concerns:
- the **base image remains immutable**,
- all runtime configuration and state are confined to the mounts listed above,
- allowing the container to run entirely in **read-only mode** with predictable behavior.

## ⚙️ Container startup design

The container implements a deterministic initialization flow to ensure consistent runtime configuration.  
A Bash entrypoint script prepares the environment by exporting all required variables, resolving user-defined values or falling back to predefined defaults.  
Configuration files (e.g., PHP and Supervisor .ini, Apache .conf, Varnish .vcl) and dynamic scripts (e.g. Varnish startup scripts) are rendered from gomplate templates using these variables.  
After successful generation, the script sanitizes the environment by unsetting all non-essential variables (except a defined whitelist required by runtime services).  
Supervisor is then launched as PID 1 to manage all application processes.  

A debug mode (`DEBUG=true`) raises the log levels to facilitate startup diagnostics.  
The entrypoint writes its own lines and the banner to **stderr**: stdout belongs to the command the
container runs, so `$(docker run ... php script.php)` receives the script's output alone.  
This approach ensures idempotent initialization, predictable config state, and no residual secrets or transient data in the container’s environment.  

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `DEBUG` | `false` | Set to `true` for debug-level logs: the entrypoint names each variable it removes, Apache logs at `debug`, nginx runs its debug binary. No value is printed. |
| `DEBUG_XTRACE` | `false` | Set to `true` to trace the whole startup sequence with `set -x`, for diagnosing a template or an unexpected value. **The trace prints every value, credentials included**, into the container log: on a workstation only, never on a deployment whose logs are collected. |

### Application startup hooks

A child image can run its own code during startup by dropping files into
`/opt/bin/container-entrypoint.d`. There are three places to do it, and they run at different moments:

| Stage | Where | When | Use it for |
|-------|-------|------|------------|
| Early hooks | `entrypoint.d/*.sh` | every start, before the environment is resolved | `<VARIABLE>_WCMTECH_DEFAULT` values |
| Boot hooks | `boot.d/*.sh`, `boot.d/*.php` | every start, after the image's own rendering | rendering your configuration, checks, idempotent migrations |
| Late hooks | `*.sh`, `*.php` | once per `/app/var` volume, after the boot hooks | one-off initialization |

**Boot hooks** — `/opt/bin/container-entrypoint.d/boot.d/*.sh` and `*.php`

They run at **every start**, after the image has rendered its own configuration and before the late
hooks, so a late hook can rely on what they render. Put here whatever lives in `/opt/etc` or
`/opt/sbin` — your vhosts, pools, Supervisor programs, application configuration — and anything that
must hold on every start. A late hook is skipped whenever `/app/var` outlives `/opt/etc`, and the
container then serves without the configuration it rendered.

```dockerfile
COPY --chown=1001:0 render.sh /opt/bin/container-entrypoint.d/boot.d/10-render.sh
```

They run exactly like late hooks — same child process, same helper functions, same
`CLEANUP_VAR_LIST`, same name order, and a non-zero exit refuses the start — with two differences:
they are not skipped, and they take **no lock**, since replicas start in parallel. So a boot hook
must be idempotent, and should write only paths that belong to the container (`/opt/etc`,
`/opt/sbin`, `/app/tmp`).

Idempotent migrations (`doctrine:migrations:migrate`, `drush updatedb`, LimeSurvey's `updatedb`)
belong here too. A late hook runs once per hook content, not once per image: a new image whose hooks
did not change skips them on a volume that already ran them, migration included. Two replicas
starting together run such a migration together; locking it is the job of the application or the
database, as it would be anywhere else.

**Late hooks** — `/opt/bin/container-entrypoint.d/*.sh` and `*.php`

They run after every configuration file has been rendered, the boot hooks included, and **before
Supervisor starts**, so no web server or php-fpm is listening yet. This is where one-off
initialization belongs. They run as uid `1001`, with `/app` as the working directory.

```dockerfile
COPY --chown=1001:0 migrate.sh /opt/bin/container-entrypoint.d/10-migrate.sh
```

Each one runs as a **child process** — `.sh` with `bash -e -o pipefail`, `.php` with `php -f`. Three
things follow from that:

- **A non-zero exit stops the boot**, and the log names the hook and its status. Any failing command
  in a hook is enough, exactly as before.
- **`exit 0` ends the hook, not the container.** Use a non-zero exit to refuse the start.
- **A variable a late hook sets does not leave it.** It reaches neither the entrypoint, nor the next
  hook, nor the application. To put a variable in the application's environment, use an early hook,
  which is sourced.

**The entrypoint's helper functions are available**, loaded through `BASH_ENV` before your script
runs — there is nothing to source. These six are supported, and their names and argument order will
not change:

| Function | Signature | What it does |
|----------|-----------|--------------|
| `log` | `log LEVEL MESSAGE` | Writes a line in the container's own format, on stderr. `LEVEL` is `INFO`, `WARN`, `ERROR` or `DEBUG`. |
| `require-writable` | `require-writable DIR` | Creates `DIR` and proves it writable with a real write. On failure, logs the reason and the exact mount to add. |
| `require-executable` | `require-executable DIR` | The same plus an execution probe, for a path you render scripts into. Catches a `noexec` mount, which otherwise fails silently. |
| `apply-template` | `apply-template SRC DEST` | Renders a gomplate template, or every `*.tmpl` in a directory. This is what the entrypoint renders its own configuration with. |
| `create-symlink` | `create-symlink SRC DEST` | Creates a symlink, replacing one that already points elsewhere. |
| `print-banner` | `print-banner [FILE]` | Prints a banner from `FILE`, defaulting to the image's own `/opt/config/motd`, protected against a log viewer that collapses runs of spaces. |

`apply-template` and `print-banner` are the interesting ones for a child image: put your own
templates and your own banner under `/opt/config`, and you get the same writability preflight, the
same log format, and the same protection against a web console that mangles ASCII art.

```bash
#!/bin/bash
print-banner /opt/config/myapp/motd
log "INFO" "myapp: rendering the application configuration"
apply-template /opt/config/myapp/settings.ini.tmpl /opt/etc/myapp/settings.ini
```

All but `log` **return 1 on failure**, which under the hook's `bash -e` ends the hook and so stops
the boot. That is usually what you want; call them with that in mind on a path that is genuinely
optional. `print-banner` is the one exception worth knowing: called with **no argument** it is
silent when the image ships no banner, because the image's own is optional; called with an explicit
path it fails loudly, because you meant that file — including when that path is a directory, which
is what a bind mount leaves behind when its source is missing on the host. Anything named with a
leading underscore is internal and may change. A `.php` hook gets none of this — it has no shell.

Three more things are worth knowing before writing one.

**They run once per `/app/var` volume, not once per image.** A fingerprint of the hook filenames
and their contents is written to `/app/var/lock/appinit`; the hooks re-run when that fingerprint
changes, and are skipped otherwise. On an ephemeral volume — a `tmpfs`, or an `emptyDir` recreated
with the pod — that means they run at every start. The fingerprint covers the top-level `*.sh` and
`*.php` files and **every file in their subdirectories**, so a step a hook sources from a directory of
its own (`myapp.d/10-migrate.sh`) counts as the hook's code: changing it re-runs the late hooks.
`entrypoint.d/` and `boot.d/` are left out, since they are other stages.

**Replicas sharing that volume are serialised.** With `/app/var/lock` on a shared claim, one replica
runs the hooks while the others wait, then find the marker written and skip. `APP_INIT_LOCK_TIMEOUT`
bounds the wait; a container that gives up fails its boot rather than run someone else's migration
alongside them.

**They see the full environment, secrets included.** Hooks run before the entrypoint sanitizes the
environment, so `SUPERVISOR_XMLRPC_UNIX_SOCKET_PASSWORD`, `AWS_SECRET_ACCESS_KEY` and anything else
passed to the container are readable. A hook that dumps `env` to a log publishes them.

**They are told what the application will not see.** `CLEANUP_VAR_LIST` holds the colon-separated
names of every variable the entrypoint unsets before the application starts: this image's php.ini
directives, pool and extension settings, AWS settings, and every `<VARIABLE>_WCMTECH_DEFAULT` a child
image declared. A hook that hands variables to the application on its own — rendering php-fpm
`env[]` entries, writing a dotenv file — has to leave those out, or it brings back exactly what the
cleanup removes, secrets included:

```bash
[[ ":${CLEANUP_VAR_LIST}:" == *":${name}:"* ]] && continue   # the image's own: leave it out
```

The list is in the late hooks' environment only; it never reaches the application.

The `cli` variant runs neither boot nor late hooks: it has no Supervisor and a shorter entrypoint. A worker
or cron image built from it has to invoke its initialization itself. It does run the early hooks below,
at every start, the same way the web variants do.

**Early hooks** — `/opt/bin/container-entrypoint.d/entrypoint.d/*.sh`

They are sourced rather than run as a child, before the environment is resolved, which makes them the
place to set `<VARIABLE>_WCMTECH_DEFAULT` values — a default of your own that a runtime environment
variable can still override. They cannot start services: nothing is rendered yet. They are loaded at
one fixed point in the sequence whatever you name them, so your own numbering cannot land after the
defaults have been resolved.

**What crosses into the application, and what does not:**

| Set in | How | Seen by a boot or late hook | Seen by the application |
|--------|-----|-----------------------------|-------------------------|
| Early hook | `FOO_WCMTECH_DEFAULT=x` | Yes, under the name `FOO` | **No** — unset just before the exec |
| Early hook | `export FOO=x` | Yes | **Yes** |
| Early hook | `FOO=x`, not exported | No | No |
| Boot or late hook | Anything at all | — | No, it dies with the hook's process |

Two things follow that are easy to get wrong. `<VARIABLE>_WCMTECH_DEFAULT` only means anything in an
early hook: the defaults are resolved before the late hooks run, so the suffix does nothing there —
it is a plain variable with a long name. And an exported variable is the only thing that reaches the
application, which is why the suffix is the right tool for a value the entrypoint needs and the
application must not see.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `APP_INIT_LOCK_TIMEOUT` | `300` | Seconds a replica waits for another one sharing `/app/var/lock` to finish running the hooks before failing its own boot. |

## 👷 Supervisor Configuration

| Environment Variable                         | Default (prd)                  | Default (dev)                  | Documentation                                                                        |
|----------------------------------------------|--------------------------------|--------------------------------|--------------------------------------------------------------------------------------|
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_ENABLED`      | "true"                         | "true"                         | [Link](https://supervisord.org/api.html#xml-rpc-api-documentation)                   |
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_PATH`         | "/app/var/run/supervisor.sock" | "/app/var/run/supervisor.sock" | [Link](https://supervisord.org/configuration.html#supervisorctl-section-values)      |
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_CHMOD`        | "0700"                         | "0700"                         | [Link](https://supervisord.org/configuration.html#unix-http-server-section-settings) |
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_AUTH_ENABLED` | "true"                         | "true"                         | [Link](https://supervisord.org/configuration.html#supervisorctl-section-values)      |
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_USERNAME`     | "admin"                        | "admin"                        | [Link](https://supervisord.org/configuration.html#supervisorctl-section-values)      |
| `SUPERVISOR_XMLRPC_UNIX_SOCKET_PASSWORD`     | random at every start          | random at every start          | [Link](https://supervisord.org/configuration.html#supervisorctl-section-values)      |
| `SUPERVISOR_XMLRPC_INET_ENABLED`             | "false"                        | "false"                        | [Link](https://supervisord.org/configuration.html#inet-http-server-section-settings) |
| `SUPERVISOR_XMLRPC_INET_HOST`                | ""                             | ""                             | [Link](https://supervisord.org/configuration.html#inet-http-server-section-settings) |
| `SUPERVISOR_XMLRPC_INET_PORT`                | "9744"                         | "9744"                         | [Link](https://supervisord.org/configuration.html#inet-http-server-section-settings) |
| `SUPERVISOR_XMLRPC_INET_USERNAME`            | "admin"                        | "admin"                        | [Link](https://supervisord.org/configuration.html#inet-http-server-section-settings) |
| `SUPERVISOR_XMLRPC_INET_PASSWORD`            | required when enabled          | required when enabled          | [Link](https://supervisord.org/configuration.html#inet-http-server-section-settings) |

> **What the socket credentials do and do not protect.** Everything in the container runs as uid
> `1001`, php-fpm included, and the socket is owned by that user. An application able to run code
> can therefore reach Supervisor whatever the password is: the credentials are not a boundary
> between the application and the process manager, and nothing in this image makes them one. They
> matter for a sidecar sharing the runtime volume, which is why the rendered files carrying them are
> written `0600`. Change `SUPERVISOR_XMLRPC_UNIX_SOCKET_PASSWORD` from its default anyway, and
> change `SUPERVISOR_XMLRPC_INET_PASSWORD` before enabling the INET server — with
> `SUPERVISOR_XMLRPC_INET_HOST` empty it listens on every interface.
| `SUPERVISOR_FAIL_FAST_ENABLED`               | "true"                         | "true"                         | see below                                                                            |
| `SUPERVISOR_FAIL_FAST_PROGRAMS`              | "nginx php-fpm apache"         | "nginx php-fpm apache"         | see below                                                                            |

### Fail-fast

The web server and PHP-FPM run with `autorestart=false`: Supervisor is not meant to bring them back, the
orchestrator is meant to replace the container. On its own Supervisor would only mark the program `EXITED`
and keep running, leaving the container up — and a master killed outside its own signal handling (SIGKILL,
OOM) leaves its workers reparented to PID 1, still holding the listen sockets and still answering requests
with nothing supervising them.

An event listener watches for that and stops Supervisor, so the container exits and the orphaned workers go with it. A stop Supervisor asked for is reported differently and is ignored, so ordinary shutdowns are unaffected. `varnish` is deliberately not watched: it runs with `autorestart=true` and recovers on its own.

The container exits with status `0`, so use a restart policy that does not look at the exit code (`always`, `unless-stopped`, or any orchestrator acting on a failed liveness probe) rather than `on-failure`.

`SUPERVISOR_FAIL_FAST_PROGRAMS` holds Supervisor _program_ names, which are not always the filename — `apache2.ini` declares `[program:apache]`. A program a given variant never starts is simply never seen, so one list covers them all. The CLI variant does not run Supervisor at all and is unaffected.

## ♻️ Logrotate Configuration

On read-only deployments (OpenShift, Kubernetes) logs are typically written to a shared writable volume — an `emptyDir` mounted at `/app/var/log` — and forwarded by a sidecar collector (Fluentd, Alloy). Without rotation those files grow until they exhaust the volume and the pod is evicted.

The image rotates them with `logrotate`, triggered every 60 seconds by a Supervisor `TICK_60` event listener (no cron daemon is required).
The state file lives on the writable `/app/var/run` volume and the default policy uses `copytruncate`, so no service has to be signalled to reopen its log file — which keeps the whole mechanism compatible with the read-only root filesystem and the non-root runtime user.

This is a **single, global policy**: the four variables below render one `logrotate` stanza that applies to every file matched by `LOGROTATE_DEFAULT_PATH`.
To change the behaviour, override those variables — the change applies to all matched files at once.
Do **not** add a second stanza that also matches a file already covered by the glob: `logrotate` registers each file to the first stanza that matches it (configuration files are read in alphabetical order) and rejects any later match with a `duplicate log entry` error, so per-file overrides that overlap the glob are ignored and make the run exit non-zero.
If you need genuinely different policies per file, keep their paths disjoint from `LOGROTATE_DEFAULT_PATH`.

| Environment Variable          | Default                            | Description                                                                                             |
|-------------------------------|------------------------------------|---------------------------------------------------------------------------------------------------------|
| `LOGROTATE_DEFAULT_PATH`      | "/app/var/log/*.log"               | Glob of log files to rotate. Point it at whatever the application writes on the shared volume.           |
| `LOGROTATE_DEFAULT_SIZE_LIMIT`| "50M"                              | Rotate a file once it grows past this size (`logrotate` `size` directive).                               |
| `LOGROTATE_DEFAULT_RETENTION` | "5"                                | Number of rotated files to keep (`logrotate` `rotate` directive).                                       |
| `LOGROTATE_DEFAULT_OPTIONS`   | "compress;copytruncate;missingok;notifempty" | `logrotate` directives applied to the stanza, separated by `;`. A directive keeps its argument: `maxage 7`, `olddir /app/var/log/old`. Keep `copytruncate` on a read-only root filesystem. The rendered stanza is validated at startup and the container refuses to boot if it is malformed. |

### Extra log files

The web server can write a second copy of its logs to files, for a sidecar that ships them, while the
container's output stays as it is:

```yaml
# nginx variants
NGINX_EXTRA_ACCESS_LOG_PATH: /app/var/log/nginx_access.log
NGINX_EXTRA_ERROR_LOG_PATH: /app/var/log/nginx_error.log
# apache variants
APACHE_EXTRA_ACCESS_LOG_PATH: /app/var/log/apache_access.log
APACHE_EXTRA_ERROR_LOG_PATH: /app/var/log/apache_error.log
```

Empty, the default, writes no file. In `/app/var/log` the files are rotated by the policy above.

The access log is in the `logfmt_extended` format, one `key=value` line per request:

- `uri` and `referer` come without their query string, which can hold tokens. A token in the path itself
  is still there.
- The duration is `dur_s`, in seconds, for nginx and `dur_us`, in microseconds, for Apache, which has no
  decimal seconds.
- Requests to the monitoring port are left out.

A vhost that sets its own logs behaves differently in each server:

| | nginx | Apache |
|---|---|---|
| Its own access log | Not in the extra file | In the extra file as well |
| Its own error log | Not in the extra file | Not in the extra file |

PHP errors are only in the container's output by default. With `PHP_FASTCGI_LOGGING=On`, PHP gives them to the
web server too, so they are in the extra error file, with the request that caused them. nginx cuts a line at
2 KB. The container's output then has them twice.

With `APACHE_EXTRA_ERROR_LOG_PATH`, Apache's errors reach the container's stdout instead of its stderr.
If the volume fills up in spite of the rotation (see [Sizing the volume](#sizing-the-volume)), that file stops
until the container restarts; the container's output goes on.

### Request ID

Every request has one ID, `rid` in the `logfmt_extended` format, to find its lines in every log. nginx or
Apache creates it, unless a proxy in front, such as Varnish, already sent one in `X-Request-Id`: 8 to 128
letters, digits or `.`, `_`, `:`, `-`. Anything else is replaced.

PHP receives it as `$_SERVER['HTTP_X_REQUEST_ID']`, for the application's own logs. To have it in the access
log of PHP-FPM, set a format with it, for example:

```yaml
PHP_FPM_ACCESS_FORMAT: 'rid=%{HTTP_X_REQUEST_ID}e status=%s dur_s=%{seconds}d mem_kb=%{kilo}M'
```

Write a quote as `\"` in this variable: PHP-FPM drops a plain one.

The ID is not sent back to the browser: a cache would store it and give it to several visitors.

### Adding a stanza of your own

`logrotate.conf` is an `include /opt/etc/logrotate.d`, and every `.tmpl` in
`/opt/config/logrotate/logrotate.d` is rendered into it at startup with the resolved environment.
Mount one there to rotate files the global glob does not cover:

```text
/opt/config/logrotate/logrotate.d/myapp.conf.tmpl   →   /opt/etc/logrotate.d/myapp.conf
```

The `options` datasource is available to your template, so a stanza can reuse
`LOGROTATE_DEFAULT_OPTIONS` rather than restate the policy:

```gotemplate
/app/var/log/myapp/*.log {
    size 10M
    rotate 3
{{- range (datasource "options") }}
    {{ . }}
{{- end }}
}
```

Keep its paths **disjoint** from `LOGROTATE_DEFAULT_PATH`, for the reason given above: a file matched
by two stanzas makes the whole run fail with `duplicate log entry`.

### Sizing the volume

`copytruncate` copies the file and then truncates the original in place, which is what lets rotation
work without signalling any service on a read-only root filesystem. Two consequences worth planning
for:

- **A small loss window.** Lines written between the copy and the truncation are lost. For access and
  error logs that is a handful of lines per rotation; if you cannot afford it, ship the logs off the
  volume with a sidecar collector rather than relying on the rotated files.
- **Transient double size.** During a rotation the live file and its copy exist together, and with
  `compress` the compressed output briefly joins them. Budget roughly
  `LOGROTATE_DEFAULT_SIZE_LIMIT × (LOGROTATE_DEFAULT_RETENTION + 2)` per matched pattern as an upper
  bound — compression usually brings the steady state well below that, but the peak is what evicts a
  pod. With the defaults, that is about 350 MB for `/app/var/log/*.log`; size the `emptyDir`
  accordingly, or lower the limit.

## 🐘 PHP Configuration

The image ships with every extension pre-installed and is designed to run read-only. Configuration is
therefore done through the environment: every `php.ini` directive is settable with a variable whose
name is the directive upper-cased, with `.` replaced by `_` — `memory_limit` is `PHP_MEMORY_LIMIT`,
`opcache.memory_consumption` is `PHP_OPCACHE_MEMORY_CONSUMPTION`.

At startup the entrypoint writes **only the directives you set** into `/opt/etc/php/conf.d`, the
writable path `PHP_INI_SCAN_DIR` points at. `/usr/local/etc/php/php.ini` — `php.ini-production` in the
`prd` variants, `php.ini-development` in the `dev` ones — is loaded first and supplies every value you
leave alone. The variable itself is removed from the environment before the application starts.

The set of directives is not a list anyone maintains: it is enumerated from PHP at build time and
shipped at `/usr/local/share/base-php/ini-directives.list`. See [docs/php.md](docs/php.md) for the
whole mechanism, the eight directives the image deliberately sets itself, and the deprecated
variables.

### Core

The table below lists the most commonly overridden core directives, with the value that applies when
you set nothing. All of them come from `php.ini` except `expose_php` and `date.timezone`, which the
image sets itself. Every other directive PHP knows is settable the same way — see
[docs/php.md](docs/php.md).

| Directive | Environment Variable | Default (prd) | Default (dev) | Documentation |
|-----------|----------------------|---------------|---------------|---------------|
| `memory_limit` | `PHP_MEMORY_LIMIT` | `128M` | `128M` | [Link](https://www.php.net/manual/en/ini.core.php#ini.memory-limit) |
| `max_execution_time` | `PHP_MAX_EXECUTION_TIME` | `30` | `30` | [Link](https://www.php.net/manual/en/info.configuration.php#ini.max-execution-time) |
| `max_input_time` | `PHP_MAX_INPUT_TIME` | `60` | `60` | [Link](https://www.php.net/manual/en/info.configuration.php#ini.max-input-time) |
| `post_max_size` | `PHP_POST_MAX_SIZE` | `8M` | `8M` | [Link](https://www.php.net/manual/en/ini.core.php#ini.post-max-size) |
| `upload_max_filesize` | `PHP_UPLOAD_MAX_FILESIZE` | `2M` | `2M` | [Link](https://www.php.net/manual/en/ini.core.php#ini.upload-max-filesize) |
| `display_errors` | `PHP_DISPLAY_ERRORS` | `Off` | `On` | [Link](https://www.php.net/manual/en/errorfunc.configuration.php#ini.display-errors) |
| `error_reporting` | `PHP_ERROR_REPORTING` | `E_ALL & ~E_DEPRECATED` | `E_ALL` | [Link](https://www.php.net/manual/en/function.error-reporting.php) |
| `expose_php` | `PHP_EXPOSE_PHP` | `Off` | `Off` | [Link](https://www.php.net/manual/en/ini.core.php#ini.expose-php) |
| `date.timezone` | `PHP_DATE_TIMEZONE` | `Europe/Brussels` | `Europe/Brussels` | [Link](https://www.php.net/manual/en/datetime.configuration.php#ini.date.timezone) |
| `open_basedir` | `PHP_OPEN_BASEDIR` | `""` | `""` | [Link](https://www.php.net/manual/en/ini.core.php#ini.open-basedir) |
| `disable_functions` | `PHP_DISABLE_FUNCTIONS` | `""` | `""` | [Link](https://www.php.net/manual/en/ini.core.php#ini.disable-functions) |
| `realpath_cache_size` | `PHP_REALPATH_CACHE_SIZE` | `4M` | `4M` | [Link](https://www.php.net/manual/en/ini.core.php#ini.realpath-cache-size) |
| `zend.assertions` | `PHP_ZEND_ASSERTIONS` | `-1` | `1` | [Link](https://www.php.net/manual/en/ini.core.php#ini.zend.assertions) |
| `zend.exception_ignore_args` | `PHP_ZEND_EXCEPTION_IGNORE_ARGS` | `On` | `Off` | [Link](https://www.php.net/manual/en/ini.core.php#ini.zend.exception-ignore-args) |

### PHP Extensions

Each extension's activation is controlled by a variable built from the **extension name**,
uppercased: `PHP_APCU_ENABLED=false` disables `apcu`, `PHP_XDEBUG_ENABLED=false` disables `xdebug`.
Enabling one links its `.ini` into the scan directory, which is what loads it; disabling one leaves
the extension on disk and out of the process.

Do not confuse `PHP_APCU_ENABLED` with `PHP_APC_ENABLED`: the second is the `apc.enabled` ini
directive, a different setting.

An extension's own directives are set like any other: upper case, with `.` turned into `_`
(`apc.shm_size` is `PHP_APC_SHM_SIZE`). See [How a directive is configured](docs/php.md#how-a-directive-is-configured).

| Environment Variable        | Extension       | Enabled (prd) | Enabled (dev) | Documentation                                                               |
|-----------------------------|-----------------|---------------|---------------|-----------------------------------------------------------------------------|
| `PHP_APCU_ENABLED`          | `apcu`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.apcu.php)                         |
| `PHP_BCMATH_ENABLED`        | `bcmath`        | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.bc.php)                           |
| `PHP_BZ2_ENABLED`           | `bz2`           | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.bzip2.php)                        |
| `PHP_CALENDAR_ENABLED`      | `calendar`      | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.calendar.php)                     |
| `PHP_EXIF_ENABLED`          | `exif`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.exif.php)                         |
| `PHP_GD_ENABLED`            | `gd`            | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.image.php)                        |
| `PHP_GETTEXT_ENABLED`       | `gettext`       | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.gettext.php)                      |
| `PHP_INTL_ENABLED`          | `intl`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.intl.php)                         |
| `PHP_LDAP_ENABLED`          | `ldap`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.ldap.php)                         |
| `PHP_MYSQLI_ENABLED`        | `mysqli`        | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.mysqli.php)                       |
| `PHP_OPCACHE_ENABLED`       | `opcache`       | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.opcache.php)                      |
| `PHP_OPENTELEMETRY_ENABLED` | `opentelemetry` | `false`       | `false`       | [Link](https://github.com/open-telemetry/opentelemetry-php-instrumentation) |
| `PHP_PCNTL_ENABLED`         | `pcntl`         | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.pcntl.php)                        |
| `PHP_PDO_MYSQL_ENABLED`     | `pdo_mysql`     | `true`        | `true`        | [Link](https://www.php.net/manual/en/ref.pdo-mysql.php)                     |
| `PHP_PDO_PGSQL_ENABLED`     | `pdo_pgsql`     | `true`        | `true`        | [Link](https://www.php.net/manual/en/ref.pdo-pgsql.php)                     |
| `PHP_PGSQL_ENABLED`         | `pgsql`         | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.pgsql.php)                        |
| `PHP_REDIS_ENABLED`         | `redis`         | `true`        | `true`        | [Link](https://github.com/phpredis/phpredis/)                               |
| `PHP_SOAP_ENABLED`          | `soap`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.soap.php)                         |
| `PHP_SODIUM_ENABLED`        | `sodium`        | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.sodium.php)                       |
| `PHP_TIDY_ENABLED`          | `tidy`          | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.tidy.php)                         |
| `PHP_XDEBUG_ENABLED`        | `xdebug`        | `false`       | `true`        | [Link](https://xdebug.org/)                                                 |
| `PHP_XSL_ENABLED`           | `xsl`           | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.xsl.php)                          |
| `PHP_ZIP_ENABLED`           | `zip`           | `true`        | `true`        | [Link](https://www.php.net/manual/en/book.zip.php)                          |

### Adding Custom Extensions from a Child Image

The parent image uses the `PHP_EXT_INSTALL` variable to define the default list of extensions to install.
To allow child images to add their own extensions without modifying the parent image, an additional variable is provided: **`PHP_EXT_INSTALL_CUSTOM`**.

The child image installs the extension itself and names it in `PHP_EXT_INSTALL_CUSTOM`, which gives it
a `PHP_<EXT>_ENABLED` switch like the image's own. It then runs `update-ini-directives`, so that the
extension's directives can be set through `PHP_*` variables and are removed from the application
environment like every other one — see [docs/php.md](docs/php.md#extensions).

This image uses **[mlocati/docker-php-extension-installer](https://github.com/mlocati/docker-php-extension-installer)** to install PHP extensions in a simple and reliable way.

**Example in a child image:**

```Dockerfile
USER root

ENV PHP_EXT_INSTALL_CUSTOM="redis-stable apcu"

RUN install-php-extensions ${PHP_EXT_INSTALL_CUSTOM} \
 && update-ini-directives

USER 1001
```

### Bringing your own vhost or php-fpm pool

What the image sets at nginx's `http` level and in php-fpm's `[global]` section applies to a vhost
and a pool a child image adds. What it sets inside its default server and its `[www]` pool does
not: dotfile blocking, the guarded PHP location, soft throttling, `request_terminate_timeout`, the
slow log. [docs/child-vhosts-and-pools.md](docs/child-vhosts-and-pools.md) lists both sides, with a
vhost and a pool to start from.

### FastCGI Process Manager (FPM)

[Configuration](docs/php-fpm.md)  

## 🪶 Apache Configuration

Apache is only active in the `apache-prd` and `apache-dev` variants. The flag below is set automatically by the image — override it only if you build a custom variant.

| Environment Variable | Default (prd) | Default (dev) | Description |
|----------------------|---------------|---------------|-------------|
| `APACHE_ENABLED` | `true` | `true` | Controls whether the entrypoint renders Apache configuration files and registers Apache as a supervised process. Set to `false` to disable Apache entirely (e.g. in a custom variant where only PHP-FPM is needed). |

| Environment Variable                          | Default (prd)                                                  | Default (dev)                                                  | Documentation                                                                        |
|-----------------------------------------------|----------------------------------------------------------------|----------------------------------------------------------------|--------------------------------------------------------------------------------------|
| `APACHE_SERVER_TOKENS`                        | `Prod`                                                         | `Prod`                                                         | [Link](https://httpd.apache.org/docs/2.4/mod/core.html#servertokens)                 |
| `APACHE_SERVER_ROOT`                          | `/app/var/www`                                                 | `/app/var/www`                                                 | [Link](https://httpd.apache.org/docs/2.4/mod/core.html#serverroot)                   |
| `APACHE_LISTEN`                               | `9000`                                                         | `9000`                                                         | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#listen)                 |
| `APACHE_SERVER_ADMIN`                         | `you@example.com`                                              | `you@example.com`                                              | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#serveradmin)            |
| `APACHE_SERVER_SIGNATURE`                     | `On`                                                           | `On`                                                           | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#serversignature)        |
| `APACHE_LOG_FORMAT_COMBINED`                  | `%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\"` | `%h %l %u %t \"%r\" %>s %b \"%{Referer}i\" \"%{User-Agent}i\"` | [Link](https://httpd.apache.org/docs/2.4/mod/mod_log_config.html)                    |
| `APACHE_LOG_FORMAT_COMMON`                    | `%h %l %u %t \"%r\" %>s %b`                                    | `%h %l %u %t \"%r\" %>s %b`                                    | [Link](https://httpd.apache.org/docs/2.4/mod/mod_log_config.html)                    |
| `APACHE_EXTRA_ACCESS_LOG_PATH`                | _(empty)_                                                      | _(empty)_                                                      | Second access log, see [Extra log files](#extra-log-files)                           |
| `APACHE_EXTRA_ERROR_LOG_PATH`                 | _(empty)_                                                      | _(empty)_                                                      | Second error log, see [Extra log files](#extra-log-files)                            |
| `APACHE_DAEMON_LOG`                           | `info`                                                         | `info`                                                         | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#loglevel)                  |
| `APACHE_TIMEOUT`                              | `60`                                                           | `60`                                                           | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#timeout)                   |
| `APACHE_KEEP_ALIVE`                           | `On`                                                           | `On`                                                           | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#keepalive)                 |
| `APACHE_KEEP_ALIVE_TIMEOUT`                   | `5`                                                            | `5`                                                            | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#maxkeepaliverequests)      |
| `APACHE_USE_CANONICAL_NAME`                   | `Off`                                                          | `Off`                                                          | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#usecanonicalname)          |
| `APACHE_ACCESS_FILE_NAME`                     | `.htaccess`                                                    | `.htaccess`                                                    | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#accessfilename)            |
| `APACHE_HOSTNAME_LOOKUPS`                     | `Off`                                                          | `Off`                                                          | [Link](https://httpd.apache.org/docs/2.4/en/mod/core.html#hostnamelookups)           |
| `APACHE_MPM_WORKER_START_SERVERS`             | `3`                                                            | `3`                                                            | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#startservers)           |
| `APACHE_MPM_WORKER_MIN_SPARE_THREADS`         | `75`                                                           | `75`                                                           | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#minsparethreads)        |
| `APACHE_MPM_WORKER_MAX_SPARE_THREADS`         | `250`                                                          | `250`                                                          | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#maxsparethreads)        |
| `APACHE_MPM_WORKER_THREADS_PER_CHILD`         | `25`                                                           | `25`                                                           | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#threadsperchild)        |
| `APACHE_MPM_WORKER_MAX_REQUEST_WORKERS`       | `400`                                                          | `400`                                                          | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#maxrequestworkers)      |
| `APACHE_MPM_WORKER_MAX_CONNECTIONS_PER_CHILD` | `0`                                                            | `0`                                                            | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#maxconnectionsperchild) |
| `APACHE_MPM_WORKER_MAX_MEM_FREE`              | `2048`                                                         | `2048`                                                         | [Link](https://httpd.apache.org/docs/2.4/mod/mpm_common.html#maxmemfree)             |

## 🟩 Nginx Configuration

Nginx is only active in the `nginx-prd` and `nginx-dev` variants. It acts as a reverse proxy in front of PHP-FPM, communicating via a Unix socket.

### Activation

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_ENABLED` | `false` | Controls whether Nginx config files are rendered and Nginx is registered as a supervised process. Set automatically by the image in the `nginx` variants. |
| `NGINX_LUA_ENABLED` | `false` | Load Lua modules (`ndk_http_module`, `ngx_http_lua_module`, `ngx_http_lua_upstream_module`). |
| `NGINX_NJS_ENABLED` | `false` | Load the NJS JavaScript module (`ngx_http_js_module`). |
| `NGINX_DEBUG_ENABLED` | `false` | Use the `nginx-debug` binary with verbose logging. Inherits `$DEBUG` if set. |

### Logging

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_DEFAULT_ACCESS_LOG_PATH` | `/dev/stdout` | Access log destination. |
| `NGINX_DEFAULT_ACCESS_LOG_FORMAT_NAME` | `combined_extended` | Log format name. Available: `main`, `main_timed`, `combined_extended`, `json_extended`, `ecs_json`, `logfmt_extended`. |
| `NGINX_DEFAULT_ERROR_LOG_PATH` | `/dev/stdout` | Error log destination. |
| `NGINX_DEFAULT_ERROR_LOG_LEVEL` | `warn` | Error log level (`debug`, `info`, `notice`, `warn`, `error`, `crit`). |
| `NGINX_EXTRA_ACCESS_LOG_PATH` | _(empty)_ | Second access log, see [Extra log files](#extra-log-files). |
| `NGINX_EXTRA_ERROR_LOG_PATH` | _(empty)_ | Second error log, at the same level. |

### Performance & Timeouts

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_KEEPALIVE_TIMEOUT` | `65s` | Keepalive connection timeout. |
| `NGINX_KEEPALIVE_REQUESTS` | `1000` | Maximum requests per keepalive connection. |
| `NGINX_SEND_TIMEOUT` | `60s` | Timeout for transmitting a response to the client. |
| `NGINX_SENDFILE` | `off` | Enable kernel `sendfile()`. Set to `on` for static file serving on bare-metal. |
| `NGINX_TCP_NOPUSH` | `on` | Send response headers in one packet. |
| `NGINX_TCP_NODELAY` | `on` | Disable Nagle's algorithm for keepalive connections. |
| `NGINX_IGNORE_INVALID_HEADERS` | `on` | Ignore headers with invalid names. |
| `NGINX_WORKER_PROCESSES` | derived from the CPU limit | Worker count. Defaults to the container's CPU allowance rounded up, or `auto` when no limit is set — nginx's own `auto` counts the _host's_ cores, since a cgroup quota is invisible to it. |
| `NGINX_CLIENT_MAX_BODY_SIZE` | `2m` | Maximum allowed request body size. Kept in step with PHP's `upload_max_filesize`: set below it and nginx answers 413 before PHP sees the upload. |
| `NGINX_CLIENT_HEADER_BUFFER_SIZE` | `1k` | Buffer size for reading client request headers. |
| `NGINX_CLIENT_HEADER_TIMEOUT` | `60s` | Timeout for reading client request headers. |
| `NGINX_CLIENT_BODY_TIMEOUT` | `60s` | Timeout for reading client request body. |
| `NGINX_CLIENT_BODY_IN_SINGLE_BUFFER` | `off` | Store client body in a single buffer. |
| `NGINX_CLIENT_BODY_IN_FILE_ONLY` | `off` | Always store client body in a temporary file. |
| `NGINX_LARGE_CLIENT_HEADER_BUFFERS_COUNT` | `4` | Number of large client header buffers. |
| `NGINX_LARGE_CLIENT_HEADER_BUFFERS_SIZE` | `8k` | Size of each large client header buffer. |
| `NGINX_SERVER_NAMES_HASH_BUCKET_SIZE` | `128` | `server_names_hash_bucket_size` directive. |
| `NGINX_SERVER_NAMES_HASH_MAX_SIZE` | `512` | `server_names_hash_max_size` directive. |

### Proxy

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_PROXY_CONNECT_TIMEOUT` | `65s` | Timeout for establishing a connection to the upstream. |
| `NGINX_PROXY_SEND_TIMEOUT` | `65s` | Timeout for transmitting a request to the upstream. |
| `NGINX_PROXY_READ_TIMEOUT` | `65s` | Timeout for reading a response from the upstream. |
| `NGINX_PROXY_REQUEST_BUFFERING` | `on` | Buffer the full client request body before proxying. |

### Compression (Gzip)

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_GZIP_ENABLED` | `on` | Enable gzip compression. |
| `NGINX_GZIP_COMP_LEVEL` | `6` | Compression level (1–9). |
| `NGINX_GZIP_MIN_LENGTH` | `256` | Minimum response length to compress (bytes). |
| `NGINX_GZIP_PROXIED` | `any` | Compress responses for proxied requests. |
| `NGINX_GZIP_VARY` | `on` | Add `Vary: Accept-Encoding` header. |
| `NGINX_GZIP_HTTP_VERSION` | `1.1` | Minimum HTTP version to compress. |
| `NGINX_GZIP_DISABLE` | `msie6` | Disable gzip for matching User-Agents. |
| `NGINX_GZIP_TYPES` | `text/plain text/css application/json ...` | MIME types to compress (space-separated). |
| `NGINX_GZIP_BUFFERS_COUNT` | `16` | Number of gzip buffers. |
| `NGINX_GZIP_BUFFERS_SIZE` | `8k` | Size of each gzip buffer. |

### Real IP

Enables trusted proxy configuration so Nginx uses the original client IP from a forwarded header instead of the proxy IP.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_REAL_IP_ENABLED` | `false` | Enable real IP resolution. |
| `NGINX_REAL_IP_TRUSTED_PROXIES` | `10.0.0.0/8 172.16.0.0/12 192.168.0.0/16` | Space-separated list of trusted proxy CIDR ranges. |
| `NGINX_REAL_IP_HEADER_NAME` | `X-Forwarded-For` | Header containing the real client IP. |
| `NGINX_REAL_IP_RECURSIVE` | `on` | Walk the full IP chain to find the original client IP. |

### Rate Limiting (Soft Throttle)

Two-zone rate limiting: a global limit for all traffic, and a stricter bot-specific limit based on User-Agent matching. Trusted IPs bypass both limits.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_SOFT_THROTTLE_ENABLED` | `false` | Enable rate limiting. Read the note below before turning it on behind a proxy. |
| `NGINX_SOFT_THROTTLE_DRY_RUN_ENABLED` | `on` | Log rate-limit events without rejecting requests (calibration mode). Disable once limits are tuned. |
| `NGINX_SOFT_THROTTLE_STATUS_CODE` | `429` | HTTP status code returned when the rate limit is exceeded. |
| `NGINX_SOFT_THROTTLE_LOG_LEVEL` | `warn` | Level a throttled request is logged at. nginx uses `error` by default, dry-run rejections included. |
| `NGINX_SOFT_THROTTLE_WHITELIST` | _(empty)_ | Space-separated CIDR ranges that bypass all rate limits (e.g. VPN, monitoring). |
| `NGINX_SOFT_THROTTLE_GLOBAL_ZONE_SIZE` | `20m` | Shared memory for the global limit zone (~320k IPs per 20m). |
| `NGINX_SOFT_THROTTLE_GLOBAL_ZONE_RATE` | `20r/s` | Global request rate limit. |
| `NGINX_SOFT_THROTTLE_GLOBAL_ZONE_BURST` | `30` | Burst allowance for the global limit. |
| `NGINX_SOFT_THROTTLE_BOTS_ZONE_SIZE` | `20m` | Shared memory for the bot limit zone. |
| `NGINX_SOFT_THROTTLE_BOTS_ZONE_RATE` | `1r/m` | Rate limit applied to detected bots. |
| `NGINX_SOFT_THROTTLE_BOTS_ZONE_BURST` | `5` | Burst allowance for the bot limit. |
| `NGINX_SOFT_THROTTLE_BOTS_USER_AGENT` | _(see below)_ | Space-separated list of User-Agent regular expression patterns identifying bots. |

> **Behind a proxy, tune the real IP first.** Both zones key on `$remote_addr`. With
> `NGINX_REAL_IP_ENABLED=false` — the default — that is the address of whatever connects, which
> behind an OpenShift router or any ingress is the router itself. Every visitor then shares one
> bucket, and the global limit of `20r/s` applies to the whole site rather than per client. Enable
> `NGINX_REAL_IP_ENABLED` and set `NGINX_REAL_IP_TRUSTED_PROXIES` before relying on these limits.


Default bot patterns: `googlebot`, `bingbot`, `baiduspider`, `yandexbot`, `duckduckbot`, `semrushbot`, `ahrefsbot`, `python-requests`, `curl`, `wget`, `adsbot-google`, and others.

**A vhost of your own is throttled only if it asks.** The limits apply to the image's default server.
A server block that a child image adds opts in with one line:

```nginx
server {
    server_name myapp.example;
    include /opt/etc/nginx/conf.d/throttling-server.conf;
    # ...
}
```

It then follows the same `NGINX_SOFT_THROTTLE_*` settings. The file always exists and holds no
directive while `NGINX_SOFT_THROTTLE_ENABLED` is not `true`, so the include is safe either way. Do not
add it to a monitoring server: a probe run with `curl` falls in the bot zone, limited to `1r/m`. A
location that answers with `return` is not throttled: `return` runs before the limits are checked.

### Basic Authentication

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_BASIC_AUTH_ENABLED` | `false` | Generate an `.htpasswd` file at startup. |
| `NGINX_BASIC_AUTH_USERNAME` | `default` | Username. |
| `NGINX_BASIC_AUTH_PASSWORD` | none | Password, **required** when basic auth is enabled: the container refuses to start without one. |
| `NGINX_BASIC_AUTH_FILE_PATH` | `/opt/etc/nginx/.htpasswd` | Path to the generated `.htpasswd` file. |

Reference in your site config:
```nginx
auth_basic "Restricted";
auth_basic_user_file /opt/etc/nginx/.htpasswd;
```

### FastCGI Cache

Caches PHP-FPM responses on disk. Cache bypass is automatically configured for mutating HTTP methods and session cookies.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `NGINX_FASTCGI_CACHE_ENABLED` | `false` | Enable FastCGI response caching. |
| `NGINX_FASTCGI_CACHE_NAME` | `microcache` | Cache zone name. Reference as `fastcgi_cache microcache;` in your site config. |
| `NGINX_FASTCGI_CACHE_KEY` | `$scheme$request_method$host$request_uri` | Cache key. |
| `NGINX_FASTCGI_CACHE_MEM_SIZE` | `10m` | Shared memory for cache metadata. |
| `NGINX_FASTCGI_CACHE_DISK_SIZE` | `1024m` | Maximum disk space for cached responses. |
| `NGINX_FASTCGI_CACHE_LEVELS` | `1:2` | Cache directory structure levels. |
| `NGINX_FASTCGI_CACHE_INACTIVE` | `1h` | Evict entries not accessed within this duration. |
| `NGINX_FASTCGI_CACHE_VALID_OK_CODE` | `200 301 302` | Status codes to cache. |
| `NGINX_FASTCGI_CACHE_VALID_OK_DURATION` | `10m` | Cache TTL for successful responses. |
| `NGINX_FASTCGI_CACHE_VALID_NOK_CODE` | `404` | Error status codes to cache. |
| `NGINX_FASTCGI_CACHE_VALID_NOK_DURATION` | `1m` | Cache TTL for error responses. |
| `NGINX_FASTCGI_NO_CACHE_METHODS` | `POST PUT DELETE PATCH` | HTTP methods that bypass the cache. |
| `NGINX_FASTCGI_NO_CACHE_COOKIES` | `~*PHPSESSID ~*symfony` | Cookie name patterns that bypass the cache. |
| `NGINX_FASTCGI_SEND_TIMEOUT` | `65s` | Timeout for sending a request to the FastCGI upstream. |
| `NGINX_FASTCGI_READ_TIMEOUT` | `65s` | Timeout for reading a response from the FastCGI upstream. |
| `NGINX_FASTCGI_BUFFER_SIZE` | `32k` | Buffer size for reading FastCGI response headers. |
| `NGINX_FASTCGI_BUFFERS_COUNT` | `8` | Number of FastCGI response buffers. |
| `NGINX_FASTCGI_BUFFERS_SIZE` | `32k` | Size of each FastCGI response buffer. |
| `NGINX_FASTCGI_REQUEST_BUFFERING` | `on` | Buffer the full client request body before forwarding to FastCGI. |

## 💨 Varnish Configuration

Varnish acts as an HTTP cache in front of Nginx or Apache. It is available in all variants but disabled by default. When enabled, it listens on port `6081` (HTTP) with port `6082` reserved for the Varnish CLI/admin interface.

The VCL configuration file (`VARNISH_VCL_CONF`) must be provided by the child image or mounted as a volume. The default path is pre-configured but the file is not shipped — it must be created for Varnish to start correctly.

### Varnish Activation

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `VARNISH_ENABLED` | `false` | Enable Varnish. When `true`, the entrypoint renders the Varnish startup scripts and registers Varnish as a supervised process. |

### Daemon

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `VARNISH_VCL_CONF` | `/opt/etc/varnish/default.vcl` | Path to the VCL configuration file. Mount or copy your VCL to this path. |
| `VARNISH_TTL` | `120` | Default TTL (seconds) for cached objects when the backend does not set an explicit `Cache-Control` or `Expires` header. |
| `VARNISH_MIN_THREADS` | `5` | Minimum number of worker threads per pool. |
| `VARNISH_MAX_THREADS` | `1000` | Maximum number of worker threads per pool. |
| `VARNISH_THREAD_TIMEOUT` | `120` | Idle timeout (seconds) before a worker thread is destroyed. |

### Storage

Varnish supports two storage backends. File storage is enabled by default; malloc (in-memory) storage can be enabled instead.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `VARNISH_STORAGE_FILE_ENABLED` | `true` | Use file-backed storage. |
| `VARNISH_STORAGE_FILE_SIZE` | `1G` | Maximum size of the file storage. |
| `VARNISH_STORAGE_MALLOC_ENABLED` | `false` | Use in-memory (malloc) storage instead of file storage. |
| `VARNISH_STORAGE_MALLOC_SIZE` | `200M` | Size of the malloc storage pool. |

### Varnish Logging

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `VARNISH_NCSA_LOG_FORMAT` | _(NCSA extended)_ | Log format for `varnishncsa`. Default includes hit/miss status and User-Agent: `%h %l %u %t %D \"%r\" %s %b %{Varnish:hitmiss}x \"%{User-agent}i\"`. |

## 🔒 Monitoring Access Control

Both variants serve their monitoring endpoints on a **separate port** — `9090` by default, against
`9000` for the application. Publish only the application port and the endpoints are unreachable from
outside, whatever the allow-list says. That is the point: behind a router or an ingress, the address
the web server sees is the _router's_, which is private and therefore matches any sensible CIDR list,
so an allow-list alone cannot tell a legitimate scraper from the internet behind the proxy.

The endpoints are php-fpm `/status` & `/ping`, the Nginx VTS `/metrics`, `/stub-status`,
`/vts-status`, `/real-time-status`, the Apache `/server-status` / `/status`, and on both
`/php-metrics`, the OPcache and APCu metrics (below). Anything else on the
monitoring port is refused — the vhost has an empty document root of its own, so it never serves an
application file.

A sidecar in the same pod shares the network namespace and reaches them over `localhost`. Nginx also
listens on a **Unix socket**, always allowed — reaching the socket already implies a host-local or
same-pod peer, e.g. an exporter reading it from a shared OpenShift `emptyDir`. Apache cannot listen
on a Unix socket, so it offers the TCP port only. The CIDR allow-list gates TCP access, and remains a
second line of defence for a deployment that does publish the monitoring port (e.g. an exporter
running as a separate service over a Swarm overlay).

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `MONITORING_ALLOW` | `127.0.0.1/32 ::1/128 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7` | Space-separated list of CIDRs allowed to reach the monitoring/status endpoints over TCP. Defaults to loopback + private (RFC1918 / IPv6 ULA) ranges. Set to `0.0.0.0/0 ::/0` to expose them to everyone, or to a narrower list to lock them down. Unix-socket access is unaffected. |
| `NGINX_LISTEN` | `9000` | Port the Nginx application server listens on. |
| `NGINX_MONITORING_LISTEN` | `9090` | Port the Nginx monitoring endpoints listen on. |
| `APACHE_LISTEN` | `9000` | Port the Apache application vhost listens on. |
| `APACHE_MONITORING_LISTEN` | `9090` | Port the Apache monitoring vhost listens on. |
| `PHP_METRICS_ENABLED` | `true` | Serve `/php-metrics` and run its php-fpm pool. `false` removes both. |

Changing a port leaves the `EXPOSE` metadata in the image pointing at `9000` and `9090`. That is
documentation only — it constrains nothing, and publishing works the same.

### OPcache and APCu metrics

`/php-metrics` serves the state of OPcache and APCu in the Prometheus format: memory used
against the configured size, scripts cached against the maximum, hits, misses, restarts,
APCu fragmentation and expunges. It also reports every php-fpm pool, `www` and those a
child image creates at start-up, found on their own: size (`pm.max_children`,
`memory_limit`) and load (active, idle, queued), read from each pool's status page; and
the container's own CPU and memory accounting from its cgroup (throttling, memory by
type: workers, caches). Both caches are sized once at start-up and fail quietly
when they are too small, as CPU spent recompiling scripts; these metrics are how to see
it. A php-fpm pool of its own (`monitoring`, one process, started on demand) runs the
script, so a scrape never takes one of the application's workers and still answers when
that pool is saturated. Nginx also caps the endpoint at 2 requests a second (burst 5, all
clients together) and answers the rest `429`: a scrape every 15 to 30 seconds is plenty.

[docs/php-cache-sizing.md](docs/php-cache-sizing.md) explains how to read them and how to
size both caches, the container's memory request and limit included.

### Client address behind a proxy

Behind a router or an ingress, the address the web server sees is the proxy's. Left alone, that is
what lands in the access log, what `Require ip` checks, and what the application reads from
`REMOTE_ADDR`. Both variants can resolve the real client address from a header instead, and both
leave it **off** by default.

The replacement applies only to requests arriving from a declared proxy, so a client connecting
directly cannot supply its own value. Only the configured header is read — naming a header of your
own is therefore also what makes a forged `X-Forwarded-For` useless.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `APACHE_REMOTE_IP_ENABLED` | `false` | Resolve the client address from a header (Apache, `mod_remoteip`). |
| `APACHE_REMOTE_IP_HEADER_NAME` | `X-Forwarded-For` | Header carrying the client address. Set it to your own if your proxies use a different one. |
| `APACHE_REMOTE_IP_TRUSTED_PROXIES` | `10.0.0.0/8 172.16.0.0/12 192.168.0.0/16` | Proxies whose requests may carry that header. |
| `NGINX_REAL_IP_ENABLED` | `false` | The same, for Nginx. |
| `NGINX_REAL_IP_HEADER_NAME` | `X-Forwarded-For` | Header carrying the client address. |
| `NGINX_REAL_IP_TRUSTED_PROXIES` | `10.0.0.0/8 172.16.0.0/12 192.168.0.0/16` | Proxies whose requests may carry that header. |
| `NGINX_REAL_IP_RECURSIVE` | `on` | Walk the header chain right to left, taking the first untrusted address. Nginx only: `mod_remoteip` always does this. |

> **Security note**: php-fpm `/status` and the Apache/Nginx status pages disclose internal runtime
> details. Do **not** publish the monitoring port on an untrusted network, and do not widen
> `MONITORING_ALLOW` to public ranges.

## ☁️ AWS CLI Configuration

AWS CLI v2 is pre-installed in all variants. The entrypoint renders `/opt/etc/aws/config` and, when
both keys are given, `/opt/etc/aws/credentials` — not `~/.aws`, which does not exist here. The
credentials file is written `0600` and is removed when no keys are given, so the default credential
chain (IAM role, instance metadata) is not shadowed by an empty profile. A wrapper baked into the
image at `/usr/local/bin/aws` points the CLI at both files; it precedes `/usr/bin/aws` on `PATH` and
reads its paths from `/opt/etc/aws/wrapper.env`, so it keeps working on a `--read-only` container
whose writable mounts are `noexec`.

> **The variables below configure the CLI, not your application — by design.** The entrypoint unsets
> every variable it resolved before handing over, so no AWS credential is left in the environment of
> your PHP process, where it would be readable through `phpinfo()`, a stack trace, `/proc/<pid>/environ`
> or any child process. This applies to every variant, `cli` included. The CLI still works, because it
> is configured through files rather than through the environment.
>
> For AWS access **from your application**, prefer a role — `AWS_ROLE_ARN` with
> `AWS_WEB_IDENTITY_TOKEN_FILE` and `AWS_REGION` carry no defaults here and are therefore passed
> through untouched — or read `/opt/etc/aws/credentials` yourself. `AWS_ENDPOINT_URL_S3` is passed
> through in the same way.
>
> **Security note**: do not pass `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` as plain
> environment variables in production. Prefer IAM instance roles, OIDC federation, or a secrets
> manager.

| Environment Variable | Default | Description |
|----------------------|---------|-------------|
| `AWS_ACCESS_KEY_ID` | `""` | AWS access key ID. |
| `AWS_SECRET_ACCESS_KEY` | `""` | AWS secret access key. |
| `AWS_SESSION_TOKEN` | `""` | Session token for temporary credentials (STS, `assume-role`). Rendered alongside the two keys; without it temporary credentials are rejected. |
| `AWS_DEFAULT_REGION` | `us-east-1` | Region written to the rendered config file. Defaults to `AWS_REGION` when that is set, so passing either one is enough. |
| `AWS_PROFILE` | `default` | Name of the profile section written to the rendered files, and the profile the wrapper selects. |
| `AWS_DEFAULT_OUTPUT` | `json` | Default output format (`json`, `text`, `table`). |
| `AWS_CONFIG_FILE` | `/opt/etc/aws/config` | Path to the generated AWS config file. |
| `AWS_SHARED_CREDENTIALS_FILE` | `/opt/etc/aws/credentials` | Path to the generated AWS credentials file. |
| `AWS_S3_ENDPOINT_URL` | `https://s3.amazonaws.com` | Read by nothing in this image and not written to the rendered configuration. To point the CLI at a compatible store (MinIO, LocalStack), pass the CLI's own `AWS_ENDPOINT_URL_S3`, which the entrypoint leaves untouched. |

## 📦 Available Docker Image Variants

| Variant  | Description            | Platform(s)      |
|----------|------------------------|------------------|
| `cli`    | PHP CLI only           | `amd64`, `arm64` |
| `fpm`    | PHP-FPM engine         | `amd64`, `arm64` |
| `apache` | Apache + PHP-FPM setup | `amd64`, `arm64` |
| `nginx`  | Nginx + PHP-FPM setup  | `amd64`, `arm64` |

Each variant comes as a production image and a `-dev` one (Composer, Node, Git, Xdebug enabled), for
example `8.5-nginx` and `8.5-nginx-dev`. The tags are described under _Tags_ below.

## 🛠️ How to Build

### 1. Setup Buildx

```bash
docker buildx create --use
```

### 2. Build a Specific Variant

```bash
docker buildx bake cli
```

### 3. Build All Variants

```bash
docker buildx bake default
```

### 4. Behind a Corporate Proxy

The build and the demo stacks work from a network that reaches the internet only through a proxy,
including a TLS-inspecting one that re-signs traffic with its own CA. Nothing changes unless these
variables are set in the calling shell:

| Variable | Effect |
|----------|--------|
| `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` (and lower case) | Passed to every build step, and to the demo containers that download at runtime. |
| `CUSTOM_CA_BUNDLE` | Absolute path to a PEM file holding the corporate CA. It is **added** to the trust store, never substituted for it. |
| `NO_CACHE=true` | Forces a cache-less rebuild on the `make build-*` path. Not needed for a CA change: that already rebuilds the CA layer. |

```bash
export HTTPS_PROXY=http://proxy.corp:3128 HTTP_PROXY=http://proxy.corp:3128 NO_PROXY=localhost,127.0.0.1
make build-all CUSTOM_CA_BUNDLE=/etc/pki/corp-root-ca.pem              # or: make bake-all ...
make -C test demo-test CUSTOM_CA_BUNDLE=/etc/pki/corp-root-ca.pem
```

- **Build.** The CA is mounted as a build secret for the steps that download (apk, Git, Go,
  `install-php-extensions`, Composer) and is **not** persisted: the published image never carries
  your internal CA.
- **Demo stacks.** `demo-symfony` downloads at runtime (Composer, `sass:build`, `importmap:install`).
  Its Makefile builds `.cache/ca-bundle.pem` (the image's own bundle plus your CA) and, only when the
  variables are set, adds `compose.proxy.yaml` and `compose.ca.yaml` to `COMPOSE_FILE`. The bats
  suites always exempt the loopback from the proxy.
- **Image pulls** are made by the Docker daemon, not by the build: configure the daemon's own proxy
  settings for those.
- **Your own containers** that call out through the proxy at runtime need the same two things the
  demo gets: the proxy variables, and the CA mounted over `/etc/ssl/certs/ca-certificates.crt`.

## 🧪 Example Usage

Extend from this image in your own `Dockerfile`. Composer ships in the dev images only, so install
the dependencies in a build stage and copy the result into the production variant:

```dockerfile
FROM smalswebtech/base-php:8.4-cli-dev AS builder
USER root
COPY . /src
WORKDIR /src
RUN composer install --no-dev --optimize-autoloader --no-interaction

FROM smalswebtech/base-php:8.4-nginx
# Root's and read-only for the runtime user, like the image's own code.
COPY --from=builder --chown=root:0 /src /app/src
# Your vhost and other templates, rendered at every start.
COPY config/ /opt/config/
```

Keep the image's entrypoint and command: they render the configuration, then start supervisord,
which runs nginx and php-fpm and answers the health check. A `CMD ["php-fpm"]` would skip all
three. [docs/child-images.md](docs/child-images.md) lists the extension points and the contract.

## 🏷️ Tags

Each tag below exists for every variant, with `-dev` appended for the development image
(`8.5-cli-dev`). Two PHP lines are maintained: 8.5 is built from `main`, 8.4 from the `8.4` branch.

| Tag | Example | Points to | Moves |
| --- | --- | --- | --- |
| `<x.y.z>-<variant>` | `8.5.12-nginx` | that PHP release | when the release is re-published (see below) |
| `<x.y>-<variant>` | `8.5-nginx` | the latest release of that PHP line | at every release or re-publication of the line |
| `<x>-<variant>` | `8-nginx` | the latest release of the **highest** line only | idem, 8.5 today |
| `<variant>` | `nginx` | idem | idem |
| `<x.y.z>-<variant>-<sha>` | `8.5.12-nginx-85ad1de` | one build of a release, by commit | never |
| `<x.y.z>-rcN-<variant>` | `8.5.13-rc1-nginx` | a prerelease, for trying a version before it is released | never moves a floating tag |

Nothing unreleased is published: the `snapshot-<variant>` tags stopped following `main` in 2026-11.
To try `main`, build it (`make bake-nginx/prd`).

**A release tag is re-published.** A non-PHP change (a security fix in a system package, an image
change) ships by building the same PHP version again, so `8.5.12-nginx` can point to a new image. The
`-<sha>` tags and the digests never move: to know exactly what runs, or to build reproducibly, pin by
digest (`smalswebtech/base-php:8.5-nginx@sha256:…`) and let Renovate propose the new digest.

The major and unversioned tags follow the highest PHP line, and only its releases: an 8.4 release
never moves `8-nginx`, and neither does a merge on `main` or a prerelease.

## 🚀 Releasing

Releases are SemVer and tied to **signed Git tags**. Pushing a tag triggers
`.github/workflows/docker.yml`, which bakes and pushes the multi-arch images
(with SBOM + provenance attestation). All release/tag operations are driven
from the `Makefile` and must be run from `main` or `8.4`, and a release is named after the PHP
version it ships. The canonical remote is auto-detected (`origin`, or `upstream` when working
from a fork) — run `make release-info` to see what was detected. The targets come from
`.github/release.mk`, which every image repository shares: [docs/release-tooling.md](docs/release-tooling.md)
describes it and the checks `release` makes.

| Command | Purpose |
| --- | --- |
| `make release-prepare VERSION=x.y.z [RETAG=1]` | Write the CHANGELOG section (dependency pins + merged pull requests, squashed or merged) for `release` or `retag` to commit, and list the commits it could not record. Nothing is committed. |
| `make release VERSION=x.y.z` | New version: signed `chore: prepare release` commit + signed tag + push + GitHub release with generated notes. |
| `make retag VERSION=x.y.z [REF=HEAD]` | Move an existing tag to a new commit (re-point a patch version) in one push, committing a prepared CHANGELOG first, fire a fresh tag build, and refresh the release notes. |
| `make release-refresh VERSION=x.y.z` | Publish a release again (latest flag, notes) when `retag` could not reach the API. |
| `make tooling-check` | Test the shared release tooling and list the sibling repositories whose copy of it differs from this one, the reference (see [docs/release-tooling.md](docs/release-tooling.md)). |
| `make sync` | Fast-forward `main` + `8.4` from the canonical remote (a branch checked out in another worktree too). |
| `make tag-restore VERSION=x.y.z` | Force-push the local tag to fix one that was moved to the wrong commit remotely. |
| `make notes VERSION=x.y.z [SINCE=x.y.z]` | Regenerate a release's notes from the previous tag. |
| `make build-version VERSION=x.y.z` | Trigger a build via `workflow_dispatch` without moving a tag. |

Destructive targets prompt for confirmation; pass `YES=1` to skip. Requires `git` and `gh`.

What the workflow builds, tests and publishes for a pull request, a merge, the weekly refresh and a
release is in [docs/ci.md](docs/ci.md).

When an advisory affects the image, [docs/cve-response.md](docs/cve-response.md) gives the order of
things: triage, the fix on both lines, the release or retag, and how it reaches the child images.

## 📄 License

This repository (Dockerfile, scripts and configuration) is licensed under the
[GNU Lesser General Public License v3.0 or later](LICENSE) (`LGPL-3.0-or-later`).

The images also contain third-party software under its own licenses, such as PHP, Alpine packages, nginx,
Apache, Node.js, the AWS CLI and gomplate. The SBOM published with each image lists them.

## 📬 Contact

Questions or improvements? [Open an issue](https://github.com/Smals-Webtech/base-php/issues) or reach out directly.
