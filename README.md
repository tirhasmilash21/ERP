# Deploy `inventory.local` (ERPNext) to Railway

Scaffold for running the existing `inventory.local` Frappe site on Railway
with its full app set. App versions are pinned to what the site's own
database reports (`tabInstalled Application`, backup dated 2026-12-27):

| App      | Version | Pinned via                        |
|----------|---------|-----------------------------------|
| frappe   | 16.52.0 | base image tag (version-16 line)  |
| erpnext  | 16.51.1 | base image `v16.51.1`             |
| hrms     | 16.51.0 | branch `version-16`               |
| insights | 3.15.0  | branch `version-3` (Insights v3)  |
| payments | 0.0.1   | branch `develop`                  |
| qine_hub | —       | EXCLUDED for now (repo unpublished) |

## Why the services are shaped this way

A Frappe stack normally runs web, workers, scheduler, and socketio as
separate containers sharing one `sites/` volume. A Railway volume attaches to
exactly one service, so this scaffold runs all Frappe processes under
supervisord inside the **app** service (the one owning the `sites/` volume),
with nginx fronting gunicorn and socket.io on the single public port:

| Service     | Source                       | Volume                                      |
|-------------|------------------------------|---------------------------------------------|
| app         | root `Dockerfile`            | `/home/frappe/frappe-bench/sites`           |
| mariadb     | `mariadb/Dockerfile`         | `/var/lib/mysql`                            |
| redis-cache | `redis-cache/Dockerfile`     | none                                        |
| redis-queue | `redis-queue/Dockerfile`     | none                                        |

## Repository layout

```
railway-deploy/
  Dockerfile                     app image: frappe/erpnext base + hrms, insights, payments, qine_hub
  entrypoint.sh                  first-boot site creation OR backup restore, then migrate
  supervisord.conf               nginx + gunicorn + socketio + 2 workers + scheduler
  nginx/nginx-app.conf.template  rendered to nginx-rendered.conf at boot
  app/railway.json               app service config-as-code
  mariadb/{Dockerfile,railway.json}
  redis-cache/{Dockerfile,railway.json}
  redis-queue/{Dockerfile,railway.json}
  scripts/local-backup.ps1       run on the bench root; prints what to upload + which vars to set
  .env.example                   every variable, with migration-only ones marked
  .gitattributes                 keeps entrypoint.sh LF-ended on Windows checkouts
```

## Prerequisites

1. ~~`qine_hub` in a git repo~~ — **excluded from this deployment for now**.
   The image builds and fresh-site deploys work without it. Restoring the
   existing site's backup does **not** work until qine_hub returns, because
   the site's database lists qine_hub among its installed apps and bench
   needs that app's code present to restore/migrate. When its repo is ready,
   re-add the `bench get-app` line (see the comment block in `Dockerfile`),
   append `qine_hub` to `APPS`, and only then set the `BACKUP_*` variables.
2. A Railway account/project and the Railway CLI or dashboard access.
3. For migrating the existing site: the three backup artifacts (see
   `scripts/local-backup.ps1`) hosted at private/expiring URLs.

## Steps

### 1. Back up the existing site (migration path)

From the **bench root** (the folder holding `apps/` and `sites/`, not this
site folder), run:

```powershell
powershell -ExecutionPolicy Bypass -File path\to\railway-deploy\scripts\local-backup.ps1
```

It runs `bench --site inventory.local backup --with-files` and prints the
three fresh artifacts plus the exact Railway variables to set. Upload those
files somewhere reachable by HTTP with a private or expiring URL (S3
presigned URL, Azure SAS, transfer.sh, etc.).

For a **fresh empty ERPNext** instead, skip this section and leave the
`BACKUP_*` variables unset.

### 2. Push this folder to git

Commit `railway-deploy/` as its own repository (copy it out of the site
folder first — the site directory contains data you must not publish):

```powershell
Copy-Item -Recurse d:\inventory.local_full\inventory.local\railway-deploy <your-repo-path>
```

Also copy the encryption key out of
`sites/inventory.local/site_config.json` (`encryption_key`); you will need it
in step 5 and nowhere else from the site folder.

### 3. Create the Railway project

1. New project → deploy from the repo.
2. Add four services, each rooted at its subfolder:
   - **app** → root directory `railway-deploy/` (build context includes
     `Dockerfile`; set the service root to the repo root and it picks
     `app/railway.json`, or point the Dockerfile path at the root
     `Dockerfile`)
   - **mariadb** → root `railway-deploy/mariadb`
   - **redis-cache** → root `railway-deploy/redis-cache`
   - **redis-queue** → root `railway-deploy/redis-queue`
3. Build variables for the app image:
   - `ERPNEXT_VERSION=v16.51.1`
4. Attach volumes:
   - app service → mount path `/home/frappe/frappe-bench/sites`
   - mariadb service → mount path `/var/lib/mysql`
5. Deploy **mariadb, redis-cache, redis-queue** first so internal DNS names
   resolve when the app boots.

### 4. MariaDB variables (mariadb service)

- `MARIADB_ROOT_PASSWORD=<strong password>`

### 5. App service variables

Set per `.env.example`:

- `DB_ROOT_PASSWORD` = same value as `MARIADB_ROOT_PASSWORD`
- `ADMIN_PASSWORD`
- `ENCRYPTION_KEY` = the local `site_config.json` `encryption_key`
  (mandatory for migration; encrypted fields fail to decrypt without it)
- Migration mode only:
  `BACKUP_DB_URL`, `BACKUP_PUBLIC_FILES_URL`, `BACKUP_PRIVATE_FILES_URL`
- Networking: generate a public domain for the app service and target the
  port Railway reports (`PORT` is honored by the entrypoint; nginx listens
  there).

The entrypoint waits for MariaDB/Redis, writes
`sites/common_site_config.json`, then either restores your backup or creates
a fresh site with all six apps installed, runs `bench migrate`, and starts
supervisord. First boot takes several minutes (site restore/install plus
migrate) before nginx answers; give the healthcheck/deploy a long grace
period or disable it for the first deploy.

### 6. Post-deploy (service shell, once)

```bash
bench --site inventory.local set-config host_name https://<your-app-domain>
bench --site inventory.local set-config socketio_url https://<your-app-domain>
# Insights v3 ships its own frontend; build once if dashboards render blank:
bench build --app insights
# optional sanity checks
bench --site inventory.local doctor
bench --site inventory.local show-config
```

Verify, in this order:

1. `https://<domain>` loads the login page (nginx is up).
2. Login as `Administrator` with `ADMIN_PASSWORD` works (restore + encryption
   key were correct).
3. Reports/records from your local data appear (DB restore worked).
4. Uploaded images/files open (public/private file archives restored).
5. Background jobs run: submit any doctype with an `on_submit` side effect,
   or check scheduled jobs under the scheduler process logs.

### 7. Later upgrades

When you bump `ERPNEXT_VERSION` (or app branches), the entrypoint's
`bench migrate` applies schema patches on boot. Take a Railway volume backup
of both volumes first (Railway supports scheduled volume backups).

## Notes and limits

- Insights v3 (`version-3` branch) is the maintained Insights app line; its
  asset build can be slow on first `bench build --app insights`.
- `payments` on `develop` tracks its default branch, matching your local
  install; pin a tag there once your repo publishes one.
- Secrets: `.env.example` documents every variable but holds no real values.
  Keep `ENCRYPTION_KEY`, DB passwords, and backup URLs out of git.
- This folder lives inside the site data directory only for convenience;
  do not deploy or publish the surrounding site folder.
