#!/usr/bin/env bash
# dut_ab.sh -- measure the mysql-8.4 SVE2 utf8mb4_0900_ai_ci patch on a DUT: distro package vs PPA.
#
#   control = Ubuntu's mysql-server                        banner: ...-0ubuntu0.26.04.2
#   patched = ppa:mitchellaugustin/agentic-perf-analysis   version: 8.4.13-0ubuntu0.26.04.2+agenticperfproposal
#
# Self-contained: the sysbench workload (sb_strcoll.lua) is embedded below and written into the
# results directory at run time, so every result set carries the exact harness that produced it.
#
# WHAT IT DOES
#   1. preflight   : installs what is missing (sysbench, mysql-server/client, python3,
#                    software-properties-common), starts the server if it is stopped, finds a working
#                    login, then checks SVE2 / patch symbol / load / governor / disk / sudo
#   2. prepare     : creates the dataset ONCE. Both arms reuse it -- the data is never re-randomised.
#   3. run ctl     : REPEATS rounds x every workload against the unpatched package
#   4. install PPA : add-apt-repository, upgrade, and VERIFY the running server's banner changed
#   5. run pat     : REPEATS rounds, identical settings, identical data
#   6. (optional)  : downgrade and re-measure control (A/B/A) to catch machine drift
#   7. analyze     : per workload -- median, CV, Mann-Whitney U, bootstrap 95% CI on the ratio
#
# WHY THE CONTROLS ARE NON-NEGOTIABLE. Both arms here are one and the same server instance at
# different times, so unlike a two-build-tree A/B they cannot be interleaved and arm-order effects
# cannot be diffed away. Attribution therefore rests on controls built into the schema: every table
# carries `s` (utf8mb4_0900_ai_ci) and `s_bin` (utf8mb4_bin) holding BYTE-IDENTICAL values with
# equivalent indexes. The b* workloads run the same queries over the same pages through a comparator
# this patch cannot reach. If they move, nothing on the patched column is attributable, and analyze
# says so in the VERDICT line. The first run of this harness on real hardware produced 1.19-1.20x on
# exactly these controls from an environment artefact; that is what caught it (findings.md S8).
#
# WHAT TO EXPECT (DGX Spark, reports/mysql-8.4/findings.md S8):
#   COUNT(DISTINCT varchar) 2.5-3.7x | = and IN (8) on prefix-shared ASCII keys 1.18-1.70x
#   index lookups on random keys 1.02-1.05x | filesort ORDER BY 1.00 (it compares strnxfrm sort
#   keys, never strnncoll) | anything integer 1.00.
#   A general OLTP suite shows ~1.02 and that is the truth, not a failed measurement.
#
# Usage
#   ./dut_ab.sh all            the whole thing (recommended; ~2.5 h at the defaults below)
#   ./dut_ab.sh quick          3 rounds x 6 workloads -- prove it works, ~15 min
#   ./dut_ab.sh probe          SAME binary, two CPU sets. Run this on an unfamiliar box FIRST.
#   ./dut_ab.sh run ctl|pat    measure one arm only (resumes after Ctrl-C; pairs with STAMP)
#   ./dut_ab.sh analyze        re-render reports from stored raw data (no server needed)
#   ./dut_ab.sh deps           install/verify the dependencies only (sysbench, mysql-server, ...)
#   ./dut_ab.sh mysql-check    check the local MySQL login without starting the service or changing data
#   ./dut_ab.sh status         what has been measured so far
#   ./dut_ab.sh selftest       validate the analyzer against synthetic data (no MySQL needed)
#   ./dut_ab.sh clean          drop the test database and remove the config drop-ins
#
# Tunables (environment):
#   REPEATS(10) RUNTIME(15) THREADS(4) TABLES(8) TABLE_SIZE(100000) STR_LEN(60)
#   WORKLOADS  SHAPE(random|collide)  BUFFER_POOL(1G)  PPA  DO_ABA(0)  RESULTS_DIR  STAMP
#   PATCH_VERSION(8.4.13-0ubuntu0.26.04.2+agenticperfproposal) exact patched package and server version
#     all/quick also require the matching stock revision (PATCH_VERSION without the +suffix).
#     If needed, they install it from the configured Ubuntu archive before preparing the data.
#   CONTROL_SNAPSHOT   optional Ubuntu archive snapshot for stock install and rollback only.
#     The patched install refreshes and uses the live PPA, never the snapshot.
#     For the default patch on Ubuntu 26.04, use CONTROL_SNAPSHOT=20261120T000000Z
#     if the live archive has superseded stock .2. Keep this set for standalone install-distro too.
#   CLIENT_CORES   taskset list for the sysbench client (empty = unpinned)
#   SERVER_CPUS    systemd AllowedCPUs for mysqld, e.g. "5-8" (empty = leave the server unpinned)
#   DRY_RUN(0)     print the apt commands instead of running them (use before letting it near a DUT)
#   FORCE_DEPS(0)  reinstall dependencies even when they look present
#   MYSQL_BENCH_USER(root) MYSQL_BENCH_PASS MYSQL_BENCH_SOCKET MYSQL_BIN MYSQLD_BIN
#
# DEPENDENCIES are installed automatically (needs passwordless sudo): sysbench, mysql-server +
# mysql-client, python3, util-linux, and software-properties-common + gnupg + dirmngr + ca-certificates
# for add-apt-repository. Missing things are decided by CAPABILITY (command -v), not package name, and
# re-tested after installing, because "mysql-server" is a metapackage whose versioned binaries get
# renamed between releases. There is deliberately NO mariadb fallback: this patch is MySQL-specific, so
# silently measuring MariaDB would be a confident lie -- it dies and tells you instead.
set -uo pipefail
# Never let a package script block on a question this script cannot answer. Purging a MySQL package with
# the default frontend, and no terminal, deadlocks forever inside dpkg's postrm -- seen directly, and it
# leaves the package database half-purged. Defaults are taken silently instead, and --force-conf* below
# keeps conffiles from prompting too. NOTE: this export is only a backstop -- sudo strips DEBIAN_FRONTEND
# (verified: `sudo env | grep -c DEBIAN_FRONTEND` = 0), so every sudo'd apt-get call must also carry the
# `DEBIAN_FRONTEND=noninteractive` prefix, or this protection does not exist.
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------- tunables
PPA=${PPA:-mitchellaugustin/agentic-perf-analysis}
PATCH_TOKEN=${PATCH_TOKEN:-agenticperfproposal}
PATCH_VERSION=${PATCH_VERSION:-8.4.13-0ubuntu0.26.04.2+agenticperfproposal}
CONTROL_SNAPSHOT=${CONTROL_SNAPSHOT:-}
TABLES=${TABLES:-8}
TABLE_SIZE=${TABLE_SIZE:-100000}
STR_LEN=${STR_LEN:-60}
THREADS=${THREADS:-4}
RUNTIME=${RUNTIME:-15}
REPEATS=${REPEATS:-10}                       # the user asked for 10 rounds per workload per arm
SBDB=${SBDB:-sbtest}
BUFFER_POOL=${BUFFER_POOL:-1G}
CONTROL_SLACK=${CONTROL_SLACK:-0.02}         # a control may drift this far and still be "clean"
SHAPE=${SHAPE:-random}
DO_ABA=${DO_ABA:-0}                          # 1 = also re-run control after the patched arm
FULL_WL=${WORKLOADS:-"index equal inlist sort group distinct bindex bequal binlist bsort bdistinct intctl"}
CLIENT_CORES=${CLIENT_CORES:-}
SERVER_CPUS=${SERVER_CPUS:-}
DRY_RUN=${DRY_RUN:-0}                            # 1 = show what dependencies would be installed, touch nothing
FORCE_DEPS=${FORCE_DEPS:-0}                      # 1 = reinstall dependencies even if they look present
STAMP=${STAMP:-$(date +%Y%m%d-%H%M%S)-$(hostname -s 2>/dev/null || echo host)}
RESULTS_DIR=${RESULTS_DIR:-$HOME/agentic-mysql-bench/$STAMP}
RAW=$RESULTS_DIR/raw
ENV_D=$RESULTS_DIR/env
LUA=$RESULTS_DIR/sb_strcoll.lua
DROPIN=/etc/mysql/conf.d/z-agentic-bench.cnf
CPU_DROPIN=/etc/systemd/system/mysql.service.d/z-agentic-bench-cpus.conf
CTL_NAMES=$ENV_D/ctl-packages.txt
CTL_PINS=$ENV_D/ctl-pins.txt
# NB: directories are created on demand (write_lua, sb_run, run_arm, analyze) so that `status` and the
# usage banner never leave an empty results tree behind in $HOME.

log() { echo "[$(date -u +%FT%TZ)] $*"; }
die() { log "FATAL: $*"; exit 1; }
ensure_dirs() { mkdir -p "$RESULTS_DIR" "$ENV_D"; }

# ---------------------------------------------------------------- mysql plumbing
# The packaged server authenticates OS-root over the unix socket (auth_socket), so running the
# client as root needs no password. Hence the sudo below -- sysbench MUST run under sudo too, or
# auth_socket rejects it: it matches on the OS user, and your login name is not root.
SB_USER=${MYSQL_BENCH_USER:-root}
SB_PASS=${MYSQL_BENCH_PASS-}
SB_SOCKET=${MYSQL_BENCH_SOCKET:-}
MYSQL_BIN=${MYSQL_BIN:-mysql}
MYSQLD_BIN=${MYSQLD_BIN:-mysqld}
ADMIN_WAY=root
ADMIN_READY=0

mysql_cli() {
  local args=(-N -B --protocol=SOCKET --host=localhost --connect-timeout=3)
  [ -n "$SB_SOCKET" ] && args+=(--socket="$SB_SOCKET")
  case "$ADMIN_WAY" in
    debian)
      # Debian/Ubuntu ship a maintenance account with full privileges; its options (user, password,
      # socket) live in a root-readable file the client can read directly.
      sudo "$MYSQL_BIN" --defaults-file=/etc/mysql/debian.cnf --no-login-paths "${args[@]}" "$@" ;;
    *)
      [ -n "$SB_PASS" ] && args+=(-p"$SB_PASS")
      sudo "$MYSQL_BIN" --no-login-paths -u "$SB_USER" "${args[@]}" "$@" ;;
  esac
}
mysql_unit() {
  if [ "$(sudo systemctl show -p LoadState --value mysql.service)" = not-found ]; then
    echo mysqld.service
  else
    echo mysql.service
  fi
}

service_error() {
  sudo journalctl -u "$1" -n 20 --no-pager >&2
  die "could not $2 $1; check the journal above and verify the full mysql-server package is installed"
}

