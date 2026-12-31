#!/usr/bin/env bats
#
# Assertions read through php-fpm rather than through the PHP CLI.
#
# The two do not always agree: a php_admin_value in the pool file overrides
# php.ini for php-fpm only, which is how an 8.4 image served memory_limit=16M
# while `php -r` in the same container reported 128M. A CLI check is the natural
# way to test locally and it is exactly the check that misses this class of
# defect, so everything below goes over HTTP through the web server.

load "helpers/tests"
load "helpers/containers"

# bats-support and bats-assert are resolved through BATS_LIB_PATH: the CI job
# gets it from bats-core/bats-action, a local run from `make -C test deps`,
# which clones the same pinned tags into test/lib.
export BATS_LIB_PATH="${BATS_LIB_PATH:+${BATS_LIB_PATH}:}${BATS_TEST_DIRNAME%/}/lib"

bats_load_library bats-support
bats_load_library bats-assert

source ${BATS_TEST_DIRNAME%/}/.env

export BATS_CONTAINER_ENGINE="${CONTAINER_ENGINE:-docker}"

export BATS_VARIANT="${BATS_VARIANT:-nginx}"
export BATS_TARGET="${BATS_TARGET:-prd}"

# Boot a container of the image under test, publish its HTTP port on the
# loopback and wait for the health check. Echoes the published port.
#
# $1 container name
# $@ additional options to pass to `docker run`
web_container_start() {
  local -r container=$1
  shift

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${container}" \
    --publish 127.0.0.1::9000 --publish 127.0.0.1::9090 \
    "$@" "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null

  # container_wait_for_healthy echoes the matched health state through retry,
  # which would otherwise end up in the port this function returns.
  container_wait_for_healthy "${container}" 60 >/dev/null

  ${BATS_CONTAINER_ENGINE} port "${container}" 9000/tcp | head -1 | sed 's/.*://'
}

# Serve a PHP snippet from the docroot of container $1 and echo the response.
#
# $1 container name
# $2 published port
# $3 PHP snippet
web_php() {
  local -r container=$1
  local -r port=$2
  local -r snippet=$3
  local -r script="probe-${RANDOM}.php"

  ${BATS_CONTAINER_ENGINE} exec -i "${container}" \
    sh -c "cat > /app/var/www/html/${script}" <<<"${snippet}"

  # On a failure, say what came back: with --fail alone an error answered
  # nothing, and the assertion that followed reported an empty output.
  local response code
  response=$(curl --silent --show-error --max-time 20 --write-out '\n%{http_code}' \
    "http://127.0.0.1:${port}/${script}" 2>&1) || {
    echo "web_php: ${script}: ${response}" >&2
    return 1
  }
  code=${response##*$'\n'}
  response=${response%$'\n'*}
  if [ "${code}" != "200" ]; then
    echo "web_php: ${script}: HTTP ${code}: ${response}" >&2
    return 1
  fi
  printf '%s\n' "${response}"
}

# Write a file into the docroot of container $1 under name $2.
web_put() {
  ${BATS_CONTAINER_ENGINE} exec -i "$1" \
    sh -c "mkdir -p \$(dirname /app/var/www/html/$2); cat > /app/var/www/html/$2"
}

# Status code for path $2 on port $1 of the container under test.
web_status() {
  curl --silent --output /dev/null --write-out '%{http_code}' --max-time 20 "http://127.0.0.1:$1$2"
}

setup_file() {
  export BATS_WEB_CONTAINER="bats-web-${BATS_VARIANT}-${BATS_TARGET}-$$"
  container_clean "${BATS_WEB_CONTAINER}"
  export BATS_WEB_PORT="$(web_container_start "${BATS_WEB_CONTAINER}")"
  export BATS_MONITORING_PORT="$(${BATS_CONTAINER_ENGINE} port "${BATS_WEB_CONTAINER}" 9090/tcp | head -1 | sed 's/.*://')"

  # Fixtures an application would hold and a base image must never hand out.
  web_put "${BATS_WEB_CONTAINER}" secret.php <<<'<?php $credential = "s3cr3t"; echo "executed";'
  web_put "${BATS_WEB_CONTAINER}" .env <<<'APP_SECRET=very-secret'
  web_put "${BATS_WEB_CONTAINER}" .git/config <<<'[remote "origin"] url = git@internal:app.git'
  web_put "${BATS_WEB_CONTAINER}" .well-known/probe.txt <<<'well-known ok'
}

# Three containers carry the hooks and settings of the tests below, so that
# fourteen tests boot three containers rather than fourteen. The first test that
# needs them starts them (fixtures_up), so a run narrowed to other tests -- the
# dev tag, the arm64 smoke test -- boots none. Every hook writes or logs something of its own,
# so they do not see each other's effects.
#
# hooks: late hooks and a boot hook, started once.
# restart: a boot hook and two late hooks on a tmpfs /opt/etc, restarted once,
# as an OpenShift pod whose emptyDir is lost while its /app/var is kept.
hook_fixtures_start() {
  local -r dir="${BATS_FILE_TMPDIR}/hooks"
  local -r hooks="${BATS_WEB_CONTAINER}-hooks"
  local -r restart="${BATS_WEB_CONTAINER}-restart"
  local -r tuned="${BATS_WEB_CONTAINER}-tuned"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local -r late=/opt/bin/container-entrypoint.d
  mkdir -p "${dir}"

  # hooks
  printf '#!/bin/bash\ntest -s /opt/etc/supervisord.conf && echo "boot saw the base rendering"\ntouch /app/tmp/boot-done\n' >"${dir}/boot-order.sh"
  printf '#!/bin/bash\ntest -e /app/tmp/boot-done && echo "late saw boot.d"\n' >"${dir}/late-order.sh"
  printf '#!/bin/bash\nexport HOOK_INJECTED=yes\n' >"${dir}/export.sh"
  cat >"${dir}/helpers.sh" <<'HOOK'
#!/bin/bash
for helper in log require-writable require-executable apply-template create-symlink; do
	type "${helper}" >/dev/null 2>&1 || { echo "hook: ${helper} is missing"; exit 1; }
done
require-writable /app/tmp
log "INFO" "hook: the parent helpers are available"
HOOK
  cat >"${dir}/cleanup-list.sh" <<'HOOK'
#!/bin/bash
for var in PHP_MEMORY_LIMIT AWS_SECRET_ACCESS_KEY; do
	[[ ":${CLEANUP_VAR_LIST}:" == *":${var}:"* ]] || { echo "hook: ${var} is not in CLEANUP_VAR_LIST"; exit 1; }
done
echo "hook: the cleanup list names the image settings"
HOOK
  printf 'memory={{ .Env.PHP_MEMORY_LIMIT }}\n' >"${dir}/app.conf.tmpl"
  printf '#!/bin/bash\napply-template /opt/config/app.conf.tmpl /opt/etc/app.conf\n' >"${dir}/render.sh"
  printf '  MY APP    v2\n  two  runs  here\n' >"${dir}/child-motd"
  printf '#!/bin/bash\nprint-banner /opt/config/child-motd\n' >"${dir}/banner.sh"

  # restart
  printf '#!/bin/bash\nmkdir -p /opt/etc/child\necho rendered > /opt/etc/child/app.conf\necho "boot hook ran"\n' >"${dir}/boot-every.sh"
  printf '#!/bin/bash\necho "late hook ran"\n' >"${dir}/late-once.sh"
  printf '#!/bin/bash\nAPP_INIT_LOCK=/tmp/hijacked\necho "clobber hook ran"\n' >"${dir}/clobber.sh"

  chmod +x "${dir}"/*.sh
  container_clean "${hooks}"
  container_clean "${restart}"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${hooks}" \
    --publish 127.0.0.1::9000 \
    --env PHP_MEMORY_LIMIT=256M \
    --volume "${dir}/boot-order.sh:${late}/boot.d/10-boot.sh:ro" \
    --volume "${dir}/late-order.sh:${late}/10-late.sh:ro" \
    --volume "${dir}/export.sh:${late}/10-export.sh:ro" \
    --volume "${dir}/helpers.sh:${late}/10-helpers.sh:ro" \
    --volume "${dir}/cleanup-list.sh:${late}/10-cleanup-list.sh:ro" \
    --volume "${dir}/app.conf.tmpl:/opt/config/app.conf.tmpl:ro" \
    --volume "${dir}/render.sh:${late}/10-render.sh:ro" \
    --volume "${dir}/child-motd:/opt/config/child-motd:ro" \
    --volume "${dir}/banner.sh:${late}/10-banner.sh:ro" \
    "${image}" >/dev/null

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${restart}" \
    --tmpfs /opt/etc:rw,mode=1777 \
    --volume "${dir}/boot-every.sh:${late}/boot.d/10-render.sh:ro" \
    --volume "${dir}/late-once.sh:${late}/10-once.sh:ro" \
    --volume "${dir}/clobber.sh:${late}/10-clobber.sh:ro" \
    "${image}" >/dev/null

  # tuned: the settings and templates an operator adds, read by tests that only
  # look at the result. Each reads its own part: the memory limit, the pool
  # size, the slowlog, an extra pool, a logrotate stanza.
  cat >"${dir}/myapp.conf.tmpl" <<'TMPL'
/app/var/log/myapp/*.log {
    size 10M
    rotate 3
{{- range (datasource "options") }}
    {{ . }}
{{- end }}
}
TMPL
  container_clean "${tuned}"
  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${tuned}" \
    --publish 127.0.0.1::9000 --publish 127.0.0.1::9090 \
    --env PHP_MEMORY_LIMIT=512M \
    --env PHP_FPM_PM_MAX_CHILDREN=7 \
    --env PHP_FPM_REQUEST_SLOWLOG_TIMEOUT=1s \
    --volume "${BATS_TEST_DIRNAME%/}/fixtures/extra-pool.conf.tmpl:/opt/config/php/php-fpm.d/extra.conf.tmpl:ro" \
    --volume "${dir}/myapp.conf.tmpl:/opt/config/logrotate/logrotate.d/myapp.conf.tmpl:ro" \
    "${image}" >/dev/null

  container_wait_for_healthy "${restart}" 60 >/dev/null
  ${BATS_CONTAINER_ENGINE} restart "${restart}" >/dev/null
  container_wait_for_healthy "${hooks}" 60 >/dev/null
  container_wait_for_healthy "${tuned}" 60 >/dev/null
  container_wait_for_healthy "${restart}" 60 >/dev/null

}

# Start the fixtures once per suite, whichever of the parallel tests asks first,
# and name them and their ports for the calling test.
fixtures_up() {
  local -r lock="${BATS_FILE_TMPDIR}/fixtures.lock" up="${BATS_FILE_TMPDIR}/fixtures.up"
  (
    flock 9
    [ -e "${up}" ] || { hook_fixtures_start && touch "${up}"; }
  ) 9>"${lock}"
  [ -e "${up}" ] || return 1

  BATS_HOOKS_CONTAINER="${BATS_WEB_CONTAINER}-hooks"
  BATS_RESTART_CONTAINER="${BATS_WEB_CONTAINER}-restart"
  BATS_TUNED_CONTAINER="${BATS_WEB_CONTAINER}-tuned"
  BATS_HOOKS_PORT="$(${BATS_CONTAINER_ENGINE} port "${BATS_HOOKS_CONTAINER}" 9000/tcp | head -1 | sed 's/.*://')"
  BATS_TUNED_PORT="$(${BATS_CONTAINER_ENGINE} port "${BATS_TUNED_CONTAINER}" 9000/tcp | head -1 | sed 's/.*://')"
  BATS_TUNED_MONITORING_PORT="$(${BATS_CONTAINER_ENGINE} port "${BATS_TUNED_CONTAINER}" 9090/tcp | head -1 | sed 's/.*://')"
}

teardown_file() {
  # Every container a test starts is named after BATS_WEB_CONTAINER.
  container_clean_prefix "${BATS_WEB_CONTAINER}"
  ${BATS_CONTAINER_ENGINE} image rm -f "base-php-child:${BATS_VARIANT}-${BATS_TARGET}" >/dev/null 2>&1 || true
  ${BATS_CONTAINER_ENGINE} volume rm -f "${BATS_WEB_CONTAINER}-lock" "${BATS_WEB_CONTAINER}-log" \
    "${BATS_WEB_CONTAINER}-etc" "${BATS_WEB_CONTAINER}-fplock" >/dev/null 2>&1 || true
}

# bats test_tags=dev
@test "[$TEST_FILE] The container reports healthy" {
  container_assert_healthy "${BATS_WEB_CONTAINER}"
}

# bats test_tags=dev
@test "[$TEST_FILE] php-fpm runs the expected PHP version" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" '<?php echo PHP_VERSION;'
  assert_line "${BATS_PHP_VERSION}"
}

# bats test_tags=dev
@test "[$TEST_FILE] php-fpm answers requests over FastCGI, not as source" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" '<?php echo "executed";'
  assert_line "executed"
}

# Guards the php_admin_value regression: the pool file must not pin memory_limit,
# or the two assertions below report 16M whatever php.ini and the environment say.
@test "[$TEST_FILE] memory_limit through php-fpm is the php.ini default" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" '<?php echo ini_get("memory_limit");'
  assert_line "${BATS_PHP_MEMORY_LIMIT}"
}

@test "[$TEST_FILE] PHP_MEMORY_LIMIT reaches php-fpm" {
  fixtures_up

  # Nothing may run between `run` and the assertion: any command resets $output.
  run web_php "${BATS_TUNED_CONTAINER}" "${BATS_TUNED_PORT}" '<?php echo ini_get("memory_limit");'
  assert_line "512M"
}

# The other half of the override contract, and the half nothing pinned. The
# variable has to configure php-fpm and then disappear before the application
# runs -- that is what the _WCMTECH_DEFAULT convention buys: 99-export-vars.sh
# registers every name it promotes, 99-cleanup-vars.sh unsets them just before
# supervisord is exec'd. The pool keeps `clear_env = no`, so without that pass
# the raw value would be sitting in getenv().
#
# Both halves are asserted on one line on purpose. A directive that lost its
# declaration would still be rendered -- gomplate reads the environment either
# way -- and would start leaking in silence: from the outside, "overridable" and
# "overridable and leaking" look the same until you ask for both at once.
@test "[$TEST_FILE] An ini override does not reach the application environment" {
  fixtures_up

  run web_php "${BATS_TUNED_CONTAINER}" "${BATS_TUNED_PORT}" \
    '<?php echo "limit=", ini_get("memory_limit"), " env=", getenv("PHP_MEMORY_LIMIT") ?: "(absent)";'
  assert_line "limit=512M env=(absent)"
}

@test "[$TEST_FILE] A request may allocate up to the configured limit" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" \
    '<?php $b = str_repeat("x", 32 * 1024 * 1024); echo "allocated ", strlen($b);'
  assert_line "allocated 33554432"
}

# php.ini asks for 30s and 60s. The image rendered 0 and -1 instead -- the CLI
# SAPI hard-codes those two whatever php.ini says, and the startup probe reads
# its defaults with `php -r` -- so a web request ran with no time limit at all,
# the pool leaving request_terminate_timeout at 0 as well.
#
# Read through php-fpm, like everything else here and for the same reason: a CLI
# check reports the CLI's own 0 and -1 and would pass against the defect.
@test "[$TEST_FILE] A web request keeps the php.ini time limits" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" \
    '<?php echo "exec=", ini_get("max_execution_time"), " input=", ini_get("max_input_time");'
  assert_line "exec=30 input=60"
}

# The other timer, and the only one that covers a request PHP cannot stop by
# itself. max_execution_time counts the time PHP spends running; on Unix a
# blocking system call is not counted, so a query waiting on a database or a
# call to a dead upstream ran unbounded. Measured with the timeout at 0: a
# script in sleep(20) answered 200 after 20.04s, and php-fpm still reported the
# worker as active 25s after the caller had been interrupted at 3s.
@test "[$TEST_FILE] The pool bounds a request that PHP cannot time out" {
  run ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" \
    sed -n 's/^request_terminate_timeout *= *//p' /opt/etc/php/php-fpm.d/base-php.conf
  assert_output "75s"
}

# The default is 75s, above nginx's own 65s, so asserting it end to end would
# cost the suite more than a minute of sleeping. The mechanism is the same at
# 3s, and this also pins that the knob still reaches the pool.
@test "[$TEST_FILE] A request blocked in a system call is terminated" {
  local -r name="${BATS_WEB_CONTAINER}-blocked"
  local port start elapsed

  port="$(web_container_start "${name}" --env PHP_FPM_REQUEST_TERMINATE_TIMEOUT=3s)"

  ${BATS_CONTAINER_ENGINE} exec -i "${name}" \
    sh -c 'cat > /app/var/www/html/blocked.php' <<<'<?php sleep(20); echo "finished";'

  start=${SECONDS}
  run curl --silent --output /dev/null --write-out '%{http_code}' --max-time 30 \
    "http://127.0.0.1:${port}/blocked.php"

  # nginx reports the dead FastCGI peer as 502, apache's mod_proxy_fcgi as 503.
  assert_output --regexp '^(502|503)$'

  elapsed=$((SECONDS - start))
  [ "${elapsed}" -lt 10 ]
}

# ini_get_all() only knows the SAPI that runs it, and the shipped list is
# generated at build by the CLI. Eight directives exist under FPM and not under
# the CLI -- fastcgi.logging, which this image forces, among them -- so the
# Dockerfile appends them by hand. This keeps that addendum honest: everything
# php-fpm declares has to be in the list, or the directive quietly leaves the
# mechanism, stops being overridable and stops being cleaned.
@test "[$TEST_FILE] The shipped list covers every directive php-fpm declares" {
  local shipped declared

  shipped="$(${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" \
    cat /usr/local/share/base-php/ini-directives.list)"

  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" \
    '<?php foreach (array_keys(ini_get_all(null, false)) as $name) { echo $name, "\n"; }'
  assert_success
  declared="${output}"

  # Left-only lines: declared by php-fpm, absent from the list.
  run comm -23 <(LC_ALL=C sort <<<"${declared}") <(LC_ALL=C sort <<<"${shipped}")
  assert_output ""
}

