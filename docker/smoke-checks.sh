#!/bin/sh
# Runs inside the smoke checks container, which boots the baked
# docs-backend image itself: the two production images must serve the plugin
# apps they were built with (PLUGIN_APPS comes from the compose file's
# environment), and the image's own Django must find its migrations up to
# date. The smoke database is fresh on every run, so migrations are applied
# first and only then asserted; a failing assertion exits non-zero so
# `docker compose up --exit-code-from checks` fails smoke.
set -eu

features=$(wget -qO- http://docs-backend:8000/api/v1.0/config/ |
  grep -oE '"FEATURES"[[:space:]]*:[[:space:]]*\[[^]]*\]')
for app in $PLUGIN_APPS; do
  case "$features" in
    *"\"$app\""*) ;;
    *) echo "error: $app missing from FEATURES" >&2; exit 1 ;;
  esac
  # The frontend's nginx runs an auth_request against the backend with the
  # original Host; docs-frontend:3000 is not in the backend's ALLOWED_HOSTS,
  # so the route is asserted through a Host the backend admits.
  wget -qO- --header="Host: docs-backend" \
    "http://docs-frontend:3000/apps/$app/index/" >/dev/null 2>&1 ||
    { echo "error: /apps/$app/ not served" >&2; exit 1; }
done

python manage.py migrate
python manage.py migrate --check
python manage.py makemigrations --check --dry-run

echo "smoke: ok"
