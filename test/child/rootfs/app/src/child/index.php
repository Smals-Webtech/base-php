<?php

// What the child image sees of itself, one "name=value" per line, for tests.web.bats.
header('Content-Type: text/plain');

$read = static fn (string $file): string => is_readable($file) ? trim((string) file_get_contents($file)) : '';

foreach (
    [
        'vhost' => $_SERVER['CHILD_VHOST'] ?? '',
        'pool' => getenv('CHILD_POOL'),
        'extension' => extension_loaded('dba') ? 'dba' : '',
        'directive' => ini_get('dba.default_handler'),
        'ini' => ini_get('user_agent'),
        'boot' => $read('/opt/etc/child/greeting'),
        'late' => $read('/app/var/child-once'),
        'leaked' => implode(',', array_filter(
            ['PHP_DBA_DEFAULT_HANDLER', 'CHILD_GREETING'],
            static fn (string $name): bool => getenv($name) !== false,
        )),
    ] as $name => $value
) {
    echo $name, '=', (string) $value, "\n";
}
