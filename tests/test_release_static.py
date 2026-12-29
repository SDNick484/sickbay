"""What ha-deploy's release mode reads from this repo, checked without Alpine, the deployer or the network.

deploy/app.toml is the manifest, deploy/build.sh builds one release (and fills the installer's payload), and
deploy/sickbay.initd is the init script of both ways to install. The real adopt, deploy and rollback run in
deploy/rehearse.sh (the CI `release` job), which also runs `ha-deploy manifest-check`."""
import posixpath
import re
import subprocess
import tomllib
from pathlib import Path

import pytest

from test_installer_static import build, built_path, payload_names

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = tomllib.loads((ROOT / "deploy" / "app.toml").read_text())
HEAD = (ROOT / "installer" / "setup-head.sh").read_text()
INITD = (ROOT / "deploy" / "sickbay.initd").read_text()
REHEARSE = (ROOT / "deploy" / "rehearse.sh").read_text()
SHA = "a" * 40

# docs/contract.md in SDNick484/ha-deploy, schema 1: key -> (type, required)
KEYS = {"schema": (int, True), "service_user": (str, True), "services": (list, True), "init_scripts": (dict, True),
        "data_dirs": (list, True), "build": (list, True), "apk_packages": (list, False), "snapshot_exclude": (list, False),
        "migrate": (list, False), "cron": (list, False), "health_timeout_s": (int, False), "ignore_paths": (list, False)}


def release(out, repo=ROOT):
    """Build a release the way the deployer does: only these four variables."""
    out.mkdir()
    subprocess.run(["sh", "deploy/build.sh"], cwd=repo, check=True, capture_output=True,
                   env={"PATH": "/usr/bin:/bin", "HOME": str(out.parent), "HADEPLOY_OUT": str(out), "HADEPLOY_SHA": "0" * 40})
    return out


def files_in(top):
    return {p.relative_to(top).as_posix() for p in top.rglob("*") if not p.is_dir()}


# ---------------------------------------------------------------- the manifest
def test_manifest_meets_the_rules_that_need_no_host():
    assert (ROOT / "deploy" / "app.toml").stat().st_size <= 64 * 1024
    assert set(MANIFEST) <= set(KEYS), "unknown key"
    for key, (kind, required) in KEYS.items():
        assert key in MANIFEST or not required, f"{key} is missing"
        assert key not in MANIFEST or type(MANIFEST[key]) is kind, f"{key} must be a {kind.__name__}"
    for key, value in MANIFEST.items():
        if isinstance(value, list) and key != "cron":
            assert all(isinstance(v, str) and v for v in value), key
    assert MANIFEST["schema"] == 1
    assert re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}", MANIFEST["service_user"])
    assert MANIFEST["services"] and set(MANIFEST["init_scripts"]) == set(MANIFEST["services"])
    assert all(re.fullmatch(r"[a-z0-9][a-z0-9+._-]{0,63}", p) for p in MANIFEST["apk_packages"])
    assert 5 <= MANIFEST["health_timeout_s"] <= 600
    for path in [*MANIFEST["init_scripts"].values(), *MANIFEST["ignore_paths"]]:
        assert not path.startswith("/") and ".." not in path.split("/") and posixpath.normpath(path) == path, path
    for path in [*MANIFEST["data_dirs"], *MANIFEST.get("snapshot_exclude", [])]:
        assert path.startswith("/var/lib/") and posixpath.normpath(path) == path, path


def test_manifest_says_what_this_app_is():
    assert MANIFEST["service_user"] == "sickbay" and MANIFEST["services"] == ["sickbay"]
    assert MANIFEST["init_scripts"] == {"sickbay": "deploy/sickbay.initd"}
    assert MANIFEST["data_dirs"] == ["/var/lib/sickbay"]
    assert MANIFEST["build"] == ["sh", "deploy/build.sh"]
    assert "migrate" not in MANIFEST         # app.init_db migrates at every start
    assert "cron" not in MANIFEST            # ops/sickbay-backup runs as root: the installer's
    assert "snapshot_exclude" not in MANIFEST  # files/ cannot be made again and must match the database


def test_manifest_packages_are_the_installers():
    apk = re.search(r"^apk add --no-cache (.+) >/dev/null$", HEAD, re.M).group(1).split()
    assert MANIFEST["apk_packages"] == apk


