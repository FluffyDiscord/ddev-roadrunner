[![add-on registry](https://img.shields.io/badge/DDEV-Add--on_Registry-blue)](https://addons.ddev.com)
[![tests](https://github.com/fluffydiscord/ddev-roadrunner/actions/workflows/tests.yml/badge.svg?branch=master)](https://github.com/fluffydiscord/ddev-roadrunner/actions/workflows/tests.yml?query=branch%3Amaster)
[![last commit](https://img.shields.io/github/last-commit/fluffydiscord/ddev-roadrunner)](https://github.com/fluffydiscord/ddev-roadrunner/commits)
[![release](https://img.shields.io/github/v/release/fluffydiscord/ddev-roadrunner)](https://github.com/fluffydiscord/ddev-roadrunner/releases/latest)

# DDEV RoadRunner

> [!NOTE]
> This add-on was created with the assistance of AI. It has been verified end-to-end against real DDEV + Docker, but review it before relying on it in your environment.

Run your **Symfony** app on [RoadRunner](https://roadrunner.dev/) in [DDEV](https://ddev.com/) — with DDEV's nginx in front, exactly like you'd run it in production.

## Overview

RoadRunner is a high-performance PHP application server written in Go: it keeps long-running PHP **worker** processes warm between requests instead of booting per request (php-fpm). This add-on runs RoadRunner as a **FastCGI backend** and points DDEV's nginx at it, using [`fluffydiscord/roadrunner-symfony-bundle`](https://github.com/FluffyDiscord/roadrunner-symfony-bundle).

> [!IMPORTANT]
> Unlike php-fpm, RoadRunner **cannot serve a plain `index.php`** — it needs a PSR-7 worker loop. The bundle provides it by turning `public/index.php` into a worker via the Symfony Runtime component. This add-on installs the RoadRunner **infrastructure** (the `rr` binary + DDEV wiring); you do a short, one-time **app setup** to adopt the bundle.

## How it works

```
ddev-router ──TLS──► nginx ──fastcgi_pass 127.0.0.1:9000──► RoadRunner (http.fcgi) ──► PHP worker ──► Symfony
                      └─ serves static files directly
```

- `webserver_type` stays **`nginx-fpm`**: nginx terminates TLS, serves static files, and proxies PHP over FastCGI to RoadRunner — the same role it plays for php-fpm.
- The add-on installs `.ddev/nginx_full/nginx-site.conf` — a copy of DDEV's own site config with the app's PHP `fastcgi_pass` pointed at RoadRunner through the `$roadrunner_fastcgi` variable (`127.0.0.1:9000` unless you [route to a second pool](#routing-to-a-second-pool)). It carries no DDEV generated-file marker, so DDEV treats it as a user override and never regenerates it: the routing is stable across restarts with no runtime patching. Don't add the marker to it, or DDEV puts php-fpm back on the next start. `ddev add-on remove roadrunner` deletes it and DDEV restores the php-fpm default; if you committed it, also run `git rm --cached .ddev/nginx_full/nginx-site.conf`. Its `root` is set to your project's docroot at install time (see [Configuration](#configuration)).
- `ddev import-db` stops the add-on's RoadRunner daemon while it runs and starts it again afterwards. Postgres refuses to drop a database that the workers still hold connections to.
  > A failed import leaves RoadRunner stopped, so the site answers 502. Run `ddev restart`.
- php-fpm stays running but **idle** — DDEV's container healthcheck (`/phpstatus`) and the `/xhprof` UI keep using it; your app traffic goes to RoadRunner.

## Requirements

- DDEV `v1.24.10`+
- PHP **8.4+** (`fluffydiscord/roadrunner-symfony-bundle` v8 requires it): `ddev config --php-version=8.5`
- Project type `symfony` or `php`. The add-on refuses other types, because it would replace their nginx routing rules.

The add-on installs the RoadRunner **3.5.0** server binary. To run another version, see [Pinning Another RoadRunner Version](#pinning-another-roadrunner-version).

## Installation

```bash
ddev add-on get fluffydiscord/ddev-roadrunner
git add -f .ddev/nginx_full/nginx-site.conf
```

Then complete **App setup** below and `ddev restart`. Commit the `.ddev` directory, and after setup your project's `.rr.yaml`.

The `-f` matters: DDEV's generated `.ddev/.gitignore` lists `nginx_full/nginx-site.conf` until the next `ddev start`. A clone without that file silently falls back to php-fpm.

Running `ddev add-on get` again upgrades the add-on. The previous nginx override is replaced, and a copy stays in `.ddev/nginx-site.conf.ddev-roadrunner-backup`. Delete that copy once you've checked it holds no edits of yours; don't commit it. If `.ddev/nginx_full/nginx-site.conf` is your own file, the install stops and asks you to move it aside.

If you edited `.ddev/nginx_full/nginx-site.conf`, move your server-level edits (routing, extra `location` blocks) into a file in `.ddev/nginx/`, which every upgrade keeps. Edits inside the PHP `location` block can't move there: each upgrade replaces them.

## App setup (required, one time)

**1. Install the bundle** (its Flex recipe registers it and sets `RR_RPC`):

```bash
ddev composer config extra.symfony.allow-contrib true
ddev composer require fluffydiscord/roadrunner-symfony-bundle
```

**2. Swap the kernel trait** in `src/Kernel.php` (the recipe can't do this for you):

```diff
- use Symfony\Bundle\FrameworkBundle\Kernel\MicroKernelTrait;
+ use FluffyDiscord\RoadRunnerBundle\Kernel\RoadRunnerMicroKernelTrait;

  class Kernel extends BaseKernel
  {
-     use MicroKernelTrait;
+     use RoadRunnerMicroKernelTrait;
```

**3. Make `.rr.yaml` use FastCGI.** The recipe creates an HTTP-mode `.rr.yaml` (`http.address`). Because this add-on fronts RoadRunner with nginx over FastCGI, switch it to `http.fcgi`:

```yaml
# .rr.yaml
http:
  fcgi:
    address: tcp://0.0.0.0:9000   # nginx connects here
  pool:
    debug: true                   # dev: fresh worker per request (edits are picked up immediately)
```

Also remove `gzip` from `http.middleware`: DDEV's nginx already compresses responses, and RoadRunner 3.5 skips `gzip` with a warning.

(Or copy the add-on's [`example.rr.yaml`](./example.rr.yaml) to your project root.)

**4. Restart:**

```bash
ddev restart
```

Your Symfony app is now served at `https://<project>.ddev.site` by RoadRunner.

<details>
<summary>Installed non-interactively (the recipe didn't run)?</summary>

Composer skips third-party (contrib) Flex recipes in non-interactive mode. Do the recipe's work manually:

- **Register the bundle** in `config/bundles.php`: `FluffyDiscord\RoadRunnerBundle\FluffyDiscordRoadRunnerBundle::class => ['all' => true],`
- **Add** `RR_RPC=tcp://127.0.0.1:6001` to `.env`.
- Copy [`example.rr.yaml`](./example.rr.yaml) to your project root as `.rr.yaml`.

Then do steps 2 and 4 above. *(Symptom of a missing registration: a 500 with `non-existent service "FluffyDiscord\RoadRunnerBundle\Worker\WorkerRegistry"`.)*
</details>

## Configuration

Two values have sensible defaults but are adjustable:

| What | Default | How to change |
|---|---|---|
| **Docroot** (the nginx override's `root`) | `public` (your `ddev config --docroot`) | Set at install from your project's docroot. To change later, edit `root` in `.ddev/nginx_full/nginx-site.conf` and `ddev restart` (or re-run `ddev add-on get` after `ddev config --docroot=…`). |
| **RoadRunner config file** (which file `rr` loads) | `.rr.yaml` | `ddev dotenv set .ddev/.env.web --rr-config-file=.rr.dev.yaml && ddev restart` |

The config-file knob is handy for keeping separate dev/prod RoadRunner configs in one repo (e.g. a debug-pool `.rr.dev.yaml` vs. a worker-pool `.rr.yaml`).

## Pinning Another RoadRunner Version

If your production image runs another RoadRunner version, copy that binary over the add-on's in a Dockerfile of your own:

```dockerfile
# .ddev/web-build/Dockerfile.roadrunner-version
COPY --from=ghcr.io/roadrunner-server/roadrunner:2025.1.13 /usr/bin/rr /usr/local/bin/rr
```

DDEV appends the `Dockerfile.*` files in name order, so this one runs after the add-on's `Dockerfile.roadrunner`. Run `ddev restart`, then check the version with `ddev exec /usr/local/bin/rr --version`.

## Usage

| Command | Description |
|---|---|
| `ddev rr <args>` | Run the RoadRunner CLI — e.g. `ddev rr reset`, `ddev rr workers`, `ddev rr jobs` |
| `ddev exec /usr/local/bin/rr --version` | RoadRunner **server** version (bare `rr` is the project's `vendor/bin/rr` CLI tool) |
| `ddev logs -f` | Follow RoadRunner / web logs |
| `ddev php -v` | Check the PHP version |

## The `.rr.yaml` file

RoadRunner reads **your project's own `.rr.yaml`** (project root). DDEV bind-mounts it, so it's **live and editable** — change it and `ddev restart` (or `ddev rr reset`). **The add-on does not copy or manage it** (no `#ddev-generated` marker) — it's entirely yours. For this add-on it must expose `http.fcgi.address: tcp://0.0.0.0:9000` (see step 3). To load a differently-named file, set `RR_CONFIG_FILE` (see [Configuration](#configuration)).

## Development vs. production

`pool.debug: true` gives a **fresh worker per request**, so edited PHP is picked up immediately (php-fpm-like) — ideal for dev, but no persistent-worker speed. For production-like behavior, use a worker pool and reload after edits:

```yaml
http:
  pool:
    num_workers: 4
    # max_jobs: 64           # recycle a worker after N requests
    # max_worker_memory: 128 # MB
```

```bash
ddev rr reset   # reload workers after editing PHP, in pool mode
```

## Xdebug & xhprof

`ddev xdebug on|off` and `ddev xhprof on|off` also reload the workers of the add-on's RoadRunner daemon (`rr reset`), so the change reaches persistent workers too, such as an HTTP worker pool or Temporal workers. The xhprof UI is at `https://<project>.ddev.site/xhprof`.

> [!NOTE]
> On macOS with Mutagen, file-sync latency can briefly delay the "edit → next request" reload. Give it a moment, or `ddev rr reset`.

## Routing to a Second Pool

If some requests need their own RoadRunner pool (e.g. end-to-end tests against a non-debug app), run a second `rr serve` and send those requests to it. nginx passes PHP requests to `$roadrunner_fastcgi`, which defaults to `127.0.0.1:9000`. A snippet of yours in `.ddev/nginx/` can change it per request:

```nginx
# .ddev/nginx/roadrunner-e2e.conf
if ($http_x_e2e = 1) {
    set $roadrunner_fastcgi 127.0.0.1:9001;
}
```

Use an `IP:port` or a `unix:` socket path. nginx can't resolve a host name here and answers 502.

Start the second pool as an extra daemon with its own FastCGI and RPC addresses:

```yaml
# .ddev/config.e2e.yaml
web_extra_daemons:
    - name: roadrunner-e2e
      command: >-
          bash -c 'APP_DEBUG=0 exec /usr/local/bin/rr serve -w /var/www/html
          -c ${RR_CONFIG_FILE:-.rr.yaml}
          -o http.fcgi.address=tcp://127.0.0.1:9001
          -o rpc.listen=tcp://127.0.0.1:6002'
      directory: /var/www/html
hooks:
    pre-import-db:
        - exec: supervisorctl stop webextradaemons:roadrunner-e2e
    post-import-db:
        - exec: supervisorctl start webextradaemons:roadrunner-e2e
```

DDEV adds this daemon and these hooks to the add-on's own, and the hooks free the pool's database connections during `ddev import-db`. Then run `ddev restart`.

- RoadRunner sets `RR_RPC` from `rpc.listen`, so the bundle reaches the right pool.
- Override every other address your `.rr.yaml` listens on (e.g. `http.address`, `status.address`). If it also runs Jobs, Temporal or KV, give the second pool its own config file with `-c`.
- `ddev xdebug on|off` reloads only the add-on's pool. For a worker pool (no `pool.debug`), reload the second one too: `ddev rr reset -o rpc.listen=tcp://127.0.0.1:6002`.

## Trusted proxies

RoadRunner is behind nginx and `ddev-router`. If you need correct client IPs or HTTPS detection in Symfony, trust the proxy:

```yaml
# config/packages/framework.yaml
framework:
    trusted_proxies: 'private_ranges'
    trusted_headers: ['x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto', 'x-forwarded-port', 'x-forwarded-prefix']
```

## Other frameworks

This add-on targets Symfony via `fluffydiscord/roadrunner-symfony-bundle`. RoadRunner also runs **Laravel** (via [Octane](https://laravel.com/docs/octane)), **Spiral** (natively), and **plain PSR-7** workers — each needs a different `.rr.yaml` `server.command` and worker; adapt your `.rr.yaml` accordingly.

## Resources

- [RoadRunner documentation](https://docs.roadrunner.dev/)
- [`fluffydiscord/roadrunner-symfony-bundle`](https://github.com/FluffyDiscord/roadrunner-symfony-bundle)
- [DDEV custom nginx / webserver](https://docs.ddev.com/en/stable/users/extend/customization-extendibility/)

## Credits

**Contributed by [@FluffyDiscord](https://github.com/FluffyDiscord)** — author of `fluffydiscord/roadrunner-symfony-bundle`.
