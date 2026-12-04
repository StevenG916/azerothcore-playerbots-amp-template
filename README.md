# AzerothCore (Playerbots) — AMP template

An [AMP](https://cubecoders.com/AMP) Generic Module template for a World of Warcraft 3.3.5a (Wrath of the
Lich King) server with AI-controlled bot players:
[AzerothCore, Playerbots fork](https://github.com/mod-playerbots/azerothcore-wotlk) +
[mod-playerbots](https://github.com/mod-playerbots/mod-playerbots).

One instance holds everything: the source and build, the map data, a private MySQL server, the login
server and the world server. No game client is included; players need their own 3.3.5a (build 12340) client.

## What the buttons do

| AMP action | What happens |
|---|---|
| **Update** | Fetches both repositories, compiles them (skipped when nothing changed), downloads the pre-extracted map data, creates the config files and the databases. The first Update is a full compile: 20–60 minutes and about 2 GB of RAM per compile job. |
| **Start** | Starts MySQL (local socket only, no network port), dumps the databases as a restore point, starts the login server, then runs the world server. The first start imports the world database and takes several minutes. |
| **Stop** | Sends `server shutdown 1` (saves characters), then stops the login server and MySQL. |
| **Console** | The world server's own console: `server info`, `account create <name> <password>`, `account set gmlevel <name> 3 -1`, `playerbots rndbot stats`, … |

## Requirements

- Linux x86_64. Run the instance **in a container** (the template asks for `cubecoders/ampbase:ubuntu-24.04`
  and installs the compiler, libraries and MySQL into it). Without a container the same packages must be on the host.
- About 16 GB of RAM free for the first compile at 8 jobs (set *Compile Jobs* lower on a shared host),
  then roughly 6 GB while running with 50–100 bots. About 10 GB of disk.

## First use

1. Create the instance, set **Realm Address** to the server's LAN IP, press **Update**, then **Start**.
2. In the console: `account create <name> <password>`, and for a GM account `account set gmlevel <name> 3 -1`.
3. On the client, put `set realmlist <Realm Address>` in `Data\enUS\realmlist.wtf`.

Ports: 3724/TCP (login) and 8085/TCP (world), or whatever AMP assigned; the instance's port list shows them.

### Letting people in from outside your network

1. Set **Public Address** to a hostname or IP that reaches your router.
2. Forward the Login Port and the World Port (TCP) on the router to this machine.
3. Outside players put the public address in `realmlist.wtf`; players on your own network keep using the LAN address.

The login server hands LAN clients the LAN address and everyone else the public one. Accounts can only be
created from the console, there is no sign-up page. **Failed Logins Before Ban** (default 10) blocks an IP
address for 10 minutes after that many wrong passwords. The module's unauthenticated bot command port is kept off.

## Settings

Settings in the AMP panel are passed to the server as environment overrides, which take priority over the
`.conf` files: realm name and address, bot population, XP and drop rates, map update threads, database
cache size, compile jobs, and which repositories/branches to build.

Everything else is in the instance's File Manager and is yours to edit (never touched again after it is created):

| Path (under `azerothcore/`) | What |
|---|---|
| `source/env/dist/etc/worldserver.conf` | Core game rules |
| `source/env/dist/etc/modules/playerbots.conf` | Bot behaviour |
| `source/env/dist/etc/authserver.conf` | Login server |
| `mysql/my.cnf` | MySQL tuning |
| `logs/` | `Server.log`, `Errors.log`, `Playerbots.log`, `Auth.log`, `authserver-console.log` |
| `backups/<UTC date>/` | Database dumps taken before every start (newest 14 kept) |
| `mysql/data/` | The live database files — do not copy these while the server runs |

## Backups and moving data

- Restore points are plain `mysqldump` files in `backups/`: accounts, characters and bot data, plus the config
  files. The world database is not dumped; it is rebuilt from the source tree.
- Take one now (server running or stopped): `./acore-amp.sh dump`
- Load dumps (server stopped): `./acore-amp.sh import <folder containing acore_auth.sql.gz, acore_characters.sql.gz, acore_playerbots.sql.gz>`.
  This replaces those databases, so it is also how an existing AzerothCore Playerbots server is moved in.
  Every file is checked for completeness first, and the current data is dumped to `backups/` before anything is replaced.
- The dump taken before each start is consistent across all three databases. One taken while the server is running
  is consistent per database only.
- AMP's own instance backup copies the files as they are. Use the dumps in `backups/` to restore, not the
  copied `mysql/data/` of a running server.

## Adding other AzerothCore modules

- Put the module's folder (a git checkout) in `source/modules/` and press Update. The server is recompiled
  with it; the module's `.conf.dist` appears in `source/env/dist/etc/modules/` and its SQL updates are applied at the
  next start. Update never changes the revision of a module you added; only the core and mod-playerbots are fetched.
- A module that needs its own helper program (a bridge process, for example): put an executable file in
  `local/run.d/`. Each file there is started next to the world server and stopped with it, with its output in
  `logs/helper-<name>.log`. It receives `WOW_ROOT` (the `azerothcore` folder) and `WOW_DB_SOCKET` (the MySQL
  socket; the database has no network port) in its environment, and should `exec` its program so the stop
  signal reaches it. Update never touches the `local/` folder.
- Rebuilds are cached: with `ccache` available (it is in the container's package list for new instances; for an
  older instance put a `ccache` binary in `local/bin/`, which is first on the script's PATH), compiled files are
  kept in `source/var/ccache`, and a rebuild after "nothing really changed" takes a minute or two instead of an
  hour. Without it every Update that compiles is a full build, because the container reinstalls its packages at
  each start and their new timestamps make every file look out of date.
- A change of your own to the server's or a module's source: save it as `local/patches/<name>.patch` (a `git diff`),
  where `<name>` is `core` or the module's folder name. Update restores the upstream files, applies the patch again
  and rebuilds when a patch changes. If upstream changes the same lines, Update stops and says which patch to fix.

## Files

- `azerothcore-playerbots.kvp`, `…config.json`, `…metaconfig.json`, `…ports.json`, `…updates.json`, `manifest.json` — the template.
- `acore-amp.sh` — the lifecycle script the template downloads into the instance (`update`, `run`, `dump`, `import`).
