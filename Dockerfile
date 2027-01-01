# Custom ERPNext image for the "inventory.local" site (Railway app service).
#
# App matrix pinned to the versions recorded in the site's own database
# (tabInstalled Application, backup dated 2026-12-27):
#   frappe   16.52.0   (version-16)
#   erpnext  16.51.1   (version-16)
#   hrms     16.51.0   (version-16)
#   insights 3.15.0    (version-3)
#   payments 0.0.1      (develop)
#   qine_hub 0.0.1      (main)
#
# frappe + erpnext ship in the base image at the pinned tag; the rest are
# fetched below. Before building, set QINE_HUB_REPO to your app's git URL.

ARG ERPNEXT_VERSION=v16.51.1
FROM frappe/erpnext:${ERPNEXT_VERSION}

USER frappe
WORKDIR /home/frappe/frappe-bench

# qine_hub intentionally excluded for now (its repo is not published yet).
# Fresh-site deploys work as-is. Migrating the existing site backup is NOT
# possible until qine_hub returns: its data records qine_hub as an installed
# app, and bench restore/migrate needs the app code present to succeed.

# frappe + erpnext already ship in the base image, so --resolve-deps is NOT
# used: it would re-fetch erpnext as a new app and collide with the one
# baked into the image ("Incompatible version of erpnext is already installed").
# --skip-assets keeps `bench build` out of the get-app steps: the asset build
# is flaky inside Railway's builder and gets its own retry-on-boot path below.
# hrms/insights are pinned to release TAGS matching the site's recorded
# versions (16.51.0 / 3.15.0): git clone --branch accepts tags. Pinning hrms
# matters because its version-16 HEAD now requires frappe >= 16.60 while the
# base image ships 16.52 -- the pinned tag's requirement matches.
# payments: try the tag matching the site's recorded 0.0.1 first, then a
# version-16 branch, and only fall back to develop (its HEAD now targets
# frappe >= 17 and only warns on a 16.x image).
RUN bench get-app --skip-assets --branch v16.51.0 https://github.com/frappe/hrms.git \
 && bench get-app --skip-assets --branch v3.15.0  https://github.com/frappe/insights.git \
 && (bench get-app --skip-assets --branch v0.0.1     https://github.com/frappe/payments.git \
  || bench get-app --skip-assets --branch version-16 https://github.com/frappe/payments.git \
  || bench get-app --skip-assets --branch develop    https://github.com/frappe/payments.git)

# Build assets once here; failure is tolerated because the entrypoint retries
# on first boot when sites/assets is missing (see entrypoint.sh).
RUN bench build --production || echo "WARN: bench build failed at image build; entrypoint will retry on boot"

# Entrypoint + process configs. supervisord runs nginx, gunicorn (web),
# socketio (realtime), both queue workers and the scheduler in this one
# container, because the Railway volume holding sites/ can attach to only
# one service and every Frappe process must read/write that same folder.
USER root
# supervisor: not guaranteed present in the base image (supervisord start failures).
# mariadb-client: the entrypoint's half-created-site probe shells out to `mariadb`;
# without the binary every check degrades to a warning and wedged sites never rebuild.
RUN apt-get update && apt-get install -y --no-install-recommends supervisor mariadb-client && rm -rf /var/lib/apt/lists/*
COPY --chown=frappe:frappe entrypoint.sh /usr/local/bin/entrypoint.sh
COPY supervisord.conf /opt/supervisord.conf
COPY nginx/nginx-app.conf.template /opt/nginx-app.conf.template
RUN chmod +x /usr/local/bin/entrypoint.sh

# Entrypoint must run as root: Railway bind-mounts the sites volume as
# root-owned, so the frappe user cannot create the site folder. The
# entrypoint chowns the volume to frappe; supervisord.conf drops back to
# user=frappe for every process it supervises.
USER root
EXPOSE 8080 8000 9000
ENTRYPOINT ["bash", "/usr/local/bin/entrypoint.sh"]
CMD ["supervisord", "-n", "-c", "/opt/supervisord.conf"]
