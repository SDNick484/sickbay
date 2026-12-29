#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a
# throwaway Alpine container of the deploy host's release.
#
#   docker run --rm -v "$PWD":/src:ro alpine:3.24 sh /src/deploy/rehearse.sh
#
# It installs ha-deploy (pinned below), then:
#   0. installs the previous commit with its own installer, puts markers in the settings and in the
#      data, and installs the commit under test (A) over it with A's installer: /healthz reports A
#   1. adopts the running install into release mode, at the commit it reports: the build runs
#      unprivileged and the service restarts from /opt/sickbay/current
#   2. deploys a second commit (B) and sees /healthz report B
#   3. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   4. removes what the installer left in /opt/sickbay and checks that the service and the nightly
#      backup still work; then runs the installer again and checks that it leaves the app alone
# The markers must survive every step. Prints "ALL OK" last.
#
# It tests the commit that is checked out (HEAD), not uncommitted changes. /src must be a full clone
# (not shallow, and not a git worktree, whose .git points outside the container). PREV=<commit>
# chooses another previous commit than HEAD's first parent, which on a pull request is main.
# What it cannot show: OpenRC as PID 1, the real network, and the real settings and data.
#
# Every marker is made up. The app holds health records: nothing real belongs in this file.
set -eu

# The ha-deploy commit this was written against (0.7.4). Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=0937d9738b5f4f50d03361e2a17309cc462715c3

ID=sickbay
SERVICE=sickbay
SVC_USER=sickbay
REPO=SDNick484/sickbay
DEST=/opt/sickbay
CONF=/etc/conf.d/sickbay
DATA=/var/lib/sickbay
BACKUPS=/var/backups/sickbay
SNAPSHOTS=/var/backups/ha-deploy/$ID
HEALTH=http://127.0.0.1:8774/healthz
CHECKOUT=/srv/apps/sickbay
ORIGIN=/srv/origin/sickbay.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json
LOG=/var/log/sickbay.log

