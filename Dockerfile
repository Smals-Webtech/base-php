# syntax=docker/dockerfile:1.29
# renovate: datasource=docker depName=alpine versioning=docker
ARG ALPINE_VERSION_ARG=3.24
# renovate: datasource=docker depName=php versioning=semver extractVersion=^(?<version>\d+\.\d+\.\d+)-fpm-alpine3\.24$
ARG PHP_VERSION_ARG=8.4.28
# renovate: datasource=docker depName=mlocati/php-extension-installer versioning=semver
ARG PHP_EXT_INSTALLER_VERSION_ARG=2.13.4
ARG NODE_VERSION_ARG=22
# renovate: datasource=github-releases depName=composer/composer versioning=semver
ARG COMPOSER_VERSION_ARG=2.11.3
# renovate: datasource=github-releases depName=hairyhenderson/gomplate versioning=semver extractVersion=^v(?<version>.+)$
ARG GOMPLATE_VERSION_ARG=5.3.1
# The four extensions that come from PECL, pinned (see the install step of fpm-prd).
# renovate: datasource=custom.pecl depName=apcu
ARG APCU_VERSION_ARG=5.1.28
# renovate: datasource=custom.pecl depName=redis
ARG REDIS_VERSION_ARG=6.3.0
# renovate: datasource=custom.pecl depName=xdebug
ARG XDEBUG_VERSION_ARG=3.5.3
# renovate: datasource=custom.pecl depName=opentelemetry
ARG OPENTELEMETRY_VERSION_ARG=1.5.0

FROM alpine:${ALPINE_VERSION_ARG} AS ca-bundle

# CA_BUNDLE_SHA is the checksum of the custom CA, passed by the caller. A secret
# mount does not take part in the build cache key, so without this an image built
# once without the CA -- or with a different one -- silently reuses a stale
# ca-bundle layer and the CA never reaches the bundle. Referencing the ARG in the
# RUN ties this layer's cache to the CA's content: a changed or newly added CA
# rebuilds it, and an empty value (no CA) keeps a stable cache.
ARG CA_BUNDLE_SHA=""
RUN --mount=type=secret,id=ca_bundle,required=false \
    : "${CA_BUNDLE_SHA}" ; \
    cp /etc/ssl/certs/ca-certificates.crt /ca-bundle.pem ; \
    if [ -f /run/secrets/ca_bundle ]; then cat /run/secrets/ca_bundle >> /ca-bundle.pem ; fi

FROM mlocati/php-extension-installer:${PHP_EXT_INSTALLER_VERSION_ARG} AS php-ext-installer

# Build gomplate from source instead of copying the upstream prebuilt binary.
# Same version, same recipe as upstream (their Dockerfile also uses
# golang:1.27-alpine, plain `go build ./cmd/gomplate`, CGO disabled, no build
# tags), so behaviour is identical — but recompiling here picks up the current
# Go 1.27 patch release, which clears the Go stdlib CVEs. The upstream prebuilt
# binary is frozen at whatever Go patch was current when it was released, so it
# accumulates stdlib CVEs between gomplate releases; building from source is
# self-healing on every rolling rebuild.
#
# Dependency CVEs are upstream's job: gomplate's own go.mod is the source of
# truth, so do NOT pin dependency versions here — a stale pin silently
# *downgrades* what upstream ships and can undo a security fix. To upgrade:
# bump GOMPLATE_VERSION (here + docker-bake.hcl), rebuild, then scan the
# resulting /usr/bin/gomplate (e.g. `trivy rootfs`). Only if that scan shows
# dependency CVEs that upstream has not yet fixed should a targeted bump be
# added back.
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS gomplate
ARG TARGETOS TARGETARCH GOMPLATE_VERSION_ARG
WORKDIR /src
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    apk add --no-cache git \
    && git clone --depth 1 --branch "v${GOMPLATE_VERSION_ARG}" https://github.com/hairyhenderson/gomplate.git /src \
    && CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
       go build -trimpath \
      -ldflags "-w -s -X github.com/hairyhenderson/gomplate/v5/version.Version=v${GOMPLATE_VERSION_ARG}" \
      -o /out/gomplate ./cmd/gomplate

