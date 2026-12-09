group "default" {
  targets = ["fpm-prd","nginx-prd","apache-prd","cli-prd","fpm-dev","nginx-dev","apache-dev","cli-dev"]
}

variable "ENABLE_ATTESTATIONS" {
  default = "true"
}

variable "VARIANTS" {
  default = ["fpm", "nginx", "apache", "cli"]
}

# renovate: datasource=docker depName=alpine versioning=docker
variable "ALPINE_VERSION" {
  default = "3.24"
}

# renovate: datasource=docker depName=php versioning=semver extractVersion=^(?<version>\d+\.\d+\.\d+)-fpm-alpine3\.24$
variable "PHP_VERSION" {
  default = "8.4.28"
}

# renovate: datasource=docker depName=mlocati/php-extension-installer versioning=semver
variable "PHP_EXT_INSTALLER_VERSION" {
  default = "2.13.4"
}

# renovate: datasource=repology depName=alpine_3_24/apache2 versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
variable "APACHE_VERSION" {
  default = "2.4.71"
}

# renovate: datasource=repology depName=alpine_3_24/nginx versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
variable "NGINX_VERSION" {
  default = "1.30.8"
}

variable "NODE_VERSION" {
  default = "22"
}

# renovate: datasource=github-releases depName=composer/composer versioning=semver
variable "COMPOSER_VERSION" {
  default = "2.11.4"
}

# renovate: datasource=repology depName=alpine_3_24/aws-cli versioning=loose extractVersion=^(?<version>.+?)(-r\d+)?$
variable "AWS_CLI_VERSION" {
  default = "2.34.63"
}

# renovate: datasource=custom.pecl depName=apcu
variable "APCU_VERSION" {
  default = "5.1.28"
}

# renovate: datasource=custom.pecl depName=redis
variable "REDIS_VERSION" {
  default = "6.3.0"
}

# renovate: datasource=custom.pecl depName=xdebug
variable "XDEBUG_VERSION" {
  default = "3.5.3"
}

# renovate: datasource=custom.pecl depName=opentelemetry
variable "OPENTELEMETRY_VERSION" {
  default = "1.5.0"
}

# renovate: datasource=github-releases depName=hairyhenderson/gomplate versioning=semver extractVersion=^v(?<version>.+)$
variable "GOMPLATE_VERSION" {
  default = "5.3.1"
}

variable "DOCKER_IMAGE_NAME" {
  default = "smalswebtech/base-php"
}

variable "DOCKER_IMAGE_VERSION" {
  default = "snapshot"
}

# Whether this branch builds the highest PHP line (main today, 8.5). Only that line
# publishes the major tag (`8-<variant>`) and the unversioned one (`<variant>`):
# both builds used to push them, so whichever line was tagged last owned them, and
# `8-nginx` ended up on 8.4 after a retag of 8.4.27. Set to false on every older
# version branch -- and on the old line's branch when a new minor moves to main.
variable "DOCKER_IMAGE_LATEST" {
  default = false
}

# A stable release: x.y.z from a git tag or a dispatch, no prerelease, no snapshot.
# The unversioned tag follows releases only. It used to come from every build,
# so a push to main moved `<variant>` to an untagged snapshot, and a prerelease
# (8.5.13-rc1) would have moved it too.
variable "STABLE_RELEASE" {
  default = length(regexall("^v?[0-9]+\\.[0-9]+\\.[0-9]+$", DOCKER_IMAGE_VERSION)) > 0
}

variable "GIT_HASH" {}

variable "HTTP_PROXY" {
  default = ""
}

variable "HTTPS_PROXY" {
  default = ""
}

variable "NO_PROXY" {
  default = ""
}

variable "http_proxy" {
  default = HTTP_PROXY
}

variable "https_proxy" {
  default = HTTPS_PROXY
}

variable "no_proxy" {
  default = NO_PROXY
}

variable "CUSTOM_CA_BUNDLE" {
  default = ""
}

# Checksum of the custom CA, read from the environment (the Makefile computes it).
# It busts the ca-bundle stage cache when the CA changes -- a secret mount alone
# does not, so a stale bundle without the CA would otherwise be reused.
variable "CA_BUNDLE_SHA" {
  default = ""
}

target "_ca" {
  secret = CUSTOM_CA_BUNDLE != "" ? ["id=ca_bundle,src=${CUSTOM_CA_BUNDLE}"] : []
  args = {
    CA_BUNDLE_SHA = CA_BUNDLE_SHA != "" ? CA_BUNDLE_SHA : null
  }
}

function "tag" {
  params = [version, tgt, variant, githash]
  result = [
    # remove latest- prefix while "latest" version must be just $variant-$target tag
    version == "" ? "" : "${DOCKER_IMAGE_NAME}:${trimprefix("${version}-${variant}${tgt == "dev" ? "-dev" : ""}${githash == "" ? "" : "-${githash}"}", "latest-")}",
  ]
}

# cleanTag ensures that the tag is a valid Docker tag
# see https://github.com/distribution/distribution/blob/v2.8.2/reference/regexp.go#L37
function "clean_tag" {
  params = [tag]
  result = substr(regex_replace(regex_replace(tag, "[^\\w.-]", "-"), "^([^\\w])", "r$0"), 0, 127)
}

# semver adds semver-compliant tag if a semver version number is passed, or returns the revision itself
# see https://semver.org/#is-there-a-suggested-regular-expression-regex-to-check-a-semver-string
function "semver" {
  params = [rev]
  result = __semver(_semver(regexall("^v?(?P<major>0|[1-9]\\d*)\\.(?P<minor>0|[1-9]\\d*)\\.(?P<patch>0|[1-9]\\d*)(?:-(?P<prerelease>(?:0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\\.(?:0|[1-9]\\d*|\\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\\+(?P<buildmetadata>[0-9a-zA-Z-]+(?:\\.[0-9a-zA-Z-]+)*))?$", rev)))
}

