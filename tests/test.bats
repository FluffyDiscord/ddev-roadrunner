#!/usr/bin/env bats

# Bats is a testing framework for Bash: https://bats-core.readthedocs.io/en/stable/
# Local run (install bats-core, bats-assert, bats-file, bats-support first):
#   bats ./tests/test.bats
#   bats ./tests/test.bats --filter-tags infra        # just the fast infra smoke test
#   bats ./tests/test.bats --print-output-on-failure --show-output-of-passing-tests --verbose-run

setup() {
  set -eu -o pipefail

  # Update this to your add-on's GitHub repository:
  export GITHUB_REPO=fluffydiscord/ddev-roadrunner

  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  export PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p ~/tmp
  export TESTDIR=$(mktemp -d ~/tmp/${PROJNAME}.XXXXXX)
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"
}

teardown() {
  set -eu -o pipefail
  cd "${TESTDIR}" 2>/dev/null || true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${HOME}/tmp/${PROJNAME}" >> "${GITHUB_ENV}"
  else
    [ "${TESTDIR}" != "" ] && rm -rf "${TESTDIR}"
  fi
}

# Starts a project whose raw PSR-7 worker (tests/testdata/<worker>) only RoadRunner can serve.
# Usage: setup_psr7_project <worker> <http.pool setting> [extra ddev config flags...]
setup_psr7_project() {
  local worker="$1"
  local pool_setting="$2"
  shift 2

  mkdir -p public
  run ddev config --project-name="${PROJNAME}" --docroot=public --php-version=8.5 "$@"
  assert_success
  run ddev start -y
  assert_success
  run ddev composer init --no-interaction --name=test/psr7
  assert_success
  run ddev composer require spiral/roadrunner-http nyholm/psr7
  assert_success
  cp "${DIR}/tests/testdata/${worker}" public/index.php

  # RoadRunner reads the project's OWN .rr.yaml (the add-on does not ship one). A raw PSR-7
  # worker needs FastCGI mode (http.fcgi) so DDEV's nginx can front it. Without this file
  # `rr serve` cannot start and nginx would fall back to php-fpm executing the worker as a
  # web script, which fatals on the goridge STDIN relay (CLI-only constant).
  cat > .rr.yaml <<YAML
version: "3"
server:
  command: "php public/index.php"
http:
  fcgi:
    address: tcp://0.0.0.0:9000
  pool:
    ${pool_setting}
rpc:
  listen: tcp://127.0.0.1:6001
YAML
}

# Adds the README's second pool (FastCGI 9001, RPC 6002). Each pool echoes its RR_POOL as "pool=".
add_second_pool() {
  run ddev dotenv set .ddev/.env.web --rr-pool=main
  assert_success
  cat > .ddev/config.e2e-pool.yaml <<'YAML'
web_extra_daemons:
    - name: roadrunner-e2e
      command: >-
          bash -c 'RR_POOL=e2e exec /usr/local/bin/rr serve -w /var/www/html
          -c ${RR_CONFIG_FILE:-.rr.yaml}
          -o http.fcgi.address=tcp://127.0.0.1:9001
          -o rpc.listen=tcp://127.0.0.1:6002'
      directory: /var/www/html
hooks:
    pre-import-db:
        - exec: supervisorctl stop webextradaemons:roadrunner-e2e
    post-import-db:
        - exec: supervisorctl start webextradaemons:roadrunner-e2e
YAML
}