step() { printf '\n==== %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }
dump() {
	# shellcheck disable=SC2012  # newest two by mtime; the deployer names these logs
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2) $LOG; do
		[ -f "$f" ] && { printf '\n---- %s\n' "$f"; tail -n 60 "$f"; }
	done
	[ -f "$STATE" ] && { printf '\n---- %s\n' "$STATE"; cat "$STATE"; }
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health() { wget -q -T 5 -O - "$HEALTH" 2>/dev/null || true; }
health_commit() {
	health | python3 -c 'import json, sys; print(json.load(sys.stdin).get("commit") or "")' 2>/dev/null || true
}
wait_commit() {
	for _ in $(seq 100); do [ "$(health_commit)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }

# The app runs on the system gunicorn, so what tells a plain install from a release is where
# gunicorn runs: its --chdir argument, and the directory that resolved to when it started.
# From /proc: busybox ps cuts long command lines short. The supervisor's own command line also
# holds gunicorn's arguments, so match the interpreter. The first match is the master.
server_pid() {
	for d in /proc/[0-9]*; do
		if tr '\0' ' ' <"$d/cmdline" 2>/dev/null | grep -q '^[^ ]*python[^ ]* .*gunicorn.* app:app'; then
			echo "${d#/proc/}"
			return 0
		fi
	done
	return 0
}
server_chdir() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n '/^--chdir$/{n;p;q;}'
}
# As the service user: without CAP_SYS_PTRACE, root may not read another user's /proc/<pid>/cwd.
server_cwd() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	su-exec $SVC_USER readlink "/proc/$pid/cwd" 2>/dev/null || true
}
runs_from() {   # runs_from CHDIR CWD
	[ "$(server_chdir)" = "$1" ] && [ "$(server_cwd)" = "$2" ]
}
where() { echo "--chdir '$(server_chdir)' in '$(server_cwd)'"; }

markers() {   # markers WHAT: the settings, a file, an attached file, and a row are still there
	grep -q '^# rehearsal marker$' $CONF || fail "$1 lost the marker in $CONF"
	[ "$(cat $DATA/marker)" = marker ] || fail "$1 lost the marker in $DATA"
	[ "$(cat $DATA/files/marker)" = marker ] || fail "$1 lost the marker in $DATA/files"
	[ "$(su-exec $SVC_USER sqlite3 $DATA/sickbay.db "SELECT count(*) FROM doctors WHERE name = 'Dr. Rivera'")" = 1 ] ||
		fail "$1 lost the marker in the database"
	[ "$(stat -c '%U:%G %a' $CONF)" = "root:root 600" ] || fail "$1 left $CONF $(stat -c '%U:%G %a' $CONF)"
	[ "$(stat -c '%U:%G %a' $DATA)" = "$SVC_USER:$SVC_USER 750" ] || fail "$1 left $DATA $(stat -c '%U:%G %a' $DATA)"
}
# The nightly backup runs as root, so it is not in the manifest: it is the installer's copy, and
# nothing the deployer does may remove or change it.
backup_job() {
	cmp -s /etc/periodic/daily/sickbay-backup /src/ops/sickbay-backup || fail "$1 removed or changed the nightly backup"
	[ -x /etc/periodic/daily/sickbay-backup ] || fail "$1 left the nightly backup not executable"
}
dest_holds() { find $DEST -mindepth 1 -maxdepth 1 | sed "s#^$DEST/##" | sort | tr '\n' ' '; }
# Everything about the releases that the installer must not change.
releases_print() {
	readlink $DEST/current
	find $DEST/releases -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}

step "What the host already has: OpenRC and git"
apk add --no-cache openrc git su-exec python3 >/dev/null
# OpenRC in a container: it needs to believe it has booted, and that the network (which the
# service `need`s) is provided by the host
printf 'rc_sys="docker"\nrc_provide="loopback net"\n' >>/etc/rc.conf
mkdir -p /run/openrc /etc/logrotate.d && touch /run/openrc/softlevel

src_git() { git -c safe.directory=/src -C /src "$@"; }
A=$(src_git rev-parse --verify HEAD) || fail "/src is not a git clone (a git worktree does not work here: clone it first)"
[ "$(src_git rev-parse --is-shallow-repository)" = false ] || fail "/src is a shallow clone: check it out with its history"
PREV=$(src_git rev-parse --verify "${PREV:-HEAD^1}^{commit}") || fail "there is no previous commit"

step "ha-deploy at $(printf '%.7s' "$HA_DEPLOY_SHA")"
git clone -q "$HA_DEPLOY_REPO" /usr/local/src/ha-deploy
git -C /usr/local/src/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /usr/local/src/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 || { cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }
ha-deploy manifest-check /src/deploy/app.toml || fail "deploy/app.toml is not a valid manifest"

step "The repo: A is the commit under test, B is a good change, C cannot start"
install -d -o deploy -g deploy /srv/origin
git -c safe.directory='*' clone -q --bare file:///src "$ORIGIN"
chown -R deploy:deploy "$ORIGIN"
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/app.py"
# B's build also says who ran it and whether that user could write to the source
# shellcheck disable=SC2016  # for B's build, not for this shell
as_deploy "echo 'echo \"rehearsal: built by \$(id -un), source \$([ -w app.py ] && echo writable || echo read-only)\"' >>$WORK/deploy/build.sh"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/app.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
git_deploy "clone -q -b main $ORIGIN $CHECKOUT"
# The root helper fetches the pinned repository from GitHub itself, and B and C are not there.
# Root's own git configuration, which deploy cannot write, serves that URL from the local copy.
git config --system "url.file://$ORIGIN.insteadOf" "https://github.com/$REPO.git"
git config --system --add safe.directory "$ORIGIN"
echo "PREV=$PREV A=$A B=$B C=$C"

step "0. the installer: the previous commit, markers, then A over it"
git -c safe.directory='*' clone -q "file://$ORIGIN" /tmp/prev
git -C /tmp/prev -c advice.detachedHead=false checkout -q "$PREV"
sh /tmp/prev/installer/build.sh >/dev/null 2>&1 || fail "the previous commit's installer does not build"
sh /tmp/prev/dist/setup-sickbay.sh >/tmp/setup-prev.log 2>&1 || { cat /tmp/setup-prev.log; fail "the previous commit's installer failed"; }
echo '# rehearsal marker' >>$CONF
su-exec $SVC_USER sh -c "echo marker >$DATA/marker && echo marker >$DATA/files/marker"
su-exec $SVC_USER sqlite3 $DATA/sickbay.db "INSERT INTO doctors (name) VALUES ('Dr. Rivera')" || fail "could not write the marker row"
markers "writing the markers"

cp -R /src /tmp/app   # the installer is built into dist/, and /src is read-only
# A clone made to run this by hand has a local origin; CI's is GitHub, as an owner's is.
git -C /tmp/app remote set-url origin "https://github.com/$REPO"
sh /tmp/app/installer/build.sh >/dev/null 2>&1 || fail "the installer does not build"
sh /tmp/app/dist/setup-sickbay.sh >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer failed"; }
wait_commit "$A" || fail "after the installer $HEALTH answers '$(health)', expected A"
[ "$(health)" = "{\"status\":\"ok\",\"commit\":\"$A\"}" ] || fail "/healthz holds more than status and commit: $(health)"
[ "$(cat $DEST/COMMIT)" = "$(printf '%s\n%s' "$A" "$REPO")" ] || fail "$DEST/COMMIT is: $(cat $DEST/COMMIT)"
runs_from $DEST $DEST || fail "after the installer gunicorn runs with $(where)"
cmp -s /etc/init.d/$SERVICE /src/deploy/sickbay.initd || fail "/etc/init.d/$SERVICE is not deploy/sickbay.initd"
markers "the installer"
backup_job "the installer"
ls $BACKUPS/sickbay-*.tar.gz >/dev/null 2>&1 || fail "the installer took no backup"
ok "installed over $(printf '%.7s' "$PREV"): the service runs from $DEST, health reports A, and the markers survive"

rc-service $SERVICE stop >/dev/null
[ -z "$(health)" ] || fail "something still answers on $HEALTH after a stop"
python3 - "$HEALTH" "$A" <<'PY' || fail "the service did not answer within 60 s of a cold start"
import json, subprocess, sys, time, urllib.request
t = time.monotonic()
subprocess.run(["rc-service", "sickbay", "start"], check=True, stdout=subprocess.DEVNULL)
while time.monotonic() - t < 60:
    try:
        if json.load(urllib.request.urlopen(sys.argv[1], timeout=5)).get("commit") == sys.argv[2]:
            print(f"cold start: {time.monotonic() - t:.1f} s (deploy/app.toml's health_timeout_s has to be well above it)")
            sys.exit(0)
    except OSError:
        pass
    time.sleep(0.05)
sys.exit(1)
PY

step "1. adopt, at the commit the running install reports"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Sickbay" mode=release repo=$REPO src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$HEALTH checks="release"
REG
/opt/ha-deploy/bin/ha-deploy-root sync-doas
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
# An older installer wrote an init script that knows only $DEST: adoption has to replace it.
echo '# rehearsal: an older init script' >>/etc/init.d/$SERVICE
as_deploy "ha-deploy adopt $ID" || fail "adopt failed"
wait_commit "$A" || fail "after adopt $HEALTH answers '$(health)', expected A"
[ "$(readlink $DEST/current)" = "releases/$A" ] || fail "current points at $(readlink $DEST/current)"
runs_from $DEST/current "$DEST/releases/$A" || fail "after adopt gunicorn runs with $(where)"
[ "$(state 's["result"]')" = adopted ] || fail "the state file's result is $(state 's["result"]')"
[ "$(cat $DEST/current/COMMIT)" = "$(printf '%s\n%s' "$A" "$REPO")" ] || fail "the release's COMMIT is: $(cat $DEST/current/COMMIT)"
[ "$(find $DEST/current/ -mindepth 1 -maxdepth 1 ! -name '*.py' | sed 's#.*/##' | sort | tr '\n' ' ')" = ".ha-deploy COMMIT deploy static " ] ||
	fail "the release holds: $(ls -A $DEST/current/)"
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/sickbay.initd || fail "adopt did not install the release's init script"
markers adopt
backup_job adopt
ok "adopted: the service runs releases/A, health reports A, and the markers survive"

# What the README says about the snapshots: root only, and a full copy of the records
[ "$(stat -c '%U:%G %a' /var/backups/ha-deploy)" = "root:root 700" ] || fail "/var/backups/ha-deploy is $(stat -c '%U:%G %a' /var/backups/ha-deploy)"
snap=$(find $SNAPSHOTS -mindepth 1 -maxdepth 1 -name "*-$(printf '%.7s' "$A")")
[ -f "$snap/0/sickbay.db" ] && [ -f "$snap/0/files/marker" ] || fail "the snapshot '$snap' does not hold the database and files/"
ok "the snapshot is under a root-only directory and holds the database and files/"

step "2. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/tmp/deploy-b.log || { cat /tmp/deploy-b.log; fail "the deploy of B failed"; }
wait_commit "$B" || fail "after the deploy $HEALTH answers '$(health)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after B gunicorn runs with $(where)"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "the state file after B: $(state 's')"
grep -rhq "rehearsal: built by deploy-build-$ID, source read-only" /var/log/ha-deploy/$ID/ || fail "B was not built by deploy-build-$ID from a read-only source"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B"
backup_job "the deploy of B"
ok "deployed B, built by deploy-build-$ID from a read-only source: health reports B from releases/B"

step "3. deploy C, which cannot start: the deployer must put B back"
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/tmp/deploy-c.log; then cat /tmp/deploy-c.log; fail "the deploy of C reported success"; fi
wait_commit "$B" || fail "after the rollback $HEALTH answers '$(health)', expected B"
grep -q 'rehearsal: release C cannot start' $LOG || fail "C failed, but not because it could not start"
runs_from $DEST/current "$DEST/releases/$B" || fail "after the rollback gunicorn runs with $(where)"
[ "$(state 's["result"]')" = rolled_back ] || fail "the state file's result is $(state 's["result"]')"
[ "$(state '"'"$C"'" in s["bad"]')" = True ] || fail "C is not on the state file's bad list"
markers "the rollback"
backup_job "the rollback"
ok "C was rolled back: health reports B, C is marked bad, and the markers survive"

step "4. without what the installer left in $DEST: a restart, the backup, and the installer again"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
[ "$(dest_holds)" = "current releases " ] || fail "$DEST holds: $(dest_holds)"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart $HEALTH answers '$(health)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after a restart gunicorn runs with $(where)"
rm -f $BACKUPS/sickbay-*.tar.gz
/etc/periodic/daily/sickbay-backup || fail "the nightly backup failed"
tar -tzf $BACKUPS/sickbay-*.tar.gz | grep -qx 'files/marker' || fail "the nightly backup does not hold files/marker"
ok "the service and the nightly backup need only $DEST/current"

before=$(releases_print)
pid=$(server_pid)
sed -i '/^APP_NAME=/d' $CONF   # as if this installer brought a new setting
sh /tmp/app/dist/setup-sickbay.sh >/tmp/setup-4.log 2>&1 || { cat /tmp/setup-4.log; fail "the installer failed on an adopted host"; }
grep -q 'deployed by ha-deploy' /tmp/setup-4.log || { cat /tmp/setup-4.log; fail "the installer did not say the app is deployed by ha-deploy"; }
grep -q '^APP_NAME="Logbook"$' $CONF || fail "the installer did not add a missing setting"
[ "$(releases_print)" = "$before" ] || fail "the installer changed $DEST/releases or $DEST/current"
[ "$(dest_holds)" = "current releases " ] || fail "the installer unpacked into $DEST: $(dest_holds)"
[ ! -e $DEST.new ] && [ ! -e $DEST.old ] || fail "the installer left $DEST.new or $DEST.old"
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/sickbay.initd || fail "the installer replaced the init script"
[ "$(server_pid)" = "$pid" ] || fail "the installer restarted the service"
rc-update show default | grep -q "^ *$SERVICE " || fail "$SERVICE is not in the default runlevel"
wait_commit "$B" || fail "after the installer $HEALTH answers '$(health)', expected B"
markers "the installer, on an adopted host,"
backup_job "the installer, on an adopted host,"
ok "the installer left the releases, the init script, and the running service alone"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
