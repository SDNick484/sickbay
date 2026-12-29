"""/healthz: the one answer without a login. `status` and the commit this code was deployed from, nothing else.
(That it is open, and that nothing else is, is in tests/test_identity.py.) The app has no degraded state, so no 503."""
import os

import pytest

import app as sickbay
import settings
from conftest import LAN_IP

SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER = "f" * 40


@pytest.fixture
def commit_file(tmp_path, monkeypatch):
    path = tmp_path / "COMMIT"
    monkeypatch.setattr(sickbay, "COMMIT_FILE", str(path))
    return path


def healthz(client):
    r = client.get("/healthz", environ_base={"REMOTE_ADDR": LAN_IP})
    assert r.status_code == 200 and r.mimetype == "application/json"
    return r.get_json()


def test_commit_file_is_beside_the_running_code():
    assert sickbay.COMMIT_FILE == os.path.join(os.path.dirname(os.path.abspath(sickbay.__file__)), "COMMIT")
    assert os.path.dirname(sickbay.COMMIT_FILE) == settings.BASE


@pytest.mark.parametrize("content", [f"{SHA}\nexample/sickbay\n", f"{SHA}\n\n", f"{SHA}\n", SHA])
def test_reports_the_first_line_of_the_commit_file(client, commit_file, content):
    commit_file.write_text(content)
    assert healthz(client) == {"status": "ok", "commit": SHA}


def test_without_a_commit_file_there_is_no_commit(client, commit_file):
    assert healthz(client) == {"status": "ok"}


@pytest.mark.parametrize("content", [
    b"", b"\n", b"\n" + SHA.encode(), SHA[:39].encode(), SHA[:7].encode(), SHA.encode() + b"0", SHA.upper().encode(),
    b" " + SHA.encode(), SHA.encode() + b" \n", SHA.encode() + b"\r\n", b"g" * 40, b"\xff" * 40, b"0" * 5000,
    "\u0660".encode() * 40])
def test_a_malformed_commit_file_is_left_out(client, commit_file, content):
    commit_file.write_bytes(content)
    assert healthz(client) == {"status": "ok"}


def test_an_unreadable_commit_file_is_left_out(client, commit_file):
    commit_file.mkdir()
    assert healthz(client) == {"status": "ok"}


def test_the_commit_is_read_on_every_request(client, commit_file):
    commit_file.write_text(SHA + "\n")
    assert healthz(client)["commit"] == SHA
    commit_file.write_text(OTHER + "\n")
    assert healthz(client)["commit"] == OTHER
    commit_file.unlink()
    assert healthz(client) == {"status": "ok"}