stop_server()  { sudo systemctl stop  mysql 2>/dev/null || sudo systemctl stop  mysqld 2>/dev/null || true; }
restart_server() {
  local unit; unit=$(mysql_unit)
  sudo systemctl restart "$unit" || service_error "$unit" restart
  if [ "$ADMIN_READY" = 1 ]; then
    wait_for_mysql 60 || die "MySQL did not accept the previously working login after restart: $MYSQL_ERROR"
  else
    ensure_admin_auth check
  fi
}

# Version of the RUNNING server. Not of the binary on disk: those two disagree more often than you
# would like after a package swap that left an old instance resident.
running_version() { mysql_cli -e "SELECT @@version" 2>/dev/null | tail -1; }
norm_version()    { echo "${1%%+*}"; }         # strip +suffix so the two arms' versions compare equal

# Is the patch actually in the installed binary? The fast path is in an anonymous namespace, so it
# may be a local symbol: try nm, then the ELF symtab.
patch_symbol_present() {
  local bin; bin=$(command -v "$MYSQLD_BIN" || true)
  [ -n "$bin" ] || { echo "no-mysqld"; return; }
  local n
  n=$(nm -C "$bin" 2>/dev/null | grep -c 'my_strnncoll_uca900_ascii_fast'); [ "${n:-0}" -gt 0 ] && { echo yes; return; }
  n=$(readelf -sW "$bin" 2>/dev/null | grep -c 'my_strnncoll_uca900_ascii_fast'); [ "${n:-0}" -gt 0 ] && { echo yes; return; }
  echo no
}