function "_semver" {
    params = [matches]
    result = length(matches) == 0 ? {} : matches[0]
}

function "__semver" {
    params = [v]
    # The major tag only from the highest line (see DOCKER_IMAGE_LATEST).
    result = v == {} ? [clean_tag(DOCKER_IMAGE_VERSION)] : v.prerelease == null ? concat(DOCKER_IMAGE_LATEST ? [v.major] : [], ["${v.major}.${v.minor}", "${v.major}.${v.minor}.${v.patch}"]) : ["${v.major}.${v.minor}.${v.patch}-${v.prerelease}"]
}

target "_proxy" {
  args = {
    HTTP_PROXY  = HTTP_PROXY  != "" ? HTTP_PROXY  : null
    HTTPS_PROXY = HTTPS_PROXY != "" ? HTTPS_PROXY : null
    NO_PROXY    = NO_PROXY    != "" ? NO_PROXY    : null
    http_proxy  = http_proxy  != "" ? http_proxy  : null
    https_proxy = https_proxy != "" ? https_proxy : null
    no_proxy    = no_proxy    != "" ? no_proxy    : null
  }
}

target "default" {
  inherits = ["_proxy", "_ca"]

  name = "${variant}-${tgt}"

  matrix = {
    tgt = ["prd","dev"]
    variant = ["cli", "fpm", "nginx", "apache"]
  }

  context    = "."
  dockerfile = "Dockerfile"
  target     = "${variant}-${tgt}"

  platforms  = [
    "linux/amd64",
    "linux/arm64"
  ]

  args = {
    ALPINE_VERSION_ARG = ALPINE_VERSION
    PHP_VERSION_ARG = DOCKER_IMAGE_VERSION == "snapshot" ? PHP_VERSION : DOCKER_IMAGE_VERSION
    PHP_EXT_INSTALLER_VERSION_ARG = PHP_EXT_INSTALLER_VERSION
    NODE_VERSION_ARG = NODE_VERSION
    COMPOSER_VERSION_ARG = COMPOSER_VERSION
    AWS_CLI_VERSION_ARG = AWS_CLI_VERSION
    APACHE_VERSION_ARG = APACHE_VERSION
    NGINX_VERSION_ARG = NGINX_VERSION
    GOMPLATE_VERSION_ARG = GOMPLATE_VERSION
    APCU_VERSION_ARG = APCU_VERSION
    REDIS_VERSION_ARG = REDIS_VERSION
    XDEBUG_VERSION_ARG = XDEBUG_VERSION
    OPENTELEMETRY_VERSION_ARG = OPENTELEMETRY_VERSION
  }

  labels = {
    "be.smals.webtech.base.build-date"     = "${timestamp()}"
    "be.smals.webtech.base.name"           = "Base PHP 8.4.x Docker Image"
    "be.smals.webtech.base.description"    = "Docker base image is the basic image on which you add layers (which are basically filesystem changes) and create a final image containing your App."
    "be.smals.webtech.base.url"            = "https://www.smals.be"
    "be.smals.webtech.base.vcs-ref"        = GIT_HASH
    "be.smals.webtech.base.vcs-url"        = "https://github.com/Smals-Webtech/base-php"
    "be.smals.webtech.base.vendor"         = "sebastian.molle@smals.be"
    "be.smals.webtech.base.version"        = DOCKER_IMAGE_VERSION == "snapshot" ? PHP_VERSION : DOCKER_IMAGE_VERSION
    "be.smals.webtech.base.release"        = GIT_HASH
    "be.smals.webtech.base.environment"    = tgt
    "be.smals.webtech.base.variant"        = variant
    "be.smals.webtech.base.schema-version" = "1.0"
    # The OCI annotation keys, which registries, scanners and Renovate read to
    # link an image back to its repository and its exact commit.
    "org.opencontainers.image.created"     = "${timestamp()}"
    "org.opencontainers.image.title"       = "Base PHP 8.4.x Docker Image"
    "org.opencontainers.image.description" = "Docker base image is the basic image on which you add layers (which are basically filesystem changes) and create a final image containing your App."
    "org.opencontainers.image.url"         = "https://www.smals.be"
    "org.opencontainers.image.source"      = "https://github.com/Smals-Webtech/base-php"
    "org.opencontainers.image.revision"    = GIT_HASH
    "org.opencontainers.image.version"     = DOCKER_IMAGE_VERSION == "snapshot" ? PHP_VERSION : DOCKER_IMAGE_VERSION
    "org.opencontainers.image.vendor"      = "Smals"
    "org.opencontainers.image.licenses"    = "LGPL-3.0-or-later"
  }

  tags = distinct(flatten([
      DOCKER_IMAGE_LATEST && STABLE_RELEASE ? tag("latest", tgt, variant, "") : [],
      GIT_HASH != "" && DOCKER_IMAGE_VERSION != "snapshot" ? tag("${DOCKER_IMAGE_VERSION}", tgt, variant, "${substr(GIT_HASH, 0, 7)}") : [],     
      DOCKER_IMAGE_VERSION == "snapshot"
        ? [tag("snapshot", tgt, variant, "")]
        : [for v in semver(DOCKER_IMAGE_VERSION) : tag(v, tgt, variant, "")]
    ])
  )

  attest = ENABLE_ATTESTATIONS == "true" ? [
    {
      type = "provenance"
      mode = "max"
    },
    {
      type = "sbom"
    }
  ] : []

}
