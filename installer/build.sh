#!/bin/sh
# Build dist/setup-sickbay.sh: installer/setup-head.sh, a line __PAYLOAD_BELOW__, then the app as a base64 tarball.
#   sh installer/build.sh
# Household defaults come from deploy/deploy.env (git-ignored; see deploy/deploy.env.example). Without it nothing
# is baked in. DEPLOY_ENV=<file> reads another file.
# The app's own files come from deploy/build.sh, the one list of what ships, which ha-deploy's release mode builds
# with too. This adds what only an install by hand needs: the init script, the nightly backup, and COMMIT.
set -eu
cd "$(dirname "$0")/.."
ENV_FILE=${DEPLOY_ENV:-deploy/deploy.env}
STAGE=$(mktemp -d /tmp/sickbay-stage.XXXXXX 2>/dev/null || mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p dist "$STAGE/sickbay"

HADEPLOY_OUT="$STAGE/sickbay" sh deploy/build.sh
for f in deploy/sickbay.initd ops/sickbay-backup; do
  [ -f "$f" ] || { echo "$f is missing."; exit 1; }
  mkdir -p "$STAGE/sickbay/$(dirname "$f")" && cp "$f" "$STAGE/sickbay/$f"
done

# COMMIT: what this build is, for /healthz and `ha-deploy adopt`, in the form ha-deploy writes into a release: the full
# SHA, then owner/name of a GitHub origin (else an empty line). A build with uncommitted changes is no commit, so it
# gets no file, and /healthz then reports none.
if HASH=$(git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) && [ -z "$(git rev-parse --show-prefix)" ]; then
  CHANGES=$(git status --porcelain -- ':(glob)*.py' static ops installer deploy)
  if [ -n "$CHANGES" ]; then
    echo "warning: uncommitted changes in what ships: no COMMIT in the installer, so /healthz will report no commit." >&2
  else
    REPO=$(git config --get remote.origin.url 2>/dev/null | sed -n 's#^.*github\.com[:/]\([^/]*/[^/]*\)$#\1#p' | sed 's/\.git$//' | grep -E '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$' || true)
    printf '%s\n%s\n' "$HASH" "$REPO" > "$STAGE/sickbay/COMMIT"
  fi
else
  echo "warning: not a git checkout: no COMMIT in the installer, so /healthz will report no commit." >&2
fi

# Clean cache directories portably (avoid find -exec + which BusyBox find can reject)
find "$STAGE" \( -name __pycache__ -o -name .pytest_cache \) -exec rm -rf {} \; 2>/dev/null || true

# Household defaults: ': "${KEY:=value}"' lines, so a variable in the environment still wins.
DEFAULTS="$STAGE/defaults"
: > "$DEFAULTS"
if [ -f "$ENV_FILE" ]; then
  for key in ALLOWED_EMAILS USERS APP_NAME CF_TEAM_DOMAIN CF_AUD; do
    val=$(sed -n "s/^$key=//p" "$ENV_FILE" | head -n1 | sed "s/^[\"']//;s/[\"']\$//")
    if printf '%s' "$val" | grep -q '["`$\\]'; then
      echo "$key in $ENV_FILE contains a character that is not allowed: double quote, backtick, dollar sign or backslash."; exit 1
    fi
    # shellcheck disable=SC2016  # the ${...} is meant for the installer, not for this shell
    [ -n "$val" ] && printf ': "${%s:=%s}"\n' "$key" "$val" >> "$DEFAULTS"
  done
else
  echo "note: $ENV_FILE not found; no household defaults are baked in (copy deploy/deploy.env.example)." >&2
fi

# Check for GNU tar options (--owner/--group) which BusyBox tar does not support
TAR_EXTRA=""
if tar --owner=0 --group=0 --help >/dev/null 2>&1; then
  TAR_EXTRA="--owner=0 --group=0"
fi

OUT=dist/setup-sickbay.sh
{
  sed "/^# __DEPLOY_DEFAULTS__\$/r $DEFAULTS" installer/setup-head.sh
  echo "__PAYLOAD_BELOW__"
  # shellcheck disable=SC2086  # TAR_EXTRA is empty or two flags: it must word-split
  ( cd "$STAGE" && tar $TAR_EXTRA -czf - sickbay ) | base64
} > "$OUT"
chmod +x "$OUT"
sh -n "$OUT"
echo "Built $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
