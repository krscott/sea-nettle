# The plugin payload of one Server Sync release.
{
  fetchurl,
  runCommand,
  unzip,
  version,
  hash,
}:

let
  archive = fetchurl {
    url = "https://github.com/JPKribs/jellyfin-plugin-serversync/releases/download/v${version}/jellyfin-plugin-serversync-${version}.zip";
    inherit hash;
  };
in
runCommand "jellyfin-server-sync-${version}" { nativeBuildInputs = [ unzip ]; } ''
  mkdir -p "$out"
  unzip -q ${archive} -d "$out"
''