@test "[$TEST_FILE] expose_php stays off" {
  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" '<?php echo ini_get("expose_php") ? "on" : "off";'
  assert_line "off"
}

@test "[$TEST_FILE] Xdebug is absent from a production image" {
  [ "${BATS_TARGET}" = "prd" ] || skip "the development image ships Xdebug on purpose"

  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" \
    '<?php echo extension_loaded("xdebug") ? "loaded" : "absent";'
  assert_line "absent"
}

# The monitoring server declared the application docroot as its root and had no
# catch-all, so every path that was not an endpoint fell through to the static
# handler -- returning PHP as source, and outside the MONITORING_ALLOW check,
# which guards the named locations only.
@test "[$TEST_FILE] The monitoring port serves no application file" {
  run web_status "${BATS_MONITORING_PORT}" /secret.php
  assert_line "404"
}

@test "[$TEST_FILE] The monitoring port endpoints still answer" {
  local endpoint endpoints

  # The two web servers expose different sets: the nginx ones come from VTS and
  # the stub-status module, apache's from mod_status. What both must satisfy is
  # that every endpoint they do publish answers on the monitoring port.
  case "${BATS_VARIANT}" in
    nginx)  endpoints="/healthcheck /metrics /vts-status /stub-status /real-time-status /status /ping /php-metrics" ;;
    apache) endpoints="/server-status /status /real-time-status /php-metrics" ;;
    *)      skip "no monitoring port on the ${BATS_VARIANT} variant" ;;
  esac

  for endpoint in ${endpoints}; do
    run web_status "${BATS_MONITORING_PORT}" "${endpoint}"
    assert_line "200"
  done
}

# The body of /php-metrics on port $1, or a failure with what came back.
php_metrics() {
  curl --silent --show-error --fail --max-time "${2:-20}" "http://127.0.0.1:$1/php-metrics"
}

# bats test_tags=dev
@test "[$TEST_FILE] /php-metrics serves OPcache and APCu metrics in the Prometheus format" {
  run php_metrics "${BATS_MONITORING_PORT}"
  assert_success
  assert_line "php_opcache_enabled 1"
  assert_line "php_apcu_enabled 1"
  assert_line --regexp '^php_opcache_max_cached_keys [0-9]+$'
  # A child image declares its application; this image has none to report.
  refute_line --partial "app_info"

  # Every sample is a name, optional labels and a number: what a scraper parses.
  run bash -c "grep -vE '^# (HELP|TYPE) ' <<<\"\${output}\" | grep -vE '^[a-z_]+(\{[^}]*\})? -?[0-9.eE+-]+$'"
  assert_output ""
}

# OPcache and APCu belong to the php-fpm master: the monitoring pool must read the
# caches the application pool fills, or every value is the empty pool's own.
@test "[$TEST_FILE] /php-metrics reads the caches of the application pool" {
  local -r key="bats-${RANDOM}"

  run web_php "${BATS_WEB_CONTAINER}" "${BATS_WEB_PORT}" "<?php var_export(apcu_store('${key}', str_repeat('x', 1024)));"
  assert_line "true"

  # The image's own index.php: the probe above is too recent to be cached
  # (opcache.file_update_protection skips files changed in the last 2 seconds).
  run web_status "${BATS_WEB_PORT}" /
  assert_output "200"

  run php_metrics "${BATS_MONITORING_PORT}"
  assert_success
  assert_line --regexp '^php_apcu_inserts_total [1-9][0-9]*$'
  assert_line --regexp '^php_apcu_entries [1-9][0-9]*$'
  # index.php and the metrics script itself: both are counted, so the two pools
  # share one cache.
  assert_line --regexp '^php_opcache_cached_scripts ([2-9]|[1-9][0-9]+)$'
}

