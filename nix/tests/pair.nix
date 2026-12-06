# The source and replica Jellyfin that the VM tests share, and their test script helpers. Each
# serves HTTPS through nginx with a test certificate that the other trusts.
{ pkgs }:

let
  certs = pkgs.runCommand "test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir "$out"
    for name in source replica; do
      openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj "/CN=$name" \
        -addext "subjectAltName=DNS:$name" \
        -keyout "$out/$name.key" -out "$out/$name.crt"
    done
  '';

  # Two short videos for the source's media; the setup spec whitelists one.
  media = pkgs.runCommand "test-media" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    mkdir "$out"
    for name in clip other; do
      ffmpeg -loglevel error -f lavfi -i testsrc=duration=3:size=160x120:rate=10 -c:v mpeg4 "$out/$name.mp4"
    done
  '';

  # The same spec on both servers; each `sea-nettle setup` run sets up its own side.
  setupSpec = {
    source = {
      url = "https://source";
      # An administrator, so the watch history of every mapped user syncs.
      syncAccount = {
        name = "replica-sync";
        passwordFile = "/run/replica-sync-password";
        administrator = true;
      };
    };
    replica = {
      url = "https://replica";
      syncAccount = {
        name = "source-sync";
        passwordFile = "/run/source-sync-password";
        administrator = false;
      };
    };
    libraries.movies = {
      name = "Movies";
      type = "movies";
      sourcePath = "/srv/media/movies";
      content.whitelist = [ "Clip (2020)" ];
    };
    # Every replica user is mapped: the source streams links only for mapped users.
    users = {
      alice = { };
      bob = { };
      source-admin = { };
      carol.passwordFile = "/run/carol-password";
    };
    syncHistory = true;
  };

  server = {
    # Jellyfin refuses to start with less than 2 GiB free in its data directory.
    virtualisation.diskSize = 4096;
    virtualisation.memorySize = 2048;
    environment.systemPackages = [ pkgs.util-linux ];
    # The tests re-run activation (R-SERVER-2) and switch Server Sync versions (R-SERVER-7).
    system.switch.enable = true;
    # The test writes the password at runtime, so it never reaches the Nix store (R-SERVER-6).
    sea-nettle.jellyfin.initialAdmin.passwordFile = "/run/jellyfin-admin-password";
    sea-nettle.jellyfin.setup = setupSpec;
    security.pki.certificateFiles = [
      "${certs}/source.crt"
      "${certs}/replica.crt"
    ];
  };

  # nginx stands in for Tailscale Serve's HTTPS proxy.
  https = name: {
    services.nginx = {
      enable = true;
      virtualHosts.${name} = {
        onlySSL = true;
        sslCertificate = "${certs}/${name}.crt";
        sslCertificateKey = "${certs}/${name}.key";
        locations."/".proxyPass = "http://127.0.0.1:8096";
      };
    };
    networking.firewall.allowedTCPPorts = [ 443 ];
  };