# bats test_tags=symfony
@test "PRIMARY: Symfony app served by RoadRunner via the bundle" {
  set -eu -o pipefail

  run ddev config --project-name="${PROJNAME}" --project-type=symfony --docroot=public --php-version=8.5
  assert_success
  run ddev start -y
  assert_success

  run ddev composer create-project "symfony/skeleton:^7.4"
  assert_success
  run ddev composer require fluffydiscord/roadrunner-symfony-bundle
  assert_success

  # Swap the kernel trait (the one app change that must be made by hand in real use).
  sed -i.orig \
    -e 's|use Symfony\\Bundle\\FrameworkBundle\\Kernel\\MicroKernelTrait;|use FluffyDiscord\\RoadRunnerBundle\\Kernel\\RoadRunnerMicroKernelTrait;|' \
    -e 's|use MicroKernelTrait;|use RoadRunnerMicroKernelTrait;|' \
    src/Kernel.php
  echo 'RR_RPC=tcp://127.0.0.1:6001' >> .env

  # Simulate what the bundle's Flex contrib recipe does (composer ignores contrib recipes
  # non-interactively): register the bundle AND provide the project's own .rr.yaml. The add-on
  # does NOT copy .rr.yaml — it uses the project's bind-mounted file.
  cp "${DIR}/tests/testdata/bundles.php" config/bundles.php
  cp "${DIR}/example.rr.yaml" .rr.yaml

  mkdir -p src/Controller
  cp "${DIR}/tests/testdata/PingController.php" src/Controller/PingController.php
  cp "${DIR}/tests/testdata/routes.yaml" config/routes.yaml

  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "roadrunner-symfony-ok pid="

  run curl -sfI http://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "HTTP/1.1 200"

  # nginx (still nginx-fpm) forwards PHP to RoadRunner's FastCGI listener, not the php-fpm socket.
  run ddev exec --raw grep -m1 -F 'set $roadrunner_fastcgi 127.0.0.1:9000;' /etc/nginx/sites-enabled/nginx-site.conf
  assert_success

  # The RoadRunner FastCGI backend daemon is running.
  run ddev exec supervisorctl status
  assert_output --regexp 'webextradaemons:roadrunner[[:space:]]+RUNNING'

  # Asserts the pinned version, not merely that a binary runs — otherwise a stale
  # or silently re-pointed tag passes. Bump alongside web-build/Dockerfile.roadrunner.
  run ddev exec /usr/local/bin/rr --version
  assert_success
  assert_output --partial "3.5.0"
}

# bats test_tags=infra
@test "INFRA: raw PSR-7 worker served by RoadRunner; static assets served" {
  set -eu -o pipefail

  # The project's .rr.yaml is what makes this test prove RoadRunner (not php-fpm) is serving.
  setup_psr7_project psr7-index.php 'debug: true'
  cp "${DIR}/tests/testdata/public-asset.txt" public/public-asset.txt

  run ddev add-on get "${DIR}"
  assert_success
  # The add-on installs a markerless nginx override that repoints PHP at RoadRunner.
  assert_file_exist .ddev/nginx_full/nginx-site.conf
  run ddev restart -y
  assert_success

  # nginx must forward PHP to RoadRunner (:9000), not the php-fpm socket.
  run ddev exec --raw grep -m1 -F 'set $roadrunner_fastcgi 127.0.0.1:9000;' /etc/nginx/sites-enabled/nginx-site.conf
  assert_success

  # A raw PSR-7 worker can ONLY be served by RoadRunner — php-fpm would fatal on the STDIN
  # relay. So this 200 is proof RoadRunner is serving via FastCGI.
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "RoadRunner OK pid="

  run curl -sf https://${PROJNAME}.ddev.site/public-asset.txt
  assert_success
  assert_output --partial "static-ok"

  run ddev rr reset
  assert_success
}

# bats test_tags=removal
@test "REMOVAL: removing the add-on cleans its own files and leaves the project's .rr.yaml intact" {
  set -eu -o pipefail

  mkdir -p public
  cp "${DIR}/example.rr.yaml" .rr.yaml          # the user's own config (not the add-on's)
  run ddev config --project-name="${PROJNAME}" --docroot=public --php-version=8.5
  assert_success
  run ddev start -y
  assert_success

  run ddev add-on get "${DIR}"
  assert_success
  assert_file_exist .ddev/config.roadrunner.yaml
  assert_file_exist .ddev/nginx_full/nginx-site.conf   # the markerless nginx override

  run ddev add-on remove roadrunner
  assert_success
  assert_file_not_exist .ddev/config.roadrunner.yaml      # add-on's #ddev-generated files are removed
  assert_file_not_exist .ddev/nginx_full/nginx-site.conf  # removal_actions delete the markerless override
  assert_file_exist .rr.yaml                              # the project's .rr.yaml is untouched

  run ddev restart -y
  assert_success
}

