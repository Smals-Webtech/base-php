<?php

/*
 * OPcache and APCu metrics, in the Prometheus text format.
 *
 * Served on the monitoring server as /php-metrics, through the dedicated "monitoring"
 * php-fpm pool. Both caches belong to the php-fpm master and are shared by all its
 * pools, so this pool reads exactly what the application sees, without taking one of
 * its workers: the endpoint still answers when the application pool is saturated.
 *
 * Usage and the configured limits are exposed side by side, so that the ratios a
 * sizing needs (cached scripts against the maximum, memory used against the size) are
 * a division in PromQL. docs/php-cache-sizing.md explains how to read them.
 */

declare(strict_types=1);

/**
 * The samples, grouped by metric: the text format wants every line of a metric together,
 * and the pools are walked one after the other.
 *
 * @var array<string, list<string>> $families
 */
$families = [];

/**
 * One sample; HELP and TYPE head its metric's group.
 *
 * @param array<string, string> $labels
 */
$metric = static function (
    string $name,
    string $type,
    string $help,
    float|int|bool $value,
    array $labels = [],
) use (&$families): void {
    $families[$name] ??= ["# HELP {$name} {$help}", "# TYPE {$name} {$type}"];
    $pairs = [];
    foreach ($labels as $key => $label) {
        $pairs[] = $key . '="' . addcslashes($label, "\\\"\n") . '"';
    }
    $suffix = $pairs === [] ? '' : '{' . implode(',', $pairs) . '}';
    $families[$name][] = $name . $suffix . ' ' . (string) (is_bool($value) ? (int) $value : $value);
};

header('Content-Type: text/plain; version=0.0.4; charset=utf-8');
header('Cache-Control: no-store');

$metric('php_info', 'gauge', 'PHP version, always 1.', 1, ['version' => PHP_VERSION]);

// The application and its version, when the child image's build wrote them: see
// docs/child-images.md. No file, or one that does not hold both, exposes nothing.
$app = json_decode((string) @file_get_contents(__DIR__ . '/app-info.json'), true);
if (is_string($app['name'] ?? null) && is_string($app['version'] ?? null)) {
    $metric(
        'app_info',
        'gauge',
        'Application and its version, always 1.',
        1,
        ['name' => $app['name'], 'version' => $app['version']],
    );
}

// OPcache. opcache_get_status() returns false when OPcache is off, and also when
// opcache.restrict_api keeps this script out: both read as "not enabled".
$status = function_exists('opcache_get_status') ? @opcache_get_status(false) : false;
$config = function_exists('opcache_get_configuration') ? @opcache_get_configuration() : false;
$opcache = is_array($status) && $status['opcache_enabled'] && is_array($config);

$metric(
    'php_opcache_enabled',
    'gauge',
    'Whether OPcache is enabled and readable (1) or not (0).',
    $opcache,
);

