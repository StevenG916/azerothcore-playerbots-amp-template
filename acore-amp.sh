#!/usr/bin/env bash
# AzerothCore + Playerbots under AMP — one script for the whole lifecycle.
#
#   acore-amp.sh update          fetch sources, compile, download map data,
#                                create configs and the database
#   acore-amp.sh run             start MySQL + authserver, run worldserver in
#                                the foreground (its console is this script's
#                                stdin/stdout), shut everything down on exit
#   acore-amp.sh dump            dump accounts/characters/bot data to backups/
#   acore-amp.sh import <dir>    load acore_*.sql.gz dumps from <dir>
#
# Everything lives beside this script (AMP's App.RootDir). Settings arrive as
# WOW_* environment variables; unset or empty means "leave the default alone".
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=$ROOT/source
DIST=$SRC/env/dist
BIN=$DIST/bin
ETC=$DIST/etc
# Tools you add yourself (for example a standalone ccache binary) go in local/bin.
PATH=$ROOT/local/bin:$PATH
LOGS=$ROOT/logs
BACKUPS=$ROOT/backups
DBDIR=$ROOT/mysql
DBDATA=$DBDIR/data
DBCNF=$DBDIR/my.cnf
DBPID=$DBDIR/mysqld.pid
LOCK=$ROOT/.lock
# Dumped in this order so a dump taken while the server runs never holds a
# character whose account is missing (the world database is rebuilt from source).
SAVED_DBS=(acore_playerbots acore_characters acore_auth)
KEEP_DUMPS=${WOW_KEEP_DUMPS:-14}