# The file is written by a child image's build. Whatever it holds, the page answers and
# stays readable by a scraper.
@test "[$TEST_FILE] /php-metrics reports the application of app-info.json, and only a valid one" {
  local -r name="${BATS_WEB_CONTAINER}-appinfo"
  local -r file="${BATS_TEST_TMPDIR}/app-info.json"
  local monitoring content

  echo '{"name":"my \"app\"","version":"11.4.15"}' >"${file}"
  chmod 644 "${file}"
  web_container_start "${name}" --volume "${file}:/usr/local/lib/base-php/app-info.json:ro" >/dev/null
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  run php_metrics "${monitoring}"
  assert_success
  assert_line 'app_info{name="my \"app\"",version="11.4.15"} 1'

  for content in '' 'not json' '"text"' '{"name":"app","version":11}'; do
    echo "${content}" >"${file}"
    run php_metrics "${monitoring}"
    assert_success
    assert_line "php_opcache_enabled 1"
    refute_line --partial "app_info"
  done
}

# The reason for a pool of its own: a saturated application pool is when the
# metrics matter, and a scrape that queued behind it would time out.
@test "[$TEST_FILE] /php-metrics answers while the application pool is saturated" {
  local -r name="${BATS_WEB_CONTAINER}-busy"
  local port monitoring

  port="$(web_container_start "${name}" --env PHP_FPM_PM_MAX_CHILDREN=1)"
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"
  web_put "${name}" busy.php <<<'<?php sleep(8); echo "done";'

  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${port}/busy.php" &
  sleep 1

  # The one application worker is busy: the application queues ...
  run curl --silent --output /dev/null --write-out '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/"
  refute_output "200"

  # ... and the metrics do not.
  run php_metrics "${monitoring}" 3
  assert_success
  assert_line "php_opcache_enabled 1"
  wait
}

# A client scraping in a loop is answered 429 by nginx and never reaches PHP: the
# cost of the endpoint has a ceiling whatever the rate. Apache has no equivalent;
# there the one-process pool is the ceiling.
# The size of the application pool, so that its saturation (phpfpm_active_processes from
# /status?openmetrics) has something to be divided by. memory_limit is the one the
# application pool uses, not the 32M the monitoring pool runs with.
@test "[$TEST_FILE] /php-metrics reports the size of the application pool" {
  fixtures_up

  run php_metrics "${BATS_TUNED_MONITORING_PORT}"
  assert_success
  assert_line 'php_fpm_pool_info{pool="www",pm="ondemand"} 1'
  assert_line 'php_fpm_pool_max_children{pool="www"} 7'
  assert_line 'php_fpm_pool_memory_limit_bytes{pool="www"} 536870912'
  assert_line 'php_fpm_pool_up{pool="www"} 1'
  assert_line --regexp '^php_fpm_pool_idle_processes\{pool="www"\} [1-9][0-9]*$'
}

# A pool a child image adds, one per site or instance, is found on its own, with its own
# size, memory_limit and load.
@test "[$TEST_FILE] /php-metrics finds and reports every php-fpm pool" {
  fixtures_up

  run php_metrics "${BATS_TUNED_MONITORING_PORT}"
  assert_success
  assert_line 'php_fpm_pool_up{pool="www"} 1'
  assert_line 'php_fpm_pool_info{pool="extra",pm="static"} 1'
  assert_line 'php_fpm_pool_max_children{pool="extra"} 2'
  assert_line 'php_fpm_pool_memory_limit_bytes{pool="extra"} 100663296'
  assert_line 'php_fpm_pool_up{pool="extra"} 1'
  assert_line 'php_fpm_pool_total_processes{pool="extra"} 2'
  refute_line --partial 'pool="monitoring"'

  # Each worker's last request, under the names and labels of the hipages exporter.
  assert_line --regexp '^phpfpm_process_last_request_memory\{child="1",pool="extra"\} [0-9]+$'
  assert_line --regexp '^phpfpm_process_last_request_cpu\{child="0",pool="www"\} [0-9.]+$'
  assert_line --regexp '^phpfpm_process_request_duration\{child="0",pool="www"\} [0-9]+$'
}

# A saturated pool queues its own status request: it is reported down after 250 ms, and
# the rest of the scrape (the other pools, the caches, the cgroup) is not held up.
@test "[$TEST_FILE] /php-metrics reports a saturated pool without waiting on it" {
  local -r name="${BATS_WEB_CONTAINER}-busypool"
  local port monitoring

  port="$(web_container_start "${name}" --env PHP_FPM_PM_MAX_CHILDREN=1)"
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"
  web_put "${name}" busy.php <<<'<?php sleep(8); echo "done";'

  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${port}/busy.php" &
  sleep 1

  run php_metrics "${monitoring}" 2
  assert_success
  assert_line 'php_fpm_pool_up{pool="www"} 0'
  assert_line "php_opcache_enabled 1"
  wait
}

# The container's own CPU and memory accounting, read from cgroup v2: the limits given
# to the container come back, and the shared memory of the caches is a type of its own.
@test "[$TEST_FILE] /php-metrics reports the container's CPU and memory from its cgroup" {
  local -r name="${BATS_WEB_CONTAINER}-cgroup"
  local monitoring

  web_container_start "${name}" --cpus 0.5 --memory 256m >/dev/null
  ${BATS_CONTAINER_ENGINE} exec "${name}" test -f /sys/fs/cgroup/cgroup.controllers || skip "cgroup v1 host"
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  run php_metrics "${monitoring}"
  assert_success
  assert_line 'cgroup_cpu_limit_cores 0.5'
  assert_line 'cgroup_memory_limit_bytes 268435456'
  assert_line --regexp '^cgroup_cpu_throttled_periods_total [0-9]+$'
  assert_line --regexp '^cgroup_memory_usage_bytes [1-9][0-9]*$'
  assert_line --regexp '^cgroup_memory_stat_bytes\{type="shmem"\} [0-9]+$'
}

# php-fpm's own Prometheus output, which the pool metrics come from: no exporter needed.
@test "[$TEST_FILE] /status?openmetrics serves the pool metrics of php-fpm" {
  run curl --silent --fail --max-time 20 "http://127.0.0.1:${BATS_MONITORING_PORT}/status?openmetrics"
  assert_success
  assert_line "phpfpm_up 1"
  assert_line --regexp '^phpfpm_active_processes [0-9]+$'
}

# A container of its own: the burst would answer 429 to the other tests, which run in
# parallel against the shared one.
@test "[$TEST_FILE] nginx caps the rate of /php-metrics" {
  local -r name="${BATS_WEB_CONTAINER}-ratelimit"
  local monitoring codes=""

  [ "${BATS_VARIANT}" = nginx ] || skip "limit_req is nginx's"

  web_container_start "${name}" >/dev/null
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  for _ in $(seq 1 20); do
    codes="${codes} $(web_status "${monitoring}" /php-metrics)"
  done
  run echo "${codes}"
  assert_output --partial "429"

  # The bucket refills at 2 a second: a scrape after a pause is served again.
  sleep 3
  run web_status "${monitoring}" /php-metrics
  assert_output "200"
}

# nginx refuses to start on a limit_req or cache zone smaller than 8 memory pages. The
# hosts these suites run on have 4 KiB pages, where 32k is enough; a Raspberry Pi 5 has
# 16 KiB ones and some arm64 servers 64 KiB. So the sizes are read, not tried: 512k.
@test "[$TEST_FILE] Every nginx shared memory zone fits hosts with large memory pages" {
  [ "${BATS_VARIANT}" = nginx ] || skip "shared memory zones are nginx's"
  local zones zone size

  zones="$(${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" nginx -T -c /opt/etc/nginx/nginx.conf 2>/dev/null |
    grep -vE '^[[:space:]]*#' | grep -oE 'zone=[A-Za-z0-9_-]+:[0-9]+[kKmM]?')"
  grep -q '^zone=php_metrics:' <<<"${zones}"

  for zone in ${zones}; do
    size="${zone##*:}"
    case "${size}" in
      *[kK]) size=$((${size%?} * 1024)) ;;
      *[mM]) size=$((${size%?} * 1024 * 1024)) ;;
    esac
    [ "${size}" -ge $((512 * 1024)) ] || fail "${zone} is under 512k"
  done
}

# Seen from the host through the published port, the client is the bridge
# gateway: outside 127.0.0.1/32, so refused, while a scrape from inside the
# container (a sidecar, over localhost) is not.
@test "[$TEST_FILE] MONITORING_ALLOW guards /php-metrics" {
  local -r name="${BATS_WEB_CONTAINER}-acl"
  local monitoring

  web_container_start "${name}" --env MONITORING_ALLOW=127.0.0.1/32 >/dev/null
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  run web_status "${monitoring}" /php-metrics
  assert_output "403"

  run ${BATS_CONTAINER_ENGINE} exec "${name}" curl --silent --output /dev/null --write-out '%{http_code}' http://127.0.0.1:9090/php-metrics
  assert_output "200"
}

@test "[$TEST_FILE] PHP_METRICS_ENABLED=false removes /php-metrics and its pool" {
  local -r name="${BATS_WEB_CONTAINER}-nometrics"
  local monitoring

  web_container_start "${name}" --env PHP_METRICS_ENABLED=false >/dev/null
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  run web_status "${monitoring}" /php-metrics
  assert_output "404"

  run ${BATS_CONTAINER_ENGINE} exec "${name}" test -e /app/var/run/php-fpm/monitoring.sock
  assert_failure
}

@test "[$TEST_FILE] /php-metrics answers on a read-only root file system under an arbitrary uid" {
  local -r name="${BATS_WEB_CONTAINER}-rometrics"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only --user 12345:0 \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${name}" curl --silent --fail http://127.0.0.1:9090/php-metrics
  assert_success
  assert_line "php_opcache_enabled 1"
}

# A prefix match answered on /metricsfoo and resolved any path under the
# /real-time-status alias.
@test "[$TEST_FILE] The monitoring endpoints are exact paths" {
  run web_status "${BATS_MONITORING_PORT}" /metricsfoo
  assert_line "404"
}

@test "[$TEST_FILE] Dotfiles in the docroot are not served" {
  run web_status "${BATS_WEB_PORT}" /.env
  assert_line "404"
}

@test "[$TEST_FILE] A file inside a dot directory is not served" {
  run web_status "${BATS_WEB_PORT}" /.git/config
  assert_line "404"
}

@test "[$TEST_FILE] /.well-known keeps its normal handling" {
  run web_status "${BATS_WEB_PORT}" /.well-known/probe.txt
  assert_line "200"
}

# The docroot was browsable and the PHP front controller was not a DirectoryIndex
# candidate, so / returned a listing of the application files instead of running
# the application.
@test "[$TEST_FILE] The document root is not browsable" {
  ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" rm -f /app/var/www/html/index.html
  web_put "${BATS_WEB_CONTAINER}" index.php <<<'<?php echo "front controller";'

  run curl --silent --max-time 20 "http://127.0.0.1:${BATS_WEB_PORT}/"
  assert_line "front controller"
}

@test "[$TEST_FILE] TRACE is refused" {
  run curl --silent --output /dev/null --write-out '%{http_code}' --max-time 20 \
    --request TRACE "http://127.0.0.1:${BATS_WEB_PORT}/"
  refute_line "200"
}

# ServerTokens is Prod, so the error page footer must not disagree by printing
# the server version and port.
@test "[$TEST_FILE] Error pages carry no server signature" {
  run curl --silent --max-time 20 "http://127.0.0.1:${BATS_WEB_PORT}/no-such-path"
  refute_output --partial "<address>"
}

