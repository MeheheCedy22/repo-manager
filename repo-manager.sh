#!/usr/bin/env bash
#
# repo-manager.sh - fetch / pull / push / inspect many local git repositories at once.
#
# Platform independent: it only talks to your remotes through plain git (SSH recommended),
# so GitHub, GitLab, Bitbucket, Gitea/Forgejo, Codeberg, Azure DevOps, self-hosted ... all work.
# It never clones, never creates remote branches, never force-pushes, never merges (fast-forward only).
#
# Requirements: bash >= 4.4, git >= 2.23, jq >= 1.6 (timeout/gtimeout recommended)
#
# Files (override the directory with $REPO_MANAGER_HOME):
#   ~/.repo-manager/config.json   sources, exclusions, settings
#   ~/.repo-manager/state.json    last known per-repo / per-branch state
#   ~/.repo-manager/logs/         rotated logs (5 newest kept)
#   ~/.repo-manager/lock/         present while a mutating command runs
#
# Exit codes: 0 ok | 1 fatal error | 2 finished but some repos had errors
#             3 another instance is running | 64 usage error | 130/143 interrupted

# shellcheck disable=SC2016  # jq filters are intentionally single-quoted
# shellcheck disable=SC2329  # on_err/cleanup are invoked through trap

# Probe the newer features this script uses. Chained with && because set -e is ignored inside an if condition.
# The eval hides array syntax from shells like dash, which would fail to parse this block and skip the message.
if ! ( shopt -s inherit_errexit extglob &&
       declare -A _map &&
       mapfile -d '' -t _lines </dev/null &&
       printf -v _now '%(%Y)T' -1 &&
       { true & wait -n; } &&
       eval 'set -u; _empty=(); : "${_empty[@]}" "${BASH_VERSION,,}"' ) 2>/dev/null; then
  echo "repo-manager: this shell lacks required features, bash >= 4.4 is needed (found: ${BASH_VERSION:-not bash}). macOS: brew install bash" >&2
  exit 1
fi

set -Eeuo pipefail
shopt -s inherit_errexit extglob

readonly VERSION="2.15.1"
PROG=${0##*/}
readonly PROG
readonly MAIN_PID=$$

# ------------------------------------------------------------------ defaults
readonly DEF_DEPTH=4
readonly DEF_JOBS=16 # local work scales with jobs; network calls are also capped per host by HOST_SLOTS
readonly HOST_SLOTS=8 # network git calls at once per host: below sshd's default MaxStartups (10), which drops the rest
readonly DEF_TIMEOUT=120
readonly DEF_SSH_OPTS='-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=3'
readonly DEF_PRUNE='["node_modules",".cache",".venv","venv",".tox","__pycache__",".gradle",".npm",".cargo"]'

fullpath() { # path -> absolute path. Existing parts are resolved physically; the rest may not exist yet
  local p=$1 tail="" part
  local -a parts=()
  # shortcut: ~otheruser/ is treated as a relative path, expand it here if anyone needs it
  # shellcheck disable=SC2088  # literal "~" typed by the user (quoted), expand it ourselves
  if [[ $p == "~" || $p == "~/"* ]]; then p=${HOME:-}${p#\~}; fi
  if [[ $p != /* ]]; then p=$PWD/$p; fi # absolute from here on, so cd cannot be redirected by CDPATH
  while [[ ! -d $p ]]; do
    tail=${p##*/}/$tail
    p=${p%/*}
    p=${p:-/}
  done
  p=$(cd -P -- "$p" 2>/dev/null && pwd -P) || return 1
  p=${p%/}
  IFS=/ read -ra parts <<<"$tail"
  for part in "${parts[@]}"; do
    case $part in
      ""|.) ;;
      ..) p=${p%/*} ;;
      *) p=$p/$part ;;
    esac
  done
  printf '%s' "${p:-/}"
}

APP_DIR=${REPO_MANAGER_HOME:-${HOME:-}/.repo-manager}
if [[ $APP_DIR == "/.repo-manager" ]]; then echo "repo-manager: HOME is not set" >&2; exit 1; fi
if [[ $APP_DIR != /* ]]; then APP_DIR=$(fullpath "$APP_DIR") || { echo "repo-manager: cannot resolve the app directory" >&2; exit 1; }; fi
CONFIG_FILE=$APP_DIR/config.json
STATE_FILE=$APP_DIR/state.json
LOG_DIR=$APP_DIR/logs
LOCK_DIR=$APP_DIR/lock
LOG_FILE=""
TMP=""
LOCK_HELD=0
EXIT_CODE=0

# ------------------------------------------------------------------ options
CMD=""
SUBARGS=()
FILTER_SOURCES=()
PATHS=()
FILTERS=()
PROVIDER_FILTER=""
OPT_DEPTH=""
OPT_JOBS=""
DRY_RUN=0
JSON=0
VERBOSE=0
QUIET=0
PULL_FETCH=0
COLOR_MODE=auto

# ------------------------------------------------------------------ settings loaded from config
DEPTH=$DEF_DEPTH
JOBS=$DEF_JOBS
NET_TIMEOUT=$DEF_TIMEOUT
INCLUDE_NESTED=0
SELF_UPDATE=1
USE_FZF=1
FZF_LAYOUT="split"
QUEUE=0 QUEUE_DELAY=3 # settings.commandQueue, settings.queueDelaySeconds: the split menu's command queue
SPLIT_DIR="" # the menu's temp files: inputrc, and the split menu's run outputs
SELF="" # this script, as a full path
SSH_OPTS=$DEF_SSH_OPTS
PRUNE_DIRS=()
EXCLUSIONS=()
SRC_LINES=()
declare -A HOST_PROVIDERS=()
TIMEOUT_BIN=""

# ------------------------------------------------------------------ UI
C_RED='' C_GRN='' C_YEL='' C_CYN='' C_DIM='' C_BLD='' C_RST='' C_DRY=''
E_RED='' E_YEL='' E_RST=''
SYM_OK='ok' SYM_CHG='+' SYM_WARN='!' SYM_ERR='x' SYM_UP='^' SYM_DN='v' SEP='|' SYM_RULE='-' SYM_PROMPT='>' SYM_MORE='...' SYM_RUN='>' SYM_NEW='*'

setup_ui() {
  local lc=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
  lc=${lc,,}
  if [[ $lc == *utf-8* || $lc == *utf8* ]]; then
    SYM_OK='✔' SYM_CHG='✚' SYM_WARN='!' SYM_ERR='✖' SYM_UP='↑' SYM_DN='↓' SEP='·' SYM_RULE='─' SYM_PROMPT='❯' SYM_MORE='…' SYM_RUN='▶' SYM_NEW='●'
  fi
  if [[ -z ${NO_COLOR:-} && $COLOR_MODE != never ]]; then
    if [[ -t 1 || $COLOR_MODE == always ]]; then
      C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_CYN=$'\e[36m' C_DIM=$'\e[2m' C_BLD=$'\e[1m' C_RST=$'\e[0m'
      C_DRY=$'\e[1;35m' # dry run: its own color, bold magenta
    fi
    if [[ -t 2 || $COLOR_MODE == always ]]; then
      E_RED=$'\e[31m' E_YEL=$'\e[33m' E_RST=$'\e[0m'
    fi
  fi
}

log() { # level message
  local ts
  if (( DRY_RUN )); then return 0; fi
  printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
  { printf '[%s] [%s] %s\n' "$ts" "$1" "$2" >>"$LOG_FILE"; } 2>/dev/null || true
}
err()  { printf '%serror:%s %s\n' "$E_RED" "$E_RST" "$*" >&2; log ERROR "$*"; }
warn() { printf '%swarning:%s %s\n' "$E_YEL" "$E_RST" "$*" >&2; log WARN "$*"; }
note() { printf '%s\n' "$*" >&2; log INFO "$*"; }
die()  { err "$*"; exit 1; }
usage_err() {
  err "$*"
  echo "Try '$PROG --help'." >&2
  if [[ -z $SPLIT_DIR ]]; then update_hint; fi # not in the menu, which has its own self-update
  exit 64
}
update_hint() { echo "Not in the help? Run '$PROG self-update', then '$PROG --help' again." >&2; }

on_err() {
  local rc=$1 line=$2 cmd=$3
  err "unexpected failure (exit $rc) at line $line: $cmd"
}

kill_tree() { # TERM a process and all its descendants (deepest first)
  local c
  for c in $(pgrep -P "$1" 2>/dev/null || true); do kill_tree "$c"; done
  kill -TERM "$1" 2>/dev/null || true
}

cleanup() {
  local pid
  if [[ ${BASHPID:-$$} != "$MAIN_PID" ]]; then return 0; fi
  trap - EXIT
  for pid in $(jobs -p 2>/dev/null || true); do
    kill_tree "$pid"
  done
  if [[ -n $TMP && -d $TMP ]]; then rm -rf -- "$TMP"; fi
  if [[ -n $SPLIT_DIR && -d $SPLIT_DIR ]]; then rm -rf -- "$SPLIT_DIR"; fi
  release_lock
}

usage() {
  cat <<EOF
$PROG $VERSION
Manage many local git repositories at once (any git host, SSH friendly).

USAGE
  $PROG [options] <command> [args]
  $PROG
      with no command, in a terminal: interactive menu (uses fzf if installed)

REPOSITORY COMMANDS  (every branch of every discovered repository)
  fetch     git fetch --all --prune; report branches that have updates
  pull      fast-forward branches that are behind their upstream
            (no network unless --fetch)
  push      push branches that are ahead of their upstream
            (never forced, never new branches)
  sync      fetch + pull + push in one pass
  status    uncommitted changes and ahead/behind/diverged/gone per branch
            (no network)
  log       last commit per repository
  list      list discovered repositories
  report    last known state from state.json (no git calls)

OTHER COMMANDS
  self-update  fast-forward the git clone this script runs from; also checked
               when the menu starts (config set selfUpdate false turns that off)
  completion   print a bash completion script for commands, options, source
               names and settings; add to ~/.bashrc:
                 eval "\$($PROG completion)"

CONFIGURATION COMMANDS
  source                       directories that are scanned for repositories
    add NAME PATH [-d DEPTH]   add a source; PATH may be relative or start
                               with ~ and is saved as a full path; -d sets
                               its own search depth
    remove NAME                remove a source (repositories are untouched)
    enable NAME...             use disabled sources again
    disable NAME...            skip sources without removing them; -s NAME
                               still picks one for a single run
    list                       show all sources (default)

  exclude                      repositories to skip
    add PATTERN                PATTERN is a path (also excludes everything
                               below it; saved as a full path), a repo
                               folder name, or a glob matched against the
                               absolute path
    remove PATTERN             remove an exclusion
    list                       show all exclusions (default)

  config                       settings in config.json
    show                       print the whole config (default)
    path                       print where config.json is
    set KEY VALUE              change a setting; KEY is one of:
      maxDepth N                 search depth below each source, 0-20
      jobs N                     parallel jobs, 1-64
      networkTimeoutSeconds N    timeout for network git calls, >= 5
      includeNestedRepos BOOL    true or false
      sshOptions TEXT            options added to every ssh call
      selfUpdate BOOL            check for updates when the menu starts
      useFzf BOOL                use fzf for the menu if installed (default
                                 true; false prints the menu instead)
      fzfLayout split|list       fzf menu layout; split (default) shows
                                 each command's output beside the menu
      commandQueue BOOL          split layout: keys pressed while a command
                                 runs are queued (default false)
      queueDelaySeconds N        queued commands: undo time, and the pause
                                 after the previous one, 0-60 (default 3)
      pruneDirs "DIR ..."        folder names never searched for repositories
      hostProviders "HOST=NAME ..."  provider shown for your own git hosts

OPTIONS
  -s, --source NAME    only this configured source (repeatable)
  -p, --path DIR       scan DIR instead of the sources (repeatable, not saved)
  -f, --filter TEXT    only repositories whose relative path contains TEXT
                       (case-insensitive, globs allowed)
      --provider NAME  only repositories whose remote is on this provider
                       (github, gitlab, bitbucket, ...)
  -d, --max-depth N    directory levels to search below each source
                       (0 = the source itself is a repository)
  -j, --jobs N         parallel jobs (default from config, currently $DEF_JOBS)
  -n, --dry-run        show what would happen; no network, nothing changed
      --fetch          (pull) run a fetch first
      --json           machine readable output on stdout
  -v, --verbose        also show up-to-date branches and informational lines
  -q, --quiet          only show repositories that need attention
      --color WHEN     auto | always | never (NO_COLOR is honoured)
      --no-color       same as --color never
  -h, --help           this text
      --version        print the version

SAFETY
  * pull is --ff-only; diverged branches, dirty working trees and repos in
    the middle of a merge/rebase/cherry-pick/bisect are skipped and
    reported, never touched.
  * branches that are not checked out are fast-forwarded without touching
    your working tree.
  * push only sends commits to the branch's existing upstream; no force,
    no tags, no new branches.
  * network commands never prompt (BatchMode for ssh, no terminal prompts)
    and have a timeout.
  * mutating commands take a lock so two runs cannot overlap.

EXAMPLES
  $PROG source add work ~/Documents/work/bitbucket
  $PROG source add personal ~/code -d 3
  $PROG sync -j 8
  $PROG status -s personal
  $PROG pull -n --fetch --json | jq '.repos[].events'
EOF
}

# ------------------------------------------------------------------ small helpers
is_uint() { [[ ${1:-} =~ ^[0-9]+$ ]]; }
in_range() { is_uint "${1:-}" && (( $1 >= $2 && $1 <= $3 )); } # value min max

need_val() { if (( $# < 2 )); then usage_err "option $1 requires a value"; fi; }

confirm() {
  local a
  if [[ ! -t 0 ]]; then return 1; fi
  read -r -p "$1 [y/N] " a || return 1
  [[ $a =~ ^[Yy] ]]
}

abspath() { # physical absolute path of an existing directory
  local p
  p=$(fullpath "$1") || return 1
  if [[ ! -d $p ]]; then return 1; fi
  printf '%s' "$p"
}

exclude_pattern() { # what looks like a path becomes a full path; repo names and patterns starting with a glob stay as typed
  case $1 in
    [*?[]*) printf '%s' "$1" ;;
    */*|.|..|"~") fullpath "$1" ;;
    *) if [[ -d $1 ]]; then fullpath "$1"; else printf '%s' "$1"; fi ;;
  esac
}

json_edit() { # file, then jq args (filter last); atomic in-place update
  local file=$1 tmp
  shift
  tmp=$(mktemp "$file.XXXXXX") || die "cannot create temp file next to $file"
  if jq "$@" "$file" >"$tmp"; then
    mv -f -- "$tmp" "$file"
  else
    rm -f -- "$tmp"
    die "failed to update $file"
  fi
}

# ------------------------------------------------------------------ requirements / setup
install_cmd() { # tools -> the command that installs them on this system; nothing if the distro is not known
  local k v id="" like="" cmd="" sudo="sudo "
  if (( EUID == 0 )); then sudo=""; fi
  if [[ $OSTYPE == darwin* ]]; then
    id=macos
  elif [[ -r /etc/os-release ]]; then
    while IFS='=' read -r k v; do
      v=${v//[\"\']/}
      case $k in ID) id=$v ;; ID_LIKE) like=$v ;; esac
    done </etc/os-release
  fi
  for k in $id $like; do # a derivative names the distros it is based on in ID_LIKE
    case $k in
      macos) cmd="brew install" ;;
      debian|ubuntu) cmd="${sudo}apt install" ;;
      fedora|rhel|centos) cmd="${sudo}dnf install" ;;
      arch) cmd="${sudo}pacman -S" ;;
      suse|opensuse*) cmd="${sudo}zypper install" ;;
      alpine) cmd="${sudo}apk add" ;;
      void) cmd="${sudo}xbps-install -S" ;;
      nixos) cmd="nix-shell -p" ;;
      *) continue ;;
    esac
    v="$*"
    printf '%s %s' "$cmd" "${v/timeout/coreutils}"
    return 0
  done
}

install_hint() { # text, tools -> ". text: command", or nothing if the distro is not known
  local cmd
  cmd=$(install_cmd "${@:2}")
  if [[ -n $cmd ]]; then printf '. %s: %s' "$1" "$cmd"; fi
}

tools_die() { # message, tools it is about: fatal, but names the commands that work without them
  local cmds="'$PROG --help'"
  err "$1"
  if [[ " ${*:2} " != *" git "* ]] && command -v git >/dev/null 2>&1; then cmds="'$PROG self-update', then $cmds"; fi
  echo "Until then you can still run $cmds." >&2
  exit 1
}

require_tools() { # tools among git and jq: dies if one is missing or too old
  local t v
  local -a missing=()
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  if (( ${#missing[@]} )); then tools_die "missing required tool(s): ${missing[*]}$(install_hint "Install with" "${missing[@]}")" "${missing[@]}"; fi

  for t in "$@"; do
    v=$("$t" --version)
    if [[ $v =~ ([0-9]+)\.([0-9]+) ]]; then
      case $t in
        git) if (( BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 23) )); then
               tools_die "git >= 2.23 is required (found: $v)$(install_hint "Update with" git)" git
             fi ;;
        jq) if (( BASH_REMATCH[1] < 1 || (BASH_REMATCH[1] == 1 && BASH_REMATCH[2] < 6) )); then
              tools_die "jq >= 1.6 is required (found: $v)$(install_hint "Update with" jq)" jq
            fi ;;
      esac
    fi
  done
  if command -v timeout >/dev/null 2>&1; then TIMEOUT_BIN=timeout
  elif command -v gtimeout >/dev/null 2>&1; then TIMEOUT_BIN=gtimeout
  fi
}

ensure_app_dirs() {
  mkdir -p -- "$APP_DIR" "$LOG_DIR" || die "cannot create $APP_DIR"
  chmod 700 -- "$APP_DIR" 2>/dev/null || true
}