in
{
  nodes.source =
    { lib, ... }:
    {
      imports = [
        server
        (https "source")
        ../modules/jellyfin.nix
        ../modules/server-sync.nix
      ];
      sea-nettle.jellyfin = {
        initialAdmin.name = "source-admin";
        mediaDirectory = "/srv/media";
        servePort = 8445;
      };
      systemd.tmpfiles.rules = [ "d /srv/media 0755 root root -" ];

      # Tailscale Serve needs a tailnet, so only its commands are stubbed; the unit keeps its
      # dependencies.
      services.tailscale.enable = true;
      systemd.services.jellyfin-serve.serviceConfig = {
        ExecStart = lib.mkForce "${pkgs.coreutils}/bin/true";
        ExecStop = lib.mkForce "${pkgs.coreutils}/bin/true";
      };
    };

  nodes.replica = {
    imports = [
      server
      (https "replica")
      ../modules/replica.nix
    ];
    # Peer Login's source URL defaults to the setup spec's.
    sea-nettle.jellyfin.initialAdmin.name = "replica-admin";
  };

  # Python for the start of a test script.
  helpers = ''
    import hashlib
    import itertools
    import json
    import shlex
    import time

    PEER_LOGIN = "74c2e693-6ab7-40fa-858d-c752d48cb45c"
    SERVER_SYNC = "ebd650b5-6f4c-4ccb-b10d-23dffb3a7286"
    PEER_PROVIDER = "Jellyfin.Plugin.PeerLogin.PeerAuthenticationProvider"
    ADMIN_PASSWORD_FILE = "/run/jellyfin-admin-password"
    # Password files the setup spec names.
    PASSWORDS = {
        "/run/replica-sync-password": "replica-sync-pw",
        "/run/source-sync-password": "source-sync-pw",
        "/run/carol-password": "carol-1",
    }


    # Jellyfin revokes a user's earlier token when they sign in again from the same device.
    device_ids = itertools.count()


    def api(machine, method, path, body=None, token=None, expect=200, device="vm-test", base="http://127.0.0.1:8096"):
        auth = f'MediaBrowser Client="VM Test", Device="vm", DeviceId="{device}", Version="1"'
        if token:
            auth += f', Token="{token}"'
        cmd = (
            f"curl -sS -o /tmp/body -w '%{{http_code}}' -X {method}"
            f" {shlex.quote(base + path)} -H {shlex.quote('Authorization: ' + auth)}"
        )
        if body is not None:
            cmd += f" -H 'Content-Type: application/json' --data-binary {shlex.quote(json.dumps(body))}"
        status = int(machine.succeed(cmd))
        text = machine.succeed("cat /tmp/body")
        assert status == expect, f"{machine.name} {method} {path}: expected {expect}, got {status}: {text}"
        # Error responses are plain text.
        return json.loads(text) if status < 300 and text.strip() else None


    def sign_in(machine, username, password, expect=200):
        result = api(
            machine,
            "POST",
            "/Users/AuthenticateByName",
            {"Username": username, "Pw": password},
            expect=expect,
            device=f"vm-test-{next(device_ids)}",
        )
        return result["AccessToken"] if expect == 200 else None


    def wait_for_jellyfin(machine):
        machine.wait_for_unit("jellyfin.service")
        machine.wait_for_open_port(8096)
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:8096/health | grep Healthy")


    def restart_jellyfin(machine):
        machine.succeed("systemctl restart jellyfin.service")
        wait_for_jellyfin(machine)


    def write_secret(machine, path, password):
        machine.succeed(f"(umask 077; printf '%s\\n' {shlex.quote(password)} >{path})")


    def write_admin_password(machine, password):
        write_secret(machine, ADMIN_PASSWORD_FILE, password)


    def wizard_completed(machine):
        return api(machine, "GET", "/System/Info/Public")["StartupWizardCompleted"]


    def unit_time(machine, unit, prop):
        return int(machine.succeed(f"systemctl show -P {prop} {unit}"))


    def admin_log(machine):
        return machine.succeed("journalctl -b -o cat -u jellyfin-initial-admin.service")


    def source_user_id(name):
        return next(u["Id"] for u in api(source, "GET", "/Users", token=source_admin) if u["Name"] == name)


    def replica_user(name):
        return next(u for u in api(replica, "GET", "/Users", token=replica_admin) if u["Name"] == name)


    def plugin(machine, token, plugin_id):
        return next(p for p in api(machine, "GET", "/Plugins", token=token) if p["Id"].replace("-", "") == plugin_id.replace("-", ""))


    def server_sync_config(machine, token):
        return api(machine, "GET", f"/Plugins/{SERVER_SYNC}/Configuration", token=token)


    def edit_server_sync_config(machine, token, edit):
        # Posts stored keys back as read, encrypted; Server Sync keeps them while URLs are unchanged.
        config = server_sync_config(machine, token)
        edit(config)
        api(machine, "POST", f"/Plugins/{SERVER_SYNC}/Configuration", config, token=token, expect=204)


    def set_entry(machine, token, **fields):
        edit_server_sync_config(machine, token, lambda c: c["Servers"][0].update(fields))


    def set_mapping(machine, token, **fields):
        edit_server_sync_config(machine, token, lambda c: c["Servers"][0]["LibraryMappings"][0].update(fields))


    def stable_server_sync_config(machine, token):
        # Server Sync's tasks stamp their last run times.
        return {k: v for k, v in server_sync_config(machine, token).items() if not k.startswith("Last")}


    def configuration(machine, token):
        """What `sea-nettle status`, and a `sea-nettle setup` with nothing to do, leave unchanged
        (R-PAIR-1, R-PAIR-6)."""
        active = plugin(machine, token, SERVER_SYNC)["Status"] == "Active"
        # Jellyfin's sign-in bookkeeping: every sign-in, including the command's own, updates
        # these, and a failed one counts toward lockout.
        users = []
        for user in api(machine, "GET", "/Users", token=token):
            user = {k: v for k, v in user.items() if k not in ("LastLoginDate", "LastActivityDate")}
            user["Policy"] = {k: v for k, v in user["Policy"].items() if k != "InvalidLoginAttemptCount"}
            users.append(user)
        return (
            stable_server_sync_config(machine, token) if active else None,
            users,
            api(machine, "GET", "/Library/VirtualFolders", token=token),
        )


    # Everything the commands printed, for R-PAIR-2.
    outputs = []


    def no_own_session(machine, token):
        """R-PAIR-3: the run's own session has ended."""
        devices = api(machine, "GET", "/Devices", token=token)["Items"]
        assert not [d for d in devices if d.get("AppName") == "sea-nettle"], devices
        sessions = api(machine, "GET", "/Sessions", token=token)
        assert not [s for s in sessions if s.get("Client") == "sea-nettle"], sessions


    def status(machine, token, expect, text=False):
        """Runs `sea-nettle status` and returns its output; checks R-PAIR-1 and R-PAIR-3 around every run."""
        before = configuration(machine, token)
        flags = "" if text else " --json"
        code, out = machine.execute(f"sea-nettle status{flags} 2>/tmp/status-stderr")
        err = machine.succeed("cat /tmp/status-stderr")
        outputs.append(out + err)
        assert code == expect, f"{machine.name}: status exited {code}, expected {expect}: {out}{err}"
        assert configuration(machine, token) == before, f"{machine.name}: status changed the configuration"
        no_own_session(machine, token)
        if text or code not in (0, 3):
            # A failed run prints its error to stderr.
            return out + err
        return json.loads(out)


    def attention(machine, token, expect):
        """The attention codes of a status report."""
        return codes(status(machine, token, expect))


    def codes(report):
        return sorted(a["code"] for a in report["attention"])


    def setup(machine, token, expect, command="sea-nettle setup --json"):
        """Runs `sea-nettle setup` and returns its report, or its output if it failed."""
        code, out = machine.execute(f"{command} 2>/tmp/setup-stderr")
        err = machine.succeed("cat /tmp/setup-stderr")
        outputs.append(out + err)
        assert code == expect, f"{machine.name}: setup exited {code}, expected {expect}: {out}{err}"
        no_own_session(machine, token)
        return json.loads(out) if code in (0, 3) else out + err


    def wait_for(condition, timeout=300):
        deadline = time.monotonic() + timeout
        while not condition():
            assert time.monotonic() < deadline, "timed out"
            time.sleep(2)


    def replica_entry():
        return server_sync_config(replica, replica_admin)["Servers"][0]


    def library(machine, token, name):
        return next(l for l in api(machine, "GET", "/Library/VirtualFolders", token=token) if l["Name"] == name)


    def movies(machine, token, library_id):
        return api(machine, "GET", f"/Items?ParentId={library_id}&Recursive=true&IncludeItemTypes=Movie", token=token)["Items"]


    def write_secrets_and_media():
        """What the setup spec needs on the hosts."""
        for machine in [source, replica]:
            for path, password in PASSWORDS.items():
                write_secret(machine, path, password)
        source.succeed(
            "mkdir -p '/srv/media/movies/Clip (2020)' '/srv/media/movies/Other (2021)'"
            " && cp ${media}/clip.mp4 '/srv/media/movies/Clip (2020)/Clip (2020).mp4'"
            " && cp ${media}/other.mp4 '/srv/media/movies/Other (2021)/Other (2021).mp4'"
        )


    def run_task(machine, token, key):
        """Runs a Jellyfin scheduled task to its end."""
        task = next(t for t in api(machine, "GET", "/ScheduledTasks", token=token) if t["Key"] == key)
        current = lambda: api(machine, "GET", f"/ScheduledTasks/{task['Id']}", token=token)
        wait_for(lambda: current()["State"] == "Idle")
        before = current().get("LastExecutionResult")
        api(machine, "POST", f"/ScheduledTasks/Running/{task['Id']}", token=token, expect=204)
        wait_for(lambda: current()["State"] == "Idle" and current().get("LastExecutionResult") != before)
        result = current()["LastExecutionResult"]
        assert result["Status"] == "Completed", result


    def link_files():
        return replica.succeed("find /var/lib/jellyfin/replica/movies -name '*.strm'").strip().splitlines()


    def sync_links():
        """Syncs content to the replica, and returns the one linked movie there."""
        run_task(replica, replica_admin, "ServerSyncContent")
        assert link_files() == ["/var/lib/jellyfin/replica/movies/Clip (2020)/Clip (2020).strm"], replica.succeed("find /var/lib/jellyfin/replica")
        library_id = library(replica, replica_admin, "Movies")["ItemId"]
        api(replica, "POST", "/Library/Refresh", token=replica_admin, expect=204)
        wait_for(lambda: movies(replica, replica_admin, library_id))
        [clip] = movies(replica, replica_admin, library_id)
        return clip


    def plays(token, name, clip):
        """Whether a replica user can stream the linked movie, whole."""
        # A player asks for playback info first; then the replica asks the source whether the user may
        # stream. A refusal there can be an error or an empty answer, so only the stream decides.
        auth = f'Authorization: MediaBrowser Client="VM Test", Device="vm", DeviceId="vm-{name}", Version="1", Token="{token}"'
        replica.succeed("rm -f /tmp/clip.mp4")
        replica.execute(
            f"curl -s -o /dev/null -H {shlex.quote(auth)} -H 'Content-Type: application/json' --data '{{}}'"
            f" 'http://127.0.0.1:8096/Items/{clip['Id']}/PlaybackInfo?userId={replica_user(name)['Id']}'"
        )
        code, _ = replica.execute(
            f"curl -sf -o /tmp/clip.mp4 -H {shlex.quote(auth)} 'http://127.0.0.1:8096/Videos/{clip['Id']}/stream?static=true'"
        )
        if code != 0:
            return False
        expected = hashlib.sha256(open("${media}/clip.mp4", "rb").read()).hexdigest()
        assert replica.succeed("sha256sum /tmp/clip.mp4").split()[0] == expected
        return True


    def allow_playback(name, allowed):
        """Sets whether a source user may play media."""
        user = api(source, "GET", f"/Users/{source_user_id(name)}", token=source_admin)
        policy = dict(user["Policy"], EnableMediaPlayback=allowed)
        api(source, "POST", f"/Users/{user['Id']}/Policy", policy, token=source_admin, expect=204)

  '';
}