if ($opcache) {
    $memory = $status['memory_usage'];
    $strings = $status['interned_strings_usage'] ?? null;
    $stats = $status['opcache_statistics'];
    $directives = $config['directives'];

    $metric(
        'php_opcache_cache_full',
        'gauge',
        'Whether the cache is full (1): new scripts are no longer cached.',
        $status['cache_full'],
    );
    $metric(
        'php_opcache_restart_pending',
        'gauge',
        'Whether a restart of the cache is pending.',
        $status['restart_pending'],
    );
    $metric(
        'php_opcache_restart_in_progress',
        'gauge',
        'Whether a restart of the cache is in progress.',
        $status['restart_in_progress'],
    );

    $metric(
        'php_opcache_memory_size_bytes',
        'gauge',
        'opcache.memory_consumption: the shared memory of the cache, interned strings included.',
        $directives['opcache.memory_consumption'],
    );
    $metric('php_opcache_memory_used_bytes', 'gauge', 'Shared memory used.', $memory['used_memory']);
    $metric('php_opcache_memory_free_bytes', 'gauge', 'Shared memory free.', $memory['free_memory']);
    $metric(
        'php_opcache_memory_wasted_bytes',
        'gauge',
        'Shared memory held by outdated scripts, given back at the next restart.',
        $memory['wasted_memory'],
    );
    // opcache_get_configuration() reports max_wasted_percentage as a ratio already (5 -> 0.05).
    $metric(
        'php_opcache_max_wasted_ratio',
        'gauge',
        'opcache.max_wasted_percentage, as a ratio: above it, a full cache restarts.',
        $directives['opcache.max_wasted_percentage'],
    );

    if (is_array($strings)) {
        $metric(
            'php_opcache_interned_strings_buffer_bytes',
            'gauge',
            'opcache.interned_strings_buffer: the part of the shared memory kept for interned strings.',
            $strings['buffer_size'],
        );
        $metric(
            'php_opcache_interned_strings_used_bytes',
            'gauge',
            'Interned strings memory used.',
            $strings['used_memory'],
        );
        $metric('php_opcache_interned_strings', 'gauge', 'Number of interned strings.', $strings['number_of_strings']);
    }

    $metric(
        'php_opcache_max_accelerated_files',
        'gauge',
        'opcache.max_accelerated_files, as configured.',
        $directives['opcache.max_accelerated_files'],
    );
    $metric(
        'php_opcache_max_cached_keys',
        'gauge',
        'Number of keys the hash table holds (max_accelerated_files rounded up to a prime).',
        $stats['max_cached_keys'],
    );
    $metric(
        'php_opcache_cached_keys',
        'gauge',
        'Keys in use (a script reached through several paths uses several).',
        $stats['num_cached_keys'],
    );
    $metric('php_opcache_cached_scripts', 'gauge', 'Scripts in the cache.', $stats['num_cached_scripts']);

    $metric('php_opcache_hits_total', 'counter', 'Script loads served from the cache.', $stats['hits']);
    $metric(
        'php_opcache_misses_total',
        'counter',
        'Script loads compiled: not cached yet, or no room left in the cache.',
        $stats['misses'],
    );
    $metric(
        'php_opcache_blacklist_misses_total',
        'counter',
        'Script loads compiled because opcache.blacklist_filename excludes them.',
        $stats['blacklist_misses'],
    );

    foreach (['oom' => 'oom_restarts', 'hash' => 'hash_restarts', 'manual' => 'manual_restarts'] as $reason => $key) {
        $metric(
            'php_opcache_restarts_total',
            'counter',
            'Restarts of the cache: oom (memory full), hash (no key left), manual (opcache_reset).',
            $stats[$key],
            ['reason' => $reason],
        );
    }

    $metric(
        'php_opcache_start_time_seconds',
        'gauge',
        'When the cache started, in seconds since the epoch.',
        $stats['start_time'],
    );
    $metric(
        'php_opcache_last_restart_time_seconds',
        'gauge',
        'When the cache last restarted, in seconds since the epoch (0: never).',
        $stats['last_restart_time'],
    );

    $metric(
        'php_opcache_validate_timestamps',
        'gauge',
        'opcache.validate_timestamps: whether scripts are checked for changes.',
        (bool) $directives['opcache.validate_timestamps'],
    );
    $metric(
        'php_opcache_revalidate_freq_seconds',
        'gauge',
        'opcache.revalidate_freq: how often a script is checked for changes.',
        $directives['opcache.revalidate_freq'],
    );

    $jit = $status['jit'] ?? null;
    $jitOn = is_array($jit) && $jit['on'];
    $metric('php_opcache_jit_enabled', 'gauge', 'Whether the JIT is on.', $jitOn);
    if ($jitOn) {
        $metric('php_opcache_jit_buffer_size_bytes', 'gauge', 'opcache.jit_buffer_size.', $jit['buffer_size']);
        $metric('php_opcache_jit_buffer_free_bytes', 'gauge', 'JIT buffer free.', $jit['buffer_free']);
    }
}

// APCu. apcu_enabled() is false when the extension is loaded but apc.enabled is off.
$apcu = function_exists('apcu_enabled') && apcu_enabled();

$metric('php_apcu_enabled', 'gauge', 'Whether APCu is loaded and enabled (1) or not (0).', $apcu);

$info = $apcu ? apcu_cache_info(true) : false;
$sma = $apcu ? apcu_sma_info() : false;