# ---------------------------------------------------------------- CPU placement
# detect_big_cores: print THREADS cpu ids with the highest advertised frequency (then capacity).
detect_big_cores() {
  local n c f cap out=()
  n=$(nproc)
  for c in $(seq 0 $((n - 1))); do
    f=$(cat "/sys/devices/system/cpu/cpu$c/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo 0)
    cap=$(cat "/sys/devices/system/cpu/cpu$c/cpu_capacity" 2>/dev/null || echo 0)
    out+=("$(printf '%012d:%012d:%03d' "$f" "$cap" "$c")")
  done
  printf '%s\n' "${out[@]}" | sort -r | head -n "$THREADS" | awk -F: '{print $3+0}' | sort -n | paste -sd, -
}
BIG_CORES=$(detect_big_cores)
CLIENT_CORES=${CLIENT_CORES:-$BIG_CORES}

client_prefix() {  # how to launch sysbench: sudo (auth_socket) + optional pinning + resource courtesy
  local p=("sudo")
  [ -n "$CLIENT_CORES" ] && p+=(taskset -c "$CLIENT_CORES")
  p+=(nice -n 10 ionice -c3)
  echo "${p[*]}"
}

# Pinning the SERVER is how the biggest confound I found gets in, so it is opt-in and logged.
apply_server_cpus() {
  if [ -n "$SERVER_CPUS" ]; then
    sudo mkdir -p "$(dirname "$CPU_DROPIN")"
    printf '[Service]\nAllowedCPUs=%s\n' "$SERVER_CPUS" | sudo tee "$CPU_DROPIN" >/dev/null
    sudo systemctl daemon-reload
    log "mysqld restricted to CPUs [$SERVER_CPUS] via $CPU_DROPIN"
  else
    [ -f "$CPU_DROPIN" ] && { sudo rm -f "$CPU_DROPIN"; sudo systemctl daemon-reload; log "server CPU restriction removed"; }
  fi
}

# ---------------------------------------------------------------- embedded workload
write_lua() {
  mkdir -p "$(dirname "$LUA")"
  cat > "$LUA" <<'LUAEOF'
-- sb_strcoll.lua -- sysbench workload that puts my_strnncoll_uca_900() on the critical path.
--
-- Stock `sysbench oltp_read_only` CANNOT measure this patch. Its schema is
-- (id INT PK, k INT, c CHAR(120), padding CHAR(60)) with KEY k_1(k): every predicate, GROUP BY and
-- ORDER BY is on an INTEGER, and the CHAR columns appear only in the SELECT list -- transmitted,
-- never compared. my_strnncoll_uca_900 runs via InnoDB key comparison (rem0cmp.cc -> strnncollsp)
-- and via filesort, so a stock run returns 1.00x and means nothing.
--
-- FOUR CONDITIONS, or the benchmark is a null by construction:
--   1. collation utf8mb4_0900_ai_ci  (spelled out per column so a server override cannot change it)
--   2. the compared value must be a KEY: secondary index, ORDER BY/GROUP BY, or = / IN
--   3. the data must be PRINTABLE ASCII (0x20-0x7e): the fast path is the single-weight ASCII case
--      and correctly declines on accented or multibyte text
--   4. the working set must be resident (buffer pool), or you are measuring I/O
--
-- DATA SHAPE (--data_shape):
--   random  = unique keys diverging in byte 1 (the realistic tier)
--   collide = long shared prefix, differing only in the last 8 bytes (the stress tier: forces deep
--             comparisons, which is where a bulk equal-byte skip can pay)
-- Run BOTH. They answer different questions and a single number across both is meaningless.
--
-- CONTROLS: s and s_bin hold BYTE-IDENTICAL values with equivalent indexes and differ only in
-- collation, so the b* workloads are the same queries through a comparator the patch cannot reach.
-- intctl is integer-only. `distinct` is an OBSERVATION, not a control: DISTINCT deduplicates through
-- a temp table with a UNIQUE index, which compares with strnncoll, so it can legitimately move.
--
-- sysbench 1.0.20 prepared-statement API (note: bind_values does NOT exist in this version):
--   st = con:prepare(sql); p = st:bind_create(sysbench.sql.type.VARCHAR, len); st:bind_param(p);
--   p:set(v); st:execute()

local ALPHABET = " 0123456789" ..                  -- printable ASCII minus the 4 needing SQL escapes
                 "abcdefghijklmnopqrstuvwxyz" ..    -- (no '  "  `  \)
                 "ABCDEFGHIJKLMNOPQRSTUVWXYZ" ..
                 "!#$%&()*+,-./:;<=>?@[]^_{|}~"
local ALEN = #ALPHABET
local TY = sysbench.sql.type

sysbench.cmdline.options = {
   tables            = { "Number of sbtest tables", 8 },
   table_size        = { "Rows per table", 100000 },
   str_len           = { "Length of the compared VARCHAR (bytes)", 60 },
   workload          = { "index|equal|inlist|sort|group|distinct|bindex|bequal|binlist|bsort|bdistinct|intctl", "index" },
   data_shape        = { "random (realistic) | collide (stress)", "random" },
   distinct_prefixes = { "collide shape: number of shared prefixes", 256 },
}

-- fields: SQL template (%c% = string column, %t% = table), bind types (S=VARCHAR, I=INT), column
local DEF = {
   index     = { "SELECT %c% FROM %t% WHERE %c% BETWEEN ? AND ? ORDER BY %c%", "SS",       "s" },
   equal     = { "SELECT id FROM %t% WHERE %c% = ?",                            "S",        "s" },
   inlist    = { "SELECT id FROM %t% WHERE %c% IN (?,?,?,?,?,?,?,?)",           "SSSSSSSS", "s" },
   sort      = { "SELECT %c% FROM %t% ORDER BY LEFT(%c%, ?) LIMIT 999999",      "I",        "s" },
   group     = { "SELECT %c%, COUNT(*) FROM %t% WHERE k BETWEEN ? AND ? GROUP BY %c% ORDER BY %c%", "II", "s" },
   distinct  = { "SELECT COUNT(DISTINCT %c%) FROM %t%",                         "",         "s" },
   bindex    = { "SELECT %c% FROM %t% WHERE %c% BETWEEN ? AND ? ORDER BY %c%",  "SS",       "s_bin" },
   bequal    = { "SELECT id FROM %t% WHERE %c% = ?",                             "S",        "s_bin" },
   binlist   = { "SELECT id FROM %t% WHERE %c% IN (?,?,?,?,?,?,?,?)",           "SSSSSSSS", "s_bin" },
   bsort     = { "SELECT %c% FROM %t% ORDER BY LEFT(%c%, ?) LIMIT 999999",      "I",        "s_bin" },
   bdistinct = { "SELECT COUNT(DISTINCT %c%) FROM %t%",                         "",         "s_bin" },
   intctl    = { "SELECT SUM(k) FROM %t% WHERE id BETWEEN ? AND ?",              "II",       nil },
}

local function achr(i) return string.sub(ALPHABET, i, i) end

local function enc(n, width)
   local t = {}
   for i = width, 1, -1 do
      local m = n % ALEN
      t[i] = achr(m + 1)
      n = math.floor(n / ALEN)
   end
   return table.concat(t)
end

-- Deterministic key for (table, row id). Both arms, and every query, reconstruct exactly the string
-- that is stored -- which is what makes an equality lookup a real hit instead of a miss.
local function key_for(tid, id)
   local len = sysbench.opt.str_len
   if sysbench.opt.data_shape == "collide" then
      local pfx = "P" .. (id % sysbench.opt.distinct_prefixes) .. "-"
      local fill = len - #pfx - 8
      if fill < 0 then fill = 0 end
      return pfx .. string.rep(" ", fill) .. enc(tid * 1000003 + id, 8)
   end
   local t = {}
   for i = 1, len do t[i] = achr(sysbench.rand.uniform(1, ALEN)) end
   return table.concat(t)
end

local con, st, params, w

function thread_init()
   con = sysbench.sql.driver():connect()
   w = sysbench.opt.workload
   local d = DEF[w]
   if not d then error("unknown --workload=" .. tostring(w) .. " (see header for the list)") end
   local col = d[3] or "s"
   local tbl = "sbtest" .. ((sysbench.tid % sysbench.opt.tables) + 1)
   st = con:prepare(d[1]:gsub("%%c%%", col):gsub("%%t%%", tbl))
   params = {}
   for i = 1, #d[2] do
      if d[2]:sub(i, i) == "S" then params[i] = st:bind_create(TY.VARCHAR, 255)
      else params[i] = st:bind_create(TY.INT) end
   end
   if #params > 0 then st:bind_param(table.unpack(params)) end
end

function thread_done() if con then con:disconnect() end end

local function rid() return sysbench.rand.uniform(1, sysbench.opt.table_size) end

function event()
   local len = sysbench.opt.str_len
   if w == "index" or w == "bindex" then
      if sysbench.opt.data_shape == "collide" then
         local pfx = key_for(1, rid()):match("^(P%d+%-)")
         params[1]:set(pfx); params[2]:set(pfx .. "\127")
      else
         local a = key_for(1, rid())
         params[1]:set(a); params[2]:set(a:sub(1, len - 1) .. achr(ALEN))
      end
   elseif w == "equal" or w == "bequal" then
      params[1]:set(key_for(1, rid()))
   elseif w == "inlist" or w == "binlist" then
      for i = 1, 8 do params[i]:set(key_for(i, rid())) end
   elseif w == "sort" or w == "bsort" then
      params[1]:set(len)
   elseif w == "group" then
      local k0 = sysbench.rand.uniform(1, 1000000)
      params[1]:set(k0); params[2]:set(k0 + 200)
   elseif w == "intctl" then
      local i0 = sysbench.rand.uniform(1, sysbench.opt.table_size - 500)
      params[1]:set(i0); params[2]:set(i0 + 500)
   end
   -- distinct / bdistinct take no parameters
   st:execute()
end

local _drv
local function admin_con()
   if not _drv then _drv = sysbench.sql.driver() end
   return _drv:connect()
end

function cmd_drop()
   local c = admin_con()
   for i = 1, sysbench.opt.tables do c:query("DROP TABLE IF EXISTS sbtest" .. i) end
   c:disconnect()
end

function cmd_prepare()
   local c = admin_con()
   local len = sysbench.opt.str_len
   for i = 1, sysbench.opt.tables do
      c:query("DROP TABLE IF EXISTS sbtest" .. i)
      c:query(([[CREATE TABLE sbtest%d (
          id     INT NOT NULL AUTO_INCREMENT,
          k      INT NOT NULL DEFAULT 0,
          s      VARCHAR(%d) NOT NULL DEFAULT '',
          s_bin  VARCHAR(%d) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL DEFAULT '',
          pad    VARCHAR(60) NOT NULL DEFAULT '',
          PRIMARY KEY (id),
          KEY k_s (s),
          KEY k_sbin (s_bin),
          KEY k_k (k)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_0900_ai_ci]])
        :format(i, len, len))
      local rows, batch = sysbench.opt.table_size, 1000
      for off = 0, rows - 1, batch do
         local v = {}
         for j = 1, math.min(batch, rows - off) do
            local id = off + j
            local s = key_for(i, id)
            local p = (sysbench.opt.data_shape == "collide") and s or key_for(i + 99, id)
            table.insert(v, ("(%d,%d,'%s','%s','%s')"):format(
               id, sysbench.rand.uniform(1, 1000000), s, s, p))
         end
         c:query("INSERT INTO sbtest" .. i .. " (id,k,s,s_bin,pad) VALUES " .. table.concat(v, ","))
      end
      c:query("ANALYZE TABLE sbtest" .. i)
   end
   c:disconnect()
end

sysbench.cmdline.commands = { prepare = { cmd_prepare }, drop = { cmd_drop } }
LUAEOF
}

# ---------------------------------------------------------------- server config (identical for both arms)
write_dropin() {
  [ -d /etc/mysql/conf.d ] || die "/etc/mysql/conf.d missing -- is mysql-server installed?"
  cat > /tmp/agentic-bench.cnf <<EOF
# Written by dut_ab.sh for the mysql-8.4 SVE2 A/B. IDENTICAL for both arms on purpose: the only
# intended difference between arms is the patch. Buffer pool is well above the dataset so we measure
# CPU, not I/O (condition 4 in sb_strcoll.lua). Dump/load disabled so every arm starts cold.
[mysqld]
innodb_buffer_pool_size             = $BUFFER_POOL
innodb_flush_log_at_trx_commit      = 2
innodb_flush_method                 = O_DIRECT
innodb_dedicated_server             = OFF
innodb_buffer_pool_dump_at_shutdown = OFF
innodb_buffer_pool_load_at_startup  = OFF
performance_schema                  = OFF
max_connections                     = 256
table_open_cache                    = 4000
thread_cache_size                   = 32
slow_query_log                      = OFF
general_log                         = OFF
EOF
  sudo cp /tmp/agentic-bench.cnf "$DROPIN"
  rm -f /tmp/agentic-bench.cnf
  log "installed $DROPIN"
}

# ---------------------------------------------------------------- preflight
require_sudo() {
  sudo -n true 2>/dev/null || sudo -v 2>/dev/null || true
  sudo -n true 2>/dev/null || die "sudo is required (systemctl, apt, taskset) and did not authenticate"
}

# ---------------------------------------------------------------- dependencies
# A DUT is frequently a bare image: no sysbench, sometimes no mysql at all, and add-apt-repository lives
# in software-properties-common which is absent from several cloud images. So install what is missing
# rather than dying on it -- but decide by CAPABILITY, not by package name. "mysql-server" is a
# metapackage and the versioned binaries get renamed between releases (8.0 -> 8.4), so a hard-coded
# list fails on the next release; each install is followed by re-testing the capability itself.
#
#   DRY_RUN=1     print what would be installed, touch nothing (use this before letting it near a DUT)
#   FORCE_DEPS=1  reinstall even if the capabilities are present (repairs a broken sysbench)
APT_UPDATED=0
have() { command -v "$1" >/dev/null 2>&1; }

apt_update_once() {
  [ "$APT_UPDATED" = 1 ] && return 0
  APT_UPDATED=1
  [ "$DRY_RUN" = 1 ] && { log "DRY_RUN: would run apt-get update"; return 0; }
  log "apt-get update"
  sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 \
    || log "warning: apt-get update reported an error (continuing -- cached lists may still be usable)"
}

apt_install() {  # $@ = package names
  [ $# -gt 0 ] || return 0
  [ "$DRY_RUN" = 1 ] && { log "DRY_RUN: would apt-get install -y $*"; return 0; }
  apt_update_once
  log "apt-get install -y $*"
  if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"; then
    return 0
  fi
  log "  apt-get install $* failed"
  return 1
}

preseed_mysql_debconf() {  # never let a postinst block on a prompt in a non-interactive run
  [ "$DRY_RUN" = 1 ] && { log "DRY_RUN: would preseed mysql-server debconf (no interactive prompt)"; return 0; }
  have debconf-set-selections || return 0
  printf '%s\n' \
    'mysql-server-8.4 mysql-server/root_password password ""' \
    'mysql-server-8.4 mysql-server/root_password_again password ""' \
    'mysql-server-8.0 mysql-server/root_password password ""' \
    'mysql-server-8.0 mysql-server/root_password_again password ""' \
    | sudo debconf-set-selections >/dev/null 2>&1 || true
}

ppa_configured() {
  grep -rql -- "$PPA" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null
}

report_pkgs() {  # only what is ACTUALLY installed: dpkg-query -W 'mysql-*' also lists deinstalled residue
  dpkg -l 2>/dev/null | awk '/^ii +(mysql|libmysqlclient|percona|sysbench|python3|software-properties)/{print "    "$2"  "$3}'
}

snapshot_apt() {  # append the apt transaction log, labelled -- the arms must differ by the patch, and
                  # package churn is the usual way they silently stop differing
  { echo "### $(date -u +%FT%TZ) $*"
    sudo tail -n 30 /var/log/apt/history.log 2>/dev/null
    echo "--- installed now ---"; report_pkgs; } >> "$ENV_D/apt-history.txt" 2>&1 || true
}

install_deps() {
  require_sudo
  local miss=() c need_mysql=0
  if [ "$FORCE_DEPS" = 1 ]; then
    miss=(sysbench "$MYSQL_BIN" "$MYSQLD_BIN" python3 add-apt-repository taskset)
    log "FORCE_DEPS=1 -- treating all capabilities as missing: ${miss[*]}"
  else
    have sysbench             || miss+=(sysbench)
    have "$MYSQL_BIN"         || miss+=("$MYSQL_BIN")
    have "$MYSQLD_BIN"        || miss+=("$MYSQLD_BIN")
    have python3              || miss+=(python3)
    have add-apt-repository   || miss+=(add-apt-repository)
    have taskset              || miss+=(taskset)
  fi
  if [ "${#miss[@]}" -eq 0 ]; then log "dependencies already present -- nothing to install"; return 0; fi
  # 'mysql' and 'mysqld' resolve to the same package set: install it once
  local seen=" " u miss_u=()
  for c in "${miss[@]}"; do
    case " $seen " in *" $c "*) continue ;; esac
    seen+="$c "
    case "$c" in mysql|mysqld|mysql-server|mysql-client|"$MYSQL_BIN"|"$MYSQLD_BIN") need_mysql=1 ;; esac
    miss_u+=("$c")
  done
  miss=("${miss_u[@]}")
  log "missing: ${miss[*]}"

  # If we are about to INSTALL mysql and the PPA is in the sources, apt would hand us the patched build
  # as the "control" arm. Remove it in that one case -- not merely to be tidy, but because a poisoned
  # control produces a confident 1.000 rather than an error. (When mysql is already installed we leave
  # the sources alone: the arms are what they are, and verify_arm arbitrates.)
  if [ "$need_mysql" = 1 ] && ppa_configured; then
    log "ppa:$PPA is in your apt sources. Installing mysql-server from it would make the CONTROL arm the"
    log "patched build, so removing it first:"
    if [ "$DRY_RUN" = 1 ]; then
      log "DRY_RUN: would run: sudo add-apt-repository -y -r ppa:$PPA && sudo apt-get update"
    else
      sudo add-apt-repository -y -r "ppa:$PPA" || log "  warning: removal failed -- continuing, verify_arm will refuse a patched control"
      APT_UPDATED=0; apt_update_once
    fi
  fi

  for c in "${miss[@]}"; do
    case "$c" in
      sysbench)
        apt_install sysbench || die "cannot install sysbench" ;;
      python3)
        apt_install python3 || die "cannot install python3 (the analyzer needs it)" ;;
      taskset)
        apt_install util-linux || die "cannot install util-linux (taskset)" ;;
      add-apt-repository)
        # the PPA step needs more than the binary: gpg/dirmngr/cacerts to fetch and verify the signing key
        apt_install software-properties-common gnupg dirmngr ca-certificates \
          || apt_install python3-software-properties gnupg2 dirmngr ca-certificates \
          || die "cannot install software-properties-common (provides add-apt-repository)" ;;
      mysql|mysqld|mysql-server|mysql-client|"$MYSQL_BIN"|"$MYSQLD_BIN")
        # Deliberately NO mariadb fallback: this patch is MySQL-specific, and measuring MariaDB because
        # apt resolved a dependency that way would be a silent, confident lie.
        preseed_mysql_debconf
        apt_install mysql-server mysql-client \
          || apt_install mysql-server-8.4 mysql-client-8.4 \
          || die "cannot install mysql-server/mysql-client. Install it manually -- NOT mariadb, the patch is MySQL-specific." ;;
      *)
        die "internal: no install rule for capability '$c'" ;;
    esac
  done

  # Re-verify by capability, not by exit status: a metapackage can "succeed" while installing nothing
  # useful, and DRY_RUN obviously cannot satisfy anything either.
  local still=()
  have "$MYSQL_BIN"        || still+=("$MYSQL_BIN")
  have "$MYSQLD_BIN"       || still+=("$MYSQLD_BIN")
  have sysbench            || still+=(sysbench)
  have python3             || still+=(python3)
  have add-apt-repository  || still+=(add-apt-repository)
  have taskset             || still+=(taskset)
  if [ "${#still[@]}" -gt 0 ]; then
    [ "$DRY_RUN" = 1 ] && { log "DRY_RUN: after a real install these should be satisfied: ${still[*]}"; return 0; }
    die "still missing after installing: ${still[*]}. Install them manually, or point MYSQL_BIN/MYSQLD_BIN at the real paths."
  fi
  log "dependencies ready"
}

