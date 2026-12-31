# Sizing OPcache, APCu and the php-fpm pool

OPcache keeps compiled PHP scripts in shared memory; APCu keeps the values an application
stores there. Both are sized once, at start-up, and both fail quietly when they are too
small: nothing logs an error, requests still succeed, and the cost shows up as CPU. The
php-fpm pool is sized once too, and fails as loudly as it is ignored: too small, requests
queue; too large, the container is throttled or killed. This page is how to measure all
three on a running container and how to size them, the container's memory request and
limit included.

## The metrics: `/php-metrics`

The `nginx` and `apache` variants serve the metrics of both caches in the Prometheus text
format, on the monitoring port, beside the other status endpoints:

```bash
curl -s http://127.0.0.1:9090/php-metrics
```

It is guarded like them (see [Monitoring Access Control](../README.md#-monitoring-access-control)):
the port is not the application's, and `MONITORING_ALLOW` applies. `PHP_METRICS_ENABLED=false`
removes the endpoint and its pool.

A php-fpm pool of its own, `monitoring`, runs the script: one process, started on demand.
The caches belong to the php-fpm master and every pool shares them, so this pool reads
what the application sees, and a scrape never takes one of the application's workers: the
endpoint keeps answering when the application pool is saturated, which is when it matters.

### What a scrape costs

The script only reads: `opcache_get_status(false)` (without the list of scripts),
`opcache_get_configuration()`, `apcu_cache_info(true)` (without the list of entries) and
`apcu_sma_info()`, whose walk over the free blocks gives the fragmentation. It changes
nothing in either cache; it counts as one OPcache hit, its own script. The container
figures are seven small files the kernel keeps up to date under `/sys/fs/cgroup`, the
pools' their pool files and their status pages, all read and copied as they are: no
computation happens in the container, every ratio on this page is PromQL's.

Measured with APCu at its worst for that walk (30 000 entries and 30 000 free blocks):

- a scrape takes 8 to 10 ms;
- the cgroup figures add about 135 µs of CPU to a scrape: 11 µs per file read, 21 µs
  for `memory.stat`;
- each pool's status page costs about 0.3 ms of the container's CPU, the worker that
  answers it included: php-fpm answers it in C, without running PHP. An `ondemand` pool
  with no worker alive starts one to answer, which then lives for its
  `pm.process_idle_timeout`: about a millisecond more, once per scrape. Scraped every
  30 seconds, a container with three pools spends well under 0.01 % of a core on it;
- a saturated pool queues its status request behind its own: after 250 ms it is
  reported down (`php_fpm_pool_up 0`) and the scrape goes on, the other pools included;
- an application doing 7 000 requests a second on APCu keeps the same throughput when
  scraped every second;
- under a CPU limit of one core, with an application at 20 requests a second using
  about 70 % of it, a scrape every 5 seconds left the CPU throttling (`cpu.stat`) and the
  latency where they were without it.

These caches change slowly: a scrape every 15 to 30 seconds shows everything that
matters.

The cost has a ceiling whatever the rate:

- **nginx** serves `/php-metrics` 2 times a second with a burst of 5, for every client
  together, and answers the rest `429` without reaching PHP. Hammered in a loop from
  another container (about 150 requests a second), the container spent 7 % of a core,
  nginx turning requests away, and PHP ran twice a second.
- **Apache** has no equivalent: there the pool is the ceiling. It has one process, so
  scrapes never run in parallel; scraped in a loop with no pause (65 scrapes a second),
  an application lost about 20 % of its throughput.
- In both, the pool's `memory_limit` is 32 MB and `request_terminate_timeout` stops a
  script that hangs. Reaching the endpoint at all takes the monitoring port, which is
  not published, and `MONITORING_ALLOW`.

The `fpm` variant has no web server; its pool is there, on
`/app/var/run/php-fpm/monitoring.sock`, for the web server in front of it to route
`/php-metrics` to `/usr/local/lib/base-php/php-metrics.php`, as the `nginx` variant does in
`/opt/config/nginx/nginx.conf.tmpl`.

### What it exposes

Usage and the configured limits sit side by side, so every ratio below is one division.

| Metric | Meaning |
| --- | --- |
| `php_info{version}`, `app_info{name,version}` | Always 1. The PHP version, and the application's when the [child image declares it](child-images.md#reporting-your-applications-version). |
| `php_opcache_enabled` | 1 when OPcache is on and readable. 0 also when `opcache.restrict_api` keeps the script out. |
| `php_opcache_cache_full` | 1 when the cache is full: **new scripts are no longer cached**, they are compiled on every request. |
| `php_opcache_memory_{size,used,free,wasted}_bytes` | The shared memory (`opcache.memory_consumption`) and its use. Used counts the whole interned strings buffer from the start, whatever it holds. Wasted is held by outdated scripts until the next restart. |
| `php_opcache_interned_strings_{buffer,used}_bytes` | The part of that memory kept for interned strings (`opcache.interned_strings_buffer`). |
| `php_opcache_cached_scripts`, `php_opcache_cached_keys`, `php_opcache_max_cached_keys` | Scripts cached, keys used, keys available (`opcache.max_accelerated_files`, rounded up to a prime). |
| `php_opcache_hits_total`, `php_opcache_misses_total` | Script loads served from the cache, and compiled. |
| `php_opcache_restarts_total{reason}` | Restarts of the cache: `oom` (memory full), `hash` (no key left), `manual`. Each one empties it. |
| `php_opcache_start_time_seconds`, `php_opcache_last_restart_time_seconds` | When the cache started and last restarted. |
| `php_opcache_validate_timestamps`, `php_opcache_revalidate_freq_seconds` | Whether, and how often, scripts are checked for changes. |
| `php_opcache_jit_*` | The JIT buffer, when the JIT is on. |
| `php_apcu_enabled` | 1 when APCu is loaded and `apc.enabled` is on. |
| `php_apcu_memory_{size,available,used}_bytes` | The shared memory (`apc.shm_size`) and its use. |
| `php_apcu_fragmentation_ratio`, `php_apcu_free_blocks` | Free memory in blocks under 5 MB, against all the free memory, as `apc.php` counts it. |
| `php_apcu_entries`, `php_apcu_{hits,misses,inserts}_total` | Entries, and how the application uses them. |
| `php_apcu_expunges_total` | Times APCu **emptied itself** for lack of memory. |
| `php_fpm_pool_info{pool,pm}`, `php_fpm_pool_max_children{pool}` | Every php-fpm pool (`www`, and any a child image adds): its process manager and `pm.max_children`. |
| `php_fpm_pool_memory_limit_bytes{pool}` | The `memory_limit` its workers run with: the pool's own `php_admin_value`, or php.ini's (-1: none). |
| `php_fpm_pool_up{pool}` | 1 when the pool's status page answered within 250 ms; 0 when it is saturated, down, or has no `pm.status_path`. |
| `php_fpm_pool_{active,idle,total}_processes{pool}` | Its workers: serving a request, waiting, all. |
| `php_fpm_pool_listen_queue{pool}`, `php_fpm_pool_max_listen_queue{pool}`, `php_fpm_pool_listen_queue_length{pool}` | Requests waiting for a free worker, now and at most; the size of the socket's backlog. |
| `php_fpm_pool_max_children_reached_total{pool}`, `php_fpm_pool_slow_requests_total{pool}` | Times every worker was busy; requests over `request_slowlog_timeout`. |
| `php_fpm_pool_accepted_connections_total{pool}`, `php_fpm_pool_max_active_processes{pool}`, `php_fpm_pool_memory_peak_bytes{pool}`, `php_fpm_pool_start_time_seconds{pool}` | The rest of the pool's status page. |
| `phpfpm_process_last_request_{cpu,memory}{child,pool}`, `phpfpm_process_request_duration{child,pool}` | Each worker's last request: CPU in % of a core, peak memory in bytes, duration in µs. A sample, not a distribution: one request per worker, the last before the scrape. The worker answering the status page reports its own, near zero. |
| `cgroup_cpu_usage_seconds_total`, `cgroup_cpu_limit_cores` | CPU the container used, and its limit in cores. |
| `cgroup_cpu_periods_total`, `cgroup_cpu_throttled_periods_total`, `cgroup_cpu_throttled_seconds_total` | Scheduling periods, those in which the container used up its quota and **waited**, and the time it waited. |
| `cgroup_memory_{usage,peak,limit}_bytes` | Memory charged to the container, its peak, its limit. |
| `cgroup_memory_stat_bytes{type}` | That memory by type: `anon` (the processes, workers first), `shmem` (OPcache and APCu, as filled), `file` (cache the kernel reclaims), `kernel`. |
| `cgroup_pids` | Processes and threads. |

The `cgroup_*` metrics come from the container's own cgroup (v2; on a v1 host they are
absent). They are what Kubernetes and cAdvisor report about the container, read from
inside it, with the breakdown by type they do not give, and they work where there is no
cAdvisor (Swarm, Compose).

The pools are found where the image renders them, `/opt/etc/php/php-fpm.d/*.conf`, so a
pool a child image creates at start-up, one per site or instance, is reported with no
configuration. Their load is each pool's own status page, read through its socket: what
a php-fpm exporter reads, without the exporter. The `monitoring` pool leaves itself out.

`/status?openmetrics` remains, on the same port: php-fpm's own Prometheus output for the
`www` pool, without the `pool` label.

### Coming from the hipages php-fpm exporter

`/php-metrics` reads what that exporter read, the pools' status pages, so it replaces it.
The per-worker metrics keep its names and labels; the pool metrics take the `php_fpm_pool_`
prefix, and the counters a `_total` suffix:

| hipages | `/php-metrics` |
| --- | --- |
| `phpfpm_up` | `php_fpm_pool_up` |
| `phpfpm_active_processes`, `phpfpm_idle_processes`, `phpfpm_total_processes` | `php_fpm_pool_{active,idle,total}_processes` (the status request's own worker counted idle, as `PHP_FPM_FIX_PROCESS_COUNT` did) |
| `phpfpm_listen_queue`, `phpfpm_max_listen_queue`, `phpfpm_listen_queue_length` | `php_fpm_pool_listen_queue`, `php_fpm_pool_max_listen_queue`, `php_fpm_pool_listen_queue_length` |
| `phpfpm_accepted_connections`, `phpfpm_max_children_reached`, `phpfpm_slow_requests` | `php_fpm_pool_accepted_connections_total`, `php_fpm_pool_max_children_reached_total`, `php_fpm_pool_slow_requests_total` |
| `phpfpm_max_active_processes`, `phpfpm_start_since` | `php_fpm_pool_max_active_processes`, `php_fpm_pool_start_time_seconds` (a timestamp, not an age) |
| `phpfpm_process_last_request_cpu`, `phpfpm_process_last_request_memory`, `phpfpm_process_request_duration` | the same, same labels (`child`, `pool`) |
| `phpfpm_process_state`, `phpfpm_process_requests` | not reported: the pool's active and idle counts give the states |
| `phpfpm_scrape_failures` | Prometheus's own `up`, and `php_fpm_pool_up` per pool |

The `scrape_uri` label goes: a pool is named by `pool`.

### Seeing them

The demo stack scrapes `/php-metrics` on its three applications (origin and symfony on
nginx, prime on Apache), and nothing else for PHP: no php-fpm exporter. It ships a
Grafana dashboard, **PHP caches, pools and container**, built on the signals below: the
caches, then each pool's saturation and queue against the container's CPU throttling and
its memory by type.

```bash
make -C test infra/start symfony/start symfony/configure   # then origin/start, prime/start
```

Open <http://grafana.localhost> (admin / admin). The symfony application, a real Symfony
codebase, shows the interned strings buffer nearly full at PHP's default of 8 MB.

## Reading them

Read a container that has served its usual traffic for a while: right after a start the
caches are nearly empty. Each container has its own caches, so read several.

| Signal | PromQL | Healthy | Act when |
| --- | --- | --- | --- |
| OPcache full | `php_opcache_cache_full` | 0 | 1 at any time |
| Keys used | `php_opcache_cached_keys / php_opcache_max_cached_keys` | < 0.8 | > 0.9 |
| Memory used | `(php_opcache_memory_used_bytes + php_opcache_memory_wasted_bytes) / php_opcache_memory_size_bytes` | < 0.8 | > 0.9 |
| Interned strings | `php_opcache_interned_strings_used_bytes / php_opcache_interned_strings_buffer_bytes` | < 0.8 | > 0.9 |
| Compilations | `rate(php_opcache_misses_total[5m])` | near 0 once warm | steady above 0 |
| Hit ratio | `rate(php_opcache_hits_total[5m]) / (rate(php_opcache_hits_total[5m]) + rate(php_opcache_misses_total[5m]))` | > 0.99 | < 0.95 |
| OPcache restarts | `increase(php_opcache_restarts_total{reason!="manual"}[1h])` | 0 | > 0 |
| APCu memory | `php_apcu_memory_available_bytes / php_apcu_memory_size_bytes` | > 0.2 | < 0.1 |
| APCu expunges | `increase(php_apcu_expunges_total[1h])` | 0 | > 0 |
| Pool saturation | `php_fpm_pool_active_processes / php_fpm_pool_max_children` | < 0.7 most of the time | at 1 for minutes |
| Pool unreachable | `php_fpm_pool_up` | 1 | 0: saturated, or down |
| Requests waiting | `php_fpm_pool_listen_queue` | 0 | > 0 for minutes |
| Pool full | `increase(php_fpm_pool_max_children_reached_total[1h])` | 0 | > 0 |
| CPU throttling | `rate(cgroup_cpu_throttled_periods_total[5m]) / rate(cgroup_cpu_periods_total[5m])` | < 0.05 | > 0.25 |
| CPU used | `rate(cgroup_cpu_usage_seconds_total[5m]) / cgroup_cpu_limit_cores` | < 0.7 | > 0.9 |
| Memory headroom | `cgroup_memory_usage_bytes / cgroup_memory_limit_bytes` | < 0.8 | > 0.9 |

A steady miss rate on a warm container is the expensive one: every miss is a script read,
parsed and compiled by the worker that needed it. When the cache is full, it is all the
scripts that did not fit, on every request.

## Sizing

Every directive is an environment variable (see [docs/php.md](php.md)).

| Directive | Variable | PHP default | Size it from |
| --- | --- | --- | --- |
| `opcache.max_accelerated_files` | `PHP_OPCACHE_MAX_ACCELERATED_FILES` | 10000 | `php_opcache_cached_keys` on a warm container, times 1.5. The PHP files of the image (`find /app/src -name '*.php' \| wc -l`) are an upper bound, often far above: a Symfony application with 15 000 files ran on 1 750 of them. |
| `opcache.memory_consumption` (MB) | `PHP_OPCACHE_MEMORY_CONSUMPTION` | 128 | `php_opcache_memory_used_bytes` on a warm container, times 1.3. |
| `opcache.interned_strings_buffer` (MB) | `PHP_OPCACHE_INTERNED_STRINGS_BUFFER` | 8 | `php_opcache_interned_strings_used_bytes`, times 1.3. Symfony applications often need 32 to 64. A full buffer costs memory, not CPU: each script then keeps its own copy of the strings that did not fit. |
| `apc.shm_size` | `PHP_APC_SHM_SIZE` | `32M` | `php_apcu_memory_used_bytes` at its peak, times 1.5; more if fragmentation is high. |
| `opcache.validate_timestamps` | `PHP_OPCACHE_VALIDATE_TIMESTAMPS` | 1 | 0 when the code never changes in a running container (an image), to drop the checks. Test it first: a cache the application writes at runtime (Symfony, Twig) is no longer re-read when it changes. |

Start generous, read the metrics under real traffic, then trim. Changing a size restarts
nothing by itself: it applies to the next container.

## Sizing the pool

`pm.max_children` is how many requests run at once. Each one needs a core while it
computes and a slice of memory while it lives, so the pool is sized against both.

- **CPU.** A request that waits on a database or an API holds a worker without using a
  core; one that renders holds both. With `cgroup_cpu_limit_cores` cores and requests
  that spend a fraction `f` of their time on CPU, about `cores / f` workers keep the CPU
  busy. Beyond that, more workers only share the same cores: requests get slower, the
  container is throttled (`cgroup_cpu_throttled_*`), and nothing more gets served. A
  pool saturated while the CPU is not is short of workers; a pool saturated while the
  CPU is throttled is short of CPU, and more workers make it worse.
- **Memory.** The workers' own memory is `cgroup_memory_stat_bytes{type="anon"}`;
  divided by `sum(php_fpm_pool_total_processes)`, it is what one worker costs under real
  traffic.
  Every worker that can run at once must fit beside the caches (see below).

The pool decides how the container fails under a load it cannot serve: with fewer
workers, requests wait in `php_fpm_pool_listen_queue` and a proxy or the platform can shed
them; with too many, every request slows down together and the container is throttled
or killed. Adding replicas to the second case feeds the load rather than absorbing it.

## Memory: request and limit

OPcache and APCu are shared memory, created by the php-fpm master and inherited by its
workers.

- **Counted once per container**, not per worker. `ps` and `top` show the shared pages in
  the resident size of every worker; adding those up overstates the use. The container's
  own figure (`memory.current`, what Kubernetes and cAdvisor report) is the true one.
- **Charged as it fills**, not at start-up. A 512 MB OPcache costs what it holds; the
  peak is what to plan for.
- **Not reclaimable.** The kernel cannot drop these pages under pressure the way it drops
  the file cache: they count in the working set the limit is enforced on, until the
  container stops.
- **The interned strings are part of `opcache.memory_consumption`**, not in addition. The
  buffer is reserved whole at start-up: raising it from 8 to 32 MB takes 24 MB from the
  memory left for scripts, and adds nothing to the container's.

So a container needs, at least:

```text
memory limit >= opcache.memory_consumption
              + apc.shm_size
              + pm.max_children x the memory of one worker
              + the web server and supervisord (a few tens of MB)
```

The memory of one worker is bounded by `memory_limit` (`php_fpm_pool_memory_limit_bytes`);
in practice it is often far less: `anon` divided by the processes, above. On a running
container, `cgroup_memory_stat_bytes` shows the terms of the sum as they are: `shmem` the
caches as far as they are filled, `anon` the workers. The **request** places the
container on a node and covers its usual use, caches full; the **limit** is where it is
killed and covers the worst case, every worker busy at once. Raising a cache without
raising both trades a CPU problem for an out-of-memory kill.

## Several pools, several masters

The caches belong to the php-fpm **master**, not to a pool.

- **One master, several pools** (a child image adding a pool, see
  [docs/child-vhosts-and-pools.md](child-vhosts-and-pools.md)): one OPcache and one APCu,
  shared by every pool. Size them for the code of all the pools together. APCu does not
  isolate pools from each other: any of them can read, overwrite or clear the others'
  entries.
- **Several masters** (one container each, the model of this image): one cache each,
  charged to each container, cold at each start. Three replicas of a 512 MB OPcache are
  three times 512 MB.

## Without the endpoint

For an image that does not have it, [cachetool](https://github.com/gordalina/cachetool)
reads the same figures over the php-fpm socket, from inside the container:

```bash
php cachetool.phar opcache:status --fcgi=/app/var/run/php-fpm/php-fpm.sock --tmp-dir=/app/tmp
php cachetool.phar apcu:cache:info --fcgi=/app/var/run/php-fpm/php-fpm.sock --tmp-dir=/app/tmp
php cachetool.phar apcu:sma:info --fcgi=/app/var/run/php-fpm/php-fpm.sock --tmp-dir=/app/tmp
```

Only the read commands: `opcache:reset` and `apcu:cache:clear` empty the caches of a
production container, and its CPU climbs while they fill again.