FROM node:${NODE_VERSION_ARG}-alpine${ALPINE_VERSION_ARG} AS node

FROM alpine:${ALPINE_VERSION_ARG} AS builder

USER root

COPY config/ /rootfs/opt/config
COPY bin/ /rootfs/usr/local/bin
COPY lib/ /rootfs/usr/local/lib/base-php

# /opt/config/nginx/http.d ships empty: it is a mount point for the operator's
# own http-level templates, and a mount into a directory that exists creates no
# root-owned parent.
RUN mkdir -p /rootfs/opt/bin/container-entrypoint.d \
             /rootfs/opt/config/nginx/http.d \
             /rootfs/opt/sbin \
             /rootfs/opt/etc \
             /rootfs/app/var/lock \
             /rootfs/app/var/log \
             /rootfs/app/var/www \
             /rootfs/app/var/run/varnish \
             /rootfs/app/var/run/php-fpm \
             /rootfs/app/var/run/apache2 \
             /rootfs/app/var/run/nginx \
             /rootfs/app/var/cache/apache2/mod_ssl \
             /rootfs/app/var/cache/varnish/varnishd \
             /rootfs/app/var/cache/nginx/fcgi \
             /rootfs/app/src \
             /rootfs/app/tmp \
             /rootfs/app/var/tmp/client \
             /rootfs/app/var/tmp/scgi \
             /rootfs/app/var/tmp/fastcgi \
             /rootfs/app/var/tmp/uwsgi \
             /rootfs/app/var/tmp/proxy ; \
    touch /rootfs/app/var/cache/varnish/secret ;

#
# PHP-FPM / PRD
#

FROM php:${PHP_VERSION_ARG}-fpm-alpine${ALPINE_VERSION_ARG} AS fpm-prd

# renovate: datasource=repology depName=alpine_3_24/aws-cli versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
ARG AWS_CLI_VERSION_ARG=2.34.63
# renovate: datasource=repology depName=alpine_3_24/apache2 versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
ARG APACHE_VERSION_ARG=2.4.71
# renovate: datasource=repology depName=alpine_3_24/nginx versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
ARG NGINX_VERSION_ARG=1.30.8

USER root

ENV GOMAXPROCS=1
ENV PHP_EXT_INSTALL="apcu bcmath bz2 calendar exif gd gettext intl ldap mysqli opcache opentelemetry pcntl pdo_mysql pdo_pgsql pgsql redis soap sodium tidy xdebug xsl zip"
ARG APCU_VERSION_ARG REDIS_VERSION_ARG XDEBUG_VERSION_ARG OPENTELEMETRY_VERSION_ARG

COPY --from=php-ext-installer --chmod=755 --chown=root:root /usr/bin/install-php-extensions /usr/local/bin/install-php-extensions
COPY --from=gomplate --chmod=755 --chown=root:root /out/gomplate /usr/bin/gomplate

# HOME is world-writable and sticky, like the runtime directories: whatever uid
# runs the container -- an arbitrary OpenShift uid, `-u 1000`, or
# `--user $(id -u):$(id -g)` in its own gid -- has to be able to write it.
# adduser left it 2755 to uid 1001, so any other uid could not create ~/.npm,
# ~/.cache or ~/.config, and npm failed on its cache before doing anything.
# Sticky, so one uid cannot remove what another wrote; chmod keeps the setgid
# bit adduser set (3777), so what is created there keeps group 0.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    mkdir -p /home/default ; \
    echo "include=/opt/etc/php/php-fpm.d/*.conf" >> /usr/local/etc/php-fpm.conf ; \
    apk add --no-cache --virtual .base-php-rundeps aws-cli=~${AWS_CLI_VERSION_ARG} \
                                                   bash \
                                                   coreutils \
                                                   dumb-init \
                                                   gettext \
                                                   groff \
                                                   jq \
                                                   logrotate \
                                                   mailx \
                                                   mysql-client \
                                                   postgresql-client \
                                                   postgresql-libs \
                                                   ssmtp \
                                                   supervisor \
                                                   tzdata \
                                                   varnish ; \
    cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" ; \
    cp /usr/share/zoneinfo/Europe/Brussels /etc/localtime ; \
    echo "Europe/Brussels" > /etc/timezone ; \
    adduser -D -u 1001 -g default -G root -s /sbin/nologin default ; \
    chmod 1777 /home/default ;

RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    apk add --no-cache --virtual .base-php-apache-rundeps apache2=~${APACHE_VERSION_ARG} \
                                                          apache2-utils=~${APACHE_VERSION_ARG} \
                                                          apache2-proxy=~${APACHE_VERSION_ARG} \
                                                          apache2-ssl=~${APACHE_VERSION_ARG} ; \
    adduser default apache ;

RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    apk add --no-cache --virtual .base-php-nginx-rundeps nginx=~${NGINX_VERSION_ARG} \
                                                         nginx-mod-http-headers-more=~${NGINX_VERSION_ARG} \
                                                         nginx-mod-http-vts=~${NGINX_VERSION_ARG} \
                                                         nginx-debug=~${NGINX_VERSION_ARG} \
                                                         lua5.1 \
                                                         lua5.1-cjson \
                                                         lua-resty-core \
                                                         nginx-mod-devel-kit=~${NGINX_VERSION_ARG} \
                                                         nginx-mod-http-lua=~${NGINX_VERSION_ARG} \
                                                         nginx-mod-http-lua-upstream=~${NGINX_VERSION_ARG} \
                                                         nginx-mod-http-js=~${NGINX_VERSION_ARG} ; \
    adduser default nginx ;

# apcu, opentelemetry, redis and xdebug come from PECL. Named without a version,
# each build took whatever pecl.php.net offered that day, so a rebuild could
# change them silently. They are pinned (the versions live in docker-bake.hcl
# too). Coping with a PECL outage is the installer's job, not this image's.
# PHP_EXT_INSTALL stays the full list of names: the entrypoint derives the
# PHP_<EXT>_ENABLED switches from it.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    install-php-extensions $(printf '%s\n' ${PHP_EXT_INSTALL} | grep -vxE 'apcu|opentelemetry|redis|xdebug') \
                           "apcu-${APCU_VERSION_ARG}" \
                           "opentelemetry-${OPENTELEMETRY_VERSION_ARG}" \
                           "redis-${REDIS_VERSION_ARG}" \
                           "xdebug-${XDEBUG_VERSION_ARG}"

COPY --from=builder --chmod=775 --chown=1001:0 /rootfs/opt/ /opt/
COPY --from=builder --chmod=775 --chown=1001:0 /rootfs/app/ /app/
COPY --from=builder --chmod=755 --chown=root:root /rootfs/usr/local/bin/ /usr/local/bin/
# The /php-metrics script (the "monitoring" php-fpm pool): root's and read-only, outside
# the application's tree. The cli images run no php-fpm and do not get it.
COPY --from=builder --chmod=755 --chown=root:root /rootfs/usr/local/lib/base-php/ /usr/local/lib/base-php/

# The ini directives this image can be asked about, enumerated from PHP itself
# rather than written by hand -- see bin/update-ini-directives for why the list
# exists. A child image that installs an extension of its own runs the same
# script after the install.
RUN update-ini-directives