# bats test_tags=php-gate
@test "PHP-GATE: install is rejected on unsupported PHP" {
  set -eu -o pipefail

  run ddev config --project-name="${PROJNAME}" --docroot=public --php-version=8.0
  assert_success

  run ddev add-on get "${DIR}"
  assert_failure
  assert_output --partial "8.1"
}

# bats test_tags=php-gate
@test "GATES: install is rejected on other project types and on a user-owned nginx override" {
  set -eu -o pipefail

  run ddev config --project-name="${PROJNAME}" --project-type=laravel --docroot=public --php-version=8.5
  assert_success
  run ddev add-on get "${DIR}"
  assert_failure
  assert_output --partial "'laravel'"

  run ddev config --project-type=php
  assert_success
  mkdir -p .ddev/nginx_full
  printf 'server {\n    listen 80 default_server;\n}\n' > .ddev/nginx_full/nginx-site.conf
  run ddev add-on get "${DIR}"
  assert_failure
  assert_output --partial "is yours"
  run grep -c 'fastcgi_pass' .ddev/nginx_full/nginx-site.conf
  assert_output "0"
}

# bats test_tags=reinstall
@test "REINSTALL: a second add-on get replaces the managed nginx override and keeps a backup" {
  set -eu -o pipefail

  setup_psr7_project psr7-index.php 'debug: true'

  run ddev add-on get "${DIR}"
  assert_success
  echo '# stale-version-marker' >> .ddev/nginx_full/nginx-site.conf

  run ddev add-on get "${DIR}"
  assert_success
  assert_output --partial "Replaced the previous nginx override"
  run grep -c 'stale-version-marker' .ddev/nginx_full/nginx-site.conf
  assert_output "0"
  run grep -c 'stale-version-marker' .ddev/nginx-site.conf.ddev-roadrunner-backup
  assert_output "1"

  run ddev restart -y
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "RoadRunner OK pid="
}

# bats test_tags=upgrade
@test "UPGRADE: add-on get over a v1.1.0 install replaces its nginx override and keeps routing to 9000" {
  set -eu -o pipefail

  setup_psr7_project psr7-index.php 'debug: true'
  run ddev dotenv set .ddev/.env.web --rr-pool=main
  assert_success

  # Linux hosts only: v1.1.0's post-install runs GNU `sed -i`, which BSD sed (macOS) rejects.
  run ddev add-on get "${GITHUB_REPO}" --version v1.1.0
  assert_success
  run ddev restart -y
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=main"

  run ddev add-on get "${DIR}"
  assert_success
  assert_output --partial "Replaced the previous nginx override"
  run grep -c -F 'fastcgi_pass 127.0.0.1:9000;' .ddev/nginx-site.conf.ddev-roadrunner-backup
  assert_output "1"
  run grep -c -F 'fastcgi_pass $roadrunner_fastcgi;' .ddev/nginx_full/nginx-site.conf
  assert_output "1"

  run ddev restart -y
  assert_success
  run ddev exec --raw grep -m1 -F 'set $roadrunner_fastcgi 127.0.0.1:9000;' /etc/nginx/sites-enabled/nginx-site.conf
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=main"
  run ddev exec /usr/local/bin/rr --version
  assert_success
  assert_output --partial "3.5.0"
}

# bats test_tags=routing
@test "ROUTING-DEFAULT: without a project snippet every PHP request goes to the pool on 9000" {
  set -eu -o pipefail

  setup_psr7_project psr7-index.php 'debug: true'
  add_second_pool

  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  run ddev exec supervisorctl status
  assert_output --regexp 'webextradaemons:roadrunner[[:space:]]+RUNNING'
  assert_output --regexp 'webextradaemons:roadrunner-e2e[[:space:]]+RUNNING'
  run ddev exec --raw grep -m1 -F 'set $roadrunner_fastcgi 127.0.0.1:9000;' /etc/nginx/sites-enabled/nginx-site.conf
  assert_success

  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=main"
  # A header alone routes nowhere: only a project snippet changes $roadrunner_fastcgi.
  run curl -sf -H 'X-E2E: 1' https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=main"
}