# php-fpm's process_control_timeout defaults to 0, which makes the master kill
# its children on a graceful stop instead of waiting: every rollout, scale-down
# and eviction cut the requests in flight, and the client saw a 502.
@test "[$TEST_FILE] A request in flight survives a graceful stop" {
  local -r container="${BATS_WEB_CONTAINER}-drain"
  local port

  port="$(web_container_start "${container}")"
  # A clock loop, not sleep(): sleep is interrupted by the stop signal and
  # returns early, which reports a pass on an image that drains nothing.
  web_put "${container}" slow.php <<<'<?php $end = microtime(true) + 8; while (microtime(true) < $end) { usleep(100000); } echo "completed";'

  curl --silent --max-time 60 "http://127.0.0.1:${port}/slow.php" > "${BATS_TEST_TMPDIR}/drain" &
  local -r client=$!
  sleep 2
  ${BATS_CONTAINER_ENGINE} stop --time 30 "${container}" >/dev/null
  wait "${client}"

  run cat "${BATS_TEST_TMPDIR}/drain"
  assert_output "completed"
}

# Two vhosts of a child image: one includes the throttling snippet, one does not.
# They serve a file rather than `return`: return runs in the rewrite phase,
# before limit_req, so a vhost made of returns is never throttled.
throttle_vhosts() {
  local -r dir=$1
  mkdir -p "${dir}"
  echo "child vhost" >"${dir}/index.txt"
  cat >"${dir}/opted-in.conf.tmpl" <<'CONF'
server {
  listen {{ .Env.NGINX_LISTEN }};
  server_name opted-in.localhost;
  include /opt/etc/nginx/conf.d/throttling-server.conf;
  root /opt/etc/child;
  index index.txt;
}
CONF
  cat >"${dir}/opted-out.conf.tmpl" <<'CONF'
server {
  listen {{ .Env.NGINX_LISTEN }};
  server_name opted-out.localhost;
  root /opt/etc/child;
  index index.txt;
}
CONF
}

# Count the 429s among 20 back-to-back requests to host $2 on port $1.
count_429() {
  local i
  for ((i = 0; i < 20; i++)); do
    curl --silent --output /dev/null --write-out '%{http_code}\n' --max-time 5 \
      --user-agent "Mozilla/5.0" --header "Host: $2" "http://127.0.0.1:$1/"
  done | grep -c '^429$' || true
}

# The zones were declared for the whole of nginx but enforced in the image's
# default server only, so a child image's vhosts were never throttled, whatever
# NGINX_SOFT_THROTTLE_ENABLED said. A vhost now opts in by including one file.
@test "[$TEST_FILE] A vhost that includes the throttling snippet is throttled" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "soft throttling is an nginx feature"
  local -r name="${BATS_WEB_CONTAINER}-throttle"
  local -r vhosts="${BATS_TEST_TMPDIR}/vhosts"
  local port

  throttle_vhosts "${vhosts}"
  port="$(web_container_start "${name}" \
    --env NGINX_SOFT_THROTTLE_ENABLED=true \
    --env NGINX_SOFT_THROTTLE_DRY_RUN_ENABLED=off \
    --env NGINX_SOFT_THROTTLE_GLOBAL_ZONE_RATE=1r/s \
    --env NGINX_SOFT_THROTTLE_GLOBAL_ZONE_BURST=2 \
    --volume "${vhosts}/opted-in.conf.tmpl:/opt/config/nginx/sites-enabled/opted-in.conf.tmpl:ro" \
    --volume "${vhosts}/opted-out.conf.tmpl:/opt/config/nginx/sites-enabled/opted-out.conf.tmpl:ro" \
    --volume "${vhosts}/index.txt:/opt/etc/child/index.txt:ro")"

  # The default server keeps its throttling.
  [ "$(count_429 "${port}" default.localhost)" -gt 0 ]
  # A vhost that includes the snippet gets it too.
  [ "$(count_429 "${port}" opted-in.localhost)" -gt 0 ]
  # A vhost that does not is left alone: including it is the vhost's choice.
  assert_equal "$(count_429 "${port}" opted-out.localhost)" "0"
}

# The snippet is rendered even when throttling is off, and holds no directive
# then, so a vhost can include it unconditionally.
@test "[$TEST_FILE] The throttling snippet is safe to include when throttling is off" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "soft throttling is an nginx feature"
  local -r name="${BATS_WEB_CONTAINER}-nothrottle"
  local -r vhosts="${BATS_TEST_TMPDIR}/vhosts"
  local port

  throttle_vhosts "${vhosts}"
  port="$(web_container_start "${name}" \
    --volume "${vhosts}/opted-in.conf.tmpl:/opt/config/nginx/sites-enabled/opted-in.conf.tmpl:ro" \
    --volume "${vhosts}/index.txt:/opt/etc/child/index.txt:ro")"

  run curl --silent --max-time 5 --header "Host: opted-in.localhost" "http://127.0.0.1:${port}/"
  assert_output "child vhost"
  assert_equal "$(count_429 "${port}" opted-in.localhost)" "0"

  run ${BATS_CONTAINER_ENGINE} exec "${name}" grep -c "^limit_req" /opt/etc/nginx/conf.d/throttling-server.conf
  assert_output "0"
}

# nginx sizes the buffer that has to hold the whole response header at one page
# by default, so a framework putting a session cookie and a few Link headers on
# the response overran it and the request failed as a 502.
@test "[$TEST_FILE] A large response header does not fail the request" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "mod_proxy_fcgi caps a header line at 8k and offers no knob"

  web_put "${BATS_WEB_CONTAINER}" big-header.php \
    <<<'<?php header("X-Big: " . str_repeat("a", 9 * 1024)); echo "ok";'

  run web_status "${BATS_WEB_PORT}" /big-header.php
  assert_output "200"
}

# The option list used to be split on whitespace and sorted, so a directive
# carrying an argument -- "maxage 7" -- reached the stanza as two lines in
# alphabetical order. logrotate rejects that and skips the whole stanza, which
# stops every file from being rotated, silently, for the life of the container.
@test "[$TEST_FILE] A logrotate directive with an argument still rotates" {
  local -r container="${BATS_WEB_CONTAINER}-logrotate"
  local port

  port="$(web_container_start "${container}" \
    --env "LOGROTATE_DEFAULT_OPTIONS=compress;copytruncate;missingok;notifempty;maxage 7" \
    --env "LOGROTATE_DEFAULT_SIZE_LIMIT=1k")"

  ${BATS_CONTAINER_ENGINE} exec "${container}" sh -c \
    'head -c 4096 /dev/zero | tr "\0" "x" > /app/var/log/rotate-me.log; /opt/sbin/logrotate.sh'

  run ${BATS_CONTAINER_ENGINE} exec "${container}" test -f /app/var/log/rotate-me.log.1.gz
  assert_success
}

# The fail-fast listener keyed on the event payload's `expected` field, which
# reports whether the exit code was in the program's `exitcodes` list -- not
# whether supervisor asked for the exit. A SIGTERM reaching the php-fpm master
# from outside supervisor makes it exit 0, so the listener stayed silent and the
# container kept running with no php-fpm behind the web server.
@test "[$TEST_FILE] An exit of php-fpm stops the container" {
  local -r container="${BATS_WEB_CONTAINER}-failfast"

  web_container_start "${container}" >/dev/null

  ${BATS_CONTAINER_ENGINE} exec "${container}" sh -c \
    'kill -TERM $(supervisorctl -c /opt/etc/supervisord.conf pid php-fpm)'

  # A bounded wait on the state, not `retry`: retry stops as soon as the command
  # succeeds, and container_running_state succeeds while printing "true".
  local i
  for ((i = 0; i < 40; i++)); do
    [ "$(container_running_state "${container}")" = "false" ] && break
    sleep .5
  done

  run container_running_state "${container}"
  assert_output "false"
}

# nginx set access_log off inside the PHP location and apache pointed the default
# vhost logs at /dev/null, so the only trace of a PHP request was php-fpm's own
# line -- which began "- -", %R being the peer address of a unix socket.
@test "[$TEST_FILE] A PHP request is logged with the client address" {
  local -r marker="logged-${RANDOM}"

  web_put "${BATS_WEB_CONTAINER}" "${marker}.php" <<<'<?php echo "ok";'
  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${BATS_WEB_PORT}/${marker}.php"

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_WEB_CONTAINER}"
  assert_line --regexp "^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3} .*${marker}"
}

# The apache default vhost discarded everything, so a 404 -- and any 5xx, and the
# PHP errors mod_proxy_fcgi relays -- left no trace at all.
@test "[$TEST_FILE] A request that reaches no handler is still logged" {
  local -r marker="missing-${RANDOM}"

  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${BATS_WEB_PORT}/${marker}"

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_WEB_CONTAINER}"
  assert_line --regexp "^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3} .*${marker}"
}

# The logs a sidecar reads, next to the container's output. The vhost is a child image's:
# under Apache it sets its own CustomLog, and is covered all the same. A query string can
# hold a token, so none reaches the access file.
@test "[$TEST_FILE] The extra logs are written next to the container's output" {
  local -r name="${BATS_WEB_CONTAINER}-extralog" log=/app/var/log/web
  local -r vhost="${BATS_TEST_TMPDIR}/child.conf.tmpl" denied='forbidden by rule|client denied'
  local dir=nginx port monitoring

  if [ "${BATS_VARIANT}" = apache ]; then
    dir=apache2
    cat >"${vhost}" <<'TMPL'
<VirtualHost *:{{ .Env.APACHE_LISTEN }}>
    ServerName child.test
    DocumentRoot /app/var/www/html
    CustomLog /dev/stdout common
    <Location /denied>
        Require all denied
    </Location>
</VirtualHost>
TMPL
  else
    printf 'server { listen 9000; server_name child.test; location /denied { deny all; } }\n' >"${vhost}"
  fi
  chmod 0644 "${vhost}"

  port="$(web_container_start "${name}" --read-only --user 12345:0 \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --env NGINX_EXTRA_ACCESS_LOG_PATH="${log}_access.log" --env NGINX_EXTRA_ERROR_LOG_PATH="${log}_error.log" \
    --env APACHE_EXTRA_ACCESS_LOG_PATH="${log}_access.log" --env APACHE_EXTRA_ERROR_LOG_PATH="${log}_error.log" \
    --volume "${vhost}:/opt/config/${dir}/sites-enabled/child.conf.tmpl:ro")"
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${monitoring}/php-metrics"
  curl --silent --output /dev/null --max-time 20 "http://127.0.0.1:${port}/index.php"
  run curl --silent --output /dev/null --write-out '%{http_code}' --max-time 20 -H 'Host: child.test' \
    -A 'say "x"' -e 'http://from.test/p?token=SECRET1' "http://127.0.0.1:${port}/denied/it?token=SECRET2"
  assert_output 403

  # Apache logs a request once its response is sent.
  sleep 1
  run ${BATS_CONTAINER_ENGINE} exec "${name}" cat "${log}_access.log"
  assert_line --regexp '^ts=[^ ]+ .*status=200 dur_u?s=[0-9.]+ bytes=[0-9]+ method=GET .*uri="/index.php" '
  assert_line --regexp 'status=403 .*uri="/denied/it" .*referer="http://from.test/p" ua="say \\"x\\""$'
  assert_line --partial 'host="child.test"'
  refute_output --partial SECRET
  refute_output --partial php-metrics

  run ${BATS_CONTAINER_ENGINE} exec "${name}" grep -cE "${denied}" "${log}_error.log"
  assert_output 1

  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  assert_output --partial 'GET /denied/it?token=SECRET2 HTTP/1.1" 403'
  assert_line --regexp "error\\].*(${denied})"
}