# These four are written by whatever uid the container runs as, and the group bit
# is not enough on its own. `--user $(id -u):$(id -g)` -- how a build is invoked
# so that its output belongs to the person who started it -- puts the process in
# its own gid, not in group 0, so 775 owned 1001:0 locks it out. Docker only
# falls back to gid 0 when the user is given as a bare uid.
#
# 1777 is the /tmp semantics: anyone may create, only the owner may remove. It
# stays confined to the runtime directories, which ship empty.
#
# The configuration templates are root's and not group-writable: the uid an
# OpenShift pod runs as is in group 0, so 775 owned 1001:0 let the running
# container rewrite the templates it renders, as the code under /usr/local/bin
# (755) cannot be. Nothing writes there at run time; a child image adds its
# templates with COPY, at build time.
RUN find /opt/etc /opt/sbin /app/tmp /app/var -type d -exec chmod 1777 {} + && \
    chown -R root:root /opt/config && \
    chmod -R go-w /opt/config

ENV PYTHONWARNINGS="ignore" \
    PHP_INI_SCAN_DIR="/opt/etc/php/conf.d" \
    HOME=/home/default \
    TMPDIR=/app/tmp \
    PATH=/opt/bin:/opt/sbin:/usr/local/bin:/usr/bin:$PATH

WORKDIR /app

USER 1001

ENTRYPOINT ["dumb-init","--","container-entrypoint"]

EXPOSE 9000/tcp
EXPOSE 9003/tcp
EXPOSE 9090/tcp
EXPOSE 6081/tcp 6082/tcp

HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
  CMD supervisorctl -c /opt/etc/supervisord.conf status php-fpm | \
      grep -q 'RUNNING' || exit 1

CMD ["/usr/bin/supervisord", "-c", "/opt/etc/supervisord.conf"]

#
# PHP-FPM / DEV
#

FROM fpm-prd AS fpm-dev

# renovate: datasource=github-releases depName=composer/composer versioning=semver
ARG COMPOSER_VERSION_ARG=2.11.3
ARG NODE_VERSION_ARG=22

ENV PHP_XDEBUG_ENABLED="true" \
    XDEBUG_MODE=develop

LABEL be.smals.webtech.base.node-version="${NODE_VERSION_ARG}" \
      be.smals.webtech.base.composer-version="${COMPOSER_VERSION_ARG}"

USER root

# Copy only the Node.js runtime, never the node image's /usr/lib. Copying that
# whole tree replaced this image's system libraries (libcrypto3, libssl3, ...)
# with the node image's older copies while apk still recorded the newer
# versions -- a silent downgrade, invisible to scanners that read the apk
# database. libstdc++/libgcc (node's only non-musl runtime deps) are installed
# through apk below, and the npm/npx/corepack/yarn symlinks are recreated. yarn
# is relocated under /usr/local/lib so nothing is written to /opt.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=node /usr/local/include/node /usr/local/include/node
COPY --from=node /opt/yarn-v*/ /usr/local/lib/yarn/