# bats test_tags=routing
@test "ROUTING-SNIPPET: a .ddev/nginx snippet sends requests with a header to the second pool on 9001" {
  set -eu -o pipefail

  setup_psr7_project psr7-index.php 'debug: true'
  add_second_pool
  mkdir -p .ddev/nginx
  cat > .ddev/nginx/roadrunner-e2e.conf <<'NGINX'
if ($http_x_e2e = 1) {
    set $roadrunner_fastcgi 127.0.0.1:9001;
}
NGINX

  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  # The snippet's server-level set runs after the add-on's default, so it wins.
  run curl -sf -H 'X-E2E: 1' https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=e2e"
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "pool=main"
}

# bats test_tags=import-db
@test "IMPORT-DB: ddev import-db works while RoadRunner workers hold Postgres connections" {
  set -eu -o pipefail

  setup_psr7_project psr7-db-index.php 'num_workers: 2' --database=postgres:17

  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "imported=0"

  echo 'CREATE TABLE imported (id int);' > dump.sql
  run ddev import-db --file=dump.sql
  assert_success
  run ddev exec supervisorctl status
  assert_output --regexp 'webextradaemons:roadrunner[[:space:]]+RUNNING'
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "imported=1"
}

# bats test_tags=xdebug
@test "XDEBUG: ddev xdebug on/off reaches a persistent RoadRunner worker without a manual reset" {
  set -eu -o pipefail

  setup_psr7_project psr7-index.php 'num_workers: 1'

  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  first="$(curl -sf https://${PROJNAME}.ddev.site)"
  second="$(curl -sf https://${PROJNAME}.ddev.site)"
  assert_equal "${second}" "${first}"
  assert_regex "${first}" 'xdebug=no$'

  run ddev xdebug on
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "xdebug=yes"

  run ddev xdebug off
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "xdebug=no"
}

# bats test_tags=config
@test "CONFIG: non-default docroot + RR_CONFIG_FILE knobs are honored" {
  set -eu -o pipefail

  # Non-default docroot (web) and a non-default RoadRunner config filename.
  mkdir -p web
  run ddev config --project-name="${PROJNAME}" --docroot=web --php-version=8.5
  assert_success
  # The config-file knob: RoadRunner should load .rr.fcgi.yaml, NOT .rr.yaml.
  run ddev dotenv set .ddev/.env.web --rr-config-file=.rr.fcgi.yaml
  assert_success
  run ddev start -y
  assert_success

  run ddev composer init --no-interaction --name=test/config
  assert_success
  run ddev composer require spiral/roadrunner-http nyholm/psr7
  assert_success
  cp "${DIR}/tests/testdata/psr7-index.php" web/index.php

  # Custom-named config (deliberately NOT .rr.yaml) referencing the web/ docroot.
  cat > .rr.fcgi.yaml <<'YAML'
version: "3"
server:
  command: "php web/index.php"
http:
  fcgi:
    address: tcp://0.0.0.0:9000
  pool:
    debug: true
rpc:
  listen: tcp://127.0.0.1:6001
YAML

  run ddev add-on get "${DIR}"
  assert_success
  # docroot knob: post_install set the override root to the project docroot (web).
  run grep -q 'root /var/www/html/web;' .ddev/nginx_full/nginx-site.conf
  assert_success
  run ddev restart -y
  assert_success

  # No .rr.yaml exists, so a 200 proves RoadRunner loaded .rr.fcgi.yaml via RR_CONFIG_FILE.
  assert_file_not_exist .rr.yaml
  run ddev exec --raw grep -m1 -F 'set $roadrunner_fastcgi 127.0.0.1:9000;' /etc/nginx/sites-enabled/nginx-site.conf
  assert_success
  run curl -sf https://${PROJNAME}.ddev.site
  assert_success
  assert_output --partial "RoadRunner OK pid="
  # `ddev rr` reads the same config file as the daemon.
  run ddev rr reset
  assert_success
}