# One id per request, in the web server's log and in PHP's. A proxy in front may set it; a
# visitor may too, so a value that could forge a log line is replaced.
@test "[$TEST_FILE] One id follows a request through the logs" {
  local -r name="${BATS_WEB_CONTAINER}-rid" log=/app/var/log/web_access.log script="${BATS_TEST_TMPDIR}/rid.php"
  local port created

  printf '<?php echo $_SERVER["HTTP_X_REQUEST_ID"] ?? "none";' >"${script}"
  chmod 0644 "${script}"
  port="$(web_container_start "${name}" --volume "${script}:/var/www/html/rid.php:ro" \
    --env NGINX_EXTRA_ACCESS_LOG_PATH="${log}" --env APACHE_EXTRA_ACCESS_LOG_PATH="${log}" \
    --env PHP_FPM_ACCESS_FORMAT='php rid=%{HTTP_X_REQUEST_ID}e status=%s')"

  created="$(curl --silent --max-time 20 "http://127.0.0.1:${port}/rid.php")"
  [[ "${created}" =~ ^[A-Za-z0-9_-]{20,}$ ]]
  run curl --silent --max-time 20 -H 'X-Request-Id: from-varnish-1' "http://127.0.0.1:${port}/rid.php"
  assert_output from-varnish-1
  run curl --silent --max-time 20 -H 'X-Request-Id: forged" status=200' "http://127.0.0.1:${port}/rid.php"
  assert_output --regexp '^[A-Za-z0-9_-]{20,}$'
  refute_output "${created}"

  sleep 1
  run ${BATS_CONTAINER_ENGINE} exec "${name}" cat "${log}"
  assert_line --partial " rid=${created} status=200 "
  assert_line --partial " rid=from-varnish-1 status=200 "
  refute_output --partial forged

  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  assert_line "php rid=${created} status=200"
  assert_line "php rid=from-varnish-1 status=200"
}

@test "[$TEST_FILE] No log file is written unless asked for" {
  run ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" sh -c 'ls /app/var/log | grep -E "access|error"'
  refute_output
}

# The TICK_60 subscriber echoed the event header and the payload on every tick,
# and the listener's stdout -- which is the protocol channel, not a log stream --
# was captured too, so a RESULT line joined them. Two lines a minute, forever,
# burying whatever else the container had to say.
@test "[$TEST_FILE] The tick listener is quiet" {
  # The assertion only means something once a TICK_60 has fired. The shared
  # container has been up since setup_file, so by this point that has usually
  # happened already; wait out whatever is left rather than a flat 60 seconds.
  local -r started="$(${BATS_CONTAINER_ENGINE} inspect -f '{{.State.StartedAt}}' "${BATS_WEB_CONTAINER}")"
  local -r uptime=$(( $(date +%s) - $(date -d "${started}" +%s) ))

  [ "${uptime}" -gt 65 ] || sleep $(( 65 - uptime ))

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_WEB_CONTAINER}"
  refute_line --regexp "eventname:TICK_60"
  refute_line --regexp "^RESULT [0-9]"
}

# .js is served as application/javascript, which the gzip_types list omitted --
# it carried application/x-javascript and text/javascript, neither of which this
# image ever emits, so no script was ever compressed.
@test "[$TEST_FILE] Javascript is compressed" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "apache compresses application/javascript already"

  web_put "${BATS_WEB_CONTAINER}" app.js <<<"$(head -c 3000 /dev/zero | tr '\0' 'x')"

  run curl --silent --head --header 'Accept-Encoding: gzip' --max-time 20 \
    "http://127.0.0.1:${BATS_WEB_PORT}/app.js"
  assert_line --regexp '^[Cc]ontent-[Ee]ncoding: gzip'
}

# add_header appends, so these locations answered with the Content-Type nginx had
# already set plus the one they added.
@test "[$TEST_FILE] Responses carry a single Content-Type" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "the /healthcheck endpoint is nginx-only"

  run bash -c "curl --silent --head --max-time 20 http://127.0.0.1:${BATS_MONITORING_PORT}/healthcheck | grep -ci '^content-type'"
  assert_output "1"
}

# location ~ \.php$ could not match /index.php/fr/blog, so a front controller
# never received PATH_INFO and the parameters set for it were dead code. apache
# has always handled this, which left the two variants routing differently.
@test "[$TEST_FILE] A front controller receives PATH_INFO" {
  web_put "${BATS_WEB_CONTAINER}" front.php \
    <<<'<?php echo "path_info=[", $_SERVER["PATH_INFO"] ?? "", "]";'

  run curl --silent --max-time 20 "http://127.0.0.1:${BATS_WEB_PORT}/front.php/fr/blog"
  assert_output "path_info=[/fr/blog]"
}

# The other half of accepting path info: a request whose .php does not exist must
# not fall back to executing the file before it.
@test "[$TEST_FILE] A path-info request cannot execute a non-PHP file" {
  web_put "${BATS_WEB_CONTAINER}" uploads/photo.jpg <<<'<?php echo "EXECUTED"; ?>'

  run web_status "${BATS_WEB_PORT}" /uploads/photo.jpg/shell.php
  assert_output "404"
}

# The marker said whether the hooks had run, not whether they were running, so
# replicas sharing the volume it lives on all read it at once, all decided the
# hooks were pending, and all ran them. A migration hook ran once per replica.
#
# Only /app/var/lock and /app/var/log are shared here, which is the realistic
# scope: sharing /app/var whole makes the two supervisords fight over one RPC
# socket and the second container never reaches its init scripts.
@test "[$TEST_FILE] Replicas sharing the init marker run the hooks once" {
  local -r hook="${BATS_TEST_TMPDIR}/10-slow.sh"
  local -r lock="${BATS_WEB_CONTAINER}-lock"
  local -r logs="${BATS_WEB_CONTAINER}-log"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local n

  printf '#!/bin/bash\necho "ran" >> /app/var/log/hook-runs.txt\nsleep 3\n' >"${hook}"
  chmod +x "${hook}"

  for n in 1 2; do
    ${BATS_CONTAINER_ENGINE} volume create "${lock}" >/dev/null
    ${BATS_CONTAINER_ENGINE} volume create "${logs}" >/dev/null
    ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${BATS_WEB_CONTAINER}-init${n}" \
      --volume "${lock}:/app/var/lock" --volume "${logs}:/app/var/log" \
      --volume "${hook}:/opt/bin/container-entrypoint.d/10-slow.sh:ro" "${image}" >/dev/null &
  done
  wait

  container_wait_for_healthy "${BATS_WEB_CONTAINER}-init1" 60 >/dev/null
  container_wait_for_healthy "${BATS_WEB_CONTAINER}-init2" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}-init1" \
    sh -c 'grep -c ran /app/var/log/hook-runs.txt'
  assert_output "1"
}

# /opt/etc holds the rendered configuration, and PHP_INI_SCAN_DIR points at it,
# so the entrypoint read its own previous output back as input. Where the volume
# outlives the container, the extension_dir probe resolved to the symlink farm
# the entrypoint itself builds, every extension symlink was recreated pointing
# at itself, and PHP loaded none of them -- a "Symbolic link loop" per module on
# stderr, with the container still starting and serving. An override taken out
# of the environment kept applying from the same stale render.
@test "[$TEST_FILE] A reused /opt/etc does not poison the PHP configuration" {
  local -r etc="${BATS_WEB_CONTAINER}-etc"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"

  ${BATS_CONTAINER_ENGINE} volume create "${etc}" >/dev/null
  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${BATS_WEB_CONTAINER}-etc1" \
    --volume "${etc}:/opt/etc" --env PHP_MEMORY_LIMIT=512M "${image}" >/dev/null
  container_wait_for_healthy "${BATS_WEB_CONTAINER}-etc1" 60 >/dev/null
  ${BATS_CONTAINER_ENGINE} rm -f "${BATS_WEB_CONTAINER}-etc1" >/dev/null

  # Same volume, no override: the second boot has to render from the image
  # defaults rather than from what the first boot left behind.
  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${BATS_WEB_CONTAINER}-etc2" \
    --volume "${etc}:/opt/etc" "${image}" >/dev/null
  container_wait_for_healthy "${BATS_WEB_CONTAINER}-etc2" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}-etc2" \
    php -r 'echo ini_get("memory_limit"), " apcu=", (int) extension_loaded("apcu");'
  assert_line "128M apcu=1"
}

# The wrapper that points the CLI at its rendered configuration is baked into
# the image, not written to a runtime path: it has to shadow /usr/bin/aws in
# every variant, including cli, which mounts no /opt/sbin at all. It used to
# live in /opt/sbin, where a noexec mount made execve fail with EACCES while the
# shell quietly carried on with its PATH search and ran /usr/bin/aws
# unconfigured. That mount is now refused outright at startup -- see "A noexec
# /opt/sbin is refused at startup" -- so what is asserted here is the property
# that made the move worthwhile: the wrapper is image content, and it is the one
# that runs.
@test "[$TEST_FILE] The AWS wrapper is image content, not a rendered file" {
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --read-only \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --entrypoint sh "${image}" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1; command -v aws; aws configure list'
  assert_line "/usr/local/bin/aws"
  assert_line --regexp "^ *region *: us-east-1 *: config-file *: /opt/etc/aws/config *$"
}

# The image used to declare VOLUME for its four runtime paths. A VOLUME is
# inherited and cannot be removed by a child image, and anything a child writes
# to such a path during its build is silently discarded -- a cache warmup under
# /app/var would lose its files without an error.
@test "[$TEST_FILE] The image declares no VOLUME" {
  run ${BATS_CONTAINER_ENGINE} image inspect \
    --format '{{if .Config.Volumes}}{{range $k,$_ := .Config.Volumes}}{{$k}} {{end}}{{else}}none{{end}}' \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_output "none"
}

# Without the declarations a read-only container gets no anonymous volume, so an
# unusable path has to be reported at startup rather than surfacing halfway
# through the boot as a confusing render failure.
@test "[$TEST_FILE] A read-only container without mounts refuses to start" {
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --read-only \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "/opt/etc is not writable"
  assert_output --partial "--tmpfs /opt/etc"
}

@test "[$TEST_FILE] A read-only container with the documented mounts is healthy" {
  local -r name="${BATS_WEB_CONTAINER}-ro"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} inspect -f '{{.State.Health.Status}}' "${name}"
  assert_output "healthy"
}

