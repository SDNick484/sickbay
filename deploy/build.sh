#!/bin/sh
# Copy what the app needs to run into $HADEPLOY_OUT. This is the one list of the app's files, for
# both ways to install it:
#   - ha-deploy's release mode (deploy/app.toml names this as `build`) runs it as an unprivileged
#     user, in a read-only export of the commit, with only PATH, HOME, HADEPLOY_OUT, and
#     HADEPLOY_SHA set. The result becomes /opt/sickbay/releases/<sha>.
#   - installer/build.sh runs it to fill the installer's payload.
#
# Every top-level *.py ships, by glob, so a new module needs no edit here, and static/ when it
# exists. There is no venv: the service runs Alpine's gunicorn and py3-* packages (apk_packages in
# deploy/app.toml). It must not write COMMIT (what /healthz reports): ha-deploy stamps a release,
# and installer/build.sh its own payload.
set -eu
: "${HADEPLOY_OUT:?run by ha-deploy, or set HADEPLOY_OUT to an empty directory}"
[ -f app.py ] || { echo "run this from the top of the repository" >&2; exit 1; }
cp ./*.py "$HADEPLOY_OUT/"
if [ -d static ]; then cp -R static "$HADEPLOY_OUT/"; fi
