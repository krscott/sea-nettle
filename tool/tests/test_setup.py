# R-PAIR-3: setup ends a peer session whose token it does not keep, and keeps one it saved.
# R-PAIR-9: setup on the replica maps users on the source.
from __future__ import annotations

import copy
from pathlib import Path

import pytest
from test_jellyfin import ADMIN, Stub, stub
from test_spec import SPEC

from sea_nettle.edits import EntryWant, JsonObject, SignedIn, UserMappingWant
from sea_nettle.jellyfin import Jellyfin
from sea_nettle.model import as_object
from sea_nettle.setup import CONFIG, Run, map_users_on_source
from sea_nettle.spec import Spec, parse

__all__ = ["stub"]

SOURCE_ID = "5c1b0c32d7d24fb2a8d1a7c09c8a4f11"


class Local(Jellyfin):
    """This server's Jellyfin: holds Server Sync's document; a save is interrupted."""

    def __init__(self, *, save_first: bool) -> None:
        super().__init__("http://local")
        self.config: JsonObject = {"Servers": []}
        self.save_first = save_first

    def request(
        self, method: str, path: str, body: object = None, *, timeout: float = 30
    ) -> object:
        assert path == CONFIG, path
        if method == "GET":
            return copy.deepcopy(self.config)
        if self.save_first:
            self.config = as_object(body)
        # Ctrl-C while Jellyfin answers.
        raise KeyboardInterrupt


def interrupted_entry(peer_url: str, *, save_first: bool) -> None:
    value = copy.deepcopy(SPEC)
    as_object(value["source"])["url"] = peer_url
    spec = parse(value, role="replica", admin_name="admin")
    assert isinstance(spec, Spec), spec
    run = Run(Local(save_first=save_first), spec, role="replica", replica_root=Path("/r"))
    signed_in = SignedIn(
        token="peer-token",
        user="replica-sync",
        user_id="u1",
        administrator=True,
        can_download=True,
        server_name="source",
        server_id=SOURCE_ID,
    )
    run.sign_in_to_peer = lambda server_id: signed_in  # type: ignore[method-assign]
    want = EntryWant(
        peer="the source",
        url=peer_url,
        server_id=SOURCE_ID,
        mode="Pull",
        allow_linking=False,
        account="replica-sync",
        administrator=True,
        fallback_user=None,
    )
    with pytest.raises(KeyboardInterrupt):
        run.ensure_entry(want)


def test_interrupted_save_ends_the_unsaved_peer_session(stub: tuple[Stub, str]) -> None:
    state, url = stub
    state.answers["POST /Sessions/Logout"] = (204, None)
    interrupted_entry(url, save_first=False)
    assert state.calls == ["POST /Sessions/Logout"]


def test_interrupted_save_keeps_the_saved_token(stub: tuple[Stub, str]) -> None:
    state, url = stub
    interrupted_entry(url, save_first=True)
    assert state.calls == []


REPLICA_ID = "0f9e8d7c6b5a49388776655443322110"
ALICE = UserMappingWant(
    source_user_id="a1", source_name="alice", local_user_id="b1", local_name="Alice"
)


class Replica(Jellyfin):
    """The replica's Jellyfin, whose entry for the source maps Alice."""

    def __init__(self, source_user: str) -> None:
        super().__init__("http://replica")
        self.mapping = {
            "SourceUserId": source_user,
            "LocalUserId": "b1",
            "LocalUserName": "Alice",
            "IsEnabled": True,
        }

    def request(
        self, method: str, path: str, body: object = None, *, timeout: float = 30
    ) -> object:
        assert method == "GET"
        if path == "/System/Info/Public":
            return {"Id": REPLICA_ID}
        assert path == CONFIG
        return {"Servers": [{"ServerId": SOURCE_ID, "UserMappings": [self.mapping]}]}


def mapped_on_source(url: str, password_file: Path, *, source_user: str = "a1") -> Run:
    value = copy.deepcopy(SPEC)
    source = as_object(value["source"])
    source["url"] = url
    as_object(source["syncAccount"])["passwordFile"] = str(password_file)
    spec = parse(value, role="replica", admin_name="admin")
    assert isinstance(spec, Spec), spec
    run = Run(Replica(source_user), spec, role="replica", replica_root=Path("/r"))
    map_users_on_source(run, [ALICE], server_id=SOURCE_ID)
    return run


@pytest.fixture
def sync_password(tmp_path: Path) -> Path:
    path = tmp_path / "sync-password"
    path.write_text("sync-pw\n")
    return path


def source_stub(state: Stub, *entries: JsonObject) -> None:
    state.answers.update(
        {
            "POST /Users/AuthenticateByName": (200, ADMIN),
            f"GET {CONFIG}": (200, {"Servers": list(entries)}),
            f"POST {CONFIG}": (204, None),
            "POST /Sessions/Logout": (204, None),
        }
    )


def test_maps_users_on_the_source_and_signs_out(
    stub: tuple[Stub, str], sync_password: Path
) -> None:
    state, url = stub
    source_stub(state, {"ServerId": REPLICA_ID, "UserMappings": []})
    outcome = mapped_on_source(url, sync_password).outcome()
    assert outcome.changes == ("On the source, mapped replica user Alice for links",)
    assert outcome.attention == ()
    assert state.calls[-2:] == [f"POST {CONFIG}", "POST /Sessions/Logout"]


def test_existing_mapping_on_the_source_is_not_saved_again(
    stub: tuple[Stub, str], sync_password: Path
) -> None:
    state, url = stub
    mapping = {"SourceUserId": "b1", "LocalUserId": "a1", "IsEnabled": True}
    source_stub(state, {"ServerId": REPLICA_ID, "UserMappings": [mapping]})
    outcome = mapped_on_source(url, sync_password).outcome()
    assert outcome.changes == ()
    assert outcome.attention == ()
    assert f"POST {CONFIG}" not in state.calls


def test_user_whose_replica_mapping_conflicts_is_not_mapped_on_the_source(
    stub: tuple[Stub, str], sync_password: Path
) -> None:
    state, url = stub
    source_stub(state, {"ServerId": REPLICA_ID, "UserMappings": []})
    outcome = mapped_on_source(url, sync_password, source_user="family").outcome()
    assert outcome.changes == ()
    assert [a.code for a in outcome.attention] == ["source-unmapped-user"]


def test_source_without_an_entry_for_the_replica(
    stub: tuple[Stub, str], sync_password: Path
) -> None:
    state, url = stub
    source_stub(state)
    outcome = mapped_on_source(url, sync_password).outcome()
    assert [a.code for a in outcome.attention] == ["setup-source-entry-missing"]
    assert state.calls[-1] == "POST /Sessions/Logout"


def test_refused_source_sign_in_is_a_finding(stub: tuple[Stub, str], sync_password: Path) -> None:
    state, url = stub
    state.answers["POST /Users/AuthenticateByName"] = (401, None)
    outcome = mapped_on_source(url, sync_password).outcome()
    [item] = outcome.attention
    assert item.code == "setup-source-mappings" and str(sync_password) in item.fix


def test_source_session_that_stays_open_is_a_finding(
    stub: tuple[Stub, str], sync_password: Path
) -> None:
    state, url = stub
    source_stub(state, {"ServerId": REPLICA_ID, "UserMappings": []})
    state.answers["POST /Sessions/Logout"] = (500, None)
    outcome = mapped_on_source(url, sync_password).outcome()
    assert [a.code for a in outcome.attention] == ["setup-source-session"]
