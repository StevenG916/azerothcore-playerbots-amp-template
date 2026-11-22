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
LOGS=$ROOT/logs
BACKUPS=$ROOT/backups
DBDIR=$ROOT/mysql
DBDATA=$DBDIR/data
DBCNF=$DBDIR/my.cnf
DBPID=$DBDIR/mysqld.pid
RUNPID=$ROOT/.run.pid
DBS=(acore_auth acore_characters acore_playerbots acore_world)
SAVED_DBS=(acore_auth acore_characters acore_playerbots)   # world is rebuilt from source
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

db_init() {
  [[ -n $MYSQLD ]] || die "mysqld not found. Install mysql-server-core-8.0 (or newer) or run this instance in a container."
  have mysql && have mysqladmin && have mysqldump || die "mysql client tools not found (mysql-client-core-8.0)."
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
  if [[ ! -d $DBDATA/mysql ]]; then
    log "Creating a new MySQL data directory"
    rm -rf "$DBDATA"
    "$MYSQLD" --no-defaults --initialize-insecure --datadir="$DBDATA" \
      --log-error="$DBDIR/mysql-init.log" || { cat "$DBDIR/mysql-init.log" >&2; die "MySQL initialisation failed."; }
  fi
}

# Starts mysqld if it is not already answering. Sets DB_STARTED=1 when we did.
DB_STARTED=0
db_start() {
  db_init
  if db_alive; then return 0; fi
  rm -f "$SOCK" "$SOCK.lock"
  log "Starting MySQL (local socket only, no network port)"
  "$MYSQLD" --defaults-file="$DBCNF" --datadir="$DBDATA" --socket="$SOCK" \
    --pid-file="$DBPID" --skip-networking --mysqlx=OFF --secure-file-priv=NULL \
    --innodb-buffer-pool-size="${WOW_DB_BUFFER_MB:-2048}M" \
    --log-error="$DBDIR/mysql.log" </dev/null >/dev/null 2>&1 &
  local i pid=$!
  DB_STARTED=1
  for ((i = 0; i < 120; i++)); do
    db_alive && return 0
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  tail -n 30 "$DBDIR/mysql.log" >&2 || true
  die "MySQL did not start (see $DBDIR/mysql.log)."
}