if (is_array($info) && is_array($sma)) {
    $size = $sma['num_seg'] * $sma['seg_size'];

    // The free blocks, as apc.php counts them: free memory in blocks under 5 MB, against
    // all the free memory. A high ratio means the free memory is scattered, and a large
    // entry may find no room even with plenty free.
    $freeTotal = 0;
    $freeSmall = 0;
    $freeBlocks = 0;
    foreach ($sma['block_lists'] as $segment) {
        foreach ($segment as $block) {
            $freeTotal += $block['size'];
            $freeBlocks++;
            if ($block['size'] < 5 * 1024 * 1024) {
                $freeSmall += $block['size'];
            }
        }
    }

    $metric('php_apcu_memory_size_bytes', 'gauge', 'apc.shm_size: the shared memory of the cache.', $size);
    $metric('php_apcu_memory_available_bytes', 'gauge', 'Shared memory available.', $sma['avail_mem']);
    $metric(
        'php_apcu_memory_used_bytes',
        'gauge',
        'Shared memory used, entries and their overhead.',
        $size - $sma['avail_mem'],
    );
    $metric('php_apcu_entries_size_bytes', 'gauge', 'Memory held by the entries themselves.', $info['mem_size']);
    $metric(
        'php_apcu_fragmentation_ratio',
        'gauge',
        'Free memory in blocks under 5 MB, against all the free memory.',
        $freeTotal > 0 ? $freeSmall / $freeTotal : 0,
    );
    $metric('php_apcu_free_blocks', 'gauge', 'Number of free blocks.', $freeBlocks);

    $metric('php_apcu_entries', 'gauge', 'Entries in the cache.', $info['num_entries']);
    $metric('php_apcu_slots', 'gauge', 'Slots of the hash table.', $info['num_slots']);
    $metric('php_apcu_hits_total', 'counter', 'Fetches that found their entry.', $info['num_hits']);
    $metric('php_apcu_misses_total', 'counter', 'Fetches that found nothing.', $info['num_misses']);
    $metric('php_apcu_inserts_total', 'counter', 'Entries stored.', $info['num_inserts']);
    $metric('php_apcu_expunges_total', 'counter', 'Times the cache was emptied for lack of memory.', $info['expunges']);
    $metric(
        'php_apcu_ttl_seconds',
        'gauge',
        'apc.ttl: how long a stale entry may stay when memory is short (0: until it is full).',
        $info['ttl'],
    );
    $metric(
        'php_apcu_start_time_seconds',
        'gauge',
        'When the cache started, in seconds since the epoch.',
        $info['start_time'],
    );
}

// The php-fpm pools, as rendered at start-up in /opt/etc/php/php-fpm.d: "www" and any a
// child image adds, one per instance or per site, whatever their number. Read as plain
// lines (the pool files are ini-like, not ini: a quoted access.format breaks the ini
// parser), the monitoring pool itself left out.
$pools = [];
$pool = null;
$poolFiles = glob('/opt/etc/php/php-fpm.d/*.conf');
foreach ($poolFiles === false ? [] : $poolFiles as $file) {
    $poolLines = file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
    foreach ($poolLines === false ? [] : $poolLines as $line) {
        $line = trim($line);
        if ($line === '' || $line[0] === ';' || $line[0] === '#') {
            continue;
        }
        if (preg_match('/^\[(.+)\]$/', $line, $match) === 1) {
            $pool = in_array($match[1], ['global', 'monitoring'], true) ? null : $match[1];
            if ($pool !== null) {
                $pools[$pool] ??= [];
            }
            continue;
        }
        $pair = explode('=', $line, 2);
        if ($pool !== null && count($pair) === 2) {
            $pools[$pool][trim($pair[0])] = trim(trim($pair[1]), '"');
        }
    }
}

/**
 * The status page of a pool, as JSON, through its own socket: a minimal FastCGI client.
 * php-fpm answers it in C from its scoreboard, without running PHP, but it is a worker
 * of that pool that answers. A saturated pool queues the request behind its own: the
 * short timeout keeps the scrape, and the other pools, from waiting on it.
 *
 * @return array<string, mixed>|null
 */
$status = static function (string $listen, string $path): ?array {
    $address = str_starts_with($listen, '/') ? 'unix://' . $listen
        : 'tcp://' . (str_contains($listen, ':') ? $listen : '127.0.0.1:' . $listen);
    $socket = @stream_socket_client($address, $errno, $error, 0.25);
    if ($socket === false) {
        return null;
    }
    stream_set_timeout($socket, 0, 250000);

    $record = static fn (int $type, string $content): string
        => pack('CCnnCx', 1, $type, 1, strlen($content), 0) . $content;
    $pair = static function (string $name, string $value): string {
        $length = static fn (string $text): string => strlen($text) < 128
            ? chr(strlen($text)) : pack('N', strlen($text) | 0x80000000);
        return $length($name) . $length($value) . $name . $value;
    };
    $params = '';
    foreach (
        [
            'SCRIPT_NAME' => $path,
            'SCRIPT_FILENAME' => $path,
            'REQUEST_URI' => $path . '?json&full',
            'QUERY_STRING' => 'json&full',
            'REQUEST_METHOD' => 'GET',
            'SERVER_PROTOCOL' => 'HTTP/1.1',
            'GATEWAY_INTERFACE' => 'CGI/1.1',
        ] as $name => $value
    ) {
        $params .= $pair($name, $value);
    }
    // BEGIN_REQUEST (role responder), PARAMS, an empty PARAMS, an empty STDIN.
    fwrite($socket, $record(1, pack('nCx5', 1, 0)) . $record(4, $params) . $record(4, '') . $record(5, ''));

    $stdout = '';
    while (!feof($socket)) {
        $header = fread($socket, 8);
        if ($header === false || strlen($header) < 8) {
            break;
        }
        $fields = unpack('Cversion/Ctype/nid/nlength/Cpadding', $header);
        if ($fields === false) {
            break;
        }
        $content = $fields['length'] > 0 ? (string) fread($socket, $fields['length']) : '';
        if ($fields['padding'] > 0) {
            fread($socket, $fields['padding']);
        }
        if ($fields['type'] === 6) {
            $stdout .= $content;
        } elseif ($fields['type'] === 3) {
            break;
        }
    }
    $timedOut = stream_get_meta_data($socket)['timed_out'];
    fclose($socket);
    if ($timedOut) {
        return null;
    }
    $body = explode("\r\n\r\n", $stdout, 2)[1] ?? '';
    $decoded = json_decode($body, true);
    return is_array($decoded) ? $decoded : null;
};