# An emptyDir survives a container restart: the second start finds what the first
# left in /app/var, including /app/var/www/html, a link into the read-only image.
@test "[$TEST_FILE] A read-only container restarts on the same /app/var" {
  local -r name="${BATS_WEB_CONTAINER}-ro-restart"
  local -r volume="${name}-app-var"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local run

  ${BATS_CONTAINER_ENGINE} volume create "${volume}" >/dev/null
  for run in 1 2; do
    ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only --user 12345:0 \
      --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/tmp --volume "${volume}:/app/var" \
      "${image}" >/dev/null
    container_wait_for_healthy "${name}" 60 >/dev/null || true
    run ${BATS_CONTAINER_ENGINE} inspect -f '{{.State.Health.Status}}' "${name}"
    ${BATS_CONTAINER_ENGINE} rm -f "${name}" >/dev/null
    [ "${output}" = "healthy" ] || break
  done
  ${BATS_CONTAINER_ENGINE} volume rm "${volume}" >/dev/null
  assert_output "healthy"
}

# To mount a single file (a Kubernetes subPath, a bind mount), the runtime
# creates its missing parents as root before the entrypoint runs, so an
# arbitrary uid cannot create the directories rendered next to them. The boot
# used to stop on a bare mkdir error; it now names the cause and the way out.
@test "[$TEST_FILE] A file mounted into /opt/etc is refused with the reason" {
  local server
  case "${BATS_VARIANT}" in
    nginx)  server=nginx ;;
    apache) server=apache2 ;;
    *)      skip "no web server on the ${BATS_VARIANT} variant" ;;
  esac
  local -r conf="${BATS_TEST_TMPDIR}/extra.conf"
  printf '# mounted\n' >"${conf}"
  chmod 644 "${conf}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --read-only --user 12345:0 \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --volume "${conf}:/opt/etc/${server}/sites-enabled/extra.conf:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "/opt/etc/${server}/conf.d is not writable"
  assert_output --partial "A file mounted under /opt/etc makes its parent directories root-owned"
  refute_output --partial "--tmpfs /opt/etc"
}

# The way out the message points to: the same file, mounted as a template under
# /opt/config, under an arbitrary uid on a read-only root filesystem.
@test "[$TEST_FILE] A vhost template mounted under /opt/config serves under an arbitrary uid" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "the vhost below is an nginx server block"
  local -r name="${BATS_WEB_CONTAINER}-cfgmap"
  local -r tmpl="${BATS_TEST_TMPDIR}/extra.conf.tmpl"
  printf 'server {\n    listen 9100;\n    location / { return 200 "extra\\n"; }\n}\n' >"${tmpl}"
  chmod 644 "${tmpl}"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only --user 12345:0 \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --volume "${tmpl}:/opt/config/nginx/sites-enabled/extra.conf.tmpl:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${name}" curl -fsS http://127.0.0.1:9100/
  assert_output "extra"
}

# http.d carries what nginx only accepts in its http block: a vhost of the
# operator's uses a map and a rate-limit zone declared there. The static file is
# deliberate: `return` answers in the rewrite phase, before limit_req runs.
@test "[$TEST_FILE] http-level templates in /opt/config/nginx/http.d are loaded" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "http.d is an nginx feature"
  local -r name="${BATS_WEB_CONTAINER}-httpd"
  local -r dir="${BATS_TEST_TMPDIR}/httpd"
  mkdir -p "${dir}"
  cat >"${dir}/limits.conf.tmpl" <<'CONF'
map $http_user_agent $test_badbot { default 0; ~*badbot 1; }
limit_req_zone $binary_remote_addr zone=test_zone:1m rate=1r/m;
CONF
  cat >"${dir}/app.conf.tmpl" <<'CONF'
