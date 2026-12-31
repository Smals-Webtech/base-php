# A child image as docs/child-images.md describes one, built on the image under test
# by tests.web.bats: what limesurvey, adminer or elasticms do, in small. It uses only
# what that page documents, so a test that breaks here is a child image that breaks.
#
# checkov:skip=CKV_DOCKER_7: the image under test is a build argument
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

USER root

# dba: an extension the image does not ship, with an ini directive of its own.
ENV PHP_EXT_INSTALL_CUSTOM="dba"
RUN install-php-extensions ${PHP_EXT_INSTALL_CUSTOM} \
 && update-ini-directives

# The version of the application, for /php-metrics.
RUN php -r 'echo json_encode(["name" => "child", "version" => "1.2.3"]);' >/usr/local/lib/base-php/app-info.json

COPY --chown=root:0 rootfs/ /

USER 1001

# Its own site answers, rather than the processes run.
HEALTHCHECK --start-period=5s --interval=10s --timeout=2s --retries=3 \
        CMD curl --silent --fail --output /dev/null --header "Host: child.test" http://127.0.0.1:9000/ || exit 1