CORE_REPO=${WOW_CORE_REPO:-https://github.com/mod-playerbots/azerothcore-wotlk.git}
CORE_BRANCH=${WOW_CORE_BRANCH:-Playerbot}
MODULE_REPO=${WOW_MODULE_REPO:-https://github.com/mod-playerbots/mod-playerbots.git}
MODULE_BRANCH=${WOW_MODULE_BRANCH:-master}

# A Unix socket path is limited to ~107 bytes; fall back to /tmp for deep installs.
SOCK=$DBDIR/mysqld.sock
if (( ${#SOCK} > 100 )); then
  SOCK=/tmp/acore-amp-$(printf '%s' "$ROOT" | cksum | cut -d' ' -f1)/mysqld.sock
fi

log()  { printf '[acore-amp] %s\n' "$*"; }
die()  { printf '[acore-amp] ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

MYSQLD=$(command -v mysqld || true)
[[ -n $MYSQLD || ! -x /usr/sbin/mysqld ]] || MYSQLD=/usr/sbin/mysqld

sql()      { mysql --no-defaults --protocol=socket -S "$SOCK" -uroot "$@"; }
db_alive() { mysqladmin --no-defaults --protocol=socket -S "$SOCK" -uroot ping >/dev/null 2>&1; }

# set_conf FILE KEY VALUE — change one "Key = value" line, fail loudly if the
# key is missing or ambiguous so an upstream rename cannot be silently ignored.
set_conf() {
  local file=$1 key=$2 val=$3 pat count
  pat="^${key//./\\.}[[:space:]]*="
  count=$(grep -cE "$pat" "$file" || true)
  [[ $count == 1 ]] || die "$key: expected exactly 1 line in $file, found $count"
  sed -i -E "s|${pat}.*|${key} = ${val}|" "$file"
}

# ---------------------------------------------------------------- database --

# One server (or one import) per instance: an exclusive lock held for the life
# of this script. Children are started with 9>&- so they never keep it.
take_lock() {
  have flock || die "flock not found (package util-linux)."
  exec 9>"$LOCK"
  flock -n 9 || die "$1"
}

db_init() {
  [[ -n $MYSQLD ]] || die "mysqld not found. Install mysql-server-core-8.0 (or newer) or run this instance in a container."
  have mysql && have mysqladmin && have mysqldump || die "mysql client tools not found (mysql-client-core-8.0)."
  [[ ${WOW_DB_BUFFER_MB:-2048} =~ ^[0-9]+$ ]] || die "Database Cache must be a whole number of MB."
  mkdir -p "$DBDIR" "$(dirname "$SOCK")"
  if [[ ! -f $DBCNF ]]; then
    cat > "$DBCNF" <<'EOF'
# MySQL settings for this instance. Edit freely; the socket, data directory,
# buffer pool size and networking are set on the command line by acore-amp.sh.
[mysqld]
skip-log-bin
innodb_io_capacity     = 500
innodb_io_capacity_max = 2500
transaction_isolation  = READ-COMMITTED
max_connections        = 300
EOF
  fi
  [[ -f $DBDATA/mysql.ibd ]] && return 0
  # Never delete an existing data directory: it may hold recoverable game data.
  if [[ -d $DBDATA && -n $(ls -A "$DBDATA" 2>/dev/null) ]]; then
    die "$DBDATA exists but is not a complete MySQL data directory. Move it away to start fresh, or restore it; nothing was changed."
  fi
  log "Creating a new MySQL data directory"
  rm -rf "$DBDATA.new"
  "$MYSQLD" --no-defaults --initialize-insecure --datadir="$DBDATA.new" \
    --log-error="$DBDIR/mysql-init.log" 9>&- || { cat "$DBDIR/mysql-init.log" >&2; die "MySQL initialisation failed."; }
  rmdir "$DBDATA" 2>/dev/null || true
  mv "$DBDATA.new" "$DBDATA"
}

# Starts mysqld if it is not already answering. DB_STARTED=1 means this script
# started it and must stop it again (the exit handler does).
DB_STARTED=0
DB_PID=""
db_start() {
  db_init
  if db_alive; then return 0; fi
  rm -f "$SOCK" "$SOCK.lock"
  log "Starting MySQL (local socket only, no network port)"
  "$MYSQLD" --defaults-file="$DBCNF" --datadir="$DBDATA" --socket="$SOCK" \
    --pid-file="$DBPID" --skip-networking --mysqlx=OFF --secure-file-priv=NULL \
    --innodb-buffer-pool-size="${WOW_DB_BUFFER_MB:-2048}M" \
    --log-error="$DBDIR/mysql.log" </dev/null >/dev/null 2>&1 9>&- &
  DB_PID=$!
  DB_STARTED=1
  local i
  for ((i = 0; i < 120; i++)); do
    db_alive && return 0
    kill -0 "$DB_PID" 2>/dev/null || break
    sleep 1
  done
  tail -n 30 "$DBDIR/mysql.log" >&2 || true
  die "MySQL did not start (see $DBDIR/mysql.log)."
}

db_stop() {
  local i
  if db_alive; then
    log "Stopping MySQL"
    mysqladmin --no-defaults --protocol=socket -S "$SOCK" -uroot shutdown >/dev/null 2>&1 || true
  elif [[ -n $DB_PID ]] && kill -0 "$DB_PID" 2>/dev/null; then
    log "Stopping MySQL (it was still starting)"
    kill -TERM "$DB_PID" 2>/dev/null || true
  else
    return 0
  fi
  for ((i = 0; i < 120; i++)); do
    if [[ -n $DB_PID ]]; then
      kill -0 "$DB_PID" 2>/dev/null || { wait "$DB_PID" 2>/dev/null || true; DB_PID=""; return 0; }
    else
      db_alive || return 0
    fi
    sleep 1
  done
  log "MySQL is still running after 120 seconds"
}

db_setup() {
  sql <<'EOF'
CREATE USER IF NOT EXISTS 'acore'@'localhost' IDENTIFIED BY 'acore';
CREATE DATABASE IF NOT EXISTS `acore_world`      DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS `acore_characters` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS `acore_auth`       DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS `acore_playerbots` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
GRANT ALL PRIVILEGES ON `acore_world`.*      TO 'acore'@'localhost' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON `acore_characters`.* TO 'acore'@'localhost' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON `acore_auth`.*       TO 'acore'@'localhost' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON `acore_playerbots`.* TO 'acore'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;
EOF
}

table_count() { sql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$1'"; }

# A mysqldump file is complete only if it ends with its completion marker.
dump_complete() { gzip -t "$1" 2>/dev/null && zcat "$1" | tail -n 1 | grep -q '^-- Dump completed'; }

# Writes into a hidden work folder and renames it only when every dump is
# complete, so backups/ never holds a half-written restore point.
DUMP_TMP=""
cmd_dump() {
  local out stamp db count n=1 wrote=0 i d
  local -a all=()
  [[ $KEEP_DUMPS =~ ^[1-9][0-9]*$ ]] || die "WOW_KEEP_DUMPS must be a whole number of at least 1."
  db_alive || db_start
  mkdir -p "$BACKUPS"
  stamp=$(date -u +%Y-%m-%d_%H%M%S)
  out=$BACKUPS/$stamp
  while [[ -e $out ]]; do out=$BACKUPS/${stamp}_$((n++)); done
  rm -rf "$BACKUPS"/.partial-*
  DUMP_TMP=$BACKUPS/.partial-$$
  mkdir "$DUMP_TMP"
  for db in "${SAVED_DBS[@]}"; do
    count=$(table_count "$db") || die "Could not read the table list of $db."
    [[ $count =~ ^[0-9]+$ ]] || die "Unexpected table count for $db: '$count'."
    (( count > 0 )) || continue
    mysqldump --no-defaults --protocol=socket -S "$SOCK" -uroot \
      --single-transaction --quick --routines "$db" | gzip > "$DUMP_TMP/$db.sql.gz" || true
    dump_complete "$DUMP_TMP/$db.sql.gz" || die "The dump of $db failed or is incomplete; no restore point was written."
    wrote=1
  done
  if (( ! wrote )); then
    rm -rf "$DUMP_TMP"; DUMP_TMP=""
    log "Nothing to dump yet"
    return 0
  fi
  if [[ -d $ETC ]]; then tar -czf "$DUMP_TMP/conf.tar.gz" -C "$ETC" --exclude='*.dist' . ; fi
  mv "$DUMP_TMP" "$out"; DUMP_TMP=""
  log "Dump written to $out"
  # keep the newest KEEP_DUMPS restore points (the glob sorts oldest first)
  for d in "$BACKUPS"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*/; do
    [[ -d $d ]] && all+=("${d%/}")
  done
  for ((i = 0; i < ${#all[@]} - KEEP_DUMPS; i++)); do rm -rf -- "${all[i]}"; done
  return 0
}

cmd_import() {
  local dir=${1:-} db f
  local -a found=()
  [[ -d $dir ]] || die "usage: acore-amp.sh import <directory with acore_*.sql.gz>"
  take_lock "Stop the server before importing."
  # Check every file before anything is replaced.
  for db in "${SAVED_DBS[@]}"; do
    f=$dir/$db.sql.gz
    [[ -f $f ]] || { log "No $db.sql.gz in $dir, leaving $db as it is"; continue; }
    dump_complete "$f" || die "$f is damaged or not a complete mysqldump file. Nothing was changed."
    found+=("$db")
  done
  (( ${#found[@]} )) || die "No acore_*.sql.gz files found in $dir."
  db_alive || db_start
  db_setup
  log "Saving the current databases before replacing them"
  cmd_dump
  for db in "${found[@]}"; do
    f=$dir/$db.sql.gz
    log "Replacing $db with $f"
    sql -e "DROP DATABASE \`$db\`"
    db_setup
    zcat "$f" | sql "$db" || die "Loading $f failed and $db is now incomplete. The previous data is in the newest folder under $BACKUPS; import that folder to go back."
  done
  log "Import finished"
}

# ------------------------------------------------------------------ update --

# Your own changes to the fetched sources live in local/patches/<name>.patch,
# where <name> is "core" or a module folder name (for example mod-playerbots).
# Update puts the files back as upstream has them and applies the patch again,
# so a patch survives updates, and a patch that no longer fits stops the Update
# with a clear message instead of a half-built server.
patch_for() {    # checkout dir -> patch file path (may not exist)
  local name
  if [[ $1 == "$SRC" ]]; then name=core; else name=$(basename "$1"); fi
  echo "$ROOT/local/patches/$name.patch"
}

apply_local_patch() {    # checkout dir
  local dir=$1 p
  p=$(patch_for "$dir")
  [[ -f $p && -d $dir/.git ]] || return 0
  git -C "$dir" checkout --quiet -- .
  git -C "$dir" apply "$p" \
    || die "$(basename "$p") no longer applies to $(basename "$dir") (upstream changed those lines). Fix or remove $p, then Update again."
  log "Applied local patch $(basename "$p")"
}

fetch_repo() {   # dir url branch
  local dir=$1 url=$2 branch=$3
  if [[ -d $dir/.git ]]; then
    # a patched checkout is put back to upstream first; the patch is applied again afterwards
    if [[ -f $(patch_for "$dir") ]]; then git -C "$dir" checkout --quiet -- .; fi
    git -C "$dir" remote set-url origin "$url"
    git -C "$dir" fetch --quiet origin "$branch"
    git -C "$dir" checkout --quiet -B "$branch" FETCH_HEAD
  else
    git clone --quiet --branch "$branch" "$url" "$dir"
  fi
  log "$(basename "$dir"): $branch @ $(git -C "$dir" rev-parse --short HEAD)"
}

build_jobs() {
  local jobs=${WOW_BUILD_JOBS:-0} cpus ram_gb
  if ! [[ $jobs =~ ^[0-9]+$ ]] || (( jobs < 1 )); then
    cpus=$(nproc)
    ram_gb=$(awk '/MemAvailable/ {printf "%d", $2/1024/1024}' /proc/meminfo)
    jobs=$(( cpus / 2 )); (( jobs >= 1 )) || jobs=1          # leave half the cores for running servers
    (( jobs <= ram_gb / 2 )) || jobs=$(( ram_gb / 2 ))        # about 2 GB of RAM per compile job
    (( jobs >= 1 )) || jobs=1
  fi
  echo "$jobs"
}

# One line naming every module checkout and its revision. Modules you add by
# hand under source/modules are compiled in by the next Update, and an Update
# never changes their revision (only the core and mod-playerbots are fetched).
module_revisions() {
  local d out=""
  for d in "$SRC"/modules/*/; do
    [[ -e ${d}.git ]] || continue
    out+="$(basename "$d")=$(git -C "$d" rev-parse HEAD 2>/dev/null || echo unknown) "
  done
  echo "${out% }"
}

cmd_update() {
  local t missing=()
  for t in git clang cmake make curl unzip; do have "$t" || missing+=("$t"); done
  (( ${#missing[@]} == 0 )) || die "Missing build tools: ${missing[*]}. Run this instance in a container, or install AzerothCore's build dependencies on the host."
  mkdir -p "$LOGS" "$BACKUPS"

  fetch_repo "$SRC" "$CORE_REPO" "$CORE_BRANCH"
  fetch_repo "$SRC/modules/mod-playerbots" "$MODULE_REPO" "$MODULE_BRANCH"

  local rev built jobs
  local d
  apply_local_patch "$SRC"
  for d in "$SRC"/modules/*/; do apply_local_patch "${d%/}"; done
  rev="$(git -C "$SRC" rev-parse HEAD) $(module_revisions)"
  if compgen -G "$ROOT/local/patches/*.patch" >/dev/null; then
    rev+=" patches=$(cat "$ROOT"/local/patches/*.patch | cksum | cut -d' ' -f1)"
  fi
  built=$(cat "$ROOT/.built-revision" 2>/dev/null || true)
  # Earlier versions of this script recorded only the two revisions.
  if [[ $rev != *" "*" "* && $built == "$(git -C "$SRC" rev-parse HEAD) $(git -C "$SRC/modules/mod-playerbots" rev-parse HEAD)" ]]; then
    built=$rev
  fi
  if [[ $rev == "$built" && -x $BIN/worldserver && -x $BIN/authserver ]]; then
    log "Server is already built from these revisions, skipping the compile"
  else
    jobs=$(build_jobs)
    log "Compiling with $jobs parallel jobs (a full build is roughly 20-60 minutes)"
    printf 'CWARNINGS=OFF\nMTHREADS=%s\n' "$jobs" > "$SRC/conf/config.sh"
    # A compile cache (kept in source/var/ccache) turns "everything looks out of date"
    # into a few minutes: the container reinstalls its packages at every start, and
    # their fresh timestamps alone would otherwise force a full recompile.
    if have ccache; then
      printf 'AC_CCACHE=true\nexport CCACHE_MAXSIZE=%s\n' "${WOW_CCACHE_SIZE:-6G}" >> "$SRC/conf/config.sh"
      log "Compile cache: on ($(du -sh "$SRC/var/ccache" 2>/dev/null | cut -f1 || echo empty) so far)"
    fi
    (cd "$SRC" && nice -n 10 ./acore.sh compiler build)
    [[ -x $BIN/worldserver && -x $BIN/authserver ]] || die "Build finished but the server binaries are missing in $BIN."
    echo "$rev" > "$ROOT/.built-revision"
  fi

  log "Checking map data"
  (cd "$SRC" && ./acore.sh client-data)
  for t in dbc maps vmaps mmaps; do
    [[ -d $BIN/$t ]] || die "Map data folder $BIN/$t is missing after the download."
  done

  # Configs are created once from the templates and then belong to the admin.
  # (The build usually creates them already; this covers any it did not.)
  local f conf
  for f in "$ETC"/*.conf.dist "$ETC"/modules/*.conf.dist; do
    [[ -f $f ]] || continue
    conf=${f%.dist}
    [[ -f $conf ]] && continue
    cp "$f" "$conf"
    log "Created $(basename "$conf")"
  done
  # Playerbots' recommended core settings, written once so later edits stick.
  if [[ ! -f $ROOT/.conf-initialised ]]; then
    set_conf "$ETC/worldserver.conf" PlayerLimit                0     # bots count as players
    set_conf "$ETC/worldserver.conf" Quests.IgnoreAutoAccept    1     # bots otherwise miss some quests
    set_conf "$ETC/worldserver.conf" LeaveGroupOnLogout.Enabled 1     # avoids stuck bot groups
    touch "$ROOT/.conf-initialised"
    log "Applied the Playerbots core settings to worldserver.conf"
  fi

  db_start
  db_setup
  log "Databases ready: $(sql -N -e "SHOW DATABASES LIKE 'acore\_%'" | tr '\n' ' ')"
  if (( DB_STARTED )); then db_stop; DB_STARTED=0; fi
  log "Update finished"
}

# --------------------------------------------------------------------- run --

# setting ENV_NAME AC_NAME — pass an AMP setting through as an AzerothCore
# environment override (AC_<KEY> beats the .conf file). Empty = not set.
setting() {
  local v=${!1-}
  [[ -n $v ]] || return 0
  export "$2=$v"
}

AUTH_PID=""
WORLD_PID=""

# Optional helper programs for modules you added yourself (for example a
# bridge process a module needs): every executable file in local/run.d is
# started next to the world server and stopped with it. Each helper gets
# WOW_ROOT and WOW_DB_SOCKET in its environment and should "exec" its program
# so the stop signal reaches it. An Update never touches the local folder.
start_helpers() {
  local f n
  [[ -d $ROOT/local/run.d ]] || return 0
  for f in "$ROOT"/local/run.d/*; do
    [[ -f $f && -x $f ]] || continue
    n=$(basename "$f")
    log "Starting helper $n (log: $LOGS/helper-$n.log)"
    WOW_ROOT=$ROOT WOW_DB_SOCKET=$SOCK "$f" </dev/null >>"$LOGS/helper-$n.log" 2>&1 9>&- &
  done
}

# Runs on every exit, for every command: stop what this script started, in
# order (world server saves first, the database goes last).
on_exit() {
  local rc=$? p
  trap '' INT TERM          # a second signal must not interrupt the cleanup
  trap - EXIT
  for p in "$WORLD_PID" "$AUTH_PID"; do
    [[ -n $p ]] && kill -0 "$p" 2>/dev/null || continue
    kill -TERM "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  for p in $(jobs -p); do       # anything started but not yet recorded
    [[ $p == "$DB_PID" ]] && continue
    kill -TERM "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  if (( DB_STARTED )); then db_stop || true; fi
  if [[ -n $DUMP_TMP && -d $DUMP_TMP ]]; then rm -rf "$DUMP_TMP"; fi
  exit "$rc"
}

cmd_run() {
  [[ -x $BIN/worldserver && -x $BIN/authserver ]] || die "The server is not built yet. Run Update first."
  [[ -f $ETC/worldserver.conf ]] || die "Config files are missing. Run Update first."
  local i address=${WOW_REALM_ADDRESS:-} name=${WOW_REALM_NAME:-} port=${WOW_WORLD_PORT:-8085}
  local public=${WOW_REALM_PUBLIC_ADDRESS:-} mask=${WOW_REALM_SUBNET_MASK:-255.255.255.0} external
  [[ $port =~ ^[0-9]+$ ]] || die "World port '$port' is not a number."
  [[ -z $public || $public =~ ^[A-Za-z0-9.-]+$ ]] || die "Public Address '$public' is not a hostname or IPv4 address."
  [[ $mask =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Subnet mask '$mask' is not valid."
  [[ ${WOW_LOGIN_BAN_AFTER:-0} =~ ^[0-9]+$ ]] || die "Failed Logins Before Ban must be a whole number."
  mkdir -p "$LOGS" "$BACKUPS"
  take_lock "This server is already running (or an import is in progress)."

  db_start
  DB_STARTED=1          # run owns the database: always stop it on exit
  db_setup

  # A restore point before every start; cheap (seconds) once there is data.
  # Nothing is writing yet, so this one is consistent across all databases.
  if [[ $(table_count acore_characters) -gt 0 ]]; then
    ( cmd_dump ) || log "WARNING: the restore point could not be written; starting anyway"
  fi

  # Connection details: always from here, never from the .conf files.
  export AC_LOGIN_DATABASE_INFO=".;$SOCK;acore;acore;acore_auth"
  export AC_WORLD_DATABASE_INFO=".;$SOCK;acore;acore;acore_world"
  export AC_CHARACTER_DATABASE_INFO=".;$SOCK;acore;acore;acore_characters"
  export AC_PLAYERBOTS_DATABASE_INFO=".;$SOCK;acore;acore;acore_playerbots"
  export AC_LOGS_DIR="$LOGS"
  export AC_BEEP_AT_START=0
  export AC_PROCESS_PRIORITY=0            # raising priority is not permitted in a container
  export AC_APPENDER_CONSOLE="1,4,0"      # console logging without colour codes

  setting WOW_WORLD_PORT            AC_WORLD_SERVER_PORT
  setting WOW_AUTH_PORT             AC_REALM_SERVER_PORT
  setting WOW_MAP_THREADS           AC_MAP_UPDATE_THREADS
  setting WOW_XP_KILL               AC_RATE_XP_KILL
  setting WOW_XP_QUEST              AC_RATE_XP_QUEST
  setting WOW_XP_EXPLORE            AC_RATE_XP_EXPLORE
  setting WOW_DROP_MONEY            AC_RATE_DROP_MONEY
  local q
  for q in POOR NORMAL UNCOMMON RARE EPIC; do
    setting WOW_DROP_ITEMS          "AC_RATE_DROP_ITEM_$q"
  done
  setting WOW_BOTS_MIN              AC_PLAYERBOTS_MIN_RANDOM_BOTS
  setting WOW_BOTS_MAX              AC_PLAYERBOTS_MAX_RANDOM_BOTS
  setting WOW_BOTS_NEED_PLAYER      AC_PLAYERBOTS_DISABLED_WITHOUT_REAL_PLAYER
  setting WOW_BOT_XP_RATE           AC_PLAYERBOTS_RANDOM_BOT_XPRATE
  # The module's bot command server accepts commands without a login; keep it off.
  export AC_PLAYERBOTS_COMMAND_SERVER_PORT=${WOW_BOT_COMMAND_PORT:-0}
  # Login server: temporary IP ban after repeated wrong passwords (0 = off).
  setting WOW_LOGIN_BAN_AFTER       AC_WRONG_PASS_MAX_COUNT

  cd "$BIN"
  log "Starting authserver (log: $LOGS/authserver-console.log)"
  ./authserver </dev/null >"$LOGS/authserver-console.log" 2>&1 9>&- &
  AUTH_PID=$!

  # The realm row tells game clients where the world server is. authserver
  # creates it when it imports its database (a few seconds on the first start).
  [[ -n $address ]] || address=$(hostname -I 2>/dev/null | awk '{print $1}')
  for ((i = 0; i < 180; i++)); do
    kill -0 "$AUTH_PID" 2>/dev/null || { tail -n 30 "$LOGS/authserver-console.log" >&2; die "authserver exited during startup."; }
    [[ $(sql -N -e "SELECT COUNT(*) FROM acore_auth.realmlist WHERE id=1" 2>/dev/null || true) == 1 ]] && break
    sleep 1
  done
  (( i < 180 )) || die "authserver did not create its realm entry within 3 minutes (see $LOGS/authserver-console.log)."
  # Clients inside the LAN subnet are sent to the LAN address, everyone else to
  # the public one (which only works once the ports are forwarded on the router).
  if [[ $address =~ ^[A-Za-z0-9.-]+$ ]]; then
    external=${public:-$address}
    sql -e "UPDATE acore_auth.realmlist SET address='$external', localAddress='$address', localSubnetMask='$mask', port=$port WHERE id=1"
    [[ $(sql -N -e "SELECT CONCAT(address,'|',localAddress,'|',port) FROM acore_auth.realmlist WHERE id=1") == "$external|$address|$port" ]] \
      || die "The realm address could not be saved."
    if [[ -n $public ]]; then
      log "Realm address: $address:$port on the LAN, $public:$port from outside (forward TCP ${WOW_AUTH_PORT:-3724} and $port)"
    else
      log "Realm address: $address:$port, LAN only  (client realmlist.wtf: set realmlist $address)"
    fi
  else
    log "WARNING: no usable realm address ('$address'); set Realm Address in the instance settings"
  fi
  if [[ -n $name ]]; then
    name=${name//\\/\\\\}; name=${name//\'/\'\'}      # SQL string escaping
    sql -e "UPDATE acore_auth.realmlist SET name='$name' WHERE id=1"
  fi

  start_helpers
  log "Starting worldserver (the first start imports the world database and takes several minutes)"
  ./worldserver <&0 9>&- &
  WORLD_PID=$!
  local rc=0
  wait "$WORLD_PID" || rc=$?
  WORLD_PID=""
  log "worldserver exited with code $rc"
  exit "$rc"
}

trap on_exit EXIT
trap 'exit 143' INT TERM

case ${1:-} in
  update) cmd_update ;;
  run)    cmd_run ;;
  dump)   cmd_dump ;;
  import) shift; cmd_import "$@" ;;
  *)      die "usage: acore-amp.sh {update|run|dump|import <dir>}" ;;
esac