server {
    listen 9100;
    location / {
        limit_req zone=test_zone burst=1 nodelay;
        limit_req_status 429;
        if ($test_badbot) { return 403; }
        root /etc/nginx;
        try_files /mime.types =404;
    }
}
CONF
  chmod 644 "${dir}"/*.tmpl

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only --user 12345:0 \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --volume "${dir}/limits.conf.tmpl:/opt/config/nginx/http.d/limits.conf.tmpl:ro" \
    --volume "${dir}/app.conf.tmpl:/opt/config/nginx/sites-enabled/app.conf.tmpl:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${name}" curl -s -o /dev/null -w '%{http_code}' -A badbot http://127.0.0.1:9100/
  assert_output "403"
  run ${BATS_CONTAINER_ENGINE} exec "${name}" sh -c \
    'for i in 1 2 3; do curl -s -o /dev/null -w "%{http_code} " http://127.0.0.1:9100/; done'
  assert_output "200 200 429 "
}

# A hardened cluster (OpenShift's restricted-v2 SCC, the Pod Security "restricted"
# profile) runs the container under an arbitrary uid, drops every capability and
# forbids privilege escalation. Supervisor, the web server, php-fpm and the boot
# must all do without a capability, a setuid binary or root.
@test "[$TEST_FILE] A container with every capability dropped serves PHP under an arbitrary uid" {
  local -r name="${BATS_WEB_CONTAINER}-nocaps"
  local port

  port="$(web_container_start "${name}" --read-only --user 12345:0 \
    --cap-drop=ALL --security-opt no-new-privileges \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp)"

  # The docroot is image content, read-only here, so the image's own index.php is
  # what proves PHP ran: its text only exists once php-fpm has executed it.
  run curl --silent --fail --max-time 20 "http://127.0.0.1:${port}/"
  assert_success
  assert_output --partial "Docker Base image - Default index.php page"

  run ${BATS_CONTAINER_ENGINE} exec "${name}" sh -c 'ps -o user= -o comm= | sort -u'
  refute_output --partial "root"
}

# The other tests mount one file at a time into the image. This one builds an image
# FROM it (test/child), the way limesurvey or elasticms do: an extension of its own and
# its directive, a vhost, a pool, ini settings, the three kinds of hooks. It then runs
# it as OpenShift does. BUILDX_BUILDER: the default builder is the one that sees the
# local images, and the CI selects another.
@test "[$TEST_FILE] An image built on this one works as docs/child-images.md says" {
  local -r name="${BATS_WEB_CONTAINER}-child"
  local -r image="base-php-child:${BATS_VARIANT}-${BATS_TARGET}"
  local -r base="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local port label monitoring

  # A child of a dev image builds and boots the same way; the build alone costs a
  # minute, so it runs once per variant.
  [ "${BATS_TARGET}" = "prd" ] || skip "built on the prd image only"

  run env BUILDX_BUILDER=default ${BATS_CONTAINER_ENGINE} build --tag "${image}" --build-arg BASE_IMAGE="${base}" "${BATS_TEST_DIRNAME}/child"
  assert_success

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" --read-only --user 12345:0 \
    --cap-drop=ALL --security-opt no-new-privileges \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    --publish 127.0.0.1::9000 --publish 127.0.0.1::9090 \
    --env PHP_DBA_DEFAULT_HANDLER=inifile --env CHILD_GREETING=hello "${image}" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null
  port="$(${BATS_CONTAINER_ENGINE} port "${name}" 9000/tcp | head -1 | sed 's/.*://')"
  monitoring="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"

  run curl --silent --show-error --max-time 20 --header "Host: child.test" "http://127.0.0.1:${port}/"
  assert_output "vhost=${BATS_VARIANT}
pool=child
extension=dba
directive=inifile
ini=child
boot=hello
late=hello
leaked="

  # The image's own site and metrics are still there, the child's pool among them.
  run web_status "${port}" /
  assert_output "200"
  run php_metrics "${monitoring}"
  assert_line 'php_fpm_pool_up{pool="child"} 1'
  assert_line 'app_info{name="child",version="1.2.3"} 1'

  # The labels that say which base a child was built on are inherited.
  label='{{index .Config.Labels "be.smals.webtech.base.version"}}'
  run ${BATS_CONTAINER_ENGINE} image inspect --format "${label}" "${image}"
  assert_output "$(${BATS_CONTAINER_ENGINE} image inspect --format "${label}" "${base}")"
  refute_output ""
}

# /opt/sbin holds rendered scripts. A noexec mount reports nothing on its own:
# execve returns EACCES and the shell quietly moves on to the next PATH entry,
# which is how log rotation would stop without a single error line.
@test "[$TEST_FILE] A noexec /opt/sbin is refused at startup" {
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --read-only \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,noexec --tmpfs /app/var --tmpfs /app/tmp \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "/opt/sbin is mounted noexec"
}

# /opt/config/sbin is the extension point: a mounted template is rendered with
# the resolved environment and made executable, the same way the image renders
# its own supervised scripts.
@test "[$TEST_FILE] A template mounted in /opt/config/sbin becomes an executable" {
  local -r tmpl="${BATS_TEST_TMPDIR}/my-job.sh.tmpl"

  printf '#!/bin/sh\necho region={{ .Env.AWS_DEFAULT_REGION }}\n' >"${tmpl}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --volume "${tmpl}:/opt/config/sbin/my-job.sh.tmpl:ro" \
    --entrypoint sh "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1; /opt/sbin/my-job.sh'
  assert_output "region=us-east-1"
}

# The image shipped everything under /opt and /app world-writable, files
# included -- every configuration template and every hook, 89 entries in all.
#
# The first version of this test asked for none at all, which was too strong: it
# forbade what the design needs. The runtime directories have to be writable by
# whatever uid runs the container, and the group bit does not carry a process
# started as `--user $(id -u):$(id -g)`, which lands in its own gid rather than
# in group 0. They are 1777 -- the /tmp semantics -- and the invariant is that
# nothing *else* is, and that every world-writable entry is sticky, so one uid
# cannot remove another's files.
@test "[$TEST_FILE] Only the runtime directories are world-writable, and they are sticky" {
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh "${image}" -c \
    "find /opt /app -perm -o+w \
       ! -path '/opt/etc*' ! -path '/opt/sbin*' \
       ! -path '/app/var*' ! -path '/app/tmp*' 2>/dev/null | wc -l"
  assert_output "0"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh "${image}" -c \
    'find /opt /app -perm -o+w ! -perm -1000 2>/dev/null | wc -l'
  assert_output "0"

  # And the configuration templates, the 61 entries that made up most of the
  # original 89, stay out of reach.
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh "${image}" -c \
    'find /opt/config -perm -o+w 2>/dev/null | wc -l'
  assert_output "0"
}

# HOME belongs to the same family as the runtime directories: tools write their
# caches and settings there (~/.npm, ~/.cache, ~/.config), under whatever uid
# runs the container. It was 2755 to uid 1001.
@test "[$TEST_FILE] HOME is writable by an arbitrary uid, and sticky" {
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local user

  for user in 1000 4242:4242; do
    run ${BATS_CONTAINER_ENGINE} run --pull=never --rm -u "${user}" --entrypoint sh "${image}" -c \
      'mkdir -p "$HOME/.cache/probe" && echo "writable $HOME"'
    assert_success
    assert_output "writable /home/default"
  done

  # World-writable and sticky; the setgid bit adduser set stays, so what is
  # created there keeps group 0.
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint stat "${image}" -c '%A' /home/default
  assert_output "drwxrwsrwt"
}

# The common case, and the one the VOLUME declarations used to serve: a plain
# docker run. Nothing has to be mounted -- the writes land in the container
# layer. Against an image that still declares the volumes, /opt/etc shows up in
# /proc/mounts as the anonymous volume backing it, which is what this asserts is
# gone.
@test "[$TEST_FILE] A container without --read-only and without mounts is healthy" {
  local -r name="${BATS_WEB_CONTAINER}-plain"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" "${image}" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${name}" sh -c \
    'echo "separate_mounts=$(grep -c " /opt/etc " /proc/mounts)"; test -f /opt/etc/php/conf.d/base-php-core.ini && echo rendered'
  assert_line "separate_mounts=0"
  assert_line "rendered"
}

# Mounts without --read-only: what a compose file that wants the runtime state
# on a tmpfs or a named volume looks like, short of a fully hardened container.
# The rendered configuration has to land in the mount, not in the layer beneath.
@test "[$TEST_FILE] A container without --read-only but with mounts is healthy" {
  local -r name="${BATS_WEB_CONTAINER}-mounts"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" \
    --tmpfs /opt/etc --tmpfs /opt/sbin:rw,exec --tmpfs /app/var --tmpfs /app/tmp \
    "${image}" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} exec "${name}" sh -c \
    'echo "type=$(grep " /opt/etc " /proc/mounts | cut -d" " -f3)"; test -f /opt/etc/php/conf.d/base-php-core.ini && echo rendered'
  assert_line "type=tmpfs"
  assert_line "rendered"
}

# Late hooks used to be sourced into the entrypoint's own shell. Ending a script
# with `exit 0` is a common habit, and it terminated the entrypoint before it
# could exec supervisord: the container stopped with exit code 0, so nothing
# reported an error and restart-on-failure never fired.
@test "[$TEST_FILE] A hook ending in exit 0 does not stop the container" {
  local -r name="${BATS_WEB_CONTAINER}-hook0"
  local -r hook="${BATS_TEST_TMPDIR}/10-exit0.sh"

  printf '#!/bin/bash\necho "hook: doing my init"\nexit 0\n' >"${hook}"

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" \
    --volume "${hook}:/opt/bin/container-entrypoint.d/10-exit0.sh:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  assert_output --partial "hook: doing my init"
  assert_output --partial "10-exit0.sh done"
}

# A hook that fails still stops the boot -- that has not changed, and should not:
# a failed migration must not lead to a serving container. What changed is that
# the log now says which hook it was and what it returned.
@test "[$TEST_FILE] A failing hook stops the boot and is named" {
  local -r hook="${BATS_TEST_TMPDIR}/10-fail.sh"

  printf '#!/bin/bash\necho "hook: about to fail"\nexit 3\n' >"${hook}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --volume "${hook}:/opt/bin/container-entrypoint.d/10-fail.sh:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "10-fail.sh exited with 3"
}

# Sourcing put the hooks in this script's variable scope, so a hook assigning
# APP_INIT_LOCK sent the run-once fingerprint somewhere else and left the real
# marker unwritten -- which silently re-ran every hook on every start.
@test "[$TEST_FILE] A hook cannot redirect the run-once marker" {
  fixtures_up

  # The marker survived, so the second boot skipped the hook.
  run ${BATS_CONTAINER_ENGINE} exec "${BATS_RESTART_CONTAINER}" sh -c \
    'test -s /app/var/lock/appinit && echo marker-written'
  assert_output "marker-written"

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_RESTART_CONTAINER}"
  assert_equal "$(grep -c 'clobber hook ran' <<<"${output}")" "1"
}

# Late hooks run once per /app/var, so a child image that rendered its own
# configuration from one lost it whenever /opt/etc was emptied and /app/var was
# not: the next start skipped the hook, and the container served without it.
# boot.d runs at every start. A tmpfs /opt/etc is emptied by a restart, while
# the container's /app/var is kept, which is exactly that situation.
@test "[$TEST_FILE] A boot hook runs at every start, a late hook once" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_RESTART_CONTAINER}" cat /opt/etc/child/app.conf
  assert_output "rendered"

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_RESTART_CONTAINER}"
  assert_equal "$(grep -c 'boot hook ran' <<<"${output}")" "2"
  assert_equal "$(grep -c 'late hook ran' <<<"${output}")" "1"
}

# The order is the contract: a boot hook sees the image's own rendering, and a
# late hook -- a migration using a console wrapper, say -- sees what boot.d
# rendered.
@test "[$TEST_FILE] A boot hook runs after the base rendering and before the late hooks" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_HOOKS_CONTAINER}"
  assert_output --partial "boot saw the base rendering"
  assert_output --partial "late saw boot.d"
}

# A boot hook fails the way a late hook does: the start is refused and the log
# names it.
@test "[$TEST_FILE] A failing boot hook stops the boot and is named" {
  local -r hook="${BATS_TEST_TMPDIR}/10-bootfail.sh"

  printf '#!/bin/bash\necho "boot hook: about to fail"\nexit 4\n' >"${hook}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --volume "${hook}:/opt/bin/container-entrypoint.d/boot.d/10-bootfail.sh:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "10-bootfail.sh exited with 4"
}

# A late hook commonly sources its steps from a subdirectory of its own, and only
# the top level was fingerprinted: an image that changed a step and nothing else
# never ran it on a volume that had already run the hooks. The subdirectories
# count now -- except entrypoint.d/ and boot.d/, which are other stages.
@test "[$TEST_FILE] A change under a late hook's subdirectory re-runs the late hooks" {
  local -r name="${BATS_WEB_CONTAINER}-fp"
  local -r lock="${BATS_WEB_CONTAINER}-fplock"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local -r hook="${BATS_TEST_TMPDIR}/10-setup.sh"
  local -r steps="${BATS_TEST_TMPDIR}/setup.d"
  local -r stage="${BATS_TEST_TMPDIR}/boot.d"

  mkdir -p "${steps}" "${stage}"
  printf '#!/bin/bash\nsource /opt/bin/container-entrypoint.d/setup.d/10-step.sh\n' >"${hook}"
  printf 'echo "late step v1"\n' >"${steps}/10-step.sh"
  printf '#!/bin/bash\ntrue\n' >"${stage}/10-render.sh"

  start_fp() {
    ${BATS_CONTAINER_ENGINE} rm -f "${name}" >/dev/null 2>&1 || true
    ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" \
      --volume "${lock}:/app/var/lock" \
      --volume "${hook}:/opt/bin/container-entrypoint.d/10-setup.sh:ro" \
      --volume "${steps}:/opt/bin/container-entrypoint.d/setup.d:ro" \
      "$@" "${image}" >/dev/null
    container_wait_for_healthy "${name}" 60 >/dev/null
  }

  ${BATS_CONTAINER_ENGINE} volume create "${lock}" >/dev/null
  start_fp

  # Only the sourced step changes.
  printf 'echo "late step v2"\n' >"${steps}/10-step.sh"
  start_fp
  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  assert_output --partial "late step v2"

  # A file under boot.d/ is not a late hook's: the late hooks stay applied.
  start_fp --volume "${stage}:/opt/bin/container-entrypoint.d/boot.d:ro"
  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  refute_output --partial "late step v2"
  assert_output --partial "already applied for these scripts"
}

# Hooks are child processes, so what they set stays with them. This pins the
# contract: the place to put a variable in the application's environment is an
# early hook, which is sourced.
@test "[$TEST_FILE] A variable exported by a late hook does not reach the application" {
  fixtures_up

  run web_php "${BATS_HOOKS_CONTAINER}" "${BATS_HOOKS_PORT}" '<?php echo getenv("HOOK_INJECTED") ?: "(absent)";'
  assert_line "(absent)"
}

# Sourcing handed the hooks this entrypoint's functions along with everything
# else. Running them as child processes took the functions away with the rest,
# and child images had come to use `log` -- so they broke on upgrade, silently,
# at boot. BASH_ENV hands the functions back without handing back the scope:
# the assertions above still hold.
@test "[$TEST_FILE] A late hook can use the entrypoint helper functions" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_HOOKS_CONTAINER}"
  assert_output --partial "hook: the parent helpers are available"
  refute_output --partial "is missing"
}

# A hook that hands variables to the application on its own -- elasticms renders
# php-fpm env[] entries from its instance configuration -- runs before the
# cleanup, so it would bring back the image's own settings, AWS credentials
# included. It gets the list of what the cleanup removes, to leave them out; the
# list itself stays out of the application.
@test "[$TEST_FILE] A late hook receives the list of variables the image cleans" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} logs "${BATS_HOOKS_CONTAINER}"
  assert_output --partial "hook: the cleanup list names the image settings"

  run web_php "${BATS_HOOKS_CONTAINER}" "${BATS_HOOKS_PORT}" '<?php echo getenv("CLEANUP_VAR_LIST") === false ? "(absent)" : "present";'
  assert_line "(absent)"
}

# apply-template is the gomplate wrapper this entrypoint renders its own
# configuration with, and a hook now gets it too. That is the point of the
# helpers being available rather than an accident of the mechanism: a child
# image can render its own templates out of /opt/config -- the mount-in
# extension point -- with the same writability preflight and the same log lines.
#
# The variable is set on the container on purpose. A PHP_* directive variable
# carries what the operator asked for, not the value in force: the image renders
# only what is set and lets php.ini supply the rest, so a directive nobody
# overrode has no value to read here. Ask PHP for the effective one.
@test "[$TEST_FILE] A late hook can render its own template with apply-template" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_HOOKS_CONTAINER}" cat /opt/etc/app.conf
  assert_line "memory=256M"
}

# The banner mechanism is a helper rather than a block inlined in the two
# entrypoints, so a child image gets it for free: print-banner protects its own
# art against a collapsing log viewer without it having to know that no-break
# spaces, or web consoles, are involved.
@test "[$TEST_FILE] A child image can print its own banner" {
  fixtures_up

  local banner

  banner="$(${BATS_CONTAINER_ENGINE} logs "${BATS_HOOKS_CONTAINER}" 2>&1 |
    sed -e 's/\x1b\[[0-9;]*m//g' -e '/MY APP/,/two/!d')"

  # The child's art is there, and carries no collapsible run of its own.
  run grep -c 'MY APP' <<<"${banner}"
  assert_output "1"

  run grep -c '  ' <<<"${banner}"
  assert_output "0"
}

# Without an argument the image's own banner is optional -- an image that ships
# none must still boot. With an explicit path the caller meant it, so a typo has
# to be an error that names the file rather than a silent no-op.
@test "[$TEST_FILE] print-banner names a banner file it cannot read" {
  local -r hook="${BATS_TEST_TMPDIR}/10-nobanner.sh"

  printf '#!/bin/bash\nprint-banner /opt/config/typo-motd\n' >"${hook}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --volume "${hook}:/opt/bin/container-entrypoint.d/10-nobanner.sh:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "/opt/config/typo-motd is not a readable file"
}

# The shape a missing banner actually takes in practice. A bind mount whose
# source does not exist on the host makes the engine create a *directory* at the
# mount point, and a directory passes -r and reads as empty -- so the banner
# used to disappear with nothing said, on a hook that had asked for it by name.
@test "[$TEST_FILE] print-banner rejects a banner path that is a directory" {
  local -r hook="${BATS_TEST_TMPDIR}/10-dirbanner.sh"

  printf '#!/bin/bash\nprint-banner /opt/config/dir-motd\n' >"${hook}"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --volume "${BATS_TEST_TMPDIR}:/opt/config/dir-motd:ro" \
    --volume "${hook}:/opt/bin/container-entrypoint.d/10-dirbanner.sh:ro" \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "/opt/config/dir-motd is not a readable file"
}

# The endpoints used to live in the application vhost, on the port a Route or a
# Service publishes. MONITORING_ALLOW could not protect them there: behind a
# router the address the server sees is the router's, which is private and so
# matches the list -- every request from the internet did too. Measured on
# 8.5.9-apache from outside the container: /server-status, /status and
# /real-time-status all answered 200.
@test "[$TEST_FILE] The application port serves no monitoring endpoint" {
  local endpoint

  for endpoint in /server-status /status /real-time-status /php-metrics; do
    run web_status "${BATS_WEB_PORT}" "${endpoint}"
    assert_line "404"
  done
}

# Both listen ports are knobs now. A port knob that reached no template would
# behave exactly like the default and go unnoticed, which is how six inert knobs
# survived in this image until they were measured -- so this asserts the new
# port answers and the default one no longer does.
@test "[$TEST_FILE] The monitoring listen port is configurable" {
  local -r name="${BATS_WEB_CONTAINER}-port"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local var port

  case "${BATS_VARIANT}" in
    nginx)  var=NGINX_MONITORING_LISTEN ;;
    apache) var=APACHE_MONITORING_LISTEN ;;
    *)      skip "no monitoring port on the ${BATS_VARIANT} variant" ;;
  esac

  ${BATS_CONTAINER_ENGINE} run --pull=never --detach ${BATS_FAST_HEALTH} --name "${name}" \
    --publish 127.0.0.1::8090 --publish 127.0.0.1::9090 \
    --env "${var}=8090" "${image}" >/dev/null
  container_wait_for_healthy "${name}" 60 >/dev/null

  port="$(${BATS_CONTAINER_ENGINE} port "${name}" 8090/tcp | head -1 | sed 's/.*://')"
  run web_status "${port}" /status
  assert_line "200"

  # Nothing is listening on the default any more, so the connection fails and
  # curl reports 000 rather than a status code.
  port="$(${BATS_CONTAINER_ENGINE} port "${name}" 9090/tcp | head -1 | sed 's/.*://')"
  run web_status "${port}" /status
  refute_line "200"
}

# Behind a proxy the address apache reports is the proxy's, so the access log,
# Require ip and REMOTE_ADDR all named the router rather than the client. nginx
# has resolved this since it gained NGINX_REAL_IP_*; apache had no equivalent.
# Off by default on both, so this asserts the capability, not a new default.
@test "[$TEST_FILE] The client address is resolved from a configurable header" {
  [ "${BATS_VARIANT}" = "apache" ] || skip "the nginx variant resolves it through NGINX_REAL_IP_*"

  local -r name="${BATS_WEB_CONTAINER}-remoteip"
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local port

  # A name of an organisation's own, to prove the header is not hard-coded.
  port="$(web_container_start "${name}" \
    --env APACHE_REMOTE_IP_ENABLED=true \
    --env APACHE_REMOTE_IP_HEADER_NAME=X-Corp-Client-IP)"

  curl --silent --output /dev/null --max-time 20 \
    --header "X-Corp-Client-IP: 203.0.113.42" "http://127.0.0.1:${port}/"
  # Only the configured header is read, so a forged standard one changes nothing.
  curl --silent --output /dev/null --max-time 20 \
    --header "X-Forwarded-For: 198.51.100.7" "http://127.0.0.1:${port}/"

  run ${BATS_CONTAINER_ENGINE} logs "${name}"
  assert_output --partial "203.0.113.42"
  refute_output --partial "198.51.100.7"
}

# The slowlog default was php-fpm.log.slow, which the /app/var/log/*.log glob
# does not match: logrotate never considered it, so a deployment that turned the
# slowlog on grew one unbounded file on the very volume every other log was being
# rotated on. Measured on 8.5.9: 60 MB untouched while app.log rotated.
@test "[$TEST_FILE] The php-fpm slowlog is covered by the rotation glob" {
  fixtures_up

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_TUNED_CONTAINER}" sh -c \
    ': > "$(sed -n "s/^slowlog *= *//p" /opt/etc/php/php-fpm.d/base-php.conf)"
     logrotate --debug --state /tmp/rotate-probe-slowlog /opt/etc/logrotate.conf 2>&1'
  assert_output --partial "considering log /app/var/log/php-fpm-slow.log"
}