// memory_limit as php.ini and the image's ini files set it: what a pool's workers run
// with unless the pool sets its own. This pool overrides its own, which ini_get() reads.
$configured = get_cfg_var('memory_limit');
$defaultMemoryLimit = is_string($configured) ? $configured : '';

foreach ($pools as $name => $settings) {
    $labels = ['pool' => $name];
    $metric('php_fpm_pool_info', 'gauge', 'A php-fpm pool and its process manager, always 1.', 1, $labels + [
        'pm' => $settings['pm'] ?? 'dynamic',
    ]);
    if (isset($settings['pm.max_children'])) {
        $metric(
            'php_fpm_pool_max_children',
            'gauge',
            'pm.max_children of the pool.',
            (int) $settings['pm.max_children'],
            $labels,
        );
    }
    $memoryLimit = $settings['php_admin_value[memory_limit]']
        ?? $settings['php_value[memory_limit]']
        ?? $defaultMemoryLimit;
    if ($memoryLimit !== '') {
        $metric(
            'php_fpm_pool_memory_limit_bytes',
            'gauge',
            'memory_limit the workers of the pool run with (-1: none).',
            ini_parse_quantity($memoryLimit),
            $labels,
        );
    }

    $load = isset($settings['listen'], $settings['pm.status_path'])
        ? $status($settings['listen'], $settings['pm.status_path']) : null;
    $metric(
        'php_fpm_pool_up',
        'gauge',
        'Whether its status page answered within 250 ms (0: saturated, down, or no pm.status_path).',
        $load !== null,
        $labels,
    );
    if ($load === null) {
        continue;
    }
    // The status request is served by a worker of the pool, which counts itself as
    // active: given back to idle, as the php-fpm exporters do.
    $load['active processes'] = max(0, (int) $load['active processes'] - 1);
    $load['idle processes'] = (int) $load['idle processes'] + 1;
    foreach (
        [
            ['active processes', 'php_fpm_pool_active_processes', 'gauge', 'Workers serving a request.'],
            ['idle processes', 'php_fpm_pool_idle_processes', 'gauge', 'Workers waiting for a request.'],
            ['total processes', 'php_fpm_pool_total_processes', 'gauge', 'Workers, active and idle.'],
            ['max active processes', 'php_fpm_pool_max_active_processes', 'gauge', 'Most workers active at once.'],
            ['listen queue', 'php_fpm_pool_listen_queue', 'gauge', 'Requests waiting for a free worker.'],
            ['max listen queue', 'php_fpm_pool_max_listen_queue', 'gauge', 'Most requests waiting at once.'],
            ['listen queue len', 'php_fpm_pool_listen_queue_length', 'gauge', 'Size of the socket backlog.'],
            ['accepted conn', 'php_fpm_pool_accepted_connections_total', 'counter', 'Requests the pool accepted.'],
            ['max children reached', 'php_fpm_pool_max_children_reached_total', 'counter', 'Times all were busy.'],
            ['slow requests', 'php_fpm_pool_slow_requests_total', 'counter', 'Requests over request_slowlog_timeout.'],
            ['memory peak', 'php_fpm_pool_memory_peak_bytes', 'gauge', 'Highest memory a worker of the pool used.'],
            ['start time', 'php_fpm_pool_start_time_seconds', 'gauge', 'When the pool started (epoch seconds).'],
        ] as [$key, $metricName, $type, $help]
    ) {
        if (isset($load[$key])) {
            $metric($metricName, $type, $help, (int) $load[$key], $labels);
        }
    }

    // Each worker's last request, as the hipages php-fpm exporter names and labels them
    // (child: the worker's position in the status page), so that dashboards and alerts
    // built on it keep working. A sample, not a distribution: the last request of each
    // worker at the time of the scrape. The same status request carries them (&full).
    $processes = $load['processes'] ?? [];
    foreach (is_array($processes) ? array_values($processes) : [] as $child => $process) {
        if (!is_array($process)) {
            continue;
        }
        $childLabels = ['child' => (string) $child, 'pool' => $name];
        $metric(
            'phpfpm_process_last_request_cpu',
            'gauge',
            'CPU of the last request of the worker, in % of one core.',
            (float) ($process['last request cpu'] ?? 0),
            $childLabels,
        );
        $metric(
            'phpfpm_process_last_request_memory',
            'gauge',
            'Peak memory of the last request of the worker, in bytes.',
            (int) ($process['last request memory'] ?? 0),
            $childLabels,
        );
        $metric(
            'phpfpm_process_request_duration',
            'gauge',
            'Duration of the last request of the worker, in microseconds.',
            (int) ($process['request duration'] ?? 0),
            $childLabels,
        );
    }
}