rotate_logs() {
  local today size=0
  local -a old=()
  printf -v today '%(%Y-%m-%d)T' -1
  LOG_FILE=$LOG_DIR/repoman-$today.log
  if (( DRY_RUN )); then return 0; fi # rotation moves and deletes files
  if [[ -s $LOG_FILE ]]; then size=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0); fi
  size=${size//[[:space:]]/}
  if (( size > 10485760 )); then
    mv -f -- "$LOG_FILE" "${LOG_FILE%.log}-$(date +%H%M%S).log" 2>/dev/null || true
  fi
  old=("$LOG_DIR"/repoman-*.log)
  if (( ${#old[@]} <= 5 )); then return 0; fi
  # shellcheck disable=SC2012  # file names are generated by this script
  mapfile -t old < <(ls -1t -- "${old[@]}" 2>/dev/null | tail -n +6 || true)
  if (( ${#old[@]} )); then rm -f -- "${old[@]}" 2>/dev/null || true; fi
}

claim() { # path [content]: create the file only if it does not exist yet, atomically (O_EXCL); 1 = someone else has it
  # not "mkdir": uutils coreutils (Ubuntu 26.04) mkdir can succeed in two processes at once for the same directory
  local rc=0
  set -C
  { printf '%s\n' "${2:-}" >"$1"; } 2>/dev/null || rc=1
  set +C
  return "$rc"
}

lock_claim() { mkdir -p -- "$LOCK_DIR" 2>/dev/null; claim "$LOCK_DIR/pid" $$; } # the pid file is the lock; the dir stays for compatibility

acquire_lock() { # 0 = acquired, 1 = held by someone else
  local pid
  if lock_claim; then LOCK_HELD=1; return 0; fi
  pid=$(cat -- "$LOCK_DIR/pid" 2>/dev/null || true)
  if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
    err "another $PROG is already running (pid $pid). If that is wrong: rm -rf '$LOCK_DIR'"
    return 1
  fi
  warn "removing stale lock (pid ${pid:-unknown} is gone)"
  rm -rf -- "$LOCK_DIR"
  if lock_claim; then LOCK_HELD=1; return 0; fi
  err "could not acquire lock $LOCK_DIR"
  return 1
}

release_lock() {
  if (( LOCK_HELD )); then rm -rf -- "$LOCK_DIR" 2>/dev/null || true; LOCK_HELD=0; fi
}

# ------------------------------------------------------------------ config + state
default_config() {
  jq -n --argjson d "$DEF_DEPTH" --argjson j "$DEF_JOBS" --argjson t "$DEF_TIMEOUT" \
        --argjson p "$DEF_PRUNE" --arg s "$DEF_SSH_OPTS" '{
    version: 2,
    settings: {
      maxDepth: $d, jobs: $j, networkTimeoutSeconds: $t, includeNestedRepos: false,
      sshOptions: $s, pruneDirs: $p, hostProviders: {}
    },
    sources: [],
    exclusions: []
  }'
}

migrate_v1_config() {
  note "Migrating config to v2 (old file kept as $CONFIG_FILE.v1.bak)"
  cp -p -- "$CONFIG_FILE" "$CONFIG_FILE.v1.bak"
  json_edit "$CONFIG_FILE" --argjson d "$(default_config)" '
    def lst: if . == null then [] elif type == "array" then . else [.] end;
    . as $old
    | $d
    | .sources = (
        [ ($old.BaseDirs | lst)[] | select(type == "string" and length > 0) ]
        | map({ name: (split("/") | map(select(length > 0)) | (last // "source") | gsub("[^A-Za-z0-9._-]"; "_")),
                path: ., enabled: true })
        | reduce .[] as $s ({seen: {}, out: []};
            ($s.name) as $n | (.seen[$n] // 0) as $c
            | .seen[$n] = $c + 1
            | .out += [ $s | .name = (if $c == 0 then $n else "\($n)-\($c + 1)" end) ])
        | .out)
    | .exclusions = ($old.ExceptedRepos | lst | map(select(type == "string" and length > 0)) | unique)'
}

CFG=()
config_ensure() { # checks config.json (created or migrated if needed) -> CFG: the settings, then tagged lines (P X S H, E = error) for load_config
  local out
  if [[ ! -e $CONFIG_FILE ]]; then
    default_config >"$CONFIG_FILE" || die "cannot write $CONFIG_FILE"
  fi
  # one jq for everything: this runs for every command and every time the menu is drawn
  out=$(jq -r --argjson d "$DEF_DEPTH" --argjson j "$DEF_JOBS" --argjson t "$DEF_TIMEOUT" --arg s "$DEF_SSH_OPTS" --argjson p "$DEF_PRUNE" '
    if . == null or . == false then "invalid"
    elif (try ((.version // 0) < 2) catch false) then "v1"
    elif (try (((.settings // {}) | type == "object") and ((.sources // []) | type == "array")
               and ((.exclusions // []) | type == "array")) catch false) | not then "structure"
    else "ok",
      ((.settings // {}) | (.maxDepth // $d), (.jobs // $j), (.networkTimeoutSeconds // $t),
        (.includeNestedRepos // false), (.sshOptions // $s), (.selfUpdate != false), (.useFzf != false),
        (if .fzfLayout == "list" then "list" else "split" end), (.commandQueue == true), (.queueDelaySeconds // 3) | tostring),
      (try ((.settings.pruneDirs // $p) | .[] | "P\(.)") catch "E\(.)"),
      ((.exclusions // [])[] | select(type == "string" and length > 0) | "X" + .),
      (try ((.sources // [])[] | "S" + ([ .name, .path, ((.maxDepth // null) | tostring), (.enabled != false | tostring) ] | @tsv)) catch "E\(.)"),
      (try ((.settings.hostProviders // {}) | to_entries[] | "H" + ([.key, (.value | tostring)] | @tsv)) catch "E\(.)")
    end' "$CONFIG_FILE" 2>/dev/null) || out=invalid
  mapfile -t CFG <<<"$out"
  case ${CFG[0]} in
    ok) CFG=("${CFG[@]:1}") ;;
    v1) migrate_v1_config; config_ensure ;;
    structure) die "config has an invalid structure (settings/sources/exclusions): $CONFIG_FILE" ;;
    *) die "config is not valid JSON: $CONFIG_FILE" ;;
  esac
}

state_ensure() {
  local bak
  if [[ ! -e $STATE_FILE ]]; then
    printf '{"version":2,"lastUpdated":null,"repositories":{}}\n' >"$STATE_FILE" || die "cannot write $STATE_FILE"
    return 0
  fi
  if ! jq -e '.version == 2 and (.repositories | type == "object")' "$STATE_FILE" >/dev/null 2>&1; then
    bak=$STATE_FILE.bak-$(date +%Y%m%d%H%M%S)
    mv -f -- "$STATE_FILE" "$bak"
    warn "state file was invalid or from an older version; moved to $bak, starting fresh"
    printf '{"version":2,"lastUpdated":null,"repositories":{}}\n' >"$STATE_FILE" || die "cannot write $STATE_FILE"
  fi
}

load_config() {
  local l h p i
  config_ensure
  DEPTH=${CFG[0]} JOBS=${CFG[1]} NET_TIMEOUT=${CFG[2]} SSH_OPTS=${CFG[4]}
  in_range "$DEPTH" 0 20 || die "config: settings.maxDepth must be an integer 0-20"
  in_range "$JOBS" 1 64 || die "config: settings.jobs must be an integer 1-64"
  in_range "$NET_TIMEOUT" 5 86400 || die "config: settings.networkTimeoutSeconds must be an integer >= 5"
  INCLUDE_NESTED=0
  if [[ ${CFG[3]} == true ]]; then INCLUDE_NESTED=1; fi
  SELF_UPDATE=1
  if [[ ${CFG[5]} == false ]]; then SELF_UPDATE=0; fi
  USE_FZF=1
  if [[ ${CFG[6]} == false ]]; then USE_FZF=0; fi
  FZF_LAYOUT=${CFG[7]}
  QUEUE=0
  if [[ ${CFG[8]} == true ]]; then QUEUE=1; fi
  QUEUE_DELAY=${CFG[9]}
  in_range "$QUEUE_DELAY" 0 60 || die "config: settings.queueDelaySeconds must be an integer 0-60"

  if [[ -n $OPT_JOBS ]]; then JOBS=$OPT_JOBS; fi

  PRUNE_DIRS=() EXCLUSIONS=() SRC_LINES=() HOST_PROVIDERS=()
  for l in "${CFG[@]:10}"; do
    case $l in
      P*) PRUNE_DIRS+=("${l:1}") ;;
      X*) EXCLUSIONS+=("${l:1}") ;;
      S*) SRC_LINES+=("${l:1}") ;;
      H*) IFS=$'\t' read -r h p <<<"${l:1}"
          if [[ -n $h ]]; then HOST_PROVIDERS[${h,,}]=$p; fi ;;
      E*) warn "config: ${l:1}" ;; # a value of the wrong type: the rest still applies
    esac
  done
  for i in "${!EXCLUSIONS[@]}"; do # hand-edited paths, which could never match while relative
    # shellcheck disable=SC2088  # matching a literal "~", not expanding it
    case ${EXCLUSIONS[i]} in
      ./*|../*|"~"|"~/"*) EXCLUSIONS[i]=$(fullpath "${EXCLUSIONS[i]}") ;;
    esac
  done
}

# ------------------------------------------------------------------ discovery
is_excluded() { # absolute repo path
  local path=$1 e base=${1##*/}
  for e in "${EXCLUSIONS[@]}"; do
    if [[ $path == "$e" || $base == "$e" || $path == "$e"/* ]]; then return 0; fi
    # shellcheck disable=SC2053  # glob match against the pattern on purpose
    if [[ $path == $e ]]; then return 0; fi
  done
  return 1
}

matches_filter() { # relative path
  local lr=${1,,} f
  if (( ${#FILTERS[@]} == 0 )); then return 0; fi
  for f in "${FILTERS[@]}"; do
    # shellcheck disable=SC2053
    if [[ $lr == *${f,,}* ]]; then return 0; fi
  done
  return 1
}

ROOTS=()
resolve_roots() {
  ROOTS=()
  local p abs line name path depth enabled s found=0
  local -A want=()
  if (( ${#PATHS[@]} )); then
    for p in "${PATHS[@]}"; do
      if ! abs=$(abspath "$p"); then err "path does not exist or is not a directory: $p"; return 1; fi
      ROOTS+=("(cli)"$'\t'"$abs"$'\t'"${OPT_DEPTH:-$DEPTH}")
    done
    return 0
  fi
  for s in "${FILTER_SOURCES[@]}"; do want[$s]=0; done
  for line in "${SRC_LINES[@]}"; do
    IFS=$'\t' read -r name path depth enabled <<<"$line"
    if (( ${#want[@]} )); then
      if [[ -z ${want[$name]:-} ]]; then continue; fi
      want[$name]=1
    elif [[ $enabled != true ]]; then
      continue
    fi
    if [[ $depth == null || -z $depth ]]; then depth=$DEPTH; fi
    if [[ -n $OPT_DEPTH ]]; then depth=$OPT_DEPTH; fi
    ROOTS+=("$name"$'\t'"$path"$'\t'"$depth")
    found=1
  done
  for s in "${!want[@]}"; do
    if [[ ${want[$s]} == 0 ]]; then err "unknown source: $s (see '$PROG source list')"; return 1; fi
  done
  if (( ! found )); then
    if (( ${#SRC_LINES[@]} == 0 )); then
      err "no sources configured. Add one with: $PROG source add NAME PATH   (or use --path DIR)"
      if (( ! JSON )) && confirm "Add the current directory ($PWD) as source '${PWD##*/}'?"; then
        source_add_impl "${PWD##*/}" "$PWD" ""
        load_config
        resolve_roots
        return $?
      fi
    else
      err "no enabled sources match (see '$PROG source list')"
    fi
    return 1
  fi
  return 0
}

REPO_PATH=() REPO_SRC=() REPO_REL=() REPO_W=0 PROV_W=0 PROTO_W=0 META_LABEL="" META_PROTO=""
EXCLUDED_COUNT=0
discover_repos() {
  REPO_PATH=() REPO_SRC=() REPO_REL=()
  EXCLUDED_COUNT=0
  local entry rname rpath rdepth first d cand repo gd rel p nested
  local -A seen=() all=()
  local -a cands=() fargs=()
  for entry in "${ROOTS[@]}"; do
    IFS=$'\t' read -r rname rpath rdepth <<<"$entry"
    if ! rpath=$(abspath "$rpath"); then warn "source '$rname': directory not found: ${entry#*$'\t'}"; continue; fi
    fargs=("$rpath" -mindepth 1 -maxdepth $((rdepth + 1)))
    if (( ${#PRUNE_DIRS[@]} )); then
      fargs+=('(')
      first=1
      for d in "${PRUNE_DIRS[@]}"; do
        if (( first )); then first=0; else fargs+=(-o); fi
        fargs+=(-name "$d")
      done
      fargs+=(')' -prune -o)
    fi
    fargs+=(-name .git -print0 -prune)
    cands=()
    mapfile -d '' -t cands < <(find "${fargs[@]}" 2>/dev/null | sort -z || true)

    # pass 1: collect all repo roots (so nesting can be decided independent of order)
    local -a roots_here=()
    for cand in "${cands[@]}"; do
      repo=${cand%/.git}
      if [[ -z $repo ]]; then continue; fi
      if [[ -f $cand ]]; then # .git file: linked worktree or submodule
        gd=$(git -C "$repo" rev-parse --absolute-git-dir 2>/dev/null || true)
        if [[ $gd =~ /worktrees/[^/]+$ ]]; then continue; fi # linked worktree: its main repo handles it
      fi
      all[$repo]=1
      roots_here+=("$repo")
    done
    # pass 2: drop nested / duplicate / excluded
    for repo in "${roots_here[@]}"; do
      if [[ -n ${seen[$repo]:-} ]]; then continue; fi
      nested=0
      if (( ! INCLUDE_NESTED )); then
        p=$repo
        while [[ $p == */* ]]; do
          p=${p%/*}
          if [[ -z $p ]]; then break; fi
          if [[ -n ${all[$p]:-} ]]; then nested=1; break; fi
        done
      fi
      if (( nested )); then continue; fi
      seen[$repo]=1
      if [[ $repo == "$rpath" ]]; then rel=${repo##*/}; else rel=${repo#"$rpath"/}; fi
      if ! matches_filter "$rel"; then continue; fi
      if is_excluded "$repo"; then EXCLUDED_COUNT=$((EXCLUDED_COUNT + 1)); continue; fi
      REPO_PATH+=("$repo") REPO_SRC+=("$rname") REPO_REL+=("$rel")
    done
  done
}

# ------------------------------------------------------------------ remote url / provider
detect_provider() { # host -> sets W_PROVIDER (no subshell: it runs once per repo)
  local h=${1,,}
  if [[ -n $h && -n ${HOST_PROVIDERS[$h]:-} ]]; then W_PROVIDER=${HOST_PROVIDERS[$h]}; return 0; fi
  case $h in
    "") W_PROVIDER=none ;;
    local) W_PROVIDER=local ;;
    github.com|*.github.com) W_PROVIDER=github ;;
    gitlab.com|*.gitlab.com) W_PROVIDER=gitlab ;;
    bitbucket.org|*.bitbucket.org) W_PROVIDER=bitbucket ;;
    codeberg.org) W_PROVIDER=codeberg ;;
    dev.azure.com|ssh.dev.azure.com|*.visualstudio.com) W_PROVIDER=azure ;;
    git.sr.ht|sr.ht) W_PROVIDER=sourcehut ;;
    *github*) W_PROVIDER=github ;;       # ssh aliases such as github-personal
    *gitlab*) W_PROVIDER=gitlab ;;
    *bitbucket*) W_PROVIDER=bitbucket ;;
    *gitea*|*forgejo*) W_PROVIDER=gitea ;;
    *) W_PROVIDER=other ;;
  esac
}

parse_remote_url() { # url -> sets W_HOST W_PROTO W_PROVIDER
  local url=$1 rest
  W_HOST="" W_PROTO="none"
  if [[ -z $url ]]; then W_PROVIDER=none; return 0; fi
  if [[ $url =~ ^(ssh|git\+ssh|ssh\+git)://([^/]*)(/|$) ]]; then
    W_PROTO=ssh; rest=${BASH_REMATCH[2]}; rest=${rest##*@}; W_HOST=${rest%%:*}
  elif [[ $url =~ ^(https?)://([^/]*)(/|$) ]]; then
    W_PROTO=${BASH_REMATCH[1]}; rest=${BASH_REMATCH[2]}; rest=${rest##*@}; W_HOST=${rest%%:*}
  elif [[ $url =~ ^git://([^/:]*) ]]; then
    W_PROTO=git; W_HOST=${BASH_REMATCH[1]}
  elif [[ $url == file://* || $url == /* || $url == ./* || $url == ../* ]]; then
    W_PROTO='file'; W_HOST='local'
  elif [[ $url =~ ^([^@/]+@)?([^:/]+):(.*)$ ]]; then # scp-like: git@host:owner/repo.git
    W_PROTO=ssh; W_HOST=${BASH_REMATCH[2]}
  else
    W_PROTO=unknown
  fi
  W_HOST=${W_HOST,,}
  detect_provider "$W_HOST"
}

# ------------------------------------------------------------------ git network wrapper (worker context)
NET_OUT="" NET_RC=0
git_net() { # git args...  (runs in $W_PATH, never prompts, bounded by timeout)
  local -a pre=() sshenv=()
  local base mark=$TMP/unreachable/${W_HOST//\//_} slots=$TMP/hosts/${W_HOST//\//_} slot="" k
  # a host that could not be reached earlier in this run is not tried again, so a down host costs one timeout
  if [[ -n $W_HOST && -e $mark ]]; then
    NET_OUT="skipped: $W_HOST was unreachable earlier in this run" NET_RC=1
    return 0
  fi
  # take one of HOST_SLOTS slots for this host (claim is atomic); holders always release, git_net is bounded by timeout
  if [[ -n $W_HOST && $W_HOST != local ]]; then
    mkdir -p "$slots" 2>/dev/null
    while [[ -z $slot && -d $slots ]]; do
      for ((k = 0; k < HOST_SLOTS; k++)); do
        if claim "$slots/$k"; then slot=$slots/$k; break; fi
      done
      if [[ -z $slot ]]; then sleep 0.2; fi
    done
    if [[ -e $mark ]]; then # marked while this repo waited for a slot
      rm -f -- "$slot"
      NET_OUT="skipped: $W_HOST was unreachable earlier in this run" NET_RC=1
      return 0
    fi
  fi
  if [[ -n $TIMEOUT_BIN ]]; then pre=("$TIMEOUT_BIN" -k 5 "$NET_TIMEOUT"); fi
  if [[ -z ${GIT_SSH_COMMAND:-} && -z ${GIT_SSH:-} && -n $SSH_OPTS ]]; then
    base=$(git -C "$W_PATH" config --get core.sshCommand 2>/dev/null || true)
    if [[ -z $base ]]; then base=ssh; fi
    sshenv=(env "GIT_SSH_COMMAND=$base $SSH_OPTS")
  fi
  NET_OUT=$("${pre[@]}" "${sshenv[@]}" git -C "$W_PATH" "$@" 2>&1)
  NET_RC=$?
  if [[ -n $slot ]]; then rm -f -- "$slot"; fi
  # with one remote the failure is that host's; with more, only if git names it (an ssh alias hides the real name)
  if (( NET_RC )) && [[ -n $W_HOST ]] && is_unreachable "$NET_OUT" &&
     { (( ${#W_REMOTES[@]} == 1 )) || [[ ${NET_OUT,,} == *"$W_HOST"* ]]; }; then
    mkdir -p "$TMP/unreachable" && : >"$mark"
  fi
}

is_unreachable() { # output: the host could not be resolved or connected to (retrying will not help soon)
  [[ $1 == *"Could not resolve"* || $1 == *"Temporary failure in name resolution"* ||
     $1 == *"Connection timed out"* || $1 == *"Connection refused"* || $1 == *"Network is unreachable"* ||
     $1 == *"No route to host"* || $1 == *"Operation timed out"* || $1 == *"was unreachable earlier"* ]]
}

is_transient() { # rc output
  local o=$2
  if (( $1 == 124 || $1 == 137 )); then return 0; fi
  if is_unreachable "$o"; then return 1; fi
  [[ $o == *"timed out"* || $o == *"kex_exchange_identification"* || $o == *"Connection closed by"* || $o == *"Connection reset"* ||
     $o == *"early EOF"* || $o == *"RPC failed"* || $o == *"Temporary failure"* ||
     $o == *"hung up unexpectedly"* ]]
}

classify_git_error() { # rc output -> short human reason
  local rc=$1 o=$2 line
  if (( rc == 124 || rc == 137 )); then printf 'timed out after %ss' "$NET_TIMEOUT"; return 0; fi
  case $o in
    *"was unreachable earlier"*)
      printf '%s' "${o#skipped: }" ;;
    *"Permission denied (publickey"*|*"Permission denied, please try again"*)
      printf 'SSH authentication failed (is the key loaded in ssh-agent?)' ;;
    *"Host key verification failed"*)
      printf 'SSH host key verification failed (connect once manually to trust the host)' ;;
    *"Could not resolve hostname"*|*"Temporary failure in name resolution"*)
      printf 'cannot resolve remote host (offline?)' ;;
    *"Connection timed out"*|*"Connection refused"*|*"Network is unreachable"*|*"No route to host"*|*"Operation timed out"*)
      printf 'cannot connect to remote' ;;
    *"kex_exchange_identification"*|*"Connection closed by"*)
      printf 'remote closed the connection (server busy? try fewer --jobs)' ;;
    *"terminal prompts disabled"*|*"could not read Username"*|*"Authentication failed"*)
      printf 'HTTPS authentication required (use an SSH remote or a credential helper)' ;;
    *"protected branch"*|*"pre-receive hook declined"*|*"GH006"*|*"remote rejected"*)
      printf 'rejected by remote (protected branch or hook)' ;;
    *"non-fast-forward"*|*"fetch first"*|*"[rejected]"*)
      printf 'rejected: remote has commits you do not have (fetch/pull first)' ;;
    *"Repository not found"*|*"does not appear to be a git repository"*|*"not found"*)
      printf 'remote repository not found or no access' ;;
    *)
      while IFS= read -r line; do
        line=${line//[$'\t\r']/ }
        if [[ -n ${line//[[:space:]]/} ]]; then printf '%.200s' "$line"; return 0; fi
      done <<<"$o"
      printf 'git exited with status %s' "$rc" ;;
  esac
}

# ------------------------------------------------------------------ worker (one per repository, runs in a subshell)
W_PATH="" W_REL="" W_SOURCE="" W_STATUS=ok
W_BR="" W_EV="" W_BODY="" W_RO=() # branch lines, event lines, screen lines, remote-only branches
W_HOST="" W_PROTO="" W_PROVIDER="" W_REMOTEURL="" W_CUR=""
W_FETCHED=false W_VALID=true W_DIRTY=-1 W_UNTRACKED=-1 W_BW=0 W_STALE=1
W_REMOTES=()
W_NAME=() W_UP=() W_UPS=() W_REMOTE=() W_RREF=() W_AHEAD=() W_BEHIND=() W_GONE=() W_WT=()
declare -A W_ONCE=() W_HELD=()
readonly FMT=$'%(refname)\x1f%(upstream)\x1f%(upstream:short)\x1f%(upstream:remotename)\x1f%(upstream:remoteref)\x1f%(upstream:track,nobracket)\x1f%(worktreepath)'

w_event() { # level branch action message [shown] ; levels: info out plan act warn error ; shown: colored text for the screen
  local level=$1 branch=$2 action=$3 msg=$4 shown=${5:-} col=''
  msg=${msg//[$'\t\r\n']/ }
  W_EV+=$level$'\t'$branch$'\t'$action$'\t'$msg$'\n'
  case $level in # error > warn > changed > ok
    error) W_STATUS=error ;;
    warn) if [[ $W_STATUS != error ]]; then W_STATUS=warn; fi ;;
    act) if [[ $W_STATUS == ok ]]; then W_STATUS=changed; fi ;;
  esac
  if [[ $level == info ]] && (( ! VERBOSE )); then return 0; fi
  case $level in
    act) col=$C_GRN ;; plan) col=$C_DRY ;; warn) col=$C_YEL ;; error) col=$C_RED ;; info) col=$C_DIM ;;
  esac
  if [[ -n $branch ]]; then
    printf -v shown '%-*s %s%s%s' "$W_BW" "$branch" "$col" "$msg" "$C_RST"
  else
    shown=$col${shown:-$msg}$C_RST
  fi
  W_BODY+="    $shown"$'\n'
}

w_event_once() { # key level branch action message
  local key=$1
  shift
  if [[ -n ${W_ONCE[$key]:-} ]]; then return 0; fi
  W_ONCE[$key]=1
  w_event "$@"
}

REMOTES=() REMOTE_URL=""
read_remotes() { # file with "git remote -v" -> REMOTES (names), REMOTE_URL (fetch URL of origin, or else of the first one)
  local line name url first=""
  REMOTES=() REMOTE_URL=""
  while IFS= read -r line; do
    name=${line%%$'\t'*} url=${line#*$'\t'}
    if [[ $url == *" (push)" ]]; then continue; fi
    REMOTES+=("$name")
    if [[ $url == *" (fetch)"* ]]; then url=${url% (fetch)*}; else url=$name; fi # no URL set: git uses the name
    if [[ -z $first || $name == origin ]]; then first=$name REMOTE_URL=$url; fi
  done <"$1"
}

w_init() { # file with "git remote -v" (written here if missing)
  local out
  if ! out=$(git -C "$W_PATH" rev-parse --absolute-git-dir 2>&1); then
    W_VALID=false
    w_event error "" init "not a usable git repository: ${out%%$'\n'*}"
    return 1
  fi
  W_CUR=$(git -C "$W_PATH" symbolic-ref --short -q HEAD 2>/dev/null) || W_CUR="(detached)"
  # cmd_repos already ran "git remote -v" to size the columns, except for --json
  if [[ ! -e $1 ]]; then git -C "$W_PATH" remote -v >"$1" 2>/dev/null; fi
  read_remotes "$1"
  W_REMOTES=("${REMOTES[@]}") W_REMOTEURL=$REMOTE_URL
  parse_remote_url "$REMOTE_URL"
  return 0
}

w_snapshot() { # fills the W_* branch arrays from refs/heads, unless nothing moved a ref since the last time (W_STALE)
  if (( ! W_STALE )); then return 0; fi
  W_NAME=() W_UP=() W_UPS=() W_REMOTE=() W_RREF=() W_AHEAD=() W_BEHIND=() W_GONE=() W_WT=()
  local out ref up ups remote rref track wt ahead behind gone
  local re_a='ahead ([0-9]+)' re_b='behind ([0-9]+)'
  if ! out=$(git -C "$W_PATH" for-each-ref --format="$FMT" refs/heads 2>&1); then
    w_event error "" snapshot "cannot read branches: ${out%%$'\n'*}"
    return 1
  fi
  W_STALE=0
  W_BR=""
  if [[ -z $out ]]; then return 0; fi
  while IFS=$'\x1f' read -r ref up ups remote rref track wt; do
    if [[ -z $ref ]]; then continue; fi
    ahead=0 behind=0 gone=0
    if [[ $track == gone ]]; then
      gone=1
    else
      if [[ $track =~ $re_a ]]; then ahead=${BASH_REMATCH[1]}; fi
      if [[ $track =~ $re_b ]]; then behind=${BASH_REMATCH[1]}; fi
    fi
    W_NAME+=("${ref#refs/heads/}") W_UP+=("$up") W_UPS+=("$ups") W_REMOTE+=("$remote") W_RREF+=("$rref")
    W_AHEAD+=("$ahead") W_BEHIND+=("$behind") W_GONE+=("$gone") W_WT+=("$wt")
    # branch column is as wide as the longest branch name in this repo
    if (( ${#W_NAME[-1]} > W_BW )); then W_BW=${#W_NAME[-1]}; fi
    W_BR+=${ref#refs/heads/}$'\t'$ups$'\t'$ahead$'\t'$behind$'\t'$gone$'\t'$wt$'\n'
  done <<<"$out"
  return 0
}

w_remote_only() { # remote-tracking branches that have no local branch tracking them
  local refs r i
  W_RO=()
  local -A tracked=()
  refs=$(git -C "$W_PATH" for-each-ref --format='%(refname)' refs/remotes 2>/dev/null) || return 0
  for i in "${!W_NAME[@]}"; do
    if [[ -n ${W_UP[$i]} ]]; then tracked[${W_UP[$i]}]=1; fi
  done
  while IFS= read -r r; do
    if [[ -z $r || $r == refs/remotes/+([^/])/HEAD ]]; then continue; fi
    if [[ -z ${tracked[$r]:-} ]]; then W_RO+=("${r#refs/remotes/}"); fi
  done <<<"$refs"
}

w_operation() { # worktree path -> prints the operation in progress there, if any
  local wt=$1 p i
  local -a ops=(MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-merge rebase-apply) args=() paths=()
  for p in "${ops[@]}"; do args+=(--git-path "$p"); done
  mapfile -t paths < <(git -C "$wt" rev-parse "${args[@]}" 2>/dev/null)
  for i in "${!paths[@]}"; do
    p=${paths[i]}
    if [[ $p != /* ]]; then p=$wt/$p; fi
    if [[ -e $p ]]; then printf 'operation in progress (%s)' "${ops[i]}"; return 0; fi
  done
}

w_block_reason() { # worktree path -> prints why we must not touch it (nothing if it is safe)
  local n
  n=$(w_operation "$1")
  if [[ -n $n ]]; then printf '%s' "$n"; return 0; fi
  n=$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null | wc -l)
  n=${n//[[:space:]]/}
  if (( n > 0 )); then printf '%s uncommitted change(s)' "$n"; fi
  return 0
}

w_find_held() { # fills W_HELD: branch -> worktree where a rebase/bisect holds it (HEAD is detached, so %(worktreepath) is empty)
  local line wt p b
  local -a files=()
  W_HELD=()
  while IFS= read -r line; do
    if [[ $line != "worktree "* ]]; then continue; fi
    wt=${line#worktree }
    mapfile -t files < <(git -C "$wt" rev-parse --git-path rebase-merge/head-name --git-path rebase-apply/head-name --git-path BISECT_START 2>/dev/null)
    for p in "${files[@]}"; do
      if [[ $p != /* ]]; then p=$wt/$p; fi
      if [[ ! -f $p ]]; then continue; fi
      b=$(<"$p")
      b=${b#refs/heads/}
      if [[ -n $b ]]; then W_HELD[$b]=$wt; fi
    done
  done < <(git -C "$W_PATH" worktree list --porcelain 2>/dev/null)
}

w_fetch() {
  local reason
  if (( ${#W_REMOTES[@]} == 0 )); then w_event info "" fetch "no remotes configured"; return 0; fi
  if (( DRY_RUN )); then
    w_event plan "" fetch "would fetch ${#W_REMOTES[@]} remote(s): ${W_REMOTES[*]}"
    return 0
  fi
  for _ in 1 2; do
    git_net fetch --all --prune --recurse-submodules=no --quiet
    if (( NET_RC == 0 )); then break; fi
    if ! is_transient "$NET_RC" "$NET_OUT"; then break; fi
    sleep $((2 + RANDOM % 3)) # spread retries so throttled repos do not all come back at once
  done
  if (( NET_RC == 0 )); then
    W_FETCHED=true
    w_event info "" fetch "fetched ${#W_REMOTES[@]} remote(s)"
  else
    reason=$(classify_git_error "$NET_RC" "$NET_OUT")
    w_event error "" fetch "fetch failed: $reason"
  fi
}

w_report_branches() { # mode: all | problems
  local mode=$1 i n
  for i in "${!W_NAME[@]}"; do
    n=${W_NAME[$i]}
    if [[ -z ${W_UP[$i]} ]]; then
      if [[ $mode == all ]]; then w_event info "$n" state "no upstream (local only)"; fi
    elif (( W_GONE[i] )); then
      w_event_once "gone:$n" warn "$n" state "upstream no longer exists on the remote (local branch kept)"
    elif (( W_AHEAD[i] > 0 && W_BEHIND[i] > 0 )); then
      w_event_once "div:$n" warn "$n" state "diverged ($SYM_UP${W_AHEAD[$i]} $SYM_DN${W_BEHIND[$i]}): needs manual merge/rebase"
    elif [[ $mode == all ]]; then
      if (( W_BEHIND[i] > 0 )); then
        w_event out "$n" state "$SYM_DN${W_BEHIND[$i]} behind ${W_UPS[$i]} (updates available)"
      elif (( W_AHEAD[i] > 0 )); then
        w_event out "$n" state "$SYM_UP${W_AHEAD[$i]} ahead of ${W_UPS[$i]} (unpushed)"
      else
        w_event info "$n" state "up to date"
      fi
    fi
  done
}

w_pull() {
  local i n wt reason out behind held=0
  for i in "${!W_NAME[@]}"; do
    n=${W_NAME[$i]} behind=${W_BEHIND[$i]} wt=${W_WT[$i]}
    if [[ -z ${W_UP[$i]} ]] || (( W_GONE[i] || behind == 0 )); then continue; fi
    if (( W_AHEAD[i] > 0 )); then
      w_event_once "div:$n" warn "$n" pull "diverged ($SYM_UP${W_AHEAD[$i]} $SYM_DN$behind): needs manual merge/rebase; skipped"
      continue
    fi
    if (( ! held )); then w_find_held; held=1; fi # only once something can be pulled
    if [[ -n ${W_HELD[$n]:-} ]]; then
      w_event warn "$n" pull "skipped, rebase or bisect in progress in ${W_HELD[$n]}"
      continue
    fi
    if [[ -n $wt ]]; then
      reason=$(w_block_reason "$wt")
      if [[ -n $reason ]]; then
        w_event warn "$n" pull "skipped, checked-out worktree has $reason"
        continue
      fi
      if (( DRY_RUN )); then w_event plan "$n" pull "would fast-forward $SYM_DN$behind"; continue; fi
      W_STALE=1
      if out=$(git -C "$wt" merge --ff-only --quiet "${W_UP[$i]}" 2>&1); then
        w_event act "$n" pull "fast-forwarded $SYM_DN$behind"
      else
        w_event error "$n" pull "fast-forward failed: ${out%%$'\n'*}"
      fi
    else # not checked out anywhere: move the ref only, working trees untouched
      if (( DRY_RUN )); then w_event plan "$n" pull "would fast-forward $SYM_DN$behind"; continue; fi
      W_STALE=1
      if out=$(git -C "$W_PATH" fetch --quiet --recurse-submodules=no . "${W_UP[$i]}:refs/heads/$n" 2>&1); then
        w_event act "$n" pull "fast-forwarded $SYM_DN$behind (branch not checked out)"
      else
        w_event error "$n" pull "fast-forward failed: ${out%%$'\n'*}"
      fi
    fi
  done
}

w_push() {
  local i n remote rref ahead reason
  for i in "${!W_NAME[@]}"; do
    n=${W_NAME[$i]} ahead=${W_AHEAD[$i]} remote=${W_REMOTE[$i]} rref=${W_RREF[$i]}
    if [[ -z ${W_UP[$i]} ]] || (( W_GONE[i] || ahead == 0 )); then continue; fi
    if (( W_BEHIND[i] > 0 )); then
      w_event_once "div:$n" warn "$n" push "diverged ($SYM_UP$ahead $SYM_DN${W_BEHIND[$i]}): not pushed"
      continue
    fi
    if [[ -z $remote || $remote == . ]]; then
      w_event info "$n" push "upstream is a local branch; not pushed"
      continue
    fi
    if (( DRY_RUN )); then w_event plan "$n" push "would push $SYM_UP$ahead to ${W_UPS[$i]}"; continue; fi
    W_STALE=1
    git_net push --quiet --recurse-submodules=no "$remote" "refs/heads/$n:$rref"
    if (( NET_RC == 0 )); then
      w_event act "$n" push "pushed $SYM_UP$ahead to ${W_UPS[$i]}"
    else
      reason=$(classify_git_error "$NET_RC" "$NET_OUT")
      w_event error "$n" push "push failed: $reason"
    fi
  done
}

w_status() {
  local out line dirty=0 untracked=0 reason
  if ! out=$(git -C "$W_PATH" status --porcelain 2>&1); then
    w_event error "" status "git status failed: ${out%%$'\n'*}"
    return 0
  fi
  while IFS= read -r line; do
    if [[ -z $line ]]; then continue; fi
    if [[ $line == '??'* ]]; then untracked=$((untracked + 1)); else dirty=$((dirty + 1)); fi
  done <<<"$out"
  W_DIRTY=$dirty W_UNTRACKED=$untracked
  reason=$(w_operation "$W_PATH")
  if [[ -n $reason ]]; then w_event warn "" status "$reason"; fi
  if (( dirty > 0 )); then w_event warn "" status "$dirty uncommitted change(s) on $W_CUR"; fi
  if (( untracked > 0 )); then w_event info "" status "$untracked untracked file(s)"; fi
  w_report_branches all
  if (( ${#W_RO[@]} )); then w_event info "" remote-only "${#W_RO[@]} remote-only branch(es): ${W_RO[*]}"; fi
}

w_log() {
  local out
  local h d a m
  if out=$(git -C "$W_PATH" log -1 --date=short --pretty=format:'%h%x1f%ad%x1f%an%x1f%s' 2>&1); then
    IFS=$'\x1f' read -r h d a m <<<"$out"
    m=${m//[$'\t\r\n']/ }
    w_event out "" log "$h $d $a: $m" "$C_YEL$h$C_RST $C_GRN$d$C_RST $C_CYN$a$C_RST: $m"
  elif ! git -C "$W_PATH" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    w_event out "" log "no commits yet"
  else
    w_event error "" log "git log failed: ${out%%$'\n'*}"
  fi
}

remote_meta() { # file with "git remote -v" -> META_LABEL, META_PROTO of the remote w_init picks; only sizes columns
  local W_HOST W_PROTO W_PROVIDER # parse_remote_url leaves the parent's W_* alone
  read_remotes "$1"
  parse_remote_url "$REMOTE_URL"
  META_LABEL=$W_PROVIDER META_PROTO=$W_PROTO
  if [[ $W_PROVIDER == other ]]; then META_LABEL=$W_HOST; fi
}

w_record() { # writes <idx>.rec for results_json: fields split by \x1f, then branches, events and remote-only branches split by \x1e
  local ro=""
  if (( ${#W_RO[@]} )); then printf -v ro '%s\n' "${W_RO[@]}"; fi
  printf '%s\x1f' "$W_PATH" "$W_REL" "$W_SOURCE" "$W_STATUS" "$W_VALID" "$W_PROVIDER" "$W_HOST" "$W_PROTO" "$W_REMOTEURL" \
    "$W_CUR" "$W_FETCHED" "$W_DIRTY" "$W_UNTRACKED" >"$TMP/$1.rec"
  printf '\x1e%s\x1e%s\x1e%s\x1d\n' "$W_BR" "$W_EV" "$ro" >>"$TMP/$1.rec"
}

w_finalize() { # writes <idx>.rec, <idx>.out and, last, <idx>.status: without it the worker counts as crashed
  local idx=$1 sym col meta label
  case $W_STATUS in
    ok) sym=$SYM_OK col=$C_GRN ;; changed) sym=$SYM_CHG col=$C_CYN ;;
    warn) sym=$SYM_WARN col=$C_YEL ;; *) sym=$SYM_ERR col=$C_RED ;;
  esac
  label=$W_PROVIDER
  if [[ $label == other ]]; then label=$W_HOST; fi
  if [[ $W_VALID == true ]]; then
    printf -v meta '[%-*s %s %-*s %s %s]' "$PROV_W" "$label" "$SEP" "$PROTO_W" "$W_PROTO" "$SEP" "$W_CUR"
    printf -v meta '%-*s%s %s%s' "$REPO_W" "$W_SOURCE/$W_REL" "$C_RST" "$C_DIM" "$meta"
  else
    meta=$W_SOURCE/$W_REL
  fi
  printf '%s%s%s %s%s%s\n%s' "$col" "$sym" "$C_RST" "$C_BLD" "$meta" "$C_RST" "$W_BODY" >"$TMP/$idx.out"
  w_record "$idx" && printf '%s' "$W_STATUS" >"$TMP/$idx.status"
}

results_json() { # the records of all workers, on stdin -> one JSON array
  jq -Rs '
    def rows: split("\n") | map(select(length > 0) | split("\t"));
    def text: if . == "" then null else . end;
    def count: tonumber | if . < 0 then null else . end;
    split("\u001d\n")[:-1] | map(split("\u001e") as [$head, $br, $ev, $ro] | ($head | split("\u001f")) as $f
      | { path: $f[0], name: $f[1], source: $f[2], status: $f[3], valid: ($f[4] == "true") }
        + (if $f[4] == "crashed" then { fetched: false }
           else { provider: $f[5], host: $f[6], protocol: $f[7], remote: $f[8], currentBranch: $f[9], fetched: ($f[10] == "true"),
                  dirtyFiles: ($f[11] | count), untrackedFiles: ($f[12] | count) } end)
        + { branches: [ $br | rows[] | { name: .[0], upstream: (.[1] | text), ahead: (.[2] | tonumber), behind: (.[3] | tonumber),
                                         gone: (.[4] == "1"), worktree: (.[5] | text) } ],
            remoteOnly: ($ro | split("\n") | map(select(length > 0))),
            events: [ $ev | rows[] | { level: .[0], branch: (.[1] | text), action: .[2], message: .[3] } ] })'
}

process_repo() { # idx path source rel
  local idx=$1
  set +e
  trap - ERR
  W_PATH=$2 W_SOURCE=$3 W_REL=$4
  if ! w_init "$TMP/$idx.rv"; then
    w_finalize "$idx"
    return 0
  fi
  if [[ -n $PROVIDER_FILTER && $W_PROVIDER != "${PROVIDER_FILTER,,}" ]]; then
    W_STATUS=excluded
    w_record "$idx" && printf 'excluded' >"$TMP/$idx.status"
    return 0
  fi

  case $CMD in
    fetch)  w_fetch; w_snapshot; w_remote_only; w_report_branches all ;;
    pull)   if (( PULL_FETCH )); then w_fetch; fi
            w_snapshot; w_pull; w_snapshot; w_remote_only; w_report_branches problems ;;
    push)   w_snapshot; w_push; w_snapshot; w_remote_only; w_report_branches problems ;;
    sync)   w_fetch; w_snapshot; w_pull; w_snapshot; w_push; w_snapshot; w_remote_only; w_report_branches problems ;;
    status) w_snapshot; w_remote_only; w_status ;;
    log)    w_snapshot; w_log ;;
    scan)   w_snapshot; w_remote_only; w_report_branches problems ;; # menu rescan: local reads only
  esac
  w_finalize "$idx"
  return 0
}

synth_crash() { # idx : the worker died without producing a result
  local idx=$1 msg="worker terminated unexpectedly" line=""
  local W_PATH=${REPO_PATH[$1]} W_REL=${REPO_REL[$1]} W_SOURCE=${REPO_SRC[$1]} W_STATUS=error W_VALID=crashed W_BR="" W_EV
  local -a W_RO=()
  if [[ -s $TMP/$idx.err ]]; then
    IFS= read -r line <"$TMP/$idx.err" || true
    msg="$msg: ${line//[$'\t\r']/ }"
  fi
  W_EV=$'error\t\tworker\t'$msg$'\n'
  w_record "$idx"
  printf 'error' >"$TMP/$idx.status"
  printf '%s%s%s %s\n    %s%s%s\n' "$C_RED" "$SYM_ERR" "$C_RST" "$W_SOURCE/$W_REL" "$C_RED" "$msg" "$C_RST" >"$TMP/$idx.out"
}

# ------------------------------------------------------------------ orchestration
NEXT=0
TOTAL=0
flush_ready() {
  local st out
  while (( NEXT < TOTAL )) && [[ -e $TMP/$NEXT.done ]]; do
    if [[ ! -s $TMP/$NEXT.status ]]; then synth_crash "$NEXT"; fi
    if (( ! JSON )); then
      st=$(<"$TMP/$NEXT.status")
      if [[ $st != excluded ]] && ! { (( QUIET )) && [[ $st == ok || $st == changed ]]; }; then
        IFS= read -r -d '' out <"$TMP/$NEXT.out" || true # the whole file, without starting cat
        printf '%s' "$out"
      fi
    fi
    NEXT=$((NEXT + 1))
  done
}

update_state() { # merges $TMP/results.json into state.json
  local now gone="" k
  printf -v now '%(%Y-%m-%d %H:%M:%S)T' -1
  state_ensure
  # forget repositories that no longer exist on disk
  while IFS= read -r k; do
    if [[ ! -e $k/.git ]]; then gone+=$k$'\n'; fi
  done < <(jq -r --slurpfile r "$TMP/results.json" '[(.repositories | keys[]), $r[0][].path] | unique[]' "$STATE_FILE")
  json_edit "$STATE_FILE" --slurpfile r "$TMP/results.json" --arg ts "$now" --arg gone "$gone" '
    .version = 2 | .lastUpdated = $ts
    | reduce ($r[0][] | select(.status != "excluded")) as $x (.;
        (.repositories[$x.path] // {}) as $o
        | .repositories[$x.path] =
            (if $x.valid then {
               name: $x.name, source: $x.source, provider: $x.provider, host: $x.host, protocol: $x.protocol,
               remote: $x.remote, currentBranch: $x.currentBranch,
               lastChecked: $ts,
               lastFetched: (if $x.fetched then $ts else ($o.lastFetched // null) end),
               lastStatus: $x.status,
               needsPull: ([$x.branches[] | select(.behind > 0 and .upstream != null and (.gone | not))] | length > 0),
               needsPush: ([$x.branches[] | select(.ahead > 0 and .upstream != null and (.gone | not))] | length > 0),
               branches: ([$x.branches[] | {key: .name, value: {upstream, ahead, behind, gone}}] | from_entries),
               remoteOnly: $x.remoteOnly
             } else ($o + {name: $x.name, source: $x.source, lastChecked: $ts, lastStatus: "error"}) end))
    | del(.repositories[$gone | split("\n")[]])'
}

# summary of the results, shared by the text and the --json output
readonly SUMMARY_JQ='def summary: . as $r | {
    repos: ([$r[] | select(.status != "excluded")] | length),
    ok: ([$r[] | select(.status == "ok")] | length),
    changed: ([$r[] | select(.status == "changed")] | length),
    warnings: ([$r[] | select(.status == "warn")] | length),
    errors: ([$r[] | select(.status == "error")] | length),
    filteredOut: ([$r[] | select(.status == "excluded")] | length),
    fetched: ([$r[] | select(.fetched)] | length),
    pulledBranches: ([$r[].events[] | select(.action == "pull" and .level == "act")] | length),
    pushedBranches: ([$r[].events[] | select(.action == "push" and .level == "act")] | length),
    plannedActions: ([$r[].events[] | select(.level == "plan")] | length)
  };'

cmd_repos() {
  local i running=0 now lvl rpath br act msg repos ok changed warns errs pulled pushed planned
  local -a files=() lines=()
  load_config
  if ! resolve_roots; then EXIT_CODE=1; return 0; fi
  discover_repos
  TOTAL=${#REPO_PATH[@]}
  REPO_W=0 # name column of the repo lines: the longest source/name, read by the workers
  for ((i = 0; i < TOTAL; i++)); do
    if (( ${#REPO_SRC[$i]} + 1 + ${#REPO_REL[$i]} > REPO_W )); then REPO_W=$((${#REPO_SRC[$i]} + 1 + ${#REPO_REL[$i]})); fi
  done

  if (( TOTAL == 0 )); then
    if (( JSON )); then
      jq -n --arg c "$CMD" '{command: $c, summary: {repos: 0}, repos: []}'
    else
      note "No repositories found (excluded by config: $EXCLUDED_COUNT). Check '$PROG source list' / '$PROG list'."
    fi
    return 0
  fi

  case $CMD in
    fetch|pull|push|sync|scan)
      if (( ! DRY_RUN )) && ! acquire_lock; then EXIT_CODE=3; return 0; fi ;;
  esac

  TMP=$(mktemp -d "$(fullpath "${TMPDIR:-/tmp}")/repoman.XXXXXX") || die "cannot create temp dir"
  NEXT=0
  log INFO "run: cmd=$CMD repos=$TOTAL jobs=$JOBS dry_run=$DRY_RUN"
  if (( ! JSON )) && (( DRY_RUN )); then printf '%s(dry run: no network access, nothing will be changed)%s\n' "$C_DRY" "$C_RST"; fi

  PROV_W=0 PROTO_W=0 # provider and protocol columns inside [..], read by the workers
  if (( ! JSON )); then
    for ((i = 0; i < TOTAL; i++)); do # git remote -v in batches of $JOBS, then sized without more processes
      git -C "${REPO_PATH[$i]}" remote -v >"$TMP/$i.rv" 2>/dev/null &
      if (( (i + 1) % JOBS == 0 )); then wait; fi
    done
    wait
    for ((i = 0; i < TOTAL; i++)); do
      remote_meta "$TMP/$i.rv"
      if (( ${#META_LABEL} > PROV_W )); then PROV_W=${#META_LABEL}; fi
      if (( ${#META_PROTO} > PROTO_W )); then PROTO_W=${#META_PROTO}; fi
    done
  fi

  for ((i = 0; i < TOTAL; i++)); do
    (
      process_repo "$i" "${REPO_PATH[$i]}" "${REPO_SRC[$i]}" "${REPO_REL[$i]}" || true
      : >"$TMP/$i.done"
    ) </dev/null >/dev/null 2>"$TMP/$i.err" &
    running=$((running + 1))
    if (( running >= JOBS )); then
      wait -n || true
      running=$((running - 1))
      flush_ready
    fi
  done
  wait || true
  for ((i = 0; i < TOTAL; i++)); do
    if [[ ! -e $TMP/$i.done ]]; then : >"$TMP/$i.done"; fi
  done
  flush_ready

  for ((i = 0; i < TOTAL; i++)); do
    if [[ -s $TMP/$i.err ]]; then log WARN "stderr from ${REPO_PATH[$i]}: $(head -c 500 "$TMP/$i.err" | tr '\n' ' ')"; fi
    files+=("$TMP/$i.rec")
  done
  cat -- "${files[@]}" | results_json >"$TMP/results.json" || die "could not combine results"

  # one jq for the text: the counts, the lines of the error list, then every noteworthy event for the log
  mapfile -d $'\x1d' -t lines < <(jq -j "$SUMMARY_JQ"' (summary | [.repos, .ok, .changed, .warnings, .errors, .pulledBranches, .pushedBranches, .plannedActions]
      | map(tostring) | join(" ")), "\u001d",
    ([.[] as $r | $r.events[] | select(.level == "error")
      | "  \($r.source)/\($r.name)\(if .branch then " [" + .branch + "]" else "" end): \(.message)\n"] | join("")), "\u001d",
    (.[] as $r | $r.events[] | select(.level != "info") | ([.level, $r.path, (.branch // ""), .action, .message] | join("\u001f")), "\u001d")' "$TMP/results.json")
  read -r repos ok changed warns errs pulled pushed planned <<<"${lines[0]}"
  for i in "${lines[@]:2}"; do
    IFS=$'\x1f' read -r lvl rpath br act msg <<<"$i" # not tab: read would collapse the empty branch column
    log "${lvl^^}" "$rpath${br:+ [$br]} $act: $msg"
  done

  if (( JSON )); then
    printf -v now '%(%Y-%m-%dT%H:%M:%S%z)T' -1
    jq -n --arg command "$CMD" --argjson dryRun "$( ((DRY_RUN)) && echo true || echo false )" \
          --arg generatedAt "$now" --argjson excl "$EXCLUDED_COUNT" --slurpfile repos "$TMP/results.json" "$SUMMARY_JQ"'
      {command: $command, dryRun: $dryRun, generatedAt: $generatedAt, excludedByConfig: $excl,
       summary: ($repos[0] | summary), repos: [$repos[0][] | select(.status != "excluded")]}'
  else
    printf '\n%s%s repos%s' "$C_BLD" "$repos" "$C_RST"
    printf ' %s %s ok' "$SEP" "$((ok + changed))"
    if (( pulled )); then printf ' %s %s%s branch(es) pulled%s' "$SEP" "$C_GRN" "$pulled" "$C_RST"; fi
    if (( pushed )); then printf ' %s %s%s branch(es) pushed%s' "$SEP" "$C_GRN" "$pushed" "$C_RST"; fi
    if (( planned )); then printf ' %s %s%s planned action(s)%s' "$SEP" "$C_CYN" "$planned" "$C_RST"; fi
    if (( warns )); then printf ' %s %s%s with warnings%s' "$SEP" "$C_YEL" "$warns" "$C_RST"; fi
    if (( errs )); then printf ' %s %s%s with errors%s' "$SEP" "$C_RED" "$errs" "$C_RST"; fi
    if (( EXCLUDED_COUNT )); then printf ' %s %s excluded by config' "$SEP" "$EXCLUDED_COUNT"; fi
    printf '\n'
    if (( errs )); then
      printf '\n%sErrors:%s\n' "$C_RED" "$C_RST"
      printf '%s' "${lines[1]}"
    fi
  fi

  case $CMD in
    fetch|pull|push|sync|scan)
      if (( ! DRY_RUN )); then update_state; fi ;;
  esac

  if (( errs > 0 )); then EXIT_CODE=2; fi
  rm -rf -- "$TMP"; TMP=""
  release_lock
  return 0
}

cmd_list() {
  local i w=0
  load_config
  if ! resolve_roots; then EXIT_CODE=1; return 0; fi
  discover_repos
  if (( JSON )); then
    for ((i = 0; i < ${#REPO_PATH[@]}; i++)); do
      printf '%s\t%s\t%s\n' "${REPO_SRC[$i]}" "${REPO_REL[$i]}" "${REPO_PATH[$i]}"
    done | jq -Rn '[inputs | split("\t") | {source: .[0], name: .[1], path: .[2]}]'
    return 0
  fi
  for ((i = 0; i < ${#REPO_SRC[@]}; i++)); do
    if (( ${#REPO_SRC[$i]} > w )); then w=${#REPO_SRC[$i]}; fi
  done
  for ((i = 0; i < ${#REPO_PATH[@]}; i++)); do
    printf '%-*s %s\n' "$w" "${REPO_SRC[$i]}" "${REPO_PATH[$i]}"
  done
  note "${#REPO_PATH[@]} repositories (excluded by config: $EXCLUDED_COUNT)"
}

in_roots() { # absolute repo path: it lies in one of ROOTS, within that root's depth
  local entry root depth rel
  for entry in "${ROOTS[@]}"; do
    IFS=$'\t' read -r _ root depth <<<"$entry"
    if [[ $1 == "$root" ]]; then return 0; fi
    if [[ $1 != "${root%/}"/* ]]; then continue; fi
    rel=${1#"${root%/}"/}
    rel=${rel//[!\/]/}
    if (( ${#rel} < depth )); then return 0; fi
  done
  return 1
}

cmd_report() {
  local path name lf nb st i root depth all=0 updated line ws=5 w=10 wl=12 # header widths: STATE REPOSITORY "LAST FETCHED"
  local -a keep=() rows=()
  load_config
  state_ensure
  if (( ${#SRC_LINES[@]} + ${#FILTER_SOURCES[@]} + ${#PATHS[@]} == 0 )); then
    all=1 # no sources to select from: the state comes from --path runs
  else
    resolve_roots || true # it says what is wrong; report still exits 0, as it always has
    for i in "${!ROOTS[@]}"; do # state.json holds physical paths; a missing directory keeps its last state
      IFS=$'\t' read -r name root depth <<<"${ROOTS[i]}"
      ROOTS[i]="$name"$'\t'"$(fullpath "$root")"$'\t'"$depth"
    done
  fi
  {
    IFS= read -r updated
    while IFS=$'\x1f' read -r path name line; do
      if (( ! all )) && ! in_roots "$path"; then continue; fi
      if ! matches_filter "$name" || is_excluded "$path"; then continue; fi
      keep+=("$path") rows+=("$line")
    done
  } < <(jq -r '(.lastUpdated // "never"), (.repositories | to_entries[] | .key as $path | .value
    | [ (if .lastStatus == "error" then "error" elif .needsPull and .needsPush then "pull+push"
         elif .needsPull then "pull" elif .needsPush then "push" else "ok" end),
        "\(.source)/\(.name)", (.lastFetched // "never"), ((.branches // {}) | length | tostring) ] as $row
    | [$path, (.name // "-"), ($row | @tsv)] | join("\u001f"))' "$STATE_FILE")

  if (( JSON )); then
    for path in "${keep[@]}"; do printf '%s\n' "$path"; done | jq -Rn --slurpfile state "$STATE_FILE" '[inputs] as $keep
      | $state[0] | {lastUpdated, repositories: (.repositories | with_entries(select(.key as $k | $keep | index($k))))}'
    return 0
  fi
  if (( ${#keep[@]} == 0 )); then note "No state recorded yet for the selected repositories. Run '$PROG fetch' first."; return 0; fi
  mapfile -t rows < <(printf '%s\n' "${rows[@]}" | sort -t$'\t' -k2)
  # each column is as wide as its longest value or header
  for line in "${rows[@]}"; do
    IFS=$'\t' read -r st name lf nb <<<"$line"
    if (( ${#st} > ws )); then ws=${#st}; fi
    if (( ${#name} > w )); then w=${#name}; fi
    if (( ${#lf} > wl )); then wl=${#lf}; fi
  done
  printf '%s%-*s %-*s %-*s %s%s\n' "$C_BLD" "$ws" "STATE" "$w" "REPOSITORY" "$wl" "LAST FETCHED" "BRANCHES" "$C_RST"
  for line in "${rows[@]}"; do
    IFS=$'\t' read -r st name lf nb <<<"$line"
    printf '%-*s %-*s %-*s %s\n' "$ws" "$st" "$w" "$name" "$wl" "$lf" "$nb"
  done
  note "state last updated: $updated"
}

# ------------------------------------------------------------------ self-update
su_skip() { # mode message: only an explicit self-update reports why nothing was updated
  if [[ $1 == manual ]]; then err "self-update: $2"; EXIT_CODE=1; fi
}

self_update() { # auto|manual: fast-forwards the git clone this script lives in, then exits so the new version runs next time
  local mode=$1 f=${BASH_SOURCE[0]} l dir top b up remote reason counts ahead behind old new out
  local W_PATH W_HOST="" NET_TIMEOUT=$NET_TIMEOUT # for git_net; no host, so no per-host slots or marks
  local -a W_REMOTES=()
  while [[ -L $f ]]; do # installed as a symlink: follow it to the clone
    l=$(readlink "$f")
    if [[ $l == /* || $f != */* ]]; then f=$l; else f=${f%/*}/$l; fi
  done
  dir=.
  if [[ $f == */* ]]; then dir=${f%/*}; fi
  if ! top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) ||
     ! git -C "$dir" ls-files --error-unmatch -- "${f##*/}" >/dev/null 2>&1; then
    su_skip "$mode" "$f is not part of a git clone (install it with git clone to update this way)"; return 0
  fi
  W_PATH=$top
  if ! b=$(git -C "$top" symbolic-ref --short -q HEAD); then su_skip "$mode" "$top is on a detached HEAD"; return 0; fi
  if ! up=$(git -C "$top" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
    su_skip "$mode" "branch $b in $top has no upstream"; return 0
  fi
  remote=$(git -C "$top" config --get "branch.$b.remote" || true)
  if [[ -z $remote || $remote == . ]]; then su_skip "$mode" "branch $b in $top tracks a local branch"; return 0; fi
  reason=$(w_block_reason "$top")
  if [[ -n $reason ]]; then su_skip "$mode" "$top has $reason; not updated"; return 0; fi
  if (( DRY_RUN )); then note "self-update: would fetch $remote and fast-forward $b in $top"; return 0; fi
  if [[ $mode == auto ]]; then NET_TIMEOUT=5; fi # the menu should not wait long when offline
  git_net fetch --quiet "$remote"
  if (( NET_RC )); then su_skip "$mode" "fetch failed: $(classify_git_error "$NET_RC" "$NET_OUT")"; return 0; fi
  if ! counts=$(git -C "$top" rev-list --left-right --count 'HEAD...@{u}' 2>/dev/null); then
    su_skip "$mode" "cannot compare $b with $up"; return 0
  fi
  read -r ahead behind <<<"$counts"
  if (( behind == 0 )); then
    if [[ $mode == manual ]]; then note "self-update: $PROG $VERSION is up to date"; fi
    return 0
  fi
  if (( ahead > 0 )); then su_skip "$mode" "$top has $ahead local commit(s) that $up does not; not updated"; return 0; fi
  old=$(git -C "$top" rev-parse --short HEAD)
  if ! out=$(git -C "$top" merge --ff-only --quiet '@{u}' 2>&1); then
    su_skip "$mode" "fast-forward failed: ${out%%$'\n'*}"; return 0
  fi
  # git replaces files rather than rewriting them, so this running shell keeps reading the old script safely
  new=$(sed -n 's/^readonly VERSION="\(.*\)"$/\1/p' "$f" 2>/dev/null || true)
  note "$PROG updated: $VERSION -> ${new:-?} ($old..$(git -C "$top" rev-parse --short HEAD)). Run it again to use the new version."
  exit 0
}

# ------------------------------------------------------------------ configuration commands
source_add_impl() { # name path depth
  local name=$1 path=$2 depth=$3 abs
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || usage_err "source name may only contain letters, digits, '.', '_' and '-'"
  abs=$(abspath "$path") || die "directory does not exist: $path"
  if [[ -n $depth ]]; then
    in_range "$depth" 0 20 || usage_err "--max-depth must be an integer 0-20"
  fi
  config_ensure
  if jq -e --arg n "$name" '.sources | any(.name == $n)' "$CONFIG_FILE" >/dev/null; then
    die "source '$name' already exists (remove it first)"
  fi
  if jq -e --arg p "$abs" '.sources | any(.path == $p)' "$CONFIG_FILE" >/dev/null; then
    warn "another source already points at $abs"
  fi
  json_edit "$CONFIG_FILE" --arg n "$name" --arg p "$abs" --arg d "$depth" \
    '.sources += [ {name: $n, path: $p, enabled: true} + (if $d == "" then {} else {maxDepth: ($d | tonumber)} end) ]'
  note "Added source '$name' -> $abs${depth:+ (max depth $depth)}"
}

cmd_source() {
  local sub=${SUBARGS[0]:-list} name
  config_ensure
  case $sub in
    add)
      (( ${#SUBARGS[@]} >= 3 )) || usage_err "usage: $PROG source add NAME PATH [-d DEPTH]"
      source_add_impl "${SUBARGS[1]}" "${SUBARGS[2]}" "$OPT_DEPTH" ;;
    remove|rm)
      name=${SUBARGS[1]:-}; [[ -n $name ]] || usage_err "usage: $PROG source remove NAME"
      jq -e --arg n "$name" '.sources | any(.name == $n)' "$CONFIG_FILE" >/dev/null || die "no such source: $name"
      json_edit "$CONFIG_FILE" --arg n "$name" '.sources |= map(select(.name != $n))'
      note "Removed source '$name' (repositories on disk and state entries are untouched)" ;;
    enable|disable)
      (( ${#SUBARGS[@]} >= 2 )) || usage_err "usage: $PROG source $sub NAME..."
      for name in "${SUBARGS[@]:1}"; do # check every name before changing any
        jq -e --arg n "$name" '.sources | any(.name == $n)' "$CONFIG_FILE" >/dev/null || die "no such source: $name"
      done
      for name in "${SUBARGS[@]:1}"; do
        json_edit "$CONFIG_FILE" --arg n "$name" --argjson e "$([[ $sub == enable ]] && echo true || echo false)" \
          '.sources |= map(if .name == $n then .enabled = $e else . end)'
        note "Source '$name' ${sub}d"
      done ;;
    list|ls)
      if (( JSON )); then jq '.sources' "$CONFIG_FILE"; return 0; fi
      local n p d e ex full line wn=4 we=7 wd=5 # header widths: NAME ENABLED DEPTH
      local -a rows=()
      # a source without its own depth shows the default from settings.maxDepth, marked as such
      mapfile -t rows < <(jq -r --argjson d "$DEF_DEPTH" '((.settings // {}).maxDepth // $d) as $depth | .sources[] |
        [.name, .path, (if .maxDepth == null then "\($depth) (default)" else (.maxDepth | tostring) end),
         (if .enabled == false then "false" else "true" end)] | @tsv' "$CONFIG_FILE")
      # each column is as wide as its longest value or header
      for line in "${rows[@]}"; do
        IFS=$'\t' read -r n p d e <<<"$line"
        if (( ${#n} > wn )); then wn=${#n}; fi
        if (( ${#e} > we )); then we=${#e}; fi
        if (( ${#d} > wd )); then wd=${#d}; fi
      done
      printf '%s%-*s %-*s %-*s %s%s\n' "$C_BLD" "$wn" NAME "$we" ENABLED "$wd" DEPTH PATH "$C_RST"
      for line in "${rows[@]}"; do
        IFS=$'\t' read -r n p d e <<<"$line"
        ex=""
        if full=$(abspath "$p"); then p=$full; else ex=" ${C_RED}(missing)${C_RST}"; fi
        printf '%-*s %-*s %-*s %s%s\n' "$wn" "$n" "$we" "$e" "$wd" "$d" "$p" "$ex"
      done
      ;;
    *) usage_err "unknown 'source' subcommand: $sub" ;;
  esac
}

cmd_exclude() {
  local sub=${SUBARGS[0]:-list} pat=${SUBARGS[1]:-} abs=""
  config_ensure
  case $sub in
    add|remove|rm)
      [[ -n $pat ]] || usage_err "usage: $PROG exclude $sub PATTERN"
      abs=$(exclude_pattern "$pat") || abs=$pat
      if [[ $sub == add ]]; then
        json_edit "$CONFIG_FILE" --arg p "$abs" '.exclusions = ((.exclusions // []) + [$p] | unique)'
        note "Excluded: $abs"
      else
        json_edit "$CONFIG_FILE" --arg p "$abs" --arg r "$pat" '.exclusions = ((.exclusions // []) | map(select(. != $p and . != $r)))'
        note "No longer excluded: $pat"
      fi ;;
    list|ls)
      if (( JSON )); then jq '.exclusions // []' "$CONFIG_FILE"; else jq -r '(.exclusions // [])[]' "$CONFIG_FILE"; fi ;;
    *) usage_err "unknown 'exclude' subcommand: $sub" ;;
  esac
}

cmd_config() {
  local sub=${SUBARGS[0]:-show} key=${SUBARGS[1]:-} val=${SUBARGS[2]:-} kv
  local -a kvs=()
  config_ensure
  case $sub in
    show) jq . "$CONFIG_FILE" ;;
    path) printf '%s\n' "$CONFIG_FILE" ;;
    set)
      [[ -n $key && ${#SUBARGS[@]} -ge 3 ]] || usage_err "usage: $PROG config set KEY VALUE"
      case $key in
        maxDepth) in_range "$val" 0 20 || usage_err "maxDepth must be 0-20" ;;
        jobs) in_range "$val" 1 64 || usage_err "jobs must be 1-64" ;;
        networkTimeoutSeconds) in_range "$val" 5 86400 || usage_err "networkTimeoutSeconds must be >= 5" ;;
        queueDelaySeconds) in_range "$val" 0 60 || usage_err "queueDelaySeconds must be 0-60" ;;
        includeNestedRepos|selfUpdate|useFzf|commandQueue)
                   [[ $val == true || $val == false ]] || usage_err "$key must be true or false" ;;
        fzfLayout) [[ $val == list || $val == split ]] || usage_err "fzfLayout must be list or split" ;;
        sshOptions|pruneDirs|hostProviders) ;; # any text; lists are checked below
        *) usage_err "unknown setting: $key" ;;
      esac
      case $key in
        fzfLayout|sshOptions) json_edit "$CONFIG_FILE" --arg k "$key" --arg v "$val" '.settings[$k] = $v' ;;
        pruneDirs) json_edit "$CONFIG_FILE" --arg v "$val" '.settings.pruneDirs = [$v | splits("[ ,]+") | select(length > 0)]' ;;
        hostProviders)
                   read -ra kvs <<<"${val//,/ }"
                   for kv in "${kvs[@]}"; do
                     [[ $kv =~ ^[^=]+=[^=]+$ ]] || usage_err "hostProviders expects HOST=PROVIDER pairs, got: $kv"
                   done
                   json_edit "$CONFIG_FILE" --arg v "$val" \
                     '.settings.hostProviders = ([$v | splits("[ ,]+") | select(length > 0) | split("=") | {key: (.[0] | ascii_downcase), value: .[1]}] | from_entries)' ;;
        *) json_edit "$CONFIG_FILE" --arg k "$key" --argjson v "$val" '.settings[$k] = $v' ;;
      esac
      note "Set $key = $val" ;;
    *) usage_err "unknown 'config' subcommand: $sub" ;;
  esac
}

# ------------------------------------------------------------------ interactive menu
# key|label|description, shared by the printed menu and the fzf menu. Key "-" is a heading (printed menu only).
MENU_ITEMS=(
  "-|Repositories|"
  "1|Fetch|download updates from all remotes"
  "2|Pull|fast-forward branches that are behind"
  "3|Push|send branches that are ahead"
  "4|Sync|fetch, pull and push in one pass"
  "5|Status|uncommitted changes, ahead, behind"
  "6|Last commit|newest commit per repository"
  "7|Report|last saved state, no git calls"
  "8|List|discovered repositories"
  "-|Sources|"
  "9|Show sources|names, paths and depth"
  "r|Rescan sources|find new and removed repositories, no network"
  "s|Select sources|choose which ones to run on"
  "e|Enable sources|choose which ones are on at startup (saved)"
  "a|Add source|add a directory to scan"
  "-|Options|"
  "c|Settings|change settings, sources and exclusions (saved)"
  "d|Dry run|turn on or off"
  "u|Self-update|update repo-manager from its git clone, then exit"
  "0|Exit|"
)
MENU_KEY=""
FZF_OK=0
FZF_HINT=0 # 1 if MENU_MSG suggests fzf, which is asked about before the menu opens
MENU_MSG="" # what the last key did or why it did nothing, for the next menu screen in fzf
MENU_OLD="" # the last message already shown: kept on screen, marked as old, until there is a new one
NOTICE_SEEN="" # the split menu's notice when it was last left, to tell one that came since
MENU_COLS=80 # every menu screen fits in this many columns; longer values are cut

menu_head() { printf '\n  %s%s%s\n' "$C_BLD" "$1" "$C_RST"; }
text_width() { # texts -> the longest one's length in characters (in the user's locale)
  local LC_ALL=$USER_LC_ALL t m=0
  for t; do if (( ${#t} > m )); then m=${#t}; fi; done
  printf '%s' "$m"
}
fit() { # text max -> text, cut to max characters with an ellipsis (counted in the user's locale, not in bytes)
  local LC_ALL=$USER_LC_ALL t=$1
  if (( ${#t} > $2 )); then t=${t:0:$2-${#SYM_MORE}}$SYM_MORE; fi
  printf '%s' "$t"
}

menu_label_width() { # items (key|label|...) -> the longest label
  local item k l w=0
  for item in "$@"; do
    IFS='|' read -r k l _ <<<"$item"
    if [[ $k != - ]] && (( ${#l} > w )); then w=${#l}; fi
  done
  printf '%s' "$w"
}

menu_list() { # style (dim or plain) then items: key|label|text, key "-" is a heading ("-|" a blank line)
  local style=$1 item k l h w text c=""
  shift
  w=$(menu_label_width "$@")
  if [[ $style == dim ]]; then c=$C_DIM; fi
  for item in "$@"; do
    IFS='|' read -r k l h <<<"$item"
    if [[ $k == - ]]; then
      if [[ -n $l ]]; then menu_head "$l"; else echo; fi
    elif [[ -z $h ]]; then
      printf '   %s%s%s  %s\n' "$C_CYN" "$k" "$C_RST" "$l"
    else
      text=$(fit "$h" $((MENU_COLS - 8 - w)))
      printf '   %s%s%s  %-*s  %s%s%s\n' "$C_CYN" "$k" "$C_RST" "$w" "$l" "$c" "$text" "$C_RST"
    fi
  done
}
menu_repos() { menu_head "$2"; CMD=$1; cmd_repos; } # command, title

menu_status() { # plain text: what the next command runs on, and whether it is a dry run
  local on line n=0
  if (( ${#PATHS[@]} )); then
    printf -v on '%s, ' "${PATHS[@]}"
    on="Path: ${on%, }"
  elif (( ${#FILTER_SOURCES[@]} )); then
    printf -v on '%s, ' "${FILTER_SOURCES[@]}"
    on="Sources: ${on%, }"
  elif (( ${#SRC_LINES[@]} == 0 )); then
    on="No sources yet: press a to add one"
  else
    for line in "${SRC_LINES[@]}"; do
      if [[ $line == *$'\t'true ]]; then n=$((n + 1)); fi
    done
    on="Sources: $n of ${#SRC_LINES[@]} enabled"
    if (( n == ${#SRC_LINES[@]} )); then on="Sources: all enabled ($n)"; fi
  fi
  printf '%s  %s  Dry run: %s' "$(fit "$on" $((MENU_COLS - 18)))" "$SEP" "$( ((DRY_RUN)) && echo on || echo off )"
}

menu_status_line() {
  local col=$C_DIM
  if (( ${#SRC_LINES[@]} == 0 )); then col=$C_YEL; fi
  printf '  %s%s%s\n' "$col" "$(dry_colored "$(menu_status)" "$col")" "$C_RST"
}

dry_colored() { # status text [color after it] -> the text with "Dry run: on" in the dry-run color
  printf '%s' "${1/Dry run: on/$C_RST$C_DRY"Dry run: on"$C_RST${2:-}}"
}

menu_print() { # the full menu, when fzf is not usable or turned off
  local rule
  printf -v rule '%*s' 52 ''
  printf '\n  %s%sRepo Manager%s %s%s%s\n' "$C_BLD" "$C_CYN" "$C_RST" "$C_DIM" "$VERSION" "$C_RST"
  printf '  %s%s%s\n' "$C_DIM" "${rule// /$SYM_RULE}" "$C_RST"
  menu_status_line
  menu_list dim "${MENU_ITEMS[@]}"
  echo
}

menu_say() { # a quick command: with fzf its messages go to the next menu screen, as lines above fzf would pile up
  local c rc=0
  if (( ! FZF_OK )); then ( "$@" ) || rc=$?; return "$rc"; fi # a subshell both ways: an error must not close the menu
  MENU_MSG=$("$@" 2>&1) || rc=$?
  for c in "$E_RED" "$E_YEL" "$E_RST" "$C_DRY" "$C_RST"; do
    if [[ -n $c ]]; then MENU_MSG=${MENU_MSG//"$c"/}; fi
  done
  MENU_MSG=${MENU_MSG%$'\n'Try *} # no "Try --help" in the menu
  MENU_MSG=${MENU_MSG#"${MENU_MSG%%[! ]*}"}
  return "$rc"
}

menu_msg_color() { # errors, warnings and the rest differ
  case $MENU_MSG in
    *error:*) printf '%s' "$C_RED" ;;
    *warning:*|"Not installed"*|"Nothing to "*|"No sources "*|--path*) printf '%s' "$C_YEL" ;;
    *) printf '%s' "$C_GRN" ;;
  esac
}

menu_flush() { # forget keys pressed while the last command ran, so a stray key cannot start the next one
  local rest
  read -rs -n 1000 -t 0.01 rest || true
}

menu_read_key() { # one key press, no Enter needed -> MENU_KEY ("" = Enter)
  local rest
  if [[ -n $MENU_MSG ]]; then printf '  %s\n' "${MENU_MSG//$'\n'/$'\n'  }"; MENU_MSG=""; fi # no fzf, or it failed
  menu_flush
  read -rs -n 1 -p "  $C_CYN$SYM_PROMPT$C_RST " MENU_KEY || return 1
  read -rs -n 8 -t 0.01 rest || true # rest of a multi-byte key: arrows, accented letters
  if [[ $MENU_KEY == [[:print:]] ]]; then printf '%s' "$MENU_KEY"; fi
  echo
}

menu_unknown_key() { printf '  %sUnknown key.%s\n' "$C_YEL" "$C_RST"; }

fzf_usable() { # the menu works without fzf; exit 2 means too old or rejected options, including the user's own
  local rc=0
  if [[ ${TERM:-dumb} == dumb ]] || ! command -v fzf >/dev/null 2>&1; then return 1; fi
  fzf --no-input --filter=x </dev/null >/dev/null 2>&1 || rc=$?
  (( rc != 2 ))
}

menu_optional_tools() { # suggests missing or outdated optional tools when the menu starts -> MENU_MSG, FZF_HINT
  local v
  local -a missing=()
  if (( USE_FZF )) && ! command -v fzf >/dev/null 2>&1; then missing+=(fzf) FZF_HINT=1; fi
  if [[ -z $TIMEOUT_BIN ]]; then missing+=(timeout); fi
  if (( ${#missing[@]} )); then
    MENU_MSG="Not installed: ${missing[*]}$(install_hint "Install with" "${missing[@]}")"
  fi
  if (( USE_FZF && ! FZF_OK )) && v=$(fzf --version 2>/dev/null) && [[ $v =~ ^0\.([0-9]+) ]] && (( BASH_REMATCH[1] < 60 )); then
    # distros often package an old one, so their install command would not help
    MENU_MSG+=${MENU_MSG:+$'\n'}"fzf ${BASH_REMATCH[0]} is too old, 0.60 is needed: github.com/junegunn/fzf/releases"
    FZF_HINT=1
  fi
  if (( FZF_HINT )); then MENU_MSG+=$'\n'"fzf gives a better menu. Press n to go without it (sets useFzf to false),"$'\n'"or any other key to open the menu."; fi
}

menu_fzf() { # label color ("" = none), header, then items (key|label|text) -> MENU_KEY ("none" = cancelled); non-zero if fzf failed
  local c=$1 header=$2 item k l h w input="" keys="" out rc=0
  shift 2
  w=$(menu_label_width "$@")
  for item in "$@"; do
    IFS='|' read -r k l h <<<"$item"
    if [[ $k == - ]]; then continue; fi
    printf -v l '%s  %-*s  %s' "$k" "$w" "$l" "$h"
    l=$(fit "$l" $((MENU_COLS - 4))) # fzf's pointer and margin take the rest
    if [[ -n $c ]]; then l=${l:0:3}$c${l:3:w}$C_RST${l:3+w}; fi # after the cut, which counts characters
    input+=$l$'\n'
    keys+=$k,
  done
  if [[ -n $MENU_MSG$MENU_OLD ]]; then
    c=$C_DIM h="old: "
    if [[ -n $MENU_MSG ]]; then c=$(menu_msg_color) h="$SYM_NEW " MENU_OLD=$MENU_MSG; fi
    while IFS= read -r l; do
      header+=$'\n'$c$(fit "$h$l" $((MENU_COLS - 4)))$C_RST
      h="  "
    done <<<"$MENU_OLD"
  fi
  menu_flush
  out=$(LC_ALL=$USER_LC_ALL fzf --height='~100%' --layout=reverse --no-multi --no-preview --no-input --cycle --ansi \
          --header="$header" --expect="${keys}q" <<<"${input%$'\n'}") || rc=$?
  case $rc in
    0) MENU_MSG="" ;;
    1|130) MENU_MSG="" MENU_KEY=none; return 0 ;;
    *) FZF_OK=0; return 1 ;;
  esac
  k=${out%%$'\n'*}
  item=${out#*$'\n'}
  MENU_KEY=${k:-${item%% *}}
}

# The pickers read title, all_hint, names, paths, on, marked and nw (name width) from their caller, and fill chosen.
menu_pick_fzf() { # 0 = picked, 1 = cancelled, 2 = fzf failed
  local i input="" bind="" out rc=0 line
  menu_flush
  for i in "${!names[@]}"; do
    printf -v line '%-*s %s%s' "$nw" "${names[$i]}" "${paths[$i]}" "$([[ ${on[$i]} == true ]] || printf ' (disabled)')"
    input+="$i"$'\t'"$(fit "$line" $((MENU_COLS - 4)))"$'\n'
    if [[ -n ${marked[$i]:-} ]]; then bind+="pos($((i + 1)))+select+"; fi
  done
  out=$(LC_ALL=$USER_LC_ALL fzf --height='~100%' --layout=reverse --multi --no-preview --cycle \
          --delimiter=$'\t' --with-nth=2.. --bind="load:${bind}pos(1)" --bind=ctrl-a:toggle-all \
          --header="$title"$'\n'"Tab toggles  $SEP  Ctrl-A all  $SEP  Enter confirms  $SEP  Esc cancels" <<<"${input%$'\n'}") || rc=$?
  case $rc in
    0) ;;
    1|130) return 1 ;;
    *) FZF_OK=0; return 2 ;;
  esac
  while IFS= read -r line; do chosen[${line%%$'\t'*}]=1; done <<<"$out"
}

menu_pick_text() { # 0 = picked, 1 = cancelled
  local i n reply mark line
  menu_head "$title"
  for i in "${!names[@]}"; do
    mark=' '
    if [[ -n ${marked[$i]:-} ]]; then mark=x; fi
    printf -v line '%-*s %s%s' "$nw" "${names[$i]}" "${paths[$i]}" "$([[ ${on[$i]} == true ]] || printf ' (disabled)')"
    printf '   %s%2s%s  [%s]  %s\n' "$C_CYN" "$((i + 1))" "$C_RST" "$mark" "$(fit "$line" $((MENU_COLS - 12)))"
  done
  printf '\n  %sNumbers separated by spaces, a = $all_hint, empty = keep.%s\n' "$C_DIM" "$C_RST"
  read -r -p "  $C_CYN$SYM_PROMPT$C_RST " reply || return 1
  if [[ -z $reply ]]; then return 1; fi
  if [[ ${reply,,} == a ]]; then
    for i in "${!names[@]}"; do
      if [[ ${on[$i]} == true ]]; then chosen[$i]=1; fi
    done
    return 0
  fi
  for n in ${reply//,/ }; do
    if ! is_uint "$n" || ! in_range "$((10#$n))" 1 "${#names[@]}"; then err "no such number: $n"; return 1; fi
    chosen[$((10#$n - 1))]=1
  done
}

menu_select_sources() { # sets FILTER_SOURCES for this session only; empty means all enabled sources
  # shellcheck disable=SC2034 # title and all_hint are read by the pickers
  local line name path depth enabled s i rc=0 same=1 nw=0 title="Select sources" all_hint="all enabled"
  local -a names=() paths=() on=() picked=()
  local -A current=() marked=() chosen=()
  if (( ${#PATHS[@]} )); then menu_say note "--path is in use, so sources do not apply."; return 0; fi
  if (( ${#SRC_LINES[@]} == 0 )); then menu_say note "No sources yet: press a to add one."; return 0; fi
  for s in "${FILTER_SOURCES[@]}"; do current[$s]=1; done
  for line in "${SRC_LINES[@]}"; do
    IFS=$'\t' read -r name path depth enabled <<<"$line"
    if [[ -n ${current[$name]:-} ]] || { (( ${#FILTER_SOURCES[@]} == 0 )) && [[ $enabled == true ]]; }; then marked[${#names[@]}]=1; fi
    names+=("$name") paths+=("$path") on+=("$enabled")
    if (( ${#name} > nw )); then nw=${#name}; fi
  done
  if (( FZF_OK )); then menu_pick_fzf || rc=$?; else rc=2; fi
  if (( rc == 2 )); then rc=0; menu_pick_text || rc=$?; fi
  if (( rc )); then return 0; fi
  for i in "${!names[@]}"; do
    if [[ -n ${chosen[$i]:-} ]]; then picked+=("${names[$i]}"); fi
    if [[ -n ${chosen[$i]:-} && ${on[$i]} != true || -z ${chosen[$i]:-} && ${on[$i]} == true ]]; then same=0; fi
  done
  # exactly the enabled sources means no filter, so a source added later is included too
  if (( same )); then FILTER_SOURCES=(); else FILTER_SOURCES=("${picked[@]}"); fi
}

menu_enable_sources() { # saves which sources are enabled: used by plain commands and preselected at the next start
  # shellcheck disable=SC2034 # title and all_hint are read by the pickers
  local line name path depth enabled i rc=0 nw=0 title="Enable sources (saved)" all_hint="all" list=""
  local -a names=() paths=() on=() picked=()
  local -A marked=() chosen=()
  if (( ${#SRC_LINES[@]} == 0 )); then menu_say note "No sources yet: press a to add one."; return 0; fi
  for line in "${SRC_LINES[@]}"; do
    IFS=$'\t' read -r name path depth enabled <<<"$line"
    if [[ $enabled == true ]]; then marked[${#names[@]}]=1; fi
    names+=("$name") paths+=("$path") on+=(true) # all "on": the mark shows the state and a = all
    if (( ${#name} > nw )); then nw=${#name}; fi
  done
  if (( FZF_OK )); then menu_pick_fzf || rc=$?; else rc=2; fi
  if (( rc == 2 )); then rc=0; menu_pick_text || rc=$?; fi
  if (( rc )); then return 0; fi
  for i in "${!names[@]}"; do
    if [[ -n ${chosen[$i]:-} ]]; then picked+=("${names[$i]}"); fi
  done
  printf -v list '%s\n' "${picked[@]}"
  ( json_edit "$CONFIG_FILE" --arg on "$list" \
      '($on | split("\n")) as $on | .sources |= map(.name as $n | .enabled = any($on[]; . == $n))' ) || return 0
  printf -v list '%s, ' "${picked[@]}"
  menu_say note "Enabled: ${list%, }"
}

menu_rescan() { # finds repositories added to or removed from the sources and records them in state.json
  local before after p q=$QUIET n=0
  before=$(jq -r '.repositories | keys[]' "$STATE_FILE" 2>/dev/null || true)
  menu_head "Rescan sources"
  CMD=scan QUIET=1
  cmd_repos
  QUIET=$q
  if (( DRY_RUN )); then return 0; fi
  after=$(jq -r '.repositories | keys[]' "$STATE_FILE" 2>/dev/null || true)
  while IFS= read -r p; do
    if [[ -n $p ]]; then printf '  %snew:%s %s\n' "$C_GRN" "$C_RST" "$p"; n=$((n + 1)); fi
  done < <(comm -13 <(sort <<<"$before") <(sort <<<"$after"))
  while IFS= read -r p; do
    if [[ -n $p ]]; then printf '  %sgone:%s %s\n' "$C_YEL" "$C_RST" "$p"; n=$((n + 1)); fi
  done < <(comm -23 <(sort <<<"$before") <(sort <<<"$after"))
  if (( n == 0 )); then printf '  No new or removed repositories.\n'; fi
}

menu_ask() { # prompt [prefilled value] -> REPLY, with line editing and Tab completion; non-zero on Esc or Ctrl-D
  local rc=$SPLIT_DIR/inputrc user=${INPUTRC:-$HOME/.inputrc}
  if [[ -n $SPLIT_DIR && ! -e $rc ]]; then # the user's own inputrc, plus a lone Esc ending the line with ^] (not in vi mode)
    if [[ ! -r $user ]]; then user=/etc/inputrc; fi
    { if [[ -r $user ]]; then printf '$include %s\n' "$user"; fi
      printf '%s\n' 'set keyseq-timeout 150' '$if mode=emacs' '"\e": "\C-e\C-u\C-v\C-]\C-m"' '$endif'; } >"$rc"
  fi
  # readline needs the user's locale: under LC_ALL=C it garbles non-ASCII paths
  LC_ALL=$USER_LC_ALL INPUTRC=$rc read -e -r -i "${2:-}" -p "$1" REPLY || return 1
  if [[ $REPLY == *$'\035' ]]; then
    REPLY=""
    printf '\e[A\r\e[K' # erase the line that shows ^]
    return 1
  fi
}

menu_step() { printf '  %s%s/3%s %-14s%s%s%s\n' "$C_CYN" "$1" "$C_RST" "$2" "$C_DIM" "$3" "$C_RST"; } # n title hint
menu_warn() { printf '      %s%s%s\n' "$C_YEL" "$(fit "$1" $((MENU_COLS - 6)))" "$C_RST"; }

menu_add_source() { # a short form: directory, name, depth; Esc goes back at every step
  local abs name depth line w=14 dir="" taken=" "
  for line in "${SRC_LINES[@]}"; do taken+="${line%%$'\t'*} "; done
  menu_head "Add source"
  printf '  %s%s%s\n\n' "$C_DIM" "Esc goes back $SEP Tab completes $SEP arrow keys move the cursor" "$C_RST"
  menu_step 1 "Directory" "$(fit "relative to ${PWD/#"$HOME"/\~}" $((MENU_COLS - w - 7)))"
  while true; do
    menu_ask "      $SYM_PROMPT " "$dir" || return 0
    dir=$REPLY
    if [[ -z $dir ]]; then return 0; fi
    if abs=$(abspath "$dir" 2>/dev/null); then break; fi
    menu_warn "No such directory: $dir"
  done
  printf '      %s%s%s\n' "$C_DIM" "$(fit "$abs" $((MENU_COLS - 6)))" "$C_RST"
  name=${abs##*/}
  name=${name//[^A-Za-z0-9._-]/_}
  menu_step 2 "Name" "letters, digits, '.', '_' and '-'"
  while true; do
    menu_ask "      $SYM_PROMPT " "$name" || return 0
    name=$REPLY
    if [[ ! $name =~ ^[A-Za-z0-9._-]+$ ]]; then
      menu_warn "Use only letters, digits, '.', '_' and '-'."
    elif [[ $taken == *" $name "* ]]; then
      menu_warn "There is already a source named $name."
    else
      break
    fi
  done
  menu_step 3 "Search depth" "0-20, empty uses the default ($DEPTH)"
  while true; do
    menu_ask "      $SYM_PROMPT " || return 0
    depth=$REPLY
    if [[ -z $depth ]] || in_range "$depth" 0 20; then break; fi
    menu_warn "Enter a number from 0 to 20, or nothing."
  done
  echo
  if (( DRY_RUN )); then
    menu_say printf '  %sDry run: would add source %s -> %s%s\n' "$C_DRY" "$name" "$abs" "$C_RST"
    return 0
  fi
  if menu_say source_add_impl "$name" "$abs" "$depth" && (( ${#FILTER_SOURCES[@]} )); then FILTER_SOURCES+=("$name"); fi
}

# key|config key|kind|prompt: the settings screen; kind is num, bool, text or list (empty clears a list)
SETTING_ITEMS=(
  "1|maxDepth|num|Search depth below each source, 0-20"
  "2|jobs|num|Parallel jobs, 1-64"
  "3|networkTimeoutSeconds|num|Timeout for network git calls in seconds, >= 5"
  "4|includeNestedRepos|bool|"
  "5|sshOptions|text|Options added to every ssh call"
  "6|selfUpdate|bool|"
  "7|useFzf|bool|"
  "8|pruneDirs|list|Folder names never searched, separated by spaces"
  "9|hostProviders|list|HOST=PROVIDER pairs, separated by spaces"
  "l|fzfLayout|choice|list split"
  "k|commandQueue|bool|"
  "w|queueDelaySeconds|num|Seconds to undo a queued command, and the pause before it runs, 0-60"
)

menu_save() { # what to run, as words: shows it in a dry run; its messages go through menu_say
  if (( DRY_RUN )); then
    menu_say printf '  %sDry run: would run %s %s%s\n' "$C_DRY" "$PROG" "$*" "$C_RST"
    return 0
  fi
  menu_say menu_run "$@" || true
}

menu_run() { SUBARGS=("${@:2}"); "cmd_$1"; } # for menu_say, which runs it in a subshell: config, source or exclude, and its words

menu_pick_one() { # title, then items -> REPLY = the picked item; non-zero if cancelled
  local i n title=$1
  shift
  if (( $# == 0 )); then menu_say note "Nothing to $title."; return 1; fi
  for ((i = 1; i <= $#; i++)); do printf '   %s%2d%s  %s\n' "$C_CYN" "$i" "$C_RST" "$(fit "${!i}" $((MENU_COLS - 7)))"; done
  menu_ask "  Number to ${title} (empty cancels): " || return 1
  n=$REPLY
  if [[ -z $n ]]; then return 1; fi
  if ! is_uint "$n" || ! in_range "$((10#$n))" 1 "$#"; then menu_say err "no such number: $n"; return 1; fi
  n=$((10#$n))
  REPLY=${!n}
}

menu_settings() { # every setting, source and exclusion in config.json; changes are saved at once
  local k name kind prompt val line on i title="Settings (saved to config.json)"
  local -a vals=() srcs=() excl=() rows=() kvs=()
  while true; do
    load_config
    mapfile -t vals < <(jq -r --argjson d "$DEF_DEPTH" --argjson j "$DEF_JOBS" --argjson t "$DEF_TIMEOUT" \
        --arg s "$DEF_SSH_OPTS" --argjson p "$DEF_PRUNE" '(.settings // {}) |
      (.maxDepth // $d), (.jobs // $j), (.networkTimeoutSeconds // $t), (.includeNestedRepos == true), (.sshOptions // $s),
      (.selfUpdate != false), (.useFzf != false), ((.pruneDirs // $p) | join(" ")),
      ((.hostProviders // {}) | to_entries | map("\(.key)=\(.value)") | join(" ")),
      (if .fzfLayout == "list" then "list" else "split" end), (.commandQueue == true), (.queueDelaySeconds // 3)
      | tostring' "$CONFIG_FILE")
    mapfile -t excl < <(jq -r '(.exclusions // [])[]' "$CONFIG_FILE") # as saved, so remove finds them
    srcs=() on=""
    for line in "${SRC_LINES[@]}"; do
      srcs+=("${line%%$'\t'*}")
      on+="${line%%$'\t'*}$([[ $line == *$'\t'true ]] || printf ' (off)'), "
    done
    on=${on%, }
    printf -v val '%s, ' "${excl[@]}"
    val=${val%, }
    rows=()
    for i in "${!SETTING_ITEMS[@]}"; do
      IFS='|' read -r k name _ <<<"${SETTING_ITEMS[i]}"
      rows+=("$k|$name|${vals[i]:-(none)}")
    done
    rows+=("-|Sources|" "a|Add source|" "e|Enable sources|${on:-(none)}" "x|Remove source|"
           "-|Exclusions|" "n|Add exclusion|" "m|Remove exclusion|${val:-(none)}" "-||" "0|Back|")
    if (( FZF_OK )) && menu_fzf "$C_BLD$C_CYN" "$title"$'\n'"Esc goes back" "${rows[@]}"; then
      :
    else
      menu_head "$title"
      menu_list plain "${rows[@]}"
      echo
      menu_read_key || return 0
    fi
    case ${MENU_KEY,,} in
      0|q|""|none|$'\e'|$'\x04') return 0 ;;
      [1-9]|l|k|w)
        for i in "${!SETTING_ITEMS[@]}"; do
          if [[ ${SETTING_ITEMS[i]%%|*} == "${MENU_KEY,,}" ]]; then break; fi
        done
        IFS='|' read -r k name kind prompt <<<"${SETTING_ITEMS[i]}"
        val=${vals[i]}
        if [[ $kind == bool ]]; then
          if [[ $val == true ]]; then val=false; else val=true; fi
        elif [[ $kind == choice ]]; then # the next of the choices listed in prompt
          read -ra kvs <<<"$prompt"
          for k in "${!kvs[@]}"; do
            if [[ ${kvs[k]} == "$val" ]]; then break; fi
          done
          val=${kvs[(k + 1) % ${#kvs[@]}]}
        else
          menu_ask "  $prompt: " "$val" || continue
          if [[ $REPLY == "$val" ]] || [[ -z $REPLY && $kind != list ]]; then continue; fi # unchanged, or emptied: keep
          val=$REPLY
        fi
        menu_save config set "$name" "$val" ;;
      a) menu_add_source ;;
      e) menu_enable_sources ;;
      x) if menu_pick_one "remove" "${srcs[@]}"; then menu_save source remove "$REPLY"; fi ;;
      n) menu_ask '  Exclude (path, repo folder name or glob; empty cancels): ' || continue
         if [[ -n $REPLY ]]; then menu_save exclude add "$REPLY"; fi ;;
      m) if menu_pick_one "stop excluding" "${excl[@]}"; then menu_save exclude remove "$REPLY"; fi ;;
      *) menu_unknown_key ;;
    esac
  done
}

# The split fzf menu: the menu on the left, the output of the last command on the right. Commands run in the background
# (split_helper), so moving the cursor or redrawing the preview never interrupts them; while one runs, no other starts.
split_alive() { [[ -e $1/pid && ! -e $1/rc ]] && kill -0 "$(<"$1/pid")" 2>/dev/null; } # dir: a command is running

split_frame() { # columns fzf adds around the menu text, preview pane included, for the user's FZF_DEFAULT_OPTS
  # shortcut: sizes measured with fzf 0.75 (default look 7, --border +4, --style full or --list-border +3,
  # --margin/--padding 1 +2); other looks may cut a character or leave a gap: measure and add them here
  local o=" ${FZF_DEFAULT_OPTS:-} " n=7
  if [[ -n ${FZF_DEFAULT_OPTS_FILE:-} && -r $FZF_DEFAULT_OPTS_FILE ]]; then o+=" $(<"$FZF_DEFAULT_OPTS_FILE") "; fi
  if [[ $o == *" --border"[\ =]* && $o != *" --border"[\ =]none* ]]; then n=$((n + 4)); fi
  if [[ $o == *" --style"[\ =]full* || $o == *" --list-border"[\ =]* && $o != *" --list-border"[\ =]none* ]]; then n=$((n + 3)); fi
  if [[ $o == *" --margin"[\ =]* ]]; then n=$((n + 2)); fi
  if [[ $o == *" --padding"[\ =]* ]]; then n=$((n + 2)); fi
  printf '%s' "$n"
}

term_cols() { # the terminal's width (FZF_COLUMNS leaves out fzf's own border), 80 if unknown
  local c
  c=$(stty size 2>/dev/null </dev/tty || true)
  c=${c#* }
  if is_uint "$c" && (( c > 0 )); then printf '%s' "$c"; else printf '%s' "${FZF_COLUMNS:-80}"; fi
}

split_pw() { # columns menu-width -> preview width: the rest, but at least a third of the screen
  local pw=$(( $1 - $2 )) min=$(( $1 / 3 ))
  if (( pw < min )); then pw=$min; fi
  printf '%s' "$pw"
}

split_label() { # menu key -> its label
  local item k l h
  for item in "${MENU_ITEMS[@]}"; do
    IFS='|' read -r k l h <<<"$item"
    if [[ $k == "$1" ]]; then printf '%s' "$l"; return 0; fi
  done
}

split_start() { # dir key args...: starts the command of a menu key in the background, its output in dir/out
  local dir=$1 key=$2 l
  local -a cmd=()
  shift 2
  case $key in
    1) cmd=(fetch) ;; 2) cmd=(pull) ;; 3) cmd=(push) ;; 4) cmd=(sync) ;; 5) cmd=(status) ;;
    6) cmd=(log) ;; 7) cmd=(report) ;; 8) cmd=(list) ;; 9) cmd=(source list) ;;
  esac
  l=$(split_label "$key")
  rm -f -- "$dir/note" "$dir/rc" "$dir/pid"
  printf '%s' "$l" >"$dir/label"
  printf '%s  (%s %s)\n\n' "$l" "$PROG" "${cmd[*]}" >"$dir/out"
  # stdin and stdout away from fzf, which would otherwise wait for the command to end
  ( rc=0; bash "$SELF" --color always "$@" "${cmd[@]}" || rc=$?; split_now >"$dir/done"; echo "$rc" >"$dir/rc" ) \
    </dev/null >>"$dir/out" 2>&1 & # || rc: errexit
  echo $! >"$dir/pid"
}

# The command queue (settings.commandQueue; dir/qdelay holds the delay while it is on): one file per queued command in
# dir/q, run in order by split_runner. A queued command can be taken back for queueDelaySeconds, and starts that long
# after the previous one ends. The runner shows the queue in fzf's header and what happens in the preview's label,
# through fzf's --listen port and bash's /dev/tcp; without those they change only when a key is pressed.
split_now() { # milliseconds since the epoch
  if [[ -n ${EPOCHREALTIME:-} ]]; then printf '%s' $(( ${EPOCHREALTIME//[.,]/} / 1000 )); else printf '%s000' "$(printf '%(%s)T' -1)"; fi
}

split_queue() { # dir -> QFILES: the queued commands, first one first
  local f
  QFILES=()
  for f in "$1"/q/[0-9]*; do
    if [[ -e $f ]]; then QFILES+=("$f"); fi
  done
}

split_entry() { # file -> QENTRY: key, time it was queued, then the command's options; non-zero if it is gone
  QENTRY=()
  mapfile -d '' -t QENTRY 2>/dev/null <"$1" && (( ${#QENTRY[@]} >= 2 ))
}

split_notice() { # dir color text [mark]: what just happened, shown in the preview's label; marked as new by default
  printf '%s' "$3" >"$1/notice.txt"
  printf ' %s%s%s%s ' "$2" "${4-$SYM_NEW }" "$3" "$C_RST" >"$1/notice"
}

split_view() { # dir -> fzf actions that show the header (with the queue) and the latest notice
  local dir=$1 f g now fin=0 ready w state col sym=$SYM_PROMPT lines
  lines=$(<"$dir/head")
  if [[ -e $dir/qdelay ]]; then
    g=$(( $(<"$dir/qdelay") * 1000 ))
    w=$(menu_label_width "${MENU_ITEMS[@]}")
    now=$(split_now)
    if [[ -e $dir/done ]]; then fin=$(<"$dir/done"); fi
    if split_alive "$dir"; then
      printf -v lines '%s\n%s%s %-*s %s%s' "$lines" "$C_GRN" "$SYM_RUN" "$w" "$(<"$dir/label")" "running" "$C_RST"
    fi
    split_queue "$dir"
    for f in "${QFILES[@]}"; do
      split_entry "$f" || continue
      ready=$(( QENTRY[1] + g ))
      if [[ $f == "${QFILES[0]}" ]] && ! split_alive "$dir"; then
        if (( fin + g > ready )); then ready=$(( fin + g )); fi
        state="in $(( (ready - now + 999) / 1000 < 0 ? 0 : (ready - now + 999) / 1000 ))s" col=$C_CYN$C_BLD
      elif (( now < ready )); then
        state="undo $(( (ready - now + 999) / 1000 ))s" col=$C_YEL
      else
        state=queued col=$C_CYN
      fi
      printf -v lines '%s\n%s%s %-*s %s%s' "$lines" "$col" "$sym" "$w" "$(split_label "${QENTRY[0]}")" "$state" "$C_RST"
      sym=" "
    done
    printf -v lines '%s\n%s%s%s' "$lines" "$C_DIM" "Queue: Bksp/Del/Esc" "$C_RST" # always, so the keys are known
  fi
  if [[ -e $dir/notice ]]; then printf 'change-preview-label~%s~+' "$(<"$dir/notice")"; fi
  printf 'change-header:%s' "$lines"
}

split_post() { # dir actions: sends fzf actions to the menu if it is open (fzf --listen, bash /dev/tcp)
  local LC_ALL=C port key body=$2
  port=$(cat -- "$1/port" 2>/dev/null) || return 0
  key=$(cat -- "$1/apikey" 2>/dev/null) || return 0
  if ! is_uint "$port"; then return 0; fi
  ( exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 0
    printf 'POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: %s\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
      "$key" "${#body}" "$body" >&3
    read -r -t 2 _ <&3 || true ) 2>/dev/null || true
}

split_runner() { # dir, in the background: starts the queued commands in order and keeps the menu's view current
  local dir=$1 f g now fin ready was="" view last=""
  claim "$dir/runner" "$BASHPID" || return 0
  while [[ -d $dir ]]; do
    if split_alive "$dir"; then
      was=$(<"$dir/label")
    else
      if [[ -n $was ]]; then # the command just ended
        if [[ $(<"$dir/rc") == 0 ]]; then split_notice "$dir" "$C_GRN" "$SYM_OK $was finished"
        else split_notice "$dir" "$C_RED" "$SYM_ERR $was ended with exit code $(<"$dir/rc")"; fi
        was=""
      fi
      split_queue "$dir"
      if (( ${#QFILES[@]} == 0 )); then
        rm -f -- "$dir/runner"
        split_queue "$dir" # a key may have queued one just now
        if (( ${#QFILES[@]} == 0 )) || ! claim "$dir/runner" "$BASHPID"; then
          split_post "$dir" "$(split_view "$dir")"
          return 0
        fi
        continue
      fi
      f=${QFILES[0]}
      g=0 fin=0
      if [[ -e $dir/qdelay ]]; then g=$(( $(<"$dir/qdelay") * 1000 )); fi
      if [[ -e $dir/done ]]; then fin=$(<"$dir/done"); fi
      now=$(split_now)
      if split_entry "$f"; then
        ready=$(( QENTRY[1] + g ))
        if (( fin + g > ready )); then ready=$(( fin + g )); fi
        if (( now >= ready )) && mv -- "$f" "$dir/started" 2>/dev/null; then # mv fails if it was taken back just now
          split_start "$dir" "${QENTRY[0]}" "${QENTRY[@]:2}"
          was=$(<"$dir/label")
          split_notice "$dir" "$C_GRN" "$SYM_RUN $was started"
          split_post "$dir" refresh-preview
        fi
      fi
    fi
    view=$(split_view "$dir")
    if [[ $view != "$last" ]]; then split_post "$dir" "$view"; last=$view; fi
    sleep 0.25
  done
  rm -f -- "$dir/runner"
}

split_runner_up() { # dir: makes sure a runner watches the queue
  if [[ -e $1/runner ]] && kill -0 "$(<"$1/runner")" 2>/dev/null; then return 0; fi
  rm -f -- "$1/runner"
  split_runner "$1" </dev/null >/dev/null 2>&1 &
}

split_helper() { # internal, started by fzf: "key DIR KEY ARGS..." and "queue DIR last|first|all" print fzf actions,
  # "follow DIR KEY" prints the output, "port DIR" notes fzf's --listen port
  if [[ $1 == size ]]; then # "size WIDTH", on a resize: the menu keeps its width, the output gets the rest
    printf 'change-preview-window(right,%s,follow,wrap)' "$(split_pw "$(term_cols)" "$2")"
    return 0
  fi
  local action=$1 dir=$2 key=${3:-} line="" l h f n seq=0
  local -a gone=()
  shift 2
  if [[ $action == port ]]; then printf '%s' "${FZF_PORT:-}" >"$dir/port"; return 0; fi
  if [[ $action == queue ]]; then # Backspace, Delete, Ctrl-X: take back the last, the first or every queued command
    split_queue "$dir"
    if [[ $key == esc ]]; then # Esc: clears the queue like Ctrl-X; with nothing queued, it leaves the menu as always
      if (( ${#QFILES[@]} == 0 )); then echo abort; return 0; fi
      key=all
    fi
    case $key in
      last) QFILES=("${QFILES[@]: -1}") ;;
      first) QFILES=("${QFILES[@]:0:1}") ;;
    esac
    for f in "${QFILES[@]}"; do
      if split_entry "$f" && rm -- "$f" 2>/dev/null; then gone+=("$(split_label "${QENTRY[0]}")"); fi
    done
    if (( ${#gone[@]} == 0 )); then
      split_notice "$dir" "$C_DIM" "The queue is empty"
    elif [[ $key == all ]]; then
      printf -v l '%s, ' "${gone[@]}"
      split_notice "$dir" "$C_YEL" "$SYM_ERR Queue cleared: ${l%, }"
    else
      split_notice "$dir" "$C_YEL" "$SYM_ERR ${gone[0]} taken off the queue"
    fi
    split_view "$dir"
    return 0
  fi
  shift
  l=$(split_label "$key")
  if [[ $action == key ]]; then
    if [[ $key != [1-9] ]]; then echo accept; return 0; fi # typing, pickers and exit: the menu itself handles those
    if [[ -e $dir/qdelay ]]; then
      split_queue "$dir"
      if split_alive "$dir" || (( ${#QFILES[@]} )); then
        mkdir -p -- "$dir/q"
        if [[ -e $dir/seq ]]; then seq=$(<"$dir/seq"); fi
        seq=$((seq + 1))
        echo "$seq" >"$dir/seq"
        printf -v f '%s/q/%06d' "$dir" "$seq"
        printf '%s\0' "$key" "$(split_now)" "$@" >"$dir/q/.new" && mv -- "$dir/q/.new" "$f" # whole, or not at all
        n=$(( ${#QFILES[@]} + 1 ))
        split_notice "$dir" "$C_CYN" "$SYM_CHG $l queued ($n waiting), Backspace takes it back"
        split_runner_up "$dir"
        split_view "$dir"
        return 0
      fi
      split_start "$dir" "$key" "$@"
      split_notice "$dir" "$C_GRN" "$SYM_RUN $l started"
      split_runner_up "$dir" # it reports the end
      printf 'refresh-preview+%s' "$(split_view "$dir")"
      return 0
    fi
    if split_alive "$dir"; then
      printf '(%s waits: %s is still running)\n' "$l" "$(<"$dir/label")" >"$dir/note"
      echo refresh-preview
      return 0
    fi
    split_start "$dir" "$key" "$@"
    echo refresh-preview
    return 0
  fi
  # follow: the output so far, then new lines until the command ends
  if [[ ! -e $dir/out ]]; then
    h=""
    for f in "${MENU_ITEMS[@]}"; do
      if [[ ${f%%|*} == "$key" ]]; then h=${f##*|}; fi
    done
    if [[ -e $dir/qdelay ]]; then line="Keys pressed while one runs are queued."; else line="While one runs, the others wait."; fi
    printf '%s\n\n%s\n%s\n' "${l:-Repo Manager}${h:+: $h}" "The output of each command appears here." \
      "Press its key, or Enter on it. $line"
    return 0
  fi
  exec 3<"$dir/out"
  while true; do
    if IFS= read -r line <&3; then printf '%s\n' "$line"; continue; fi
    if [[ -n $line ]]; then printf '%s' "$line"; fi # a line still being written: the rest follows
    if [[ -e $dir/note && ! -e $dir/rc ]]; then cat -- "$dir/note"; rm -f -- "$dir/note"; fi # at the end, where it is seen
    if [[ -e $dir/rc ]]; then
      cat <&3
      printf '\n(finished, exit code %s)\n' "$(<"$dir/rc")"
      return 0
    fi
    if ! kill -0 "$(<"$dir/pid")" 2>/dev/null; then cat <&3; return 0; fi
    sleep 0.2
  done
}

menu_split() { # the menu in fzf with the output beside it -> MENU_KEY ("none" = cancelled); non-zero if fzf failed
  local item k l h w input="" keys="" out rc=0 run base status pw qargs="" aged="" seen
  local -a args=() binds=() digits=()
  # the session's choices, for the commands started beside the menu
  for k in "${FILTER_SOURCES[@]}"; do args+=(-s "$k"); done
  for k in "${PATHS[@]}"; do args+=(-p "$k"); done
  for k in "${FILTERS[@]}"; do args+=(-f "$k"); done
  if [[ -n $PROVIDER_FILTER ]]; then args+=(--provider "$PROVIDER_FILTER"); fi
  if [[ -n $OPT_DEPTH ]]; then args+=(-d "$OPT_DEPTH"); fi
  if [[ -n $OPT_JOBS ]]; then args+=(-j "$OPT_JOBS"); fi
  if (( DRY_RUN )); then args+=(-n); fi
  if (( VERBOSE )); then args+=(-v); fi
  if (( QUIET )); then args+=(-q); fi
  if (( PULL_FETCH )); then args+=(--fetch); fi
  if (( ${#args[@]} )); then qargs=$(printf '%q ' "${args[@]}"); fi # printf on no arguments would still print ''
  base=$(printf '%q ' bash "$SELF" -- __split)
  w=$(menu_label_width "${MENU_ITEMS[@]}")
  for item in "${MENU_ITEMS[@]}"; do
    IFS='|' read -r k l h <<<"$item"
    if [[ $k == - ]]; then continue; fi
    printf -v input '%s%s  %-*s\n' "$input" "$k" "$w" "$l"
    if [[ $k == [1-9] ]]; then
      digits+=("$k")
    else
      keys+=$k,
    fi
  done
  run="$base key $(printf '%q' "$SPLIT_DIR") {1} $qargs"
  status=$(menu_status)
  status=${status/  $SEP  /$'\n'} # on two lines: the menu column stays narrow
  printf '%s\n%s' "Repo Manager $VERSION" "$(dry_colored "$status")" >"$SPLIT_DIR/head"
  # the menu column is as wide as its longest line, frame included; the output gets the rest, also after a resize
  l=$(text_width "Repo Manager $VERSION" "${status%%$'\n'*}" "${status#*$'\n'}")
  if (( l < w + 3 )); then l=$((w + 3)); fi
  if (( QUEUE )); then # the queue is shown under the header, and fzf listens for the runner's updates
    if (( l < w + 10 )); then l=$((w + 10)); fi # "> Label  undo 60s"
    echo "$QUEUE_DELAY" >"$SPLIT_DIR/qdelay"
    if [[ ! -e $SPLIT_DIR/apikey ]]; then od -An -N16 -tx1 /dev/urandom | tr -d ' \n' >"$SPLIT_DIR/apikey"; fi
    k=$(printf '%q' "$SPLIT_DIR")
    binds+=(--listen --bind "start:execute-silent($base port $k)"
            --bind "bspace:transform($base queue $k last)" --bind "del:transform($base queue $k first)"
            --bind "ctrl-x:transform($base queue $k all)" --bind "esc:transform($base queue $k esc)")
  else
    rm -f -- "$SPLIT_DIR/qdelay"
  fi
  l=$((l + $(split_frame)))
  pw=$(split_pw "$(term_cols)" "$l")
  binds+=(--bind "resize:transform($base size $l)")
  seen=$(cat -- "$SPLIT_DIR/notice.txt" 2>/dev/null || true)
  if [[ -z $MENU_MSG && $seen != "$NOTICE_SEEN" ]]; then
    MENU_OLD=$seen # came while another screen was open, so it is shown as new
  elif [[ -n $MENU_MSG$MENU_OLD ]]; then # one line, and without the ~ that delimits the label
    k=${MENU_MSG:-$MENU_OLD}
    k=${k//$'\n'/  }
    k=$(fit "${k//\~/-}" $((pw > 29 ? pw - 13 : 16)))
    if [[ -n $MENU_MSG ]]; then
      split_notice "$SPLIT_DIR" "$(menu_msg_color)" "$k"
      MENU_OLD=$MENU_MSG
    else
      split_notice "$SPLIT_DIR" "$C_DIM" "$k" "old: "
    fi
    if (( ! QUEUE )); then aged="change-preview-label~ ${C_DIM}old: $k$C_RST ~+"; fi # by the next command; the queue has its own notices
  fi
  if [[ -e $SPLIT_DIR/notice ]]; then binds+=(--preview-label="$(<"$SPLIT_DIR/notice")"); fi
  for k in "${digits[@]}"; do
    binds+=(--bind "$k:${aged}transform($base key $(printf '%q ' "$SPLIT_DIR" "$k") $qargs)")
  done
  seen=$(cat -- "$SPLIT_DIR/notice.txt" 2>/dev/null || true)
  menu_flush
  h=$(split_view "$SPLIT_DIR")
  out=$(FZF_API_KEY=$(cat -- "$SPLIT_DIR/apikey" 2>/dev/null || true) LC_ALL=$USER_LC_ALL fzf --height='~100%' --layout=reverse \
          --no-multi --no-input --cycle --with-shell='bash -c' --header="${h#*change-header:}" --ansi --expect="${keys}q" \
          --preview="$base follow $(printf '%q' "$SPLIT_DIR") {1}" --preview-window="right,$pw,follow,wrap" \
          --bind="enter:${aged}transform($run)" "${binds[@]}" <<<"${input%$'\n'}") || rc=$?
  NOTICE_SEEN=$(cat -- "$SPLIT_DIR/notice.txt" 2>/dev/null || true)
  if [[ $NOTICE_SEEN != "$seen" ]]; then MENU_OLD=$NOTICE_SEEN; fi
  case $rc in
    0) MENU_MSG="" ;;
    1|130) MENU_MSG="" MENU_KEY=none; return 0 ;;
    *) FZF_OK=0; return 1 ;;
  esac
  k=${out%%$'\n'*}
  item=${out#*$'\n'}
  MENU_KEY=${k:-${item%% *}}
}

split_wait() { # before leaving the menu: queued commands are dropped, a command started beside it finishes first
  local f l=""
  if [[ -z $SPLIT_DIR ]]; then return 0; fi
  split_queue "$SPLIT_DIR"
  for f in "${QFILES[@]}"; do
    if split_entry "$f" && rm -f -- "$f"; then l+="$(split_label "${QENTRY[0]}"), "; fi
  done
  if [[ -n $l ]]; then note "Dropped from the queue: ${l%, }"; fi
  if split_alive "$SPLIT_DIR" || { [[ -e $SPLIT_DIR/runner ]] && kill -0 "$(<"$SPLIT_DIR/runner")" 2>/dev/null; }; then
    note "Waiting for $(cat -- "$SPLIT_DIR/label" 2>/dev/null || echo the command) to finish..."
    while split_alive "$SPLIT_DIR" || { [[ -e $SPLIT_DIR/runner ]] && kill -0 "$(<"$SPLIT_DIR/runner")" 2>/dev/null; }; do
      sleep 0.3
    done
    cat -- "$SPLIT_DIR/out"
  fi
}

interactive_menu() { # the full menu after every command: in fzf when usable, otherwise printed
  load_config
  if (( SELF_UPDATE && ! DRY_RUN )); then self_update auto; fi # exits when it updated
  FZF_OK=0
  if (( USE_FZF )) && fzf_usable; then FZF_OK=1; fi
  menu_optional_tools
  if (( FZF_HINT )); then
    echo
    menu_read_key || return 0 # shows the suggestion
    if [[ ${MENU_KEY,,} == n ]]; then menu_save config set useFzf false; fi
  fi
  SELF=$(fullpath "$0")
  SPLIT_DIR=$(mktemp -d "$(fullpath "${TMPDIR:-/tmp}")/repoman-menu.XXXXXX")
  while true; do
    load_config
    if (( FZF_OK )) && [[ $FZF_LAYOUT == split ]]; then
      if ! menu_split; then continue; fi # fzf failed: FZF_OK is 0 now, so the printed menu follows
    elif (( FZF_OK )) && menu_fzf "" "Repo Manager $VERSION"$'\n'"$(dry_colored "$(menu_status)")" "${MENU_ITEMS[@]}"; then
      :
    else
      menu_print
      menu_read_key || return 0
    fi
    case ${MENU_KEY,,} in
      0|q|none|$'\x04') split_wait; return 0 ;; # none: Esc in fzf
      "") ;; # Enter: show the menu again
      1) menu_repos fetch "Fetch" ;;
      2) menu_repos pull "Pull" ;;
      3) menu_repos push "Push" ;;
      4) menu_repos sync "Sync" ;;
      5) menu_repos status "Status" ;;
      6) menu_repos log "Last commit" ;;
      7) menu_head "Report"; cmd_report ;;
      8) menu_head "List"; cmd_list ;;
      9) menu_head "Show sources"; SUBARGS=(list); cmd_source ;;
      r) menu_rescan ;;
      s) menu_select_sources ;;
      e) menu_enable_sources ;;
      a) menu_add_source ;;
      c) menu_settings ;;
      d) DRY_RUN=$((1 - DRY_RUN)) ;;
      u) menu_head "Self-update"; self_update manual ;; # exits after an update, so the new version is started next
      *) menu_unknown_key ;;
    esac
    EXIT_CODE=0
  done
}

# ------------------------------------------------------------------ argument parsing
parse_args() {
  local -a pos=()
  while (( $# )); do
    # VALUE in "config set KEY VALUE" is data: sshOptions values normally start with "-"
    if (( ${#pos[@]} == 3 )) && [[ ${pos[0]} == config && ${pos[1]} == set && $1 != -- ]]; then
      pos+=("$1"); shift; continue
    fi
    case $1 in
      --*=*)         set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
      -s|--source)   need_val "$@"; FILTER_SOURCES+=("$2"); shift 2 ;;
      -p|--path)     need_val "$@"; PATHS+=("$2"); shift 2 ;;
      -f|--filter)   need_val "$@"; FILTERS+=("$2"); shift 2 ;;
      --provider)    need_val "$@"; PROVIDER_FILTER=$2; shift 2 ;;
      -d|--max-depth) need_val "$@"; OPT_DEPTH=$2
                     in_range "$OPT_DEPTH" 0 20 || usage_err "--max-depth must be an integer 0-20"
                     shift 2 ;;
      -j|--jobs)     need_val "$@"; OPT_JOBS=$2
                     in_range "$OPT_JOBS" 1 64 || usage_err "--jobs must be an integer 1-64"
                     shift 2 ;;
      -n|--dry-run)  DRY_RUN=1; shift ;;
      --fetch)       PULL_FETCH=1; shift ;;
      --json)        JSON=1; shift ;;
      -v|--verbose)  VERBOSE=1; shift ;;
      -q|--quiet)    QUIET=1; shift ;;
      --no-color)    COLOR_MODE=never; shift ;;
      --color)       need_val "$@"
                     case $2 in auto|always|never) COLOR_MODE=$2 ;; *) usage_err "--color expects auto|always|never" ;; esac
                     shift 2 ;;
      -h|--help)     usage; exit 0 ;;
      --version)     echo "$PROG $VERSION"; exit 0 ;;
      --)            shift; pos+=("$@"); break ;;
      -*)            usage_err "unknown option: $1" ;;
      *)             pos+=("$1"); shift ;;
    esac
  done
  if (( ${#pos[@]} )); then
    CMD=${pos[0]}
    SUBARGS=("${pos[@]:1}")
  fi
}

completion_script() { # bash completion; reads config.json itself, so pressing Tab never creates or changes anything
  cat <<'EOF'
_repo_manager_match() { # prefix, then candidates one per line -> COMPREPLY (no word splitting: patterns may hold spaces)
  local c
  while IFS= read -r c; do
    if [[ -n $c && $c == "$1"* ]]; then COMPREPLY+=("$(printf '%q' "$c")"); fi
  done
}
_repo_manager() {
  local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]} cfg i w
  local -a pos=()
  cfg=${REPO_MANAGER_HOME:-$HOME/.repo-manager}/config.json
  COMPREPLY=()
  case $prev in
    -s|--source)
      if [[ -r $cfg ]]; then _repo_manager_match "$cur" < <(jq -r '(.sources // [])[].name' "$cfg" 2>/dev/null); fi
      return 0 ;;
    -p|--path) compopt -o filenames 2>/dev/null; mapfile -t COMPREPLY < <(compgen -d -- "$cur"); return 0 ;;
    --provider) mapfile -t COMPREPLY < <(compgen -W 'github gitlab bitbucket gitea codeberg azure sourcehut other local none' -- "$cur"); return 0 ;;
    --color) mapfile -t COMPREPLY < <(compgen -W 'auto always never' -- "$cur"); return 0 ;;
    -f|--filter|-d|--max-depth|-j|--jobs) return 0 ;; # free values
  esac
  if [[ $cur == -* ]]; then
    mapfile -t COMPREPLY < <(compgen -W '-s --source -p --path -f --filter --provider -d --max-depth -j --jobs
      -n --dry-run --fetch --json -v --verbose -q --quiet --color --no-color -h --help --version' -- "$cur")
    return 0
  fi
  for ((i = 1; i < COMP_CWORD; i++)); do # the words before this one, without options and their values
    w=${COMP_WORDS[i]}
    case $w in
      -s|--source|-p|--path|-f|--filter|--provider|-d|--max-depth|-j|--jobs|--color) i=$((i + 1)) ;;
      -*) ;;
      *) pos+=("$w") ;;
    esac
  done
  case ${#pos[@]}:${pos[0]:-}:${pos[1]:-} in
    0::) mapfile -t COMPREPLY < <(compgen -W 'fetch pull push sync status log list report source exclude config
           self-update completion help version' -- "$cur") ;;
    1:source:) mapfile -t COMPREPLY < <(compgen -W 'add remove list enable disable' -- "$cur") ;;
    1:exclude:) mapfile -t COMPREPLY < <(compgen -W 'add remove list' -- "$cur") ;;
    1:config:) mapfile -t COMPREPLY < <(compgen -W 'show path set' -- "$cur") ;;
    *:source:remove|*:source:rm|*:source:enable|*:source:disable)
      if [[ -r $cfg ]]; then _repo_manager_match "$cur" < <(jq -r '(.sources // [])[].name' "$cfg" 2>/dev/null); fi ;;
    3:source:add|2:exclude:add) compopt -o filenames 2>/dev/null; mapfile -t COMPREPLY < <(compgen -d -- "$cur") ;;
    2:exclude:remove|2:exclude:rm)
      if [[ -r $cfg ]]; then _repo_manager_match "$cur" < <(jq -r '(.exclusions // [])[]' "$cfg" 2>/dev/null); fi ;;
    2:config:set) mapfile -t COMPREPLY < <(compgen -W 'maxDepth jobs networkTimeoutSeconds includeNestedRepos sshOptions
           selfUpdate useFzf fzfLayout commandQueue queueDelaySeconds pruneDirs hostProviders' -- "$cur") ;;
    3:config:set)
      case ${pos[2]} in
        includeNestedRepos|selfUpdate|useFzf|commandQueue) mapfile -t COMPREPLY < <(compgen -W 'true false' -- "$cur") ;;
        fzfLayout) mapfile -t COMPREPLY < <(compgen -W 'list split' -- "$cur") ;;
      esac ;;
  esac
  return 0
}
complete -F _repo_manager repo-manager repo-manager.sh
EOF
}

main() {
  local jq_ok=1
  parse_args "$@"
  if [[ $CMD == completion ]]; then completion_script; exit 0; fi # before setup: no app dir, no config, no log
  if [[ $CMD == __split ]]; then # fzf reads its output with --ansi
    SELF=$(fullpath "$0") COLOR_MODE=always
    setup_ui
    split_helper "${SUBARGS[@]}"
    exit 0
  fi # internal: the split fzf menu
  setup_ui
  case $CMD in # only the tools the command uses; help, version and usage errors need none
    "") if [[ -t 0 && -t 1 ]]; then require_tools git jq; fi ;;
    fetch|pull|push|sync|status|log|list) require_tools git jq ;;
    report|source|exclude|config) require_tools jq ;;
    self-update) # works without jq, so a clone can always be updated
      require_tools git
      if ! ( require_tools jq ) 2>/dev/null; then jq_ok=0; fi ;;
  esac
  ensure_app_dirs
  rotate_logs
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
  USER_LC_ALL=${LC_ALL:-}
  export LC_ALL=C GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0

  case $CMD in
    "")
      if [[ -t 0 && -t 1 ]]; then interactive_menu
      else usage >&2; echo >&2; update_hint; EXIT_CODE=64
      fi ;;
    fetch|pull|push|sync|status|log) cmd_repos ;;
    list) cmd_list ;;
    report) cmd_report ;;
    source) cmd_source ;;
    exclude) cmd_exclude ;;
    config) cmd_config ;;
    help) usage ;;
    version) echo "$PROG $VERSION" ;;
    self-update)
      if (( jq_ok )); then load_config
      else note "jq >= 1.6 not found: config.json is not read, using the default network settings"; fi
      self_update manual ;;
    *) usage_err "unknown command: $CMD" ;;
  esac
  return 0
}

main "$@"
exit "$EXIT_CODE"