db_stop() {
  db_alive || return 0
  log "Stopping MySQL"
  mysqladmin --no-defaults --protocol=socket -S "$SOCK" -uroot shutdown >/dev/null 2>&1 || true
  local i
  for ((i = 0; i < 120; i++)); do
    db_alive || return 0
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

cmd_dump() {
  local started_here=0 out db
  if ! db_alive; then db_start; started_here=1; fi
  out=$BACKUPS/$(date -u +%Y-%m-%d_%H%M%S)
  mkdir -p "$out"
  for db in "${SAVED_DBS[@]}"; do
    [[ $(table_count "$db") -gt 0 ]] || continue
    mysqldump --no-defaults --protocol=socket -S "$SOCK" -uroot \
      --single-transaction --quick --routines "$db" | gzip > "$out/$db.sql.gz"
  done
  if [[ -d $ETC ]]; then tar -czf "$out/conf.tar.gz" -C "$ETC" --exclude='*.dist' . ; fi
  if [[ -z $(ls -A "$out") ]]; then rmdir "$out"; log "Nothing to dump yet"; else log "Dump written to $out"; fi
  # keep the newest KEEP_DUMPS folders
  { ls -1d "$BACKUPS"/*/ 2>/dev/null || true; } | sort -r | tail -n +"$((KEEP_DUMPS + 1))" | xargs -r rm -rf
  (( started_here )) && db_stop
  return 0
}

cmd_import() {
  local dir=${1:-} db f started_here=0
  [[ -d $dir ]] || die "usage: acore-amp.sh import <directory with acore_*.sql.gz>"
  if [[ -f $RUNPID ]] && kill -0 "$(cat "$RUNPID")" 2>/dev/null; then die "Stop the server before importing."; fi
  if ! db_alive; then db_start; started_here=1; fi
  db_setup
  for db in "${SAVED_DBS[@]}"; do
    f=$dir/$db.sql.gz
    [[ -f $f ]] || { log "No $db.sql.gz in $dir, skipping"; continue; }
    gzip -t "$f" || die "$f is damaged"
    log "Replacing $db with $f"
    sql -e "DROP DATABASE \`$db\`"
    db_setup
    zcat "$f" | sql "$db"
  done
  (( started_here )) && db_stop
  log "Import finished"
}

# ------------------------------------------------------------------ update --

fetch_repo() {   # dir url branch
  local dir=$1 url=$2 branch=$3
  if [[ -d $dir/.git ]]; then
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

cmd_update() {
  local t missing=()
  for t in git clang cmake make curl unzip; do have "$t" || missing+=("$t"); done
  (( ${#missing[@]} == 0 )) || die "Missing build tools: ${missing[*]}. Run this instance in a container, or install AzerothCore's build dependencies on the host."
  mkdir -p "$LOGS" "$BACKUPS"

  fetch_repo "$SRC" "$CORE_REPO" "$CORE_BRANCH"
  fetch_repo "$SRC/modules/mod-playerbots" "$MODULE_REPO" "$MODULE_BRANCH"

  local rev built jobs
  rev="$(git -C "$SRC" rev-parse HEAD) $(git -C "$SRC/modules/mod-playerbots" rev-parse HEAD)"
  built=$(cat "$ROOT/.built-revision" 2>/dev/null || true)
  if [[ $rev == "$built" && -x $BIN/worldserver && -x $BIN/authserver ]]; then
    log "Server is already built from these revisions, skipping the compile"
  else
    jobs=$(build_jobs)
    log "Compiling with $jobs parallel jobs (a full build is roughly 20-60 minutes)"
    printf 'CWARNINGS=OFF\nMTHREADS=%s\n' "$jobs" > "$SRC/conf/config.sh"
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
  local f conf
  for f in "$ETC"/*.conf.dist "$ETC"/modules/*.conf.dist; do
    [[ -f $f ]] || continue
    conf=${f%.dist}
    [[ -f $conf ]] && continue
    cp "$f" "$conf"
    case $(basename "$conf") in
      worldserver.conf)
        set_conf "$conf" PlayerLimit                0     # bots count as players
        set_conf "$conf" Quests.IgnoreAutoAccept    1
        set_conf "$conf" LeaveGroupOnLogout.Enabled 1
        ;;
    esac
    log "Created $(basename "$conf")"
  done

  db_start
  db_setup
  log "Databases ready: $(sql -N -e "SHOW DATABASES LIKE 'acore\_%'" | tr '\n' ' ')"
  (( DB_STARTED )) && db_stop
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
cleanup() {
  trap - EXIT INT TERM
  rm -f "$RUNPID"
  if [[ -n $WORLD_PID ]] && kill -0 "$WORLD_PID" 2>/dev/null; then
    kill -TERM "$WORLD_PID" 2>/dev/null || true
    wait "$WORLD_PID" 2>/dev/null || true
  fi
  if [[ -n $AUTH_PID ]] && kill -0 "$AUTH_PID" 2>/dev/null; then
    kill -TERM "$AUTH_PID" 2>/dev/null || true
    wait "$AUTH_PID" 2>/dev/null || true
  fi
  db_stop
}

cmd_run() {
  [[ -x $BIN/worldserver && -x $BIN/authserver ]] || die "The server is not built yet. Run Update first."
  [[ -f $ETC/worldserver.conf ]] || die "Config files are missing. Run Update first."
  mkdir -p "$LOGS" "$BACKUPS"
  if [[ -f $RUNPID ]] && kill -0 "$(cat "$RUNPID")" 2>/dev/null; then die "This server is already running (pid $(cat "$RUNPID"))."; fi
  echo $$ > "$RUNPID"
  trap cleanup EXIT
  trap 'exit 143' INT TERM

  db_start
  db_setup

  # A restore point before every start; cheap (seconds) once there is data.
  [[ $(table_count acore_characters) -gt 0 ]] && cmd_dump

  # Connection details: always from here, never from the .conf files.
  export AC_LOGIN_DATABASE_INFO=".;$SOCK;acore;acore;acore_auth"
  export AC_WORLD_DATABASE_INFO=".;$SOCK;acore;acore;acore_world"
  export AC_CHARACTER_DATABASE_INFO=".;$SOCK;acore;acore;acore_characters"
  export AC_PLAYERBOTS_DATABASE_INFO=".;$SOCK;acore;acore;acore_playerbots"
  export AC_LOGS_DIR="$LOGS"
  export AC_BEEP_AT_START=0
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

  cd "$BIN"
  log "Starting authserver (log: $LOGS/authserver-console.log)"
  ./authserver </dev/null >"$LOGS/authserver-console.log" 2>&1 &
  AUTH_PID=$!

  # The realm row tells game clients where the world server is. It exists once
  # authserver has imported its database (a few seconds on the first start).
  local i address=${WOW_REALM_ADDRESS:-} name=${WOW_REALM_NAME:-} port=${WOW_WORLD_PORT:-8085}
  [[ $port =~ ^[0-9]+$ ]] || die "World port '$port' is not a number."
  [[ -n $address ]] || address=$(hostname -I 2>/dev/null | awk '{print $1}')
  for ((i = 0; i < 180; i++)); do
    kill -0 "$AUTH_PID" 2>/dev/null || { tail -n 30 "$LOGS/authserver-console.log" >&2; die "authserver exited during startup."; }
    [[ $(sql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='acore_auth' AND table_name='realmlist'") == 1 ]] && break
    sleep 1
  done
  if [[ $address =~ ^[A-Za-z0-9.:-]+$ ]]; then
    sql -e "UPDATE acore_auth.realmlist SET address='$address', port=$port WHERE id=1"
    log "Realm address: $address:$port  (client realmlist.wtf: set realmlist $address)"
  else
    log "WARNING: no usable realm address ('$address'); set Realm Address in the instance settings"
  fi
  if [[ -n $name ]]; then
    sql -e "UPDATE acore_auth.realmlist SET name='$(printf '%s' "$name" | sed "s/[\\\\']//g")' WHERE id=1"
  fi

  log "Starting worldserver (the first start imports the world database and takes several minutes)"
  ./worldserver <&0 &
  WORLD_PID=$!
  local rc=0
  wait "$WORLD_PID" || rc=$?
  WORLD_PID=""
  log "worldserver exited with code $rc"
  exit "$rc"
}

case ${1:-} in
  update) cmd_update ;;
  run)    cmd_run ;;
  dump)   cmd_dump ;;
  import) shift; cmd_import "$@" ;;
  *)      die "usage: acore-amp.sh {update|run|dump|import <dir>}" ;;
esac