def test_manifest_ignores_only_paths_that_exist_and_that_no_release_needs(tmp_path):
    needed = files_in(release(tmp_path / "out")) | {"deploy/app.toml", "deploy/build.sh", *MANIFEST["init_scripts"].values()}
    for path in MANIFEST["ignore_paths"]:
        assert (ROOT / path).exists(), path
        assert not [n for n in needed if n == path or n.startswith(path + "/")], path


# ---------------------------------------------------------------- the build
def test_release_and_installer_ship_the_same_app(tmp_path):
    """deploy/build.sh is the one list. The installer adds its own files and nothing else, so a new module cannot
    reach one install path and miss the other."""
    out = files_in(release(tmp_path / "out"))
    build()
    payload = {n.removeprefix("sickbay/") for n in payload_names(built_path())}
    directories = {n for n in payload if any(other.startswith(n + "/") for other in payload)} | {"sickbay"}
    assert payload - directories - out <= {"ops/sickbay-backup", "deploy/sickbay.initd", "COMMIT"}
    assert out <= payload
    assert {p.name for p in ROOT.glob("*.py")} <= out
    static = {f"static/{f}" for f in files_in(ROOT / "static")}
    assert static and static <= out and out - static == {p.name for p in ROOT.glob("*.py")}


def test_release_leaves_the_deployers_files_alone_and_links_nowhere(tmp_path):
    out = release(tmp_path / "out")
    assert not (out / "COMMIT").exists() and not (out / ".ha-deploy").exists()
    assert not [p for p in out.rglob("*") if p.is_symlink()]


def test_release_build_needs_an_output_directory_and_the_repository(tmp_path):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(tmp_path)}
    r = subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, capture_output=True, text=True, env=env)
    assert r.returncode != 0 and "HADEPLOY_OUT" in r.stderr
    r = subprocess.run(["sh", str(ROOT / "deploy" / "build.sh")], cwd=tmp_path, capture_output=True, text=True,
                       env={**env, "HADEPLOY_OUT": str(tmp_path)})
    assert r.returncode != 0 and "top of the repository" in r.stderr


# ---------------------------------------------------------------- the init script and the installer
@pytest.mark.parametrize("layout, code", [("plain", ""), ("release", "/current"), ("dangling", "/current")])
def test_init_script_runs_the_current_release_when_there_is_one(tmp_path, layout, code):
    """start_pre, run by sh with /opt/sickbay moved: a dangling link must not fall back to an old install's files."""
    app = tmp_path / "sickbay"
    (app / "releases" / SHA).mkdir(parents=True)
    if layout != "plain":
        (app / "current").symlink_to("releases/" + (SHA if layout == "release" else "0" * 40))
    script = INITD.replace("/opt/sickbay", str(app)) + '\ncheckpath() { :; }\nstart_pre\nprintf "%s" "$command_args"\n'
    args = subprocess.run(["sh", "-c", script], check=True, capture_output=True, text=True,
                          env={"PATH": "/usr/bin:/bin"}).stdout
    assert f" --chdir {app}{code} " in args and " --bind 127.0.0.1:8774 " in args and args.endswith(" app:app")


def test_installer_leaves_an_adopted_app_alone():
    """Every step that stops, replaces or starts the app is behind the release-mode check (the rehearsal runs it)."""
    assert '[ -L "$APP_DIR/current" ] && RELEASE=1' in HEAD
    assert '[ -n "$RELEASE" ] || install -m 755 "$PAYLOAD/deploy/sickbay.initd" "$INITD"' in HEAD
    install = HEAD.split("RELEASE=\n", 1)[1]
    before_stop, after_stop = install.split('rc-service "$NAME" stop', 1)
    assert before_stop.rstrip().endswith('if [ -z "$RELEASE" ]; then')
    assert after_stop.index("exit 0") < after_stop.index('rc-service "$NAME" start')


# ---------------------------------------------------------------- CI
def test_ci_runs_the_rehearsal():
    job = (ROOT / ".github" / "workflows" / "ci.yml").read_text().split("\n  release:\n", 1)[1].split("\n\n  #", 1)[0]
    assert "name:" not in job.split("steps:", 1)[0], "the check must be called `release`, as in the registry's checks="
    assert "fetch-depth: 0" in job
    assert 'docker run --rm -v "$PWD:/src:ro" alpine:3.24 sh /src/deploy/rehearse.sh' in job
    assert re.search(r"^HA_DEPLOY_SHA=[0-9a-f]{40}$", REHEARSE, re.M)
    assert "manifest-check" in REHEARSE
    assert REHEARSE.rstrip().endswith("printf '\\nALL OK\\n'")