# set -e: these commands are chained with `;`, so without it a failed Composer
# install or apk add was masked by whatever ran last, and the build succeeded
# with an image missing what the dev variant exists for.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    install-php-extensions @composer-${COMPOSER_VERSION_ARG} ; \
    apk add --no-cache --virtual .base-php-dev-rundeps git patch libstdc++ libgcc ; \
    ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm ; \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx ; \
    ln -sf ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack ; \
    ln -sf ../lib/yarn/bin/yarn /usr/local/bin/yarn ; \
    ln -sf ../lib/yarn/bin/yarnpkg /usr/local/bin/yarnpkg ; \
    cp "$PHP_INI_DIR/php.ini-development" "$PHP_INI_DIR/php.ini" ; \
    mkdir -p /home/default/.composer ; \
    chown 1001:0 /home/default/.composer ; \
    chmod -R ugo+rw /home/default/.composer ; \
    rm -rf /var/cache/apk/* ; \
    node --version && npm --version && npx --version && yarn --version

USER 1001

#
# APACHE / PRD
#

FROM fpm-prd AS apache-prd

ENV APACHE_ENABLED=true

COPY --chmod=755 --chown=1001:0 src/ /var/www/html/

HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
        CMD [ $(supervisorctl -c /opt/etc/supervisord.conf status php-fpm apache | grep -c 'RUNNING') -eq 2 ] || exit 1

#
# APACHE / DEV
#

FROM fpm-dev AS apache-dev

ENV APACHE_ENABLED=true

COPY --chmod=755 --chown=1001:0 src/ /var/www/html/

HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
        CMD [ $(supervisorctl -c /opt/etc/supervisord.conf status php-fpm apache | grep -c 'RUNNING') -eq 2 ] || exit 1

#
# NGINX / PRD
#

FROM fpm-prd AS nginx-prd

ENV NGINX_ENABLED=true

COPY --chmod=755 --chown=1001:0 src/ /var/www/html/

HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
        CMD [ $(supervisorctl -c /opt/etc/supervisord.conf status php-fpm nginx | grep -c 'RUNNING') -eq 2 ] || exit 1

#
# NGINX / DEV
#

FROM fpm-dev AS nginx-dev

ENV NGINX_ENABLED=true

COPY --chmod=755 --chown=1001:0 src/ /var/www/html/

HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
        CMD [ $(supervisorctl -c /opt/etc/supervisord.conf status php-fpm nginx | grep -c 'RUNNING') -eq 2 ] || exit 1

#
# PHP-CLI / PRD
#

FROM php:${PHP_VERSION_ARG}-cli-alpine${ALPINE_VERSION_ARG} AS cli-prd

# renovate: datasource=repology depName=alpine_3_24/aws-cli versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
ARG AWS_CLI_VERSION_ARG=2.34.63

USER root

ENV GOMAXPROCS=1
ENV PHP_EXT_INSTALL="apcu bcmath bz2 calendar exif gd gettext intl ldap mysqli opcache opentelemetry pcntl pdo_mysql pdo_pgsql pgsql redis soap sodium tidy xdebug xsl zip"
ARG APCU_VERSION_ARG REDIS_VERSION_ARG XDEBUG_VERSION_ARG OPENTELEMETRY_VERSION_ARG

COPY --from=php-ext-installer --chmod=755 --chown=root:root /usr/bin/install-php-extensions /usr/local/bin/install-php-extensions
COPY --from=gomplate --chmod=755 --chown=root:root /out/gomplate /usr/bin/gomplate

# Copy only the Node.js runtime, never the node image's /usr/lib. Copying that
# whole tree replaced this image's system libraries (libcrypto3, libssl3, ...)
# with the node image's older copies while apk still recorded the newer
# versions -- a silent downgrade, invisible to scanners that read the apk
# database. libstdc++/libgcc (node's only non-musl runtime deps) are installed
# through apk below, and the npm/npx/corepack/yarn symlinks are recreated. yarn
# is relocated under /usr/local/lib so nothing is written to /opt.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=node /usr/local/include/node /usr/local/include/node
COPY --from=node /opt/yarn-v*/ /usr/local/lib/yarn/

# HOME is world-writable and sticky: see fpm-prd.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    mkdir -p /home/default ; \
    apk add --no-cache --virtual .base-php-rundeps aws-cli=~${AWS_CLI_VERSION_ARG} \
                                                   bash \
                                                   coreutils \
                                                   dumb-init \
                                                   gettext \
                                                   groff \
                                                   jq \
                                                   libgcc \
                                                   libstdc++ \
                                                   mailx \
                                                   mysql-client \
                                                   postgresql-client \
                                                   postgresql-libs \
                                                   ssmtp \
                                                   tzdata ; \
    ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm ; \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx ; \
    ln -sf ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack ; \
    ln -sf ../lib/yarn/bin/yarn /usr/local/bin/yarn ; \
    ln -sf ../lib/yarn/bin/yarnpkg /usr/local/bin/yarnpkg ; \
    node --version ; npm --version ; npx --version ; yarn --version ; \
    cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" ; \
    cp /usr/share/zoneinfo/Europe/Brussels /etc/localtime ; \
    echo "Europe/Brussels" > /etc/timezone ; \
    adduser -D -u 1001 -g default -G root -s /sbin/nologin default ; \
    chmod 1777 /home/default ; \
    rm -rf /var/cache/apk/*