# logrotate.conf is an `include /opt/etc/logrotate.d`, so a second stanza was
# always possible in principle -- but nothing rendered one, and the README
# described a flexibility that did not exist.
@test "[$TEST_FILE] A logrotate template mounted by the operator is rendered" {
  fixtures_up

  # The stanza uses the options datasource, to prove it can reuse the shared policy.
  run ${BATS_CONTAINER_ENGINE} exec "${BATS_TUNED_CONTAINER}" sh -c \
    'mkdir -p /app/var/log/myapp && : > /app/var/log/myapp/x.log
     grep -q compress /opt/etc/logrotate.d/myapp.conf && echo options-applied
     logrotate --debug --state /tmp/rotate-probe-stanza /opt/etc/logrotate.conf 2>&1'
  assert_output --partial "options-applied"
  assert_output --partial "considering log /app/var/log/myapp/x.log"
}

# Composer is what a dev image is for, and its install step chained commands
# with `;` and no `set -e`: a failed install still produced an image.
# bats test_tags=dev
@test "[$TEST_FILE] Composer is the pinned version (dev only)" {
  [ "${BATS_TARGET}" = "dev" ] || skip "Composer ships in the dev images only"

  local -r bake="${BATS_TEST_DIRNAME%/}/../docker-bake.hcl"
  local -r version="$(sed -nE '/^variable "COMPOSER_VERSION"/,/}/s/.*default *= *"([^"]+)".*/\1/p' "${bake}")"

  run ${BATS_CONTAINER_ENGINE} exec "${BATS_WEB_CONTAINER}" composer --version --no-ansi
  assert_success
  assert_line --regexp "^Composer version ${version//./\\.} "
}

# DEBUG=true switched on `set -x`: the trace printed every password the
# entrypoint handled -- the supervisor RPC one, the basic auth one passed to
# htpasswd -- and the cleanup logged each value it removed.
@test "[$TEST_FILE] DEBUG=true prints no credential" {
  local -r container="bats-web-debug-$$"
  container_clean "${container}"

  web_container_start "${container}" \
    -e DEBUG=true \
    -e NGINX_BASIC_AUTH_ENABLED=true \
    -e NGINX_BASIC_AUTH_PASSWORD=bats-debug-basic-auth \
    -e SUPERVISOR_XMLRPC_UNIX_SOCKET_PASSWORD=bats-debug-rpc \
    -e AWS_SECRET_ACCESS_KEY=bats-debug-secret >/dev/null

  # Read before the clean-up: container_clean uses `run` too, which would replace
  # the output under test.
  local logs
  logs="$(${BATS_CONTAINER_ENGINE} logs "${container}" 2>&1)"
  container_clean "${container}"

  run printf '%s\n' "${logs}"
  assert_line --partial "[DEBUG] Unsetting SUPERVISOR_XMLRPC_UNIX_SOCKET_PASSWORD"
  refute_output --partial "bats-debug-basic-auth"
  refute_output --partial "bats-debug-rpc"
  refute_output --partial "bats-debug-secret"
}

# A9 (2026-11-24): the documented default password "pa55w0rd" protected the
# supervisor TCP listener and nginx basic auth for anyone who read the README.
@test "[$TEST_FILE] The supervisor TCP listener refuses to start without a password" {
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --env SUPERVISOR_XMLRPC_INET_ENABLED=true \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "SUPERVISOR_XMLRPC_INET_ENABLED is on without a password"

  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --env SUPERVISOR_XMLRPC_INET_ENABLED=true --env SUPERVISOR_XMLRPC_INET_PASSWORD=pa55w0rd \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "not the former default"
}

@test "[$TEST_FILE] nginx basic auth refuses to start without a password" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "basic auth belongs to the nginx variant"
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --env NGINX_BASIC_AUTH_ENABLED=true \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "NGINX_BASIC_AUTH_ENABLED is on without a password"
}

# Nobody types the socket password: supervisord, supervisorctl and the fail-fast
# listener read it from the same rendered file, so it is random at every start.
@test "[$TEST_FILE] The supervisor socket password is random at every start" {
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local first second

  first="$(${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh "${image}" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1; grep -m1 "^password" /opt/etc/supervisord.conf')"
  second="$(${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh "${image}" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1; grep -m1 "^password" /opt/etc/supervisord.conf')"
  [ -n "${first}" ]
  [ "${first}" != "password = pa55w0rd" ]
  [ "${first}" != "${second}" ]
}

# A reused /opt/etc (a volume, an emptyDir across a restart) kept the listener of
# a previous start after SUPERVISOR_FAIL_FAST_ENABLED=false.
@test "[$TEST_FILE] Switching fail-fast off removes the listener from a reused /opt/etc" {
  local -r image="$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  local -r volume="${BATS_WEB_CONTAINER}-fail-fast-etc"

  ${BATS_CONTAINER_ENGINE} volume create "${volume}" >/dev/null
  ${BATS_CONTAINER_ENGINE} run --pull=never --rm --volume "${volume}:/opt/etc" --entrypoint sh "${image}" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1'
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --volume "${volume}:/opt/etc" \
    --env SUPERVISOR_FAIL_FAST_ENABLED=false --entrypoint sh "${image}" -c \
    '/usr/local/bin/container-entrypoint true >/dev/null 2>&1; ls /opt/etc/supervisor.d'
  ${BATS_CONTAINER_ENGINE} volume rm "${volume}" >/dev/null
  refute_output --partial "fail-fast.ini"
}

# A list of blanks gave no CIDR, rendered `set_real_ip_from ;`, and nginx refused
# the configuration without naming the variable.
@test "[$TEST_FILE] Real IP with a blank proxy list is refused at startup" {
  [ "${BATS_VARIANT}" = "nginx" ] || skip "real IP belongs to the nginx variant"
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm \
    --env NGINX_REAL_IP_ENABLED=true --env "NGINX_REAL_IP_TRUSTED_PROXIES= " \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")"
  assert_failure
  assert_output --partial "empty NGINX_REAL_IP_TRUSTED_PROXIES"
}

# An OpenShift pod runs as an arbitrary uid in group 0: the code and the
# templates it renders must not be writable by that group. Symbolic links are
# left out: their own mode is always rwxrwxrwx and means nothing (the upstream
# image's /usr/local/bin/phar is one).
@test "[$TEST_FILE] The code and the templates are not writable by group 0" {
  run ${BATS_CONTAINER_ENGINE} run --pull=never --rm --entrypoint sh \
    "$(image_tag "${BATS_VARIANT}" "${BATS_TARGET}")" -c \
    'find /usr/local/bin /usr/bin/gomplate /opt/config ! -type l -perm -g+w 2>/dev/null | wc -l; stat -c %U /opt/config'
  assert_line --index 0 "0"
  assert_line --index 1 "root"
}