# ---------------------------------------------------------------- authenticating to the server
# The packaged server authenticates root over the unix socket with auth_socket, which matches on the OS
# user -- so sysbench has to run under sudo too, or it is rejected in a way that looks identical to an
# unhealthy server. If root is not usable (someone set a password), fall back to the Debian maintenance
# account and create a dedicated client user for sysbench rather than failing.
SB_BENCH_USER=${SB_BENCH_USER:-sb_bench}
SB_CRED_FILE=$ENV_D/bench-creds.env

probe_mysql() {
  local socket errors
  errors=$(mktemp) || die "cannot create temporary file for MySQL diagnostics"
  if socket=$(mysql_cli -e 'SELECT @@socket' 2>"$errors"); then
    rm -f "$errors"
    if [[ "$socket" = /* && "$socket" != *$'\n'* ]]; then
      SB_SOCKET=$socket
      return 0
    fi
    MYSQL_ERROR="server reported an unexpected socket path: $socket"
    return 1
  fi
  MYSQL_ERROR=$(<"$errors")
  MYSQL_ERROR=${MYSQL_ERROR:-MySQL client exited without an error message}
  rm -f "$errors"
  return 1
}

wait_for_mysql() {
  local i
  for ((i = 0; i < $1; i++)); do
    probe_mysql && return 0
    case "$MYSQL_ERROR" in *'ERROR 2002 '*|*'ERROR 2013 '*) ;; *) return 1 ;; esac
    [ "$((i + 1))" -eq "$1" ] || sleep 1
  done
  return 1
}

ensure_bench_user() {  # called only when the root-over-socket path is unavailable
  local pw saved=0
  if [ -f "$SB_CRED_FILE" ]; then
    saved=1
    {
      IFS= read -r SB_USER && IFS= read -r SB_PASS
    } < "$SB_CRED_FILE" || die "cannot read sysbench credentials from $SB_CRED_FILE"
    SB_USER=${SB_USER#SB_USER=}
    SB_PASS=${SB_PASS#SB_PASS=}
    [[ "$SB_USER" =~ ^[A-Za-z0-9_]{1,32}$ && "$SB_PASS" =~ ^[A-Za-z0-9]{24}$ ]] \
      || die "invalid sysbench credentials in $SB_CRED_FILE"
    ( ADMIN_WAY=root; mysql_cli -e 'SELECT 1' >/dev/null ) \
      || die "saved sysbench login failed; use a fresh STAMP and an unused SB_BENCH_USER or provide MYSQL_BENCH_USER / MYSQL_BENCH_PASS"
  else
    [[ "$SB_BENCH_USER" =~ ^[A-Za-z0-9_]{1,32}$ ]] || die "invalid SB_BENCH_USER"
    pw=$(python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(24)))') \
      || die "cannot generate the sysbench password"
    mysql_cli -e "CREATE USER '$SB_BENCH_USER'@'localhost' IDENTIFIED BY '$pw'" \
      || die "cannot create '$SB_BENCH_USER'; choose an unused SB_BENCH_USER or provide working credentials"
    ( umask 077; set -C; printf 'SB_USER=%s\nSB_PASS=%s\n' "$SB_BENCH_USER" "$pw" > "$SB_CRED_FILE" ) \
      || die "cannot save credentials to $SB_CRED_FILE"
    SB_USER=$SB_BENCH_USER SB_PASS=$pw
  fi
  mysql_cli -e "GRANT ALL PRIVILEGES ON \`$SBDB\`.* TO '$SB_USER'@'localhost'" \
    || die "cannot grant benchmark privileges on $SBDB to '$SB_USER'"
  if [ "$saved" = 1 ]; then
    log "reusing sysbench client credentials from $SB_CRED_FILE (user '$SB_USER')"
  else
    log "created MySQL user '$SB_USER' for sysbench; credentials in $SB_CRED_FILE (mode 600, per run)"
  fi
}

ensure_admin_auth() {
  [ "$ADMIN_READY" = 1 ] && return 0
  local unit login_error
  if probe_mysql; then
    ADMIN_READY=1
    log "admin path: '$SB_USER' via $SB_SOCKET"
    return 0
  fi
  if [ "${1:-start}" = start ] && [[ "$MYSQL_ERROR" == *'ERROR 2002 '* ]]; then
    unit=$(mysql_unit)
    if ! sudo systemctl is-active --quiet "$unit"; then
      log "local socket not answering; starting $unit"
      sudo systemctl start "$unit" || service_error "$unit" start
      if wait_for_mysql 60; then
        ADMIN_READY=1
        log "admin path: '$SB_USER' via $SB_SOCKET"
        return 0
      fi
    fi
  fi
  login_error=$MYSQL_ERROR
  if [ -z "${MYSQL_BENCH_USER:-}${MYSQL_BENCH_PASS:-}" ] && sudo test -r /etc/mysql/debian.cnf; then
    ADMIN_WAY=debian
    if probe_mysql; then
      ADMIN_READY=1
      log "admin path: /etc/mysql/debian.cnf via $SB_SOCKET"
      return 0
    fi
    log "/etc/mysql/debian.cnf login failed: $MYSQL_ERROR"
    ADMIN_WAY=root
  fi
  log "local MySQL login as '$SB_USER' failed: $login_error"
  case "$login_error" in
    *'ERROR 1045 '*|*'ERROR 1698 '*)
      die "the server rejected the login; set MYSQL_BENCH_USER and MYSQL_BENCH_PASS to working local credentials" ;;
    *'ERROR 2002 '*)
      die "cannot open the local MySQL socket; check systemctl status mysql and set MYSQL_BENCH_SOCKET to the actual socket path" ;;
    *) die "local MySQL connection check failed; see the client error above" ;;
  esac
}

preflight() {
  ensure_dirs
  require_sudo
  install_deps        # a bare DUT gets sysbench, mysql-server/client, python3, software-properties-common
  ensure_admin_auth   # starts the service if the install left it stopped; falls back to debian.cnf
  if [ "$ADMIN_WAY" = debian ]; then ensure_bench_user; fi

  # A PPA left configured by an earlier run would silently make the "control" arm the patched build.
  # verify_arm refuses that later, but say it here -- before two hours of measurement, not after.
  if ppa_configured; then
    log "NOTE: ppa:$PPA already appears in your apt sources. For a clean control arm remove it first:"
    log "        sudo add-apt-repository -y -r ppa:$PPA && sudo apt-get update"
  fi

  local hw2 sve la nc gov free
  hw2=$(LD_SHOW_AUXV=1 /bin/true 2>&1 | grep -m1 AT_HWCAP2 || echo none)
  sve=$(grep -o -m1 'sve2' /proc/cpuinfo | head -1)
  log "AT_HWCAP2 = ${hw2}  |  /proc/cpuinfo sve2 = ${sve:-ABSENT}"
  [ -n "$sve" ] || log "WARNING: no SVE2 here. The patch's runtime gate can never fire, so the correct"
  [ -n "$sve" ] || log "         result on this box is 1.000 everywhere. Do not conclude the patch is broken."

  la=$(cut -d' ' -f1 /proc/loadavg); nc=$(nproc)
  awk -v l="$la" -v n="$nc" 'BEGIN{exit !(l > 0.5*n)}' && die "loadavg $la on $nc cpus is too high -- let the box settle"
  log "load $la on $nc cpus | client pinned to [$CLIENT_CORES] | server CPUs: ${SERVER_CPUS:-unrestricted}"

  gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)
  [ "$gov" = performance ] || log "WARNING: governor is '$gov' not 'performance' -- frequencies may drift between rounds"

  free=$(df -P ~ | awk 'NR==2{print $4}')
  [ "${free:-0}" -gt 5242880 ] || die "less than 5 GB free under HOME for results"

  write_lua; write_dropin; apply_server_cpus
  { uname -a; echo; lscpu 2>/dev/null; echo; echo "AT_HWCAP2: $hw2"
    echo "governor: $gov"; echo "client cores: ${CLIENT_CORES:-none}"; echo "server AllowedCPUs: ${SERVER_CPUS:-none}"
    echo "load: $la on $nc cpus"; echo "admin path: $ADMIN_WAY"; echo "sysbench client user: $SB_USER"
    echo; echo "relevant packages:"; report_pkgs
  } > "$ENV_D/host.txt" 2>&1
  "$MYSQLD_BIN" --version > "$ENV_D/mysqld-version.txt" 2>&1
  dpkg -l 2>/dev/null | awk '/^ii +(mysql|libmysqlclient|percona)/{print $2" "$3}' > "$ENV_D/dpkg.txt"
  # what apt actually did during this run -- a package change is a confound, so keep the transactions
  : > "$ENV_D/apt-history.txt" 2>/dev/null || true
  snapshot_apt "after preflight (dependencies)"
  sysbench --version > "$ENV_D/sysbench-version.txt" 2>&1
  log "preflight ok"
}

# ---------------------------------------------------------------- data, prepared exactly once
# Reuse only a dataset THIS script made. A leftover `sbtest` database from stock oltp_read_only (very
# common on a box used for benchmarking) has the same table names but no s_bin, so trusting it would
# silently turn every control into an error and every ratio into noise.
#
# Does the data on disk actually have the shape we are about to benchmark? `all` runs random and then
# collide against the SAME table name, and a row count alone cannot tell those two datasets apart --
# reusing random data for the collide tier silently measures the wrong thing (the stress tier is the
# one that shows the effect, so this would read as "the patch does nothing").
shape_matches() {
  local n
  n=$(mysql_cli -e "SELECT COUNT(*) FROM (SELECT s FROM \`$SBDB\`.sbtest1 LIMIT 500) x WHERE s REGEXP '^P[0-9]+-'" 2>/dev/null | tail -1)
  case "$SHAPE:$n" in
    collide:500) return 0 ;;
    random:0)    return 0 ;;
    *) log "data on disk does not match shape=$SHAPE (prefix-shaped rows: ${n:-?}/500) -- re-preparing"; return 1 ;;
  esac
}

data_present() {
  local n cols
  n=$(mysql_cli -e "SELECT COUNT(*) FROM \`$SBDB\`.sbtest1" 2>/dev/null | tail -1) || true
  [ "${n:-0}" = "$TABLE_SIZE" ] || return 1
  cols=$(mysql_cli -e "SELECT GROUP_CONCAT(COLUMN_NAME ORDER BY COLUMN_NAME) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$SBDB' AND TABLE_NAME='sbtest1'" 2>/dev/null | tail -1) || true
  case ",$cols," in
    *,s,s_bin,*) : ;;
    *) log "sbtest1 exists with the right row count but the wrong columns ([$cols]) -- re-preparing"; return 1 ;;
  esac
  shape_matches
}

assert_schema() {  # the four null-avoidance conditions, checked against the live tables
  local bad
  bad=$(mysql_cli -e "SELECT CONCAT(COLUMN_NAME,'=',COLLATION_NAME) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$SBDB' AND TABLE_NAME='sbtest1' AND COLUMN_NAME IN ('s','s_bin') AND NOT ((COLUMN_NAME='s' AND COLLATION_NAME='utf8mb4_0900_ai_ci') OR (COLUMN_NAME='s_bin' AND COLLATION_NAME='utf8mb4_bin'))" 2>/dev/null)
  [ -z "$bad" ] || die "the prepared schema is not what the benchmark assumes: $bad. Something overrode the collation (check init_connect / collation_server); measuring this would be a null."
  local idx
  idx=$(mysql_cli -e "SELECT COUNT(DISTINCT COLUMN_NAME) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$SBDB' AND TABLE_NAME='sbtest1' AND COLUMN_NAME IN ('s','s_bin')" 2>/dev/null | tail -1)
  [ "${idx:-0}" = 2 ] || die "s and s_bin must BOTH be indexed (found $idx); without an index the comparison is a full scan, not a key compare."
  # the data really has to be printable ASCII or the fast path is never taken
  local nonascii
  nonascii=$(mysql_cli -e "SELECT COUNT(*) FROM (SELECT s FROM \`$SBDB\`.sbtest1 LIMIT 2000) x WHERE s REGEXP '[^ -~]'" 2>/dev/null | tail -1)
  [ "${nonascii:-0}" = 0 ] || log "WARNING: $nonascii/2000 sampled rows are not printable ASCII -- those rows are excluded from the fast path by design and will measure 1.00x"
  log "schema verified: s=utf8mb4_0900_ai_ci, s_bin=utf8mb4_bin, both indexed, data is printable ASCII"
}

prepare_data() {
  if data_present; then
    log "dataset already present ($TABLE_SIZE rows in $SBDB.sbtest1) -- reusing, NOT re-randomising"
  else
    log "preparing dataset: $TABLES tables x $TABLE_SIZE rows, str_len=$STR_LEN, shape=$SHAPE"
    mysql_cli -e "CREATE DATABASE IF NOT EXISTS \`$SBDB\`" || die "cannot create database $SBDB"
    sudo sysbench "$LUA" --mysql-host=localhost --mysql-user="$SB_USER" ${SB_PASS:+--mysql-password="$SB_PASS"} --mysql-socket="$SB_SOCKET" \
        --mysql-db="$SBDB" --tables="$TABLES" --table-size="$TABLE_SIZE" --str_len="$STR_LEN" \
        --data_shape="$SHAPE" prepare > "$RESULTS_DIR/prepare-$SHAPE.log" 2>&1 \
        || die "prepare failed -- see $RESULTS_DIR/prepare-$SHAPE.log"
    data_present || die "prepare finished but the dataset did not validate -- see the reason logged just above"
  fi
  # record what the data IS, so a later reader can prove both arms saw the same bytes
  mysql_cli -e "SELECT TABLE_NAME, TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA='$SBDB' ORDER BY TABLE_NAME" \
    > "$ENV_D/rowcounts-$SHAPE.txt" 2>&1
  mysql_cli -e "SELECT id, HEX(s), HEX(s_bin), (s=s_bin) FROM \`$SBDB\`.sbtest1 WHERE id IN (1,2,3)" \
    > "$ENV_D/data-sample-$SHAPE.txt" 2>&1
  mysql_cli -e "SELECT COLUMN_NAME, COLLATION_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$SBDB' AND TABLE_NAME='sbtest1' AND COLUMN_NAME IN ('s','s_bin')" \
    > "$ENV_D/collations-$SHAPE.txt" 2>&1
  mysql_cli -e "SHOW INDEX FROM \`$SBDB\`.sbtest1" > "$ENV_D/indexes-$SHAPE.txt" 2>&1
  assert_schema
  log "dataset ready (shape=$SHAPE)"
}

# ---------------------------------------------------------------- one measured pass
sb_run() {  # $1=arm  $2=workload  $3=round-or-'warm'  $4=seconds
  local arm=$1 w=$2 r=$3 t=$4
  local dir=$RAW/$SHAPE/$arm out
  mkdir -p "$dir"; out=$dir/$w.$r.txt
  # shellcheck disable=SC2046
  $(client_prefix) sysbench "$LUA" --mysql-host=localhost --mysql-user="$SB_USER" ${SB_PASS:+--mysql-password="$SB_PASS"} --mysql-socket="$SB_SOCKET" \
      --mysql-db="$SBDB" --tables="$TABLES" --table-size="$TABLE_SIZE" --str_len="$STR_LEN" \
      --data_shape="$SHAPE" --workload="$w" --threads="$THREADS" --time="$t" run > "$out" 2>&1
  local rc=$?
  # A zero exit status is NOT evidence that anything was measured: a missing `run` command word once
  # made sysbench print its banner and exit 0. Require the transactions line.
  if [ "$rc" -ne 0 ] || ! grep -q '^[[:space:]]*transactions:' "$out"; then
    log "  $arm/$SHAPE/$w r$r: NO MEASUREMENT (rc=$rc) -- $(grep -m1 -iE 'error|FATAL' "$out" | cut -c1-140)"
    return 1
  fi
  return 0
}

# Cheap proof that both arms were served the SAME rows. On a DUT the datadir survives the package
# swap so this holds by construction -- but one stray `prepare` between the arms re-randomises the
# data and quietly turns a valid A/B into noise, and a ratio table cannot tell you that happened.
data_fingerprint() {  # $1 = arm
  local arm=$1 i q out=""
  for ((i = 1; i <= TABLES; i++)); do
    q="SELECT CONCAT('sbtest$i|',COUNT(*),'|',COALESCE(SUM(CRC32(s)),0),'|',COALESCE(SUM(CRC32(s_bin)),0),'|',COALESCE(SUM(k),0)) FROM \`$SBDB\`.sbtest$i"
    out+="$(mysql_cli -e "$q" 2>/dev/null | tail -1)"$'\n'
  done
  printf '%s' "$out" > "$ENV_D/fingerprint-$SHAPE-$arm.txt"
  log "$arm: data fingerprint: $(head -n1 "$ENV_D/fingerprint-$SHAPE-$arm.txt") (per-table rows|crc(s)|crc(s_bin)|sum k)"
}

run_arm() {  # $1 = arm name (ctl|pat|ctl2|probeA|probeB)
  local arm=$1 w r
  ensure_dirs; mkdir -p "$RAW/$SHAPE/$arm"
  restart_server                       # identical cold start for every arm
  data_fingerprint "$arm"              # prove both arms measured the same rows
  for w in $WORKLOADS; do
    sb_run "$arm" "$w" warm 10 || die "$arm/$SHAPE/$w warm-up failed -- fix that before measuring anything"
  done
  for r in $(seq 1 "$REPEATS"); do
    for w in $WORKLOADS; do
      sb_run "$arm" "$w" "$r" "$RUNTIME" || log "  $arm/$SHAPE/$w r$r SKIPPED (see above)"
    done
    log "  $arm [$SHAPE] round $r/$REPEATS complete"
  done
}

# ---------------------------------------------------------------- arm identity: this is what bites people
verify_arm() {  # $1 = ctl|pat
  local want=$1 ver sym norm other over
  ver=$(running_version); sym=$(patch_symbol_present)
  [ -n "$ver" ] || die "cannot read @@version from the running server"
  echo "$ver" > "$ENV_D/version-$want-$SHAPE.txt"
  log "$want: RUNNING server = $ver | patch symbol in installed binary = $sym"
  if [ "$want" = pat ]; then
    [ "$ver" = "$PATCH_VERSION" ] || die "expected patched server version '$PATCH_VERSION', but running server reports '$ver'"
    [ "$sym" = yes ] || die "banner claims patched but the binary has no my_strnncoll_uca900_ascii_fast -- the build did not include the patch"
  else
    case "$ver" in "$PATCH_VERSION"|*"$PATCH_TOKEN"*) die "control arm still reports patched version '$ver' -- the downgrade did not take effect";; esac
    [ "$sym" = no ] || log "NOTE: the control binary unexpectedly contains the patch symbol -- is a PPA package still installed?"
  fi
  norm=$(norm_version "$ver"); other=pat; [ "$want" = pat ] && other=ctl
  if [ -f "$ENV_D/version-$other-$SHAPE.txt" ]; then
    over=$(norm_version "$(cat "$ENV_D/version-$other-$SHAPE.txt")")
    [ "$norm" = "$over" ] || die "arms differ in MORE than the patch: control=$over patched=$norm. The PPA ships a different source version, so this comparison is invalid."
  fi
}

# ---------------------------------------------------------------- package swapping
declare -a control_snapshot_args=()
if [ -n "$CONTROL_SNAPSHOT" ]; then
  [[ "$CONTROL_SNAPSHOT" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] \
    || die "CONTROL_SNAPSHOT must be a UTC snapshot ID (YYYYMMDDTHHMMSSZ)"
  control_snapshot_args=(-o "APT::Snapshot=$CONTROL_SNAPSHOT")
fi

update_swap_indexes() {
  if [ "$#" -gt 0 ]; then
    log "using Ubuntu archive snapshot $CONTROL_SNAPSHOT for stock MySQL packages"
  fi
  sudo apt-get "$@" -o APT::Update::Error-Mode=any update \
    || die "APT index refresh failed for the package swap"
}

installed_mysql_packages() {
  dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' \
    | awk '$1 == "installed" && $2 ~ /^(mysql|libmysqlclient|percona)/ {print $2"="$3}'
}

capture_ctl_packages() {
  [ "${1:-}" != refresh ] && [ -s "$CTL_NAMES" ] && [ -s "$CTL_PINS" ] && return 0
  local installed
  ensure_dirs || die "cannot create results directory $ENV_D"
  installed=$(installed_mysql_packages) || die "cannot read installed MySQL packages"
  [ -n "$installed" ] || die "no mysql-* packages found -- install mysql-server first"
  printf '%s\n' "$installed" > "$CTL_PINS" || die "cannot save control package pins"
  cut -d= -f1 "$CTL_PINS" > "$CTL_NAMES" || die "cannot save control package names"
  log "recorded distro package set: $(tr '\n' ' ' < "$CTL_NAMES")"
}

find_mysql_pins() {
  local -n result=$1
  local -n index_options=$2
  local version=$3; shift 3
  local available pkg published_version index server_pin=0
  local -A seen=()
  # Only pin packages published at this version; the snapshot can include unrelated MySQL packages.
  available=$(LC_ALL=C apt-cache "${index_options[@]}" madison "$@") || die "cannot list available MySQL package versions"
  while IFS='|' read -r pkg published_version index; do
    pkg=${pkg//[[:space:]]/}
    published_version=${published_version//[[:space:]]/}
    [[ -n "$pkg" && "$published_version" = "$version" && "$index" = *' Packages' ]] || continue
    [[ -z "${seen[$pkg]:-}" ]] || continue
    seen[$pkg]=1
    case "$pkg" in mysql-server|mysql-server-[0-9]*|mysql-server-core|mysql-server-core-*) server_pin=1 ;; esac
    result+=("$pkg=$version")
  done <<< "$available"
  [ "$server_pin" = 1 ]
}

install_mysql_pins() {
  local -n install_options=$1
  local label=$2; shift 2
  local options=(--allow-downgrades --allow-change-held-packages --no-remove)
  log "installing $label packages: $*"
  sudo apt-get "${install_options[@]}" -s install "${options[@]}" "$@" \
    || die "APT cannot resolve $label packages; leaving MySQL running"
  stop_server
  if ! sudo DEBIAN_FRONTEND=noninteractive apt-get "${install_options[@]}" install -y "${options[@]}" \
      -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"; then
    die "installing $label packages failed; check APT output and the MySQL service"
  fi
  apply_server_cpus
  restart_server
}

install_patched() {
  local names=() pins=() live_options=()
  mapfile -t names < "$CTL_NAMES" || die "cannot read control package list $CTL_NAMES"
  [ "${#names[@]}" -gt 0 ] || die "control package list is empty: $CTL_NAMES"
  log "adding PPA $PPA"
  sudo add-apt-repository -y "ppa:$PPA" || die "add-apt-repository ppa:$PPA failed"
  update_swap_indexes
  find_mysql_pins pins live_options "$PATCH_VERSION" "${names[@]}" \
    || die "APT does not list a MySQL server package at '$PATCH_VERSION' after enabling ppa:$PPA; leaving MySQL running"
  install_mysql_pins live_options patched "${pins[@]}"
  snapshot_apt "after installing ppa:$PPA (patched arm)"
  verify_arm pat
}

install_distro() {
  [ -s "$CTL_PINS" ] || die "no recorded control package set ($CTL_PINS) -- cannot downgrade safely"
  local pins=()
  mapfile -t pins < "$CTL_PINS" || die "cannot read control package pins $CTL_PINS"
  log "removing PPA $PPA and pinning back to the recorded distro versions"
  if ppa_configured; then
    sudo add-apt-repository -y -r "ppa:$PPA" || die "could not remove ppa:$PPA before refreshing stock package indexes"
  fi
  update_swap_indexes "${control_snapshot_args[@]}"
  install_mysql_pins control_snapshot_args control "${pins[@]}"
  snapshot_apt "after restoring distro packages (control arm)"
  verify_arm ctl
}

# ---------------------------------------------------------------- analysis
# Usage: analyze <shape> [arm_a=ctl] [arm_b=pat] [mode=ab|probe]
analyze() {
  local sh=$1 a=${2:-ctl} b=${3:-pat} mode=${4:-ab}
  ensure_dirs
  SHAPE=$sh REPEATS=$REPEATS THREADS=$THREADS RUNTIME=$RUNTIME TABLES=$TABLES \
  TABLE_SIZE=$TABLE_SIZE STR_LEN=$STR_LEN CLIENT_CORES=$CLIENT_CORES SERVER_CPUS=$SERVER_CPUS \
  python3 - "$RAW" "$sh" "$a" "$b" "$mode" "$CONTROL_SLACK" "$ENV_D" "$RESULTS_DIR" <<'PYEOF'
import sys, os, glob, json, math, random, statistics as st

RAW, shape, A, B, mode, slack, envd, resdir = sys.argv[1:9]
slack = float(slack)
PATCHED  = ["index", "equal", "inlist", "sort", "group"]
CONTROLS = ["bindex", "bequal", "binlist", "bsort", "bdistinct", "intctl"]
OBSERVE  = ["distinct"]

def rates(arm, w):
    """transactions/sec. sysbench prints '  transactions:  N  (R per sec.)' -- we want R."""
    out = []
    for f in sorted(glob.glob(f"{RAW}/{shape}/{arm}/{w}.*.txt")):
        if ".warm." in f:                      # untimed warm-up pass: never enters the statistics
            continue
        for ln in open(f, errors="replace"):
            s = ln.strip()
            if s.startswith("transactions:"):
                t = s.split()
                if len(t) >= 3:
                    try: out.append(float(t[2].strip("()")))
                    except ValueError: pass
    return out

def rankdata(a):
    idx = sorted(range(len(a)), key=lambda i: a[i]); r = [0.0]*len(a); i = 0
    while i < len(idx):
        j = i
        while j+1 < len(idx) and a[idx[j+1]] == a[idx[i]]: j += 1
        rv = (i+j)/2.0 + 1
        for k in range(i, j+1): r[idx[k]] = rv
        i = j+1
    return r

def mannwhitney(x, y):
    """Two-sided Mann-Whitney U, normal approximation with tie correction (no scipy)."""
    n1, n2 = len(x), len(y)
    if n1 < 3 or n2 < 3: return float("nan")
    pooled = x + y; r = rankdata(pooled)
    R1 = sum(r[:n1]); U1 = R1 - n1*(n1+1)/2.0; U = min(U1, n1*n2 - U1)
    mu = n1*n2/2.0
    cnt = {}
    for v in pooled: cnt[v] = cnt.get(v, 0) + 1
    tie = sum(t**3 - t for t in cnt.values()); N = n1 + n2
    var = (n1*n2/12.0)*((N+1) - tie/(N*(N-1))) if N > 1 else 0.0
    if var <= 0: return float("nan")
    z = (mu - U)/math.sqrt(var)
    return min(1.0, math.erfc(abs(z)/math.sqrt(2.0)))

def ci_ratio(x, y, trials=4000, seed=20261207):
    """Bootstrap 95% CI on median(B)/median(A). Seeded, so it is reproducible."""
    if not x or not y: return (float("nan"), float("nan"))
    rng = random.Random(seed); rs = []
    for _ in range(trials):
        mx = st.median(rng.choices(x, k=len(x))); my = st.median(rng.choices(y, k=len(y)))
        if mx: rs.append(my/mx)
    if not rs: return (float("nan"), float("nan"))
    rs.sort(); return (rs[int(0.025*len(rs))], rs[int(0.975*len(rs))])

def cv(v, m): return (st.stdev(v)/m) if len(v) > 1 and m else 0.0

missing = []
print(f"\n{'='*96}")
print(f" mysql-8.4 SVE2 utf8mb4_0900_ai_ci A/B   shape={shape}   mode={mode}")
for arm in (A, B):
    vp = f"{envd}/version-{arm}-{shape}.txt"
    ver = open(vp).read().strip() if os.path.exists(vp) else "UNKNOWN (not recorded)"
    n = len([f for f in glob.glob(f"{RAW}/{shape}/{arm}/*.txt") if ".warm." not in f])
    print(f"   {arm:<6}= {ver}   [{n} raw files]")
print(f"{'='*96}")

rows, flagged = [], []

# Both arms must have been served the same rows. A ratio table cannot tell you this went wrong.
def fp(arm):
    p = f"{envd}/fingerprint-{shape}-{arm}.txt"
    return open(p).read().strip() if os.path.exists(p) else None
fa, fb = fp(A), fp(B)
if fa and fb:
    if fa == fb:
        print(f"   data parity: OK -- both arms served identical rows; e.g. {fa.splitlines()[0]}")
        print(f"                (per table: rows | crc(s) | crc(s_bin) | sum k)")
    else:
        print("   data parity: *** MISMATCH -- the two arms were served DIFFERENT DATA ***")
        print("              one arm was re-prepared. Every ratio below is meaningless.")
        for la, lb in zip(fa.splitlines(), fb.splitlines()):
            print(f"     A: {la}" + ("" if la == lb else f"   vs B: {lb}   <-- differs"))
        flagged.append("DATA-PARITY")
elif fa or fb:
    print("   data parity: only one arm recorded a fingerprint -- cannot verify")
    flagged.append("DATA-PARITY-MISSING")
else:
    print("   data parity: not recorded for either arm")

def block(title, names, judge):
    print(f"\n-- {title} " + "-"*max(0, 74-len(title)))
    print(f"{'workload':10s} {'A med':>10s} {'B med':>10s} {'B/A':>7s} {'95% CI':>15s} "
          f"{'p(MW)':>8s} {'cv A/B':>13s} {'bound':>7s}  verdict")
    for w in names:
        x, y = rates(A, w), rates(B, w)
        if len(x) < 3 or len(y) < 3:
            print(f"{w:10s} {'-':>10s} {'-':>10s} {'-':>7s} {'-':>15s} {'-':>8s} {'-':>13s} {'-':>7s}"
                  f"  INSUFFICIENT DATA (n={len(x)}/{len(y)})")
            if len(x) == 0 and len(y) == 0:
                print(f"{'':10s}   (neither arm has this workload -- is WORKLOADS set the same for both?)")
            missing.append(f"{w}(n={len(x)}/{len(y)})")
            continue
        mx, my = st.median(x), st.median(y)
        ratio = my/mx if mx else float("nan")
        lo, hi = ci_ratio(x, y); p = mannwhitney(x, y)
        cx, cy = cv(x, mx), cv(y, my)
        noise = math.sqrt(cx*cx + cy*cy)
        lim = max(slack, 4*noise)
        v, bad = judge(w, ratio, lo, hi, lim)
        print(f"{w:10s} {mx:10.1f} {my:10.1f} {ratio:7.3f} {f'{lo:.3f}-{hi:.3f}':>15s} "
              f"{p:8.2g} {f'{cx:.3f}/{cy:.3f}':>13s} {lim:7.3f}  {v}")
        rows.append(dict(workload=w, mx=mx, my=my, ratio=ratio, lo=lo, hi=hi, p=p, cx=cx, cy=cy, v=v))
        if bad: flagged.append(f"{w}:{v}")

def judge_control(w, ratio, lo, hi, lim):
    if ratio != ratio: return "no data", True
    return ("control ok", False) if abs(ratio-1.0) <= lim else (f"CONTROL MOVED {ratio:.3f} (bound {lim:.3f})", True)

def judge_ab(w, ratio, lo, hi, lim):
    if ratio != ratio: return "no data", True
    if lo == lo and lo > 1.0 + lim:  return "WIN (patched faster)", False
    if hi == hi and hi < 1.0 - lim:  return "REGRESSION", False
    return "no significant change", False

if mode == "probe":
    # same binary on both arms: every workload is a control, and any movement is the environment
    def judge_ab(w, ratio, lo, hi, lim):
        return judge_control(w, ratio, lo, hi, lim)
    print("   PROBE MODE: both arms are the SAME binary. Nothing here should move. A row away from")
    print("   1.000 means CPU placement (or something else environmental) is a confound at least as")
    print("   large as the effect you are trying to measure -- fix that before running the A/B.")

block(f"patched path (utf8mb4_0900_ai_ci)  [{A} vs {B}]", PATCHED, judge_ab)
block("controls: utf8mb4_bin + integer (comparator the patch cannot reach)", CONTROLS, judge_control)
block("observations", OBSERVE, judge_ab)

ctrl = [abs(r["ratio"]-1.0) for r in rows if r["workload"] in CONTROLS and r["ratio"] == r["ratio"]]
noise = max(ctrl) if ctrl else float("nan")
print(f"\nNoise floor from the controls: max |B/A - 1| = {noise:.3f}."
      "\n   A patched-path effect smaller than that is indistinguishable from environment drift:"
      "\n   raise REPEATS or RUNTIME rather than reporting it. The bound column above is"
      "\n   max(CONTROL_SLACK, 4 x combined CV) per workload, and WIN requires the whole bootstrap"
      "\n   CI to clear it -- so 'WIN' here means bigger than the noise in BOTH directions.")
print("Read every control row before believing any patched row. If a control moved, the arms differ"
      "\nin more than the patch and the ratios above are NOT attributable.")

verdict = "INCONCLUSIVE" if (flagged or missing) else "controls clean and data complete; patched-path ratios are usable"
if flagged:   verdict = f"INCONCLUSIVE -- {', '.join(flagged[:8])}"
elif missing: verdict = f"INCOMPLETE -- missing: {', '.join(missing[:8])}"
print(f"\nVERDICT: {verdict}")

tag = f"-{shape}" if mode == "ab" else f"-{shape}-{A}vs{B}"
with open(f"{resdir}/results{tag}.csv", "w") as fh:
    fh.write("workload,category,a_median,b_median,ratio,ci_lo,ci_hi,p_mannwhitney,cv_a,cv_b,verdict\n")
    for r in rows:
        cat = "control" if r["workload"] in CONTROLS else ("observation" if r["workload"] in OBSERVE else "patched")
        fh.write(",".join([r["workload"], cat] + [f"{r[k]:.6g}" if isinstance(r[k], float) else str(r[k])
                 for k in ("mx","my","ratio","lo","hi","p","cx","cy")] + [f'"{r["v"]}"']) + "\n")
with open(f"{resdir}/raw-rates{tag}.csv", "w") as fh:
    fh.write("arm,shape,workload,round,tps\n")
    for arm in (A, B):
        for f in sorted(glob.glob(f"{RAW}/{shape}/{arm}/*.txt")):
            if ".warm." in f: continue
            base = os.path.basename(f)[:-4]; w, rnd = base.rsplit(".", 1)
            for ln in open(f, errors="replace"):
                s = ln.strip()
                if s.startswith("transactions:"):
                    t = s.split()
                    if len(t) >= 3:
                        fh.write(f"{arm},{shape},{w},{rnd},{t[2].strip('()')}\n")
meta = dict(shape=shape, mode=mode, arm_a=A, arm_b=B, workloads=os.environ.get("WORKLOADS"),
            repeats_expected=int(os.environ.get("REPEATS", 0)), threads=os.environ.get("THREADS"),
            runtime_s=os.environ.get("RUNTIME"), tables=os.environ.get("TABLES"),
            table_size=os.environ.get("TABLE_SIZE"), str_len=os.environ.get("STR_LEN"),
            client_cores=os.environ.get("CLIENT_CORES"), server_cpus=os.environ.get("SERVER_CPUS"),
            control_slack=slack, noise_floor=noise, flagged=flagged, missing=missing, verdict=verdict)
open(f"{resdir}/meta{tag}.json", "w").write(json.dumps(meta, indent=2) + "\n")
print(f"wrote results{tag}.csv, raw-rates{tag}.csv, meta{tag}.json in {resdir}")
PYEOF
}

# ---------------------------------------------------------------- analyzer self-test
selftest() {
  local t; t=$(mktemp -d)
  mkdir -p "$t/raw/selftest/ctl" "$t/raw/selftest/pat" "$t/env"
  echo "distro 8.4.13-0ubuntu0.26.04.2"        > "$t/env/version-ctl-selftest.txt"
  echo "8.4.13-0ubuntu0.26.04.2+agenticperfprop" > "$t/env/version-pat-selftest.txt"
  python3 - "$t" <<'PY'
import sys, random
t = sys.argv[1]; rng = random.Random(7)
def emit(arm, w, mu, n=10, spread=0.004):
    for r in range(1, n+1):
        v = mu * (1 + rng.gauss(0, spread))
        open(f"{t}/raw/selftest/{arm}/{w}.{r}.txt","w").write(
            "sysbench 1.0.20\n    transactions:   %d  (%.2f per sec.)\n" % (int(v*r), v))
# patched path: equal +25% (a WIN), index +0.5% (below noise -> no change), sort exactly flat
emit("ctl","equal",1000); emit("pat","equal",1250)
emit("ctl","index",2000); emit("pat","index",2010)
emit("ctl","sort",100);   emit("pat","sort",100)
emit("ctl","inlist",500); emit("pat","inlist",850)
emit("ctl","group",600);  emit("pat","group",598)
for w,mu in (("bindex",1800),("bequal",1750),("binlist",600),("bsort",95),("bdistinct",250),("intctl",500)):
    emit("ctl",w,mu); emit("pat",w,mu)
emit("ctl","distinct",70); emit("pat","distinct",260)
PY
  RESULTS_DIR=$t RAW=$t/raw ENV_D=$t/env
  echo "=== selftest: expect WIN on equal(~1.25) and inlist(~1.70); no change on index/sort/group;"
  echo "    all six controls ok; VERDICT clean. Exercises the analyzer without needing a server. ==="
  analyze selftest ctl pat ab
  local rc=$?
  echo "=== selftest: sabotage -- move a control and the verdict MUST become INCONCLUSIVE ==="
  python3 - "$t" <<'PY'
import sys, glob, re
t = sys.argv[1]
# parse exactly the way the analyzer does: the 3rd token of the transactions line, parens stripped
RX = re.compile(r"transactions:\s+\d+\s+\(([\d.]+) per sec")
def rescale(path, factor):
    s = open(path).read(); m = RX.search(s)
    if not m: raise SystemExit(f"could not find a transactions rate in {path}")
    v = float(m.group(1)) * factor
    n = int(round(v)) * 15
    open(path, "w").write("sysbench 1.0.20\n    transactions:   %d  (%.2f per sec.)\n" % (n, v))
for f in glob.glob(f"{t}/raw/selftest/pat/bequal.*.txt"):
    if ".warm." not in f: rescale(f, 1.15)
PY
  analyze selftest ctl pat ab | tail -6
  echo "=== selftest: probe mode on a synthetic 1.20 core-set difference must scream ==="
  mkdir -p "$t/raw/selftest/probeB"
  python3 - "$t" <<'PY'
import sys, glob, os, re
t = sys.argv[1]
RX = re.compile(r"transactions:\s+\d+\s+\(([\d.]+) per sec")
for f in glob.glob(f"{t}/raw/selftest/ctl/*.txt"):
    if ".warm." in f: continue
    m = RX.search(open(f).read())
    if not m: raise SystemExit(f"no rate in {f}")
    v = float(m.group(1)) * 1.20
    open(f"{t}/raw/selftest/probeB/{os.path.basename(f)}", "w").write(
        "sysbench 1.0.20\n    transactions:   %d  (%.2f per sec.)\n" % (int(v*15), v))
PY
  analyze selftest ctl probeB probe | tail -5
  rm -rf "$t"
  return $rc
}

status() {
  echo "results dir: $RESULTS_DIR"
  local sh a n
  for sh in random collide selftest; do
    for a in ctl pat ctl2 probeA probeB; do
      [ -d "$RAW/$sh/$a" ] || continue
      n=$(ls "$RAW/$sh/$a" 2>/dev/null | grep -vc '\.warm\.' || true)
      echo "  shape=$sh arm=$a: $n measured files (rounds x workloads)"
    done
  done
  local f
  for f in "$ENV_D"/version-*.txt; do [ -f "$f" ] && echo "  $(basename "$f"): $(cat "$f")"; done
  echo "  current SHAPE=$SHAPE REPEATS=$REPEATS RUNTIME=${RUNTIME}s THREADS=$THREADS"
  echo "  reports: $(ls "$RESULTS_DIR"/*.csv 2>/dev/null | wc -l) csv, $(ls "$RESULTS_DIR"/meta-*.json 2>/dev/null | wc -l) meta"
}

clean_all() {
  ensure_admin_auth check
  mysql_cli -e "DROP DATABASE IF EXISTS \`$SBDB\`" || die "could not drop database $SBDB"
  # undo the client user this script may have created in the debian.cnf fallback path
  if [ -f "$SB_CRED_FILE" ]; then
    local bu; bu=$(awk -F= '$1=="SB_USER"{print $2}' "$SB_CRED_FILE" 2>/dev/null)
    if [ -n "$bu" ]; then
      [[ "$bu" =~ ^[A-Za-z0-9_]{1,32}$ ]] || die "invalid sysbench username in $SB_CRED_FILE"
      mysql_cli -e "DROP USER IF EXISTS '$bu'@'localhost'" || die "could not drop user '$bu'"
      log "dropped sysbench user '$bu'"
    fi
    rm -f "$SB_CRED_FILE"
  fi
  [ -f "$DROPIN" ]    && sudo rm -f "$DROPIN"    && log "removed $DROPIN"
  [ -f "$CPU_DROPIN" ] && sudo rm -f "$CPU_DROPIN" && sudo systemctl daemon-reload && log "removed $CPU_DROPIN"
  log "dropped $SBDB and removed config drop-ins. Packages left alone -- undo the PPA with:"
  echo "    sudo add-apt-repository -y -r ppa:$PPA && sudo apt-get update && sudo apt-get install -y --allow-downgrades $(tr '\n' ' ' < "$CTL_PINS" 2>/dev/null)"
}

# ---------------------------------------------------------------- drivers
est_minutes() {
  local nw=$1 arms=2
  [ "$DO_ABA" = 1 ] && arms=3
  echo $(( ( nw * (REPEATS * RUNTIME + 10) * arms + 59 ) / 60 ))
}

# ---------------------------------------------------------------- arm switching (idempotent)
# The package swap lives INSIDE the shape loop, because each shape needs its own prepared dataset and
# re-preparing re-randomises it (sysbench's RNG is not seeded), so both arms must see the dataset that
# is on disk right now. That makes "which build is installed?" a state that survives Ctrl-C, a crashed
# apt, and a re-run -- so never assume it: read the running banner and install only if needed. An
# interrupted run can therefore be resumed with the same STAMP instead of being thrown away.
ensure_ctl() {
  case "$(running_version)" in
    "$PATCH_VERSION"|*"$PATCH_TOKEN"*) log "control wanted but the patched build is installed -- restoring distro packages"; install_distro ;;
  esac
  verify_arm ctl
}
ensure_pat() {
  case "$(running_version)" in
    "$PATCH_VERSION") log "requested patched build already installed"; verify_arm pat ;;
    *)                install_patched ;;
  esac
}

select_control_build() {
  local target ver installed candidate_pins=() names=()
  target=$(norm_version "$PATCH_VERSION")
  ver=$(running_version)
  [ -n "$ver" ] || die "cannot read the running MySQL version"
  case "$ver" in
    "$PATCH_VERSION"|*"$PATCH_TOKEN"*)
      install_distro
      ver=$(running_version)
      ;;
  esac
  if [ "$ver" != "$target" ]; then
    log "control is '$ver'; looking for matching stock version '$target'"
    installed=$(installed_mysql_packages) || die "cannot read installed MySQL packages"
    [ -n "$installed" ] || die "no installed MySQL packages found"
    mapfile -t names < <(printf '%s\n' "$installed" | cut -d= -f1)
    if ppa_configured; then
      sudo add-apt-repository -y -r "ppa:$PPA" || die "cannot remove ppa:$PPA before selecting the stock build"
    fi
    update_swap_indexes "${control_snapshot_args[@]}"
    if ! find_mysql_pins candidate_pins control_snapshot_args "$target" "${names[@]}"; then
      if [ -z "$CONTROL_SNAPSHOT" ] && [ "$target" = 8.4.13-0ubuntu0.26.04.2 ]; then
        die "live APT archives do not offer stock MySQL '$target'; rerun with CONTROL_SNAPSHOT=20261120T000000Z and the same STAMP. No benchmark was run."
      fi
      die "configured APT archives do not offer stock MySQL '$target'; use an Ubuntu archive snapshot with that build or a patch rebuilt for '$ver'. No benchmark was run."
    fi
    install_mysql_pins control_snapshot_args "matching stock" "${candidate_pins[@]}"
    ver=$(running_version)
    [ "$ver" = "$target" ] || die "expected stock MySQL '$target' after install, but running server reports '$ver'"
    snapshot_apt "after selecting stock MySQL $target for control"
  fi
  capture_ctl_packages refresh
}

# ---------------------------------------------------------------- drivers
# A bare invocation must NOT start measuring: `${1:-all}` once made `./dut_ab.sh` with no argument run
# the 2.5-hour benchmark, which installed packages and restarted mysql on a box that was only meant to
# show the usage text. Requiring an explicit subcommand is the cheapest possible guard against that.
do_usage() { awk 'NR==1{next} /^set -uo/{exit} {print}' "$0"; }

do_all() {
  local t0 nw; t0=$(date +%s)
  local shapes=( "$SHAPE" ); [ "$SHAPE" = both ] && shapes=(random collide)
  log "this run WILL MODIFY THE SYSTEM: apt installs missing dependencies and the matching stock MySQL build if needed,"
  log "then swaps in packages from ppa:$PPA; the mysql service is restarted several times."
  preflight; select_control_build
  WORKLOADS=$FULL_WL
  nw=$(wc -w <<< "$WORKLOADS")
  log "PLAN: ${#shapes[@]} shape(s) [${shapes[*]}] x $nw workloads x $REPEATS rounds x ${RUNTIME}s per arm"
  log "      roughly $(( $(est_minutes "$nw") * ${#shapes[@]} )) minutes for warm-ups and measurement, plus dataset preparation and package swaps"
  log "      Ctrl-C is safe: completed rounds are kept and the arm switch is re-derived from the running"
  log "      banner, so resume with the same STAMP=... and re-run '$0 all'."

  for SHAPE in "${shapes[@]}"; do
    log "=== shape=$SHAPE : control arm (distro package) ==="
    ensure_ctl
    prepare_data
    run_arm ctl
    log "=== shape=$SHAPE : installing the patched PPA ==="
    ensure_pat
    run_arm pat
    if [ "$DO_ABA" = 1 ]; then
      ensure_ctl
      log "=== shape=$SHAPE : control re-measured (A/B/A drift check) ==="
      run_arm ctl2
    fi
    { echo "############### shape=$SHAPE (median of $REPEATS x ${RUNTIME}s, $THREADS threads) ###############"
      analyze "$SHAPE"; } >> "$RESULTS_DIR/summary.txt" 2>&1
    analyze "$SHAPE"                       # also show it on the console
  done

  ensure_ctl                               # leave the box on the distro package, not the PPA
  write_lua
  log "DONE in $(( ($(date +%s) - t0)/60 )) min"
  echo
  echo "Results: $RESULTS_DIR"
  echo "  summary.txt        full report for every shape"
  echo "  results-<shape>.csv    per-workload medians, CI, p, verdict"
  echo "  raw-rates-<shape>.csv  every round as (arm,shape,workload,round,tps) -- your own statistics"
  echo "  raw/<shape>/<arm>/     the untouched sysbench output of every pass"
  echo "  env/                   host, packages, versions, row counts, hex data sample"
  echo
  echo "Compare two runs side by side:"
  echo "  column -s, -t < $RESULTS_DIR/results-collide.csv | less -S"
}

do_probe() {
  preflight; capture_ctl_packages
  local a=${PROBE_A:-$BIG_CORES} b=${PROBE_B:-}
  [ -n "$b" ] || b=$(printf '%s\n' $(seq 0 $(( $(nproc) - 1 ))) | head -n "$THREADS" | paste -sd, -)
  WORKLOADS=${PROBE_WORKLOADS:-"equal bequal intctl distinct"}
  REPEATS=${PROBE_REPEATS:-2}
  log "PROBE: identical binary, only the server's AllowedCPUs changes."
  log "  A = [$a]   B = [$b]   workloads: $WORKLOADS  (n=$REPEATS x ${RUNTIME}s)"
  SERVER_CPUS=$a; apply_server_cpus; restart_server
  SHAPE=${SHAPE:-random} prepare_data
  run_arm probeA
  SERVER_CPUS=$b; apply_server_cpus; restart_server
  run_arm probeB
  apply_server_cpus
  analyze "$SHAPE" probeA probeB probe | tee "$RESULTS_DIR/probe-$SHAPE.txt"
  echo
  echo "If any row moved: CPU placement is a confound at least as large as this patch's effect."
  echo "Run the A/B with SERVER_CPUS unset (identical placement for both arms) and trust nothing else."
}

arm_has_data() {  # 0 if this arm has at least one real (non warm-up) measurement for $SHAPE
  local f
  for f in "$RAW/$SHAPE/$1"/*.txt; do case "$f" in *.warm.txt) continue ;; "") continue ;; esac; [ -f "$f" ] && return 0; done
  return 1
}

case "${1:-}" in
  ""|help|-h|--help|usage) do_usage; exit 0 ;;
  all)      SHAPE=${SHAPE:-both} do_all ;;
  quick)    REPEATS=${REPEATS:-3} RUNTIME=${RUNTIME:-8} \
            FULL_WL="equal inlist distinct bequal bdistinct intctl" do_all ;;
  run)      shift; arm=${1:?usage: run ctl|pat|ctl2}; WORKLOADS=${WORKLOADS:-$FULL_WL}
            preflight; prepare_data
            # verify WHICH BUILD this arm really is, every time -- the patched arm most of all, since
            # a PPA that silently failed to install otherwise produces a confident-looking 1.000.
            if [ "$arm" = pat ]; then verify_arm pat; else verify_arm ctl; fi
            run_arm "$arm"
            # only compare once BOTH arms have data; a one-sided table is how you get a false 1.000
            if [ "$arm" = ctl ] && arm_has_data pat;       then analyze "$SHAPE" ctl pat ab
            elif [ "$arm" = pat ] && arm_has_data ctl;     then analyze "$SHAPE" ctl pat ab
            else log "arm '$arm' measured for shape=$SHAPE. Measure the other arm to compare, or:"
                 log "  $0 run $([ "$arm" = pat ] && echo ctl || echo pat)   then   $0 analyze $SHAPE"; fi ;;
  install-patched) require_sudo; capture_ctl_packages; install_patched ;;
  install-distro)  require_sudo; install_distro ;;
  analyze)  shift; analyze "${1:-${SHAPE:-random}}" "${2:-ctl}" "${3:-pat}" "${4:-ab}" ;;
  probe)    do_probe ;;
  deps)     require_sudo; install_deps; log "installed packages relevant to this benchmark:"; report_pkgs ;;
  mysql-check) require_sudo; ensure_admin_auth check ;;
  status)   status ;;
  selftest) selftest ;;
  clean)    require_sudo; clean_all ;;
  *)        echo "unknown subcommand: '$1'" >&2; do_usage >&2; exit 64 ;;
esac