# Same as fpm-prd: the PECL extensions pinned.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    install-php-extensions $(printf '%s\n' ${PHP_EXT_INSTALL} | grep -vxE 'apcu|opentelemetry|redis|xdebug') \
                           "apcu-${APCU_VERSION_ARG}" \
                           "opentelemetry-${OPENTELEMETRY_VERSION_ARG}" \
                           "redis-${REDIS_VERSION_ARG}" \
                           "xdebug-${XDEBUG_VERSION_ARG}"

COPY --from=builder --chmod=775 --chown=1001:0 /rootfs/opt/ /opt/
COPY --from=builder --chmod=775 --chown=1001:0 /rootfs/app/ /app/
COPY --from=builder --chmod=755 --chown=root:root /rootfs/usr/local/bin/ /usr/local/bin/

# The ini directives this image can be asked about, enumerated from PHP itself
# rather than written by hand -- see bin/update-ini-directives for why the list
# exists. A child image that installs an extension of its own runs the same
# script after the install.
RUN update-ini-directives

# These four are written by whatever uid the container runs as, and the group bit
# is not enough on its own. `--user $(id -u):$(id -g)` -- how a build is invoked
# so that its output belongs to the person who started it -- puts the process in
# its own gid, not in group 0, so 775 owned 1001:0 locks it out. Docker only
# falls back to gid 0 when the user is given as a bare uid.
#
# 1777 is the /tmp semantics: anyone may create, only the owner may remove. It
# stays confined to the runtime directories, which ship empty.
#
# The configuration templates are root's and not group-writable: the uid an
# OpenShift pod runs as is in group 0, so 775 owned 1001:0 let the running
# container rewrite the templates it renders, as the code under /usr/local/bin
# (755) cannot be. Nothing writes there at run time; a child image adds its
# templates with COPY, at build time.
RUN find /opt/etc /opt/sbin /app/tmp /app/var -type d -exec chmod 1777 {} + && \
    chown -R root:root /opt/config && \
    chmod -R go-w /opt/config

ENV PYTHONWARNINGS="ignore" \
    PHP_INI_SCAN_DIR="/opt/etc/php/conf.d" \
    HOME=/home/default \
    TMPDIR=/app/tmp \
    PATH=/opt/bin:/opt/sbin:/usr/local/bin:/usr/bin:$PATH

USER 1001

ENTRYPOINT ["dumb-init","--","container-entrypoint-cli"]

#
# PHP-CLI / DEV
#

FROM cli-prd AS cli-dev

# renovate: datasource=github-releases depName=composer/composer versioning=semver
ARG COMPOSER_VERSION_ARG=2.11.3

LABEL be.smals.webtech.base.composer-version="${COMPOSER_VERSION_ARG}"

ENV PHP_XDEBUG_ENABLED="true" \
    XDEBUG_MODE=develop

USER root

# set -e: these commands are chained with `;`, so without it a failed Composer
# install or apk add was masked by whatever ran last, and the build succeeded
# with an image missing what the dev variant exists for.
RUN --mount=type=bind,from=ca-bundle,source=/ca-bundle.pem,target=/etc/ssl/certs/ca-certificates.crt \
    set -eux ; \
    install-php-extensions @composer-${COMPOSER_VERSION_ARG} ; \
    apk add --no-cache --virtual .base-php-dev-rundeps zsh ripgrep git patch make g++ github-cli ; \
    cp "$PHP_INI_DIR/php.ini-development" "$PHP_INI_DIR/php.ini" ; \
    mkdir -p /home/default/.composer ; \
    chown 1001:0 /home/default/.composer ; \
    chmod -R ugo+rw /home/default/.composer ; \
    rm -rf /var/cache/apk/*

USER 1001

EXPOSE 9003/tcp
