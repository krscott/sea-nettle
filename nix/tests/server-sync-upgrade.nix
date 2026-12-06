# R-SERVER-7: a working pair moves from the previously pinned Server Sync to the current one, the
# replica first. When changing the pin, set `previous` to the pin it replaces, and replace the steps
# marked "This upgrade", which check what changes between these two versions.
{ pkgs, lib, ... }:

let
  previous = {
    version = "12.2.11.4";
    hash = "sha256-u5uP9m2hi+JnLQ9peAPgO/exSqikF/DECpCFpcpS8P0=";
  };

  pair = import ./pair.nix { inherit pkgs; };

  upgradable =
    { config, ... }:
    {
      options.test.previousServerSync = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      config = {
        sea-nettle.jellyfin.plugins = lib.mkIf config.test.previousServerSync {
          "Server Sync" = lib.mkForce (pkgs.callPackage ../modules/server-sync-release.nix previous);
        };
        specialisation.upgraded.configuration.test.previousServerSync = false;
        environment.systemPackages = [ pkgs.sqlite ];
      };
    };
in
{
  name = "server-sync-upgrade";

  nodes = lib.mapAttrs (_: node: {
    imports = [
      node
      upgradable
    ];
  }) pair.nodes;

  testScript = pair.helpers + ''
    PREVIOUS = "${previous.version}"


    def upgrade(machine, admin):
        """Switches to the current pin, and returns a new administrator token."""
        machine.succeed("/run/current-system/specialisation/upgraded/bin/switch-to-configuration test")
        wait_for_jellyfin(machine)
        token = sign_in(machine, admin, "admin-pw")
        server_sync = plugin(machine, token, SERVER_SYNC)
        assert server_sync["Status"] == "Active" and server_sync["Version"] != PREVIOUS, server_sync
        return token


    def schema(machine):
        return int(machine.succeed("sqlite3 $(find /var/lib/jellyfin -path '*/serversync/sync.db') 'PRAGMA user_version'"))


    def entries(machine, token):
        """A server's peer entries with their mappings, without fields a version adds."""
        mapping_keys = ("SourceLibraryId", "LocalLibraryId", "SourceRootPath", "LocalRootPath", "SourceUserId", "LocalUserId", "IsEnabled", "StorageMode", "FilterMode", "FilteredItems", "ExcludeFromLinkCache")
        entry_keys = ("Key", "Url", "ServerId", "Mode", "IsEnabled", "AllowLinking", "AuthenticatedUserId")
        return [
            {k: e[k] for k in entry_keys}
            | {field: [{k: m[k] for k in mapping_keys if k in m} for m in e[field]] for field in ("LibraryMappings", "UserMappings")}
            for e in server_sync_config(machine, token)["Servers"]
        ]


    def user_data():
        return api(replica, "GET", f"/Items/{clip['Id']}?userId={replica_user('alice')['Id']}", token=replica_admin)["UserData"]


    start_all()
    for machine in [source, replica]:
        write_admin_password(machine, "admin-pw")
        wait_for_jellyfin(machine)
        machine.succeed("systemctl restart jellyfin-initial-admin.service")
    source_admin = sign_in(source, "source-admin", "admin-pw")
    replica_admin = sign_in(replica, "replica-admin", "admin-pw")
    write_secrets_and_media()
    for name in ["alice", "bob"]:
        api(source, "POST", "/Users/New", {"Name": name, "Password": f"{name}-1"}, token=source_admin)

    with subtest("a pair works on the previous Server Sync"):
        assert plugin(replica, replica_admin, SERVER_SYNC)["Version"] == PREVIOUS
        # The version differs from the pin on purpose, so every run has a finding.
        setup(source, source_admin, 3)
        wait_for(lambda: len(movies(source, source_admin, library(source, source_admin, "Movies")["ItemId"])) == 2)
        sign_in(replica, "alice", "alice-1")
        setup(replica, replica_admin, 3)
        setup(source, source_admin, 3)
        assert codes(setup(replica, replica_admin, 3)) == ["server-sync-version"]
        # This upgrade: a pair set up before `setup` mapped users on the source.
        set_entry(source, source_admin, UserMappings=[])
        # This upgrade: a replica seeded before speeds were in Mbps.
        edit_server_sync_config(replica, replica_admin, lambda c: c.update(MaxDownloadSpeed=5, DownloadSpeedUnit="MB"))
        # Without the link cache, each play asks the source.
        set_mapping(replica, replica_admin, ExcludeFromLinkCache=True)
        clip = sync_links()
        alice_token = sign_in(replica, "alice", "alice-1")
        assert plays(alice_token, "alice", clip)
        [source_clip] = [m for m in movies(source, source_admin, library(source, source_admin, "Movies")["ItemId"]) if m["Name"].startswith("Clip")]
        api(source, "POST", f"/UserPlayedItems/{source_clip['Id']}?userId={source_user_id('alice')}", token=source_admin)
        run_task(replica, replica_admin, "ServerSyncInformation")
        assert user_data()["Played"], user_data()

    before = {"source": entries(source, source_admin), "replica": entries(replica, replica_admin)}
    files = link_files()
    old_schema = {machine.name: schema(machine) for machine in [source, replica]}

    with subtest("R-SERVER-7: the upgraded replica keeps its state and plays links from the previous source"):
        replica_admin = upgrade(replica, "replica-admin")
        assert entries(replica, replica_admin) == before["replica"]
        # This upgrade: the speed's unit and the database schema change.
        config = server_sync_config(replica, replica_admin)
        assert (config["MaxDownloadSpeed"], config["DownloadSpeedUnit"]) == (42, "Mbps"), config
        wait_for(lambda: schema(replica) > old_schema["replica"])
        assert link_files() == files and user_data()["Played"]
        alice_token = sign_in(replica, "alice", "alice-1")
        assert plays(alice_token, "alice", clip)

    with subtest("R-PAIR-9, R-SERVER-7: setup on the replica maps its users on the previous source"):
        # This upgrade: the mapping is new.
        report = setup(replica, replica_admin, 0)
        assert report["changes"] == ["On the source, mapped replica user alice for links"], report
        assert plays(alice_token, "alice", clip)
        # Scheduled syncs run while the versions differ.
        run_task(replica, replica_admin, "ServerSyncContent")
        run_task(replica, replica_admin, "ServerSyncInformation")
        assert link_files() == files and user_data()["Played"]
        before["source"] = entries(source, source_admin)

    with subtest("R-SERVER-7: the upgraded pair keeps its state, plays links, and syncs"):
        source_admin = upgrade(source, "source-admin")
        assert entries(source, source_admin) == before["source"]
        # This upgrade: the database schema changes.
        wait_for(lambda: schema(source) > old_schema["source"])
        assert attention(source, source_admin, 0) == []
        assert attention(replica, replica_admin, 0) == []
        assert plays(alice_token, "alice", clip)
        api(source, "POST", f"/UserFavoriteItems/{source_clip['Id']}?userId={source_user_id('alice')}", token=source_admin)
        run_task(replica, replica_admin, "ServerSyncContent")
        run_task(replica, replica_admin, "ServerSyncInformation")
        assert link_files() == files
        assert user_data()["Played"] and user_data()["IsFavorite"], user_data()

    with subtest("R-PAIR-6: a rerun after the upgrade changes nothing"):
        for machine, token in [(source, source_admin), (replica, replica_admin)]:
            assert setup(machine, token, 0)["changes"] == []
  '';
}