// The container's own accounting, from cgroup v2 (absent on v1: nothing is exposed).
// Files the kernel keeps up to date, read and copied: no computation here, the ratios
// are PromQL's.
$cgroup = static function (string $file): ?string {
    $raw = @file_get_contents('/sys/fs/cgroup/' . $file);
    return $raw === false ? null : trim($raw);
};
$fields = static function (?string $raw): array {
    $values = [];
    foreach (explode("\n", (string) $raw) as $line) {
        $pair = explode(' ', $line, 2);
        if (count($pair) === 2) {
            $values[$pair[0]] = $pair[1];
        }
    }
    return $values;
};

$cpu = $fields($cgroup('cpu.stat'));
if (isset($cpu['usage_usec'])) {
    $metric(
        'cgroup_cpu_usage_seconds_total',
        'counter',
        'CPU time used by the container.',
        (int) $cpu['usage_usec'] / 1000000,
    );
}
if (isset($cpu['nr_periods'], $cpu['nr_throttled'], $cpu['throttled_usec'])) {
    $metric(
        'cgroup_cpu_periods_total',
        'counter',
        'CFS periods with the CPU limit in force.',
        (int) $cpu['nr_periods'],
    );
    $metric(
        'cgroup_cpu_throttled_periods_total',
        'counter',
        'Periods in which the container used up its quota and waited.',
        (int) $cpu['nr_throttled'],
    );
    $metric(
        'cgroup_cpu_throttled_seconds_total',
        'counter',
        'Time the container spent throttled.',
        (int) $cpu['throttled_usec'] / 1000000,
    );
}
$cpuMax = explode(' ', (string) $cgroup('cpu.max'));
if (count($cpuMax) === 2 && $cpuMax[0] !== 'max' && (int) $cpuMax[1] > 0) {
    $metric(
        'cgroup_cpu_limit_cores',
        'gauge',
        'The CPU limit, in cores (quota / period).',
        (int) $cpuMax[0] / (int) $cpuMax[1],
    );
}

foreach (
    [
        'memory.current' => ['cgroup_memory_usage_bytes', 'Memory charged to the container.'],
        'memory.peak' => ['cgroup_memory_peak_bytes', 'Highest memory charged to the container since it started.'],
        'memory.max' => ['cgroup_memory_limit_bytes', 'The memory limit (absent: none).'],
        'pids.current' => ['cgroup_pids', 'Processes and threads in the container.'],
    ] as $file => [$name, $help]
) {
    $value = $cgroup($file);
    if ($value !== null && $value !== 'max' && is_numeric($value)) {
        $metric($name, 'gauge', $help, (int) $value);
    }
}

// anon is the workers' own memory, shmem holds OPcache and APCu, file is page cache the
// kernel can reclaim, kernel its own structures.
$memoryStat = $fields($cgroup('memory.stat'));
foreach (['anon', 'shmem', 'file', 'kernel'] as $type) {
    if (isset($memoryStat[$type])) {
        $metric(
            'cgroup_memory_stat_bytes',
            'gauge',
            'Memory charged to the container by type: anon (processes), shmem (OPcache, APCu), file, kernel.',
            (int) $memoryStat[$type],
            ['type' => $type],
        );
    }
}

echo implode("\n", array_merge(...array_values($families))), "\n";
