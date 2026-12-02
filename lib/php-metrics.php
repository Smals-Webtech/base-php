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

/** @var list<string> $lines */
$lines = [];
/** @var array<string, true> $declared */
$declared = [];

/**
 * One sample; HELP and TYPE are written before the first sample of a name.
 *
 * @param array<string, string> $labels
 */
$metric = static function (
    string $name,
    string $type,
    string $help,
    float|int|bool $value,
    array $labels = [],
) use (
    &$lines,
    &$declared,
): void {
    if (!isset($declared[$name])) {
        $lines[] = "# HELP {$name} {$help}";
        $lines[] = "# TYPE {$name} {$type}";
        $declared[$name] = true;
    }
    $pairs = [];
    foreach ($labels as $key => $label) {
        $pairs[] = $key . '="' . addcslashes($label, "\\\"\n") . '"';
    }
    $suffix = $pairs === [] ? '' : '{' . implode(',', $pairs) . '}';
    $lines[] = $name . $suffix . ' ' . (string) (is_bool($value) ? (int) $value : $value);
};

header('Content-Type: text/plain; version=0.0.4; charset=utf-8');
header('Cache-Control: no-store');

$metric('php_info', 'gauge', 'PHP version, always 1.', 1, ['version' => PHP_VERSION]);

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

echo implode("\n", $lines), "\n";
