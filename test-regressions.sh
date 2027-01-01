#!/usr/bin/env bash
# Regression checks. Everything happens in a throwaway temp dir: HOME is redirected too,
# so ~/.repo-manager, ~/.gitconfig and your repositories are never touched.
set -u
S=$(mktemp -d) || exit 1
trap 'kill $(jobs -p) 2>/dev/null; rm -rf -- "$S"' EXIT
S=$(cd -- "$S" && pwd -P) || exit 1 # the tool logs physical paths
# a copy outside any git clone: the real one would self-update this checkout from its remote when the menu starts
cp -- "$(cd -- "$(dirname -- "$0")" && pwd)/repo-manager.sh" "$S/repo-manager.sh" || exit 1
TOOL=$S/repo-manager.sh
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE XDG_CONFIG_HOME
export HOME=$S REPO_MANAGER_HOME=$S/home TMPDIR=$S GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global advice.detachedHead false
if ! command -v fzf >/dev/null; then # a fake, unusable one: otherwise every menu would first ask about the missing fzf
  mkdir "$S/stub"
  printf '#!/bin/sh\nexit 2\n' >"$S/stub/fzf"
  chmod +x "$S/stub/fzf"
  PATH=$PATH:$S/stub
fi

fails=0
check() { # description, then a command that must succeed
  local d=$1
  shift
  if "$@"; then echo "ok    $d"; else echo "FAIL  $d"; fails=$((fails + 1)); fi
}
run() { bash "$TOOL" --color never "$@"; }
ref() { git -C "$1" rev-parse "refs/heads/$2"; }
logged() { grep -qF -- "$1" "$S"/home/logs/repoman-*.log; }
rebasing() { test -d "$1/.git/rebase-merge" || test -d "$1/.git/rebase-apply"; }

repo() { # scenario: creates $S/<scenario>/r, a clone with 3 commits that is 1 behind origin/main
  local r=$S/$1-remote.git w=$S/$1-work c=$S/$1/r i
  git init -q --bare "$r"
  git -C "$r" symbolic-ref HEAD refs/heads/main
  git init -q "$w"
  git -C "$w" checkout -q -b main
  git -C "$w" remote add origin "$r"
  for i in 1 2 3; do
    echo "$i" >"$w/f"
    git -C "$w" add f
    git -C "$w" commit -qm "c$i"
  done
  git -C "$w" push -q origin main
  git clone -q "$r" "$c"
  echo 4 >"$w/f"
  git -C "$w" commit -qam c4
  git -C "$w" push -q origin main
  git -C "$c" fetch -q
}

conflict_rebase() { # worktree: stops a rebase of the current branch on a conflict
  local cur
  cur=$(git -C "$1" symbolic-ref --short HEAD)
  git -C "$1" checkout -q -b "side-$cur" HEAD~2
  echo conflict >"$1/f"
  git -C "$1" commit -qam side
  git -C "$1" checkout -q "$cur"
  git -C "$1" rebase --onto "side-$cur" HEAD~1 >/dev/null 2>&1
}

behind_branch() { # repo name: a branch tracking origin/main, 1 commit behind it, not checked out
  git -C "$1" branch -q --track "$2" origin/main
  git -C "$1" update-ref "refs/heads/$2" refs/heads/main
}

# saved settings as text, and any part of the config as compact JSON
cfg() { jq -r ".settings.$1" "$REPO_MANAGER_HOME/config.json"; }
cfgc() { jq -c "$1" "$REPO_MANAGER_HOME/config.json"; }
enabled_list() { jq -r '[.sources[] | select(.enabled != false) | .name] | join(" ")' "$REPO_MANAGER_HOME/config.json"; }
src() { jq -r --arg n "$1" '.sources[] | select(.name == $n) | .path' "$REPO_MANAGER_HOME/config.json"; }
excluded() { jq -e --arg p "$1" '.exclusions | index($p) != null' "$REPO_MANAGER_HOME/config.json" >/dev/null; }

# --- bash completion: words typed so far, the last one being completed -> one candidate per line
comp() {
  # shellcheck disable=SC2016 # expanded by the inner bash
  REPO_MANAGER_HOME=$S/compapp bash -c 'source <(bash "$1" completion); shift
    COMP_WORDS=("$@"); COMP_CWORD=$(($# - 1)); _repo_manager; printf "%s\n" "${COMPREPLY[@]}"' _ "$TOOL" repo-manager "$@"
}
sp() { timeout 30 bash "$TOOL" -- __split "$@"; }

pick_sources() { # app dir: sources a and b enabled, c disabled
  local n
  export REPO_MANAGER_HOME=$S/$1
  for n in a b c; do
    git init -q "$S/pick/$n/r$n"
    run source add "$n" "$S/pick/$n" >/dev/null 2>&1
  done
  run source disable c >/dev/null 2>&1
  run config set fzfLayout list >/dev/null 2>&1 # these checks read what commands print between two menus
  before=$(cksum <"$REPO_MANAGER_HOME/config.json")
}

hang_repo() { # a repository whose fetch goes through GIT_SSH_COMMAND
  export REPO_MANAGER_HOME=$S/hangapp
  git init -q "$S/hangsrc/h"
  git -C "$S/hangsrc/h" remote add origin ssh://example.invalid/x.git
  run source add h "$S/hangsrc" >/dev/null 2>&1
}

# Each argument is one key press, sent once the screen has been quiet. "@text" waits until text appears and "^" waits
# for the menu prompt: the menu forgets keys pressed before its prompt, so menu keys must not be sent any earlier.
DRIVER='
import codecs, fcntl, os, pty, select, struct, sys, termios, time
cut = sys.argv.index("--")
keys, cmd = sys.argv[1:cut], sys.argv[cut + 1:]
pid, fd = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    os.execvp(cmd[0], cmd)
seen, last = b"", time.time()
while True:
    ready, _, _ = select.select([fd], [], [], 0.05)
    if ready:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
        if b"\x1b[6n" in data:
            os.write(fd, b"\x1b[1;1R")  # fzf asks for the cursor position, as a real terminal would answer
        seen += data
        last = time.time()
    elif keys and keys[0] == "^":
        if seen.rstrip(b" ").endswith((b"\xe2\x9d\xaf", b">")):
            keys.pop(0)
    elif keys and keys[0].startswith("@"):
        if os.fsencode(keys[0][1:]) in seen:
            keys.pop(0)
    elif keys and time.time() - last > 0.25:
        os.write(fd, codecs.escape_decode(os.fsencode(keys.pop(0)))[0])
        seen, last = b"", time.time()
sys.exit(os.waitpid(pid, 0)[1] >> 8)
'
MENU_OPTS=()
menu() { timeout 25 python3 -I -c "$DRIVER" "$@" -- bash "$TOOL" --color never "${MENU_OPTS[@]}" 2>&1; }
plain_menu() { FZF_DEFAULT_OPTS=--not-an-option menu ^ "$@"; } # fzf rejects this, which forces the built-in menu
has() { grep -qF -- "$1" <<<"$2"; }
hasnt() { ! grep -qF -- "$1" <<<"$2"; }
at_prompt() { tr -d '\r' <<<"$1" | tail -n 4 | grep -q '0  Exit'; } # the menu was printed again, instead of having exited
widest() { python3 -I -c 'import re, sys; print(max(len(l) for l in re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]|\r", "", sys.stdin.read()).splitlines()))' <<<"$1"; }
no_line() { ! sed $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g; s/\r//g' <<<"$2" | grep -q -- "^$1"; } # fzf draws inside its frame, so a line starting with it was printed
items() { grep -cE '^ +[0-9a-z]  ' <<<"$1"; }
heads() { tr -d '\r' <<<"$2" | grep -cE "^  $1\$"; } # "  Pull" alone on a line: the title printed when a command runs
status_is() { grep 'Sources:' <<<"$2" | tail -1 | grep -qF -- "$1  "; }
has_fzf() { FZF_DEFAULT_OPTS=$MY_FZF fzf --no-input --filter=x </dev/null >/dev/null 2>&1 || (( $? == 1 )); } # 2: too old
MY_FZF='--style full --height 75% --layout reverse --multi --border'
fzf_menu() { FZF_DEFAULT_OPTS=$MY_FZF menu '@Repo Manager' "$@"; }

# --- the parts: each runs in its own directory (S, HOME, ...) and process, so they share nothing and run in parallel

part_git() {
  # --- a branch held by a bisect is skipped and reported, not moved
  repo bisect
  c=$S/bisect/r
  git -C "$c" bisect start HEAD HEAD~2 >/dev/null 2>&1
  before=$(ref "$c" main)
  out=$(run pull -n -p "$S/bisect" -d 1 2>&1)
  check "bisect: dry run says skipped"  grep -q 'skipped, rebase or bisect' <<<"$out"
  out=$(run pull -p "$S/bisect" -d 1 2>&1)
  check "bisect: exit 0"                test $? = 0
  check "bisect: reported as skipped"   grep -q 'skipped, rebase or bisect' <<<"$out"
  check "bisect: branch not moved"      test "$before" = "$(ref "$c" main)"

  # --- same for a rebase; other branches are still fast-forwarded
  repo rebase
  c=$S/rebase/r
  behind_branch "$c" other
  conflict_rebase "$c"
  before=$(ref "$c" main)
  out=$(run pull -p "$S/rebase" -d 1 2>&1)
  check "rebase: exit 0"                test $? = 0
  check "rebase: reported as skipped"   grep -q 'skipped, rebase or bisect' <<<"$out"
  check "rebase: branch not moved"      test "$before" = "$(ref "$c" main)"
  check "rebase: rebase still running"  rebasing "$c"
  check "rebase: other branch updated"  test "$(ref "$c" other)" = "$(git -C "$c" rev-parse refs/remotes/origin/main)"

  # --- the same when the rebase runs in a linked worktree outside the scanned directory
  repo linked
  c=$S/linked/r
  behind_branch "$c" feature
  git -C "$c" worktree add -q "$S/linked-wt" feature
  conflict_rebase "$S/linked-wt"
  before=$(ref "$c" feature)
  out=$(run pull -p "$S/linked" -d 1 2>&1)
  check "linked: reported as skipped"   grep -q 'feature .*skipped, rebase or bisect' <<<"$out"
  check "linked: branch not moved"      test "$before" = "$(ref "$c" feature)"
  check "linked: main fast-forwarded"   test "$(ref "$c" main)" = "$(git -C "$c" rev-parse refs/remotes/origin/main)"

  # --- a dry run neither writes nor deletes logs, a real run still logs
  repo dry
  logs=$S/home/logs
  mv "$logs" "$S/logs-before"
  mkdir "$logs"
  for i in 1 2 3 4 5 6 7; do : >"$logs/repoman-2000-01-0$i.log"; done
  run sync -n -p "$S/dry" -d 1 >/dev/null 2>&1
  check "dry run: logs unchanged"       test "$(find "$logs" -type f | wc -l)" = 7
  run pull -p "$S/dry" -d 1 >/dev/null 2>&1
  check "real run: writes a log"        test -s "$logs/repoman-$(date +%F).log"
  check "real run: rotation still runs" test "$(find "$logs" -type f | wc -l)" -le 6

  # --- log lines keep their columns, with and without a branch
  git init -q "$S/badlog/r"
  git -C "$S/badlog/r" remote add origin "$S/does-not-exist.git"
  git -C "$S/badlog/r" commit -q --allow-empty -m x
  run fetch -p "$S/badlog" -d 1 >/dev/null 2>&1
  check "log: repo-level line"          logged "$S/badlog/r fetch: fetch failed:"
  run pull -p "$S/bisect" -d 1 >/dev/null 2>&1
  check "log: branch-level line"        logged "$S/bisect/r [main] pull: skipped,"

  # --- config set keeps its value whole; everything else still parses as options
  run config set sshOptions "-o BatchMode=yes" >/dev/null 2>&1
  check "config: value starting with -" test "$(cfg sshOptions)" = "-o BatchMode=yes"
  run config set sshOptions -- "-o ConnectTimeout=5" >/dev/null 2>&1
  check "config: value after --"        test "$(cfg sshOptions)" = "-o ConnectTimeout=5"
  run config set sshOptions --long=1 >/dev/null 2>&1
  check "config: --x=y value stays whole" test "$(cfg sshOptions)" = "--long=1"
  run config set jobs 8 -q >/dev/null 2>&1
  check "config: option after the value" test "$(cfg jobs)" = 8
  run sync --bogus >/dev/null 2>&1
  check "args: unknown option is rejected" test $? = 64
  run status --path="$S/dry" -d 1 >/dev/null 2>&1
  check "args: --opt=value form works"  test $? = 0

  # --- a worker that dies is reported as an error, and the other repositories are not affected
  git init -q "$S/crash/a"
  git init -q "$S/crash/b"
  mkdir "$S/crashbin"
  # shellcheck disable=SC2016 # expanded by the fake git
  printf '#!/usr/bin/env bash\ncase "$*" in *crash/a\ symbolic-ref*) kill -9 "$(ps -o ppid= -p $PPID | tr -d " ")" ;; esac\nexec "%s" "$@"\n' "$(command -v git)" >"$S/crashbin/git"
  chmod +x "$S/crashbin/git"
  out=$(PATH=$S/crashbin:$PATH run status -p "$S/crash" --json 2>/dev/null)
  check "crash: exit 2"                 test $? = 2
  check "crash: reported, others fine"  test "$(jq -c '[.repos[] | [.name, .status, .valid]]' <<<"$out")" = '[["a","error",false],["b","ok",true]]'
}

part_paths() {
  # --- relative paths become full paths everywhere
  export REPO_MANAGER_HOME=$S/relapp
  W=$S/rel/work
  mkdir -p "$W/code/sub" "$S/rel/other/code" "$S/rel/other/dashdir"
  cd "$W" || exit 1
  run source add bare code >/dev/null 2>&1
  check "source: bare relative path"    test "$(src bare)" = "$W/code"
  run source add dot ./code/sub >/dev/null 2>&1
  check "source: ./ path"               test "$(src dot)" = "$W/code/sub"
  run source add up ../other/code/ >/dev/null 2>&1
  check "source: ../ and trailing /"    test "$(src up)" = "$S/rel/other/code"
  run source add here . >/dev/null 2>&1
  check "source: current directory"     test "$(src here)" = "$W"
  # shellcheck disable=SC2088  # the tool must expand a literal "~" itself
  run source add tilde "~/rel/other" >/dev/null 2>&1
  check "source: ~ path"                test "$(src tilde)" = "$S/rel/other"
  CDPATH=$S/rel/other run source add cdpath code >/dev/null 2>&1
  check "source: CDPATH is ignored"     test "$(src cdpath)" = "$W/code"
  run source add nope ./does-not-exist >/dev/null 2>&1
  check "source: missing dir is refused" test $? = 1
  check "source: nothing saved for it"  test -z "$(src nope)"
  git init -q "$S/rel/other/code/repo"
  run list -p ../other -d 2 2>/dev/null | grep -qF "$S/rel/other/code/repo"
  check "-p: relative path"             test $? = 0

  run exclude add ./gone/repo >/dev/null 2>&1
  check "exclude: path not there yet"   excluded "$W/gone/repo"
  run exclude add ../gone2/./x/../y >/dev/null 2>&1
  check "exclude: . and .. resolved"    excluded "$S/rel/gone2/y"
  run exclude add './gl*b/x' >/dev/null 2>&1
  check "exclude: relative glob"        excluded "$W/gl*b/x"
  run exclude add code >/dev/null 2>&1
  check "exclude: existing dir"         excluded "$W/code"
  run exclude add somename >/dev/null 2>&1
  check "exclude: repo name stays"      excluded somename
  run exclude add '*/vendor' >/dev/null 2>&1
  check "exclude: leading glob stays"   excluded '*/vendor'
  run exclude remove ./gone/repo >/dev/null 2>&1
  if excluded "$W/gone/repo"; then r=1; else r=0; fi
  check "exclude: remove by relative path" test "$r" = 0
  git init -q "$W/gone2"
  run exclude add ./gone2 >/dev/null 2>&1
  run list -p . -d 1 2>/dev/null | grep -qF "$W/gone2"
  check "exclude: relative path matches" test $? = 1

  export REPO_MANAGER_HOME=$S/handapp
  mkdir "$REPO_MANAGER_HOME"
  git init -q "$S/handrepos/r"
  git init -q "$S/handrepos/hidden"
  jq -n '{version: 2, settings: {}, sources: [{name: "rel", path: "../handrepos", enabled: true}, {name: "til", path: "~/rel/other", enabled: true}], exclusions: ["../handrepos/hidden"]}' >"$REPO_MANAGER_HOME/config.json"
  out=$(cd "$REPO_MANAGER_HOME" && run source list 2>&1)
  check "config: relative shown in full" grep -qF "$S/handrepos" <<<"$out"
  check "config: ~ path not missing"    test "$(grep -c missing <<<"$out")" = 0
  out=$(cd "$REPO_MANAGER_HOME" && run list -s rel 2>/dev/null)
  check "config: relative is from the current dir" grep -qF "$S/handrepos/r" <<<"$out"
  check "config: relative exclusion"    test "$(grep -c hidden <<<"$out")" = 0
  out=$(cd / && run source list 2>&1)
  check "config: elsewhere it is missing" grep -q 'rel .*missing' <<<"$out"
  jq -n --arg p "$S/handrepos" '{version: 2, settings: {pruneDirs: "x"}, sources: [{name: "ok", path: $p}]}' >"$REPO_MANAGER_HOME/config.json"
  out=$(run list 2>&1)
  check "config: wrong type is a warning" grep -q 'warning: config: ' <<<"$out"
  check "config: the rest still applies" grep -q '^ok ' <<<"$out"

  cd "$S/rel" || exit 1
  check "relative REPO_MANAGER_HOME"    test "$(REPO_MANAGER_HOME=./relhome run config path)" = "$S/rel/relhome/config.json"
  ln -s "$S/rel/relhome" "$S/rel/linkhome"
  check "absolute REPO_MANAGER_HOME is kept as is" test "$(REPO_MANAGER_HOME=$S/rel/linkhome run config path)" = "$S/rel/linkhome/config.json"
  mkdir reltmp
  TMPDIR=./reltmp run status -p other -d 2 >/dev/null 2>&1
  check "relative TMPDIR"               test $? = 0
  check "relative TMPDIR: cleaned up"   test -z "$(find reltmp -mindepth 1)"
}

part_completion() {
  mkdir -p "$S/compsrc/alpha" "$S/compsrc/beta" "$S/compdir/sub one"
  REPO_MANAGER_HOME=$S/compapp run source add alpha "$S/compsrc/alpha" >/dev/null 2>&1
  REPO_MANAGER_HOME=$S/compapp run source add beta "$S/compsrc/beta" >/dev/null 2>&1
  REPO_MANAGER_HOME=$S/compapp run exclude add 'old *' >/dev/null 2>&1
  check "completion: commands"          grep -qx completion <<<"$(comp '')"
  check "completion: options"           test "$(comp --co)" = $'--color'
  check "completion: option values"     test "$(comp --color a | sort | tr '\n' ' ')" = 'always auto '
  check "completion: -s source names"   test "$(comp -s '' | tr '\n' ' ')" = 'alpha beta '
  check "completion: subcommands"       grep -qx disable <<<"$(comp -q source '')"
  check "completion: source name"       test "$(comp source disable b)" = beta
  check "completion: config keys"       grep -qx useFzf <<<"$(comp config set '')"
  check "completion: bool values"       test "$(comp config set useFzf t)" = true
  check "completion: exclusion, quoted" test "$(comp exclude remove o)" = 'old\ \*'
  check "completion: directories"       test "$(comp source add x "$S/compdir/s")" = "$S/compdir/sub one"
  check "completion: after -p"          test "$(comp status -p "$S/compdir/s")" = "$S/compdir/sub one"
  REPO_MANAGER_HOME=$S/nocomp run completion >/dev/null
  check "completion: changes nothing"   test ! -e "$S/nocomp"
  for o in $(grep -oE '^ +(-[a-z]\|)?--[a-z-]+\)' "$TOOL" | tr -d ' )' | tr '|' '\n' | sort -u); do # every option parse_args takes
    check "completion knows $o"         grep -qE -- "(^|[ '])${o}([ ']|\$)" <(run completion)
  done
}

part_split() {
  # --- split fzf layout: the helper that fzf runs for each key and for the preview, checked without fzf
  export REPO_MANAGER_HOME=$S/splitapp
  git init -q "$S/splitsrc/r1"
  run source add sp "$S/splitsrc" >/dev/null 2>&1
  SD=$S/splitdir
  mkdir -p "$SD"
  check "split: hint before any command" grep -qF 'output of each command appears here' <(sp follow "$SD" 5)
  check "split: typing keys leave fzf"  test "$(sp key "$SD" s)" = accept
  # no terminal here (setsid), so the width comes from FZF_COLUMNS
  check "split: resize keeps the menu"  test "$(FZF_COLUMNS=120 setsid -w bash "$TOOL" -- __split size 34 </dev/null)" = 'change-preview-window(right,86,follow,wrap)'
  check "split: preview keeps a third"  test "$(FZF_COLUMNS=60 setsid -w bash "$TOOL" -- __split size 50 </dev/null)" = 'change-preview-window(right,20,follow,wrap)'
  check "split: a command starts"       test "$(sp key "$SD" 5)" = refresh-preview
  out=$(sp follow "$SD" 5)
  check "split: followed to the end"    grep -qF '(finished, exit code 0)' <<<"$out"
  check "split: command output shown"   grep -qF 'sp/r1' <<<"$out"
  git -C "$S/splitsrc/r1" remote add origin ssh://example.invalid/x.git
  GIT_SSH_COMMAND='sleep 2 #' sp key "$SD" 1 >/dev/null
  check "split: busy, second waits"     test "$(sp key "$SD" 5)" = refresh-preview
  check "split: busy, first kept"       grep -qF Fetch <(head -n 1 "$SD/out")
  out=$(sp follow "$SD" 1)
  check "split: busy note shown"        grep -qF '(Status waits: Fetch is still running)' <<<"$out"
  check "split: first one finished"     grep -qF '(finished, exit code' <<<"$out"
  check "commandQueue: bad value"        test "$(run config set commandQueue yes >/dev/null 2>&1; echo $?)" = 64
  check "queueDelaySeconds: out of range" test "$(run config set queueDelaySeconds 61 >/dev/null 2>&1; echo $?)" = 64
  run config set queueDelaySeconds 5 >/dev/null 2>&1
  check "queueDelaySeconds: saved"       test "$(jq .settings.queueDelaySeconds "$REPO_MANAGER_HOME/config.json")" = 5
  check "completion: queue keys"         test "$(comp config set queueD)" = queueDelaySeconds
  check "fzfLayout: bad value rejected" test "$(run config set fzfLayout grid >/dev/null 2>&1; echo $?)" = 64
  run config set fzfLayout split >/dev/null 2>&1
  check "fzfLayout: saved"              test "$(jq -r .settings.fzfLayout "$REPO_MANAGER_HOME/config.json")" = split
  check "completion: fzfLayout values"  test "$(comp config set fzfLayout s)" = split
}

part_queue() {
  # --- command queue (settings.commandQueue): the helper queues keys while a command runs; a runner starts them in order
  export REPO_MANAGER_HOME=$S/queueapp
  git init -q "$S/splitsrc/r1"
  git -C "$S/splitsrc/r1" remote add origin ssh://example.invalid/x.git
  run source add sp "$S/splitsrc" >/dev/null 2>&1
  QD=$S/queuedir
  mkdir -p "$QD"
  printf 'Repo Manager\nSources' >"$QD/head"
  echo 1 >"$QD/qdelay"
  out=$(GIT_SSH_COMMAND='sleep 2 #' sp key "$QD" 1)
  check "queue: idle key starts at once"  grep -qF 'refresh-preview+' <<<"$out"
  check "queue: running shown"           grep -qE 'Fetch +running' <<<"$out"
  out=$(sp key "$QD" 5)
  check "queue: busy key is queued"      grep -qE 'Status +undo 1s' <<<"$out"
  check "queue: notice says so"          grep -qF 'Status queued (1 waiting)' <<<"$out"
  sp key "$QD" 8 >/dev/null
  sp key "$QD" 9 >/dev/null
  check "queue: three waiting"           test "$(find "$QD/q" -name "0*" | wc -l)" = 3
  out=$(sp queue "$QD" last)
  check "queue: Backspace drops the last" grep -qF 'Show sources taken off the queue' <<<"$out"
  out=$(sp queue "$QD" first)
  check "queue: Delete drops the first"  grep -qF 'Status taken off the queue' <<<"$out"
  check "queue: List still waits"        grep -qE 'List +(undo|queued)' <<<"$out"
  for _ in $(seq 60); do if [[ ! -e $QD/runner && -e $QD/rc ]]; then break; fi; sleep 0.25; done
  check "queue: next ran after the first" grep -qF 'List  (repo-manager.sh list)' "$QD/out"
  check "queue: runner reported the end" grep -qF 'List finished' "$QD/notice"
  check "queue: runner gone when idle"   test ! -e "$QD/runner"
  GIT_SSH_COMMAND='sleep 2 #' sp key "$QD" 1 >/dev/null
  sp key "$QD" 5 >/dev/null
  sp key "$QD" 6 >/dev/null
  out=$(sp queue "$QD" esc)
  check "queue: Esc clears it, stays"    grep -qF 'Queue cleared: Status, Last commit' <<<"$out"
  sp key "$QD" 7 >/dev/null
  out=$(sp queue "$QD" all)
  check "queue: Ctrl-X clears it"        grep -qF 'Queue cleared: Report' <<<"$out"
  check "queue: nothing left"            test -z "$(find "$QD/q" -name "0*")"
  check "queue: Esc, empty, exits"      test "$(sp queue "$QD" esc)" = abort
  out=$(sp queue "$QD" all)
  check "queue: empty queue is said"     grep -qF 'The queue is empty' <<<"$out"
  check "queue: key hint while empty"   grep -qF 'Queue: Bksp/Del/Esc' <<<"$out"
  rm -f "$QD/qdelay"
  check "queue: off, busy key waits"     test "$(sp key "$QD" 5)" = refresh-preview
  for _ in $(seq 60); do if [[ ! -e $QD/runner ]] && ! pgrep -f "$QD" >/dev/null; then break; fi; sleep 0.25; done
}

part_report() {
  # --- report: columns stay aligned when a repository name is longer than the column
  export REPO_MANAGER_HOME=$S/reportapp
  git init -q "$S/rep/short"
  git init -q "$S/rep/games-others/active-directory-exploitation-for-beginners"
  run source add rep "$S/rep" >/dev/null 2>&1
  run fetch >/dev/null 2>&1
  out=$(run report 2>/dev/null)
  header=$(awk 'NR == 1 { print index($0, "LAST FETCHED") }' <<<"$out")
  cols=$(awk 'NR > 1 { print index($0, " never ") + 1 }' <<<"$out" | sort -u) # where the date column starts on each row
  check "report: one row per repo"      test "$(tail -n +2 <<<"$out" | wc -l)" = 2
  check "report: columns line up"       test "$(wc -l <<<"$cols")" = 1
  check "report: under its header"      test "$cols" = "$header"

  # --- report: only the selected sources (enabled, -s or -p), within their depth
  export REPO_MANAGER_HOME=$S/repselapp
  for n in a b c; do
    git init -q "$S/repsel/$n/r$n"
    run source add "$n" "$S/repsel/$n" >/dev/null 2>&1
  done
  git init -q "$S/repsel/a/x/deep"
  run fetch >/dev/null 2>&1
  run source disable b >/dev/null 2>&1
  reported() { run report --json "$@" 2>/dev/null | jq -r '[.repositories[].name] | sort | join(" ")'; }
  check "report: enabled sources only"  test "$(reported)" = "ra rc x/deep"
  check "report: -s, even disabled"     test "$(reported -s b)" = rb
  check "report: -p"                    test "$(reported -p "$S/repsel/c")" = rc
  check "report: -d"                    test "$(reported -s a -d 1)" = ra
  check "report: table filtered too"    test "$(run report -s b 2>/dev/null | tail -n +2 | wc -l)" = 1
  check "report: unknown source, exit 0" test "$(reported -s nosuch; run report -s nosuch >/dev/null 2>&1; echo $?)" = $'\n0'
  echo '{"version":2,"sources":[]}' >"$REPO_MANAGER_HOME/config.json"
  check "report: no sources, all state" test "$(reported)" = "ra rb rc x/deep"

  # --- source enable/disable take several names, and change nothing if one is unknown
  export REPO_MANAGER_HOME=$S/multiapp
  for n in a b c; do mkdir -p "$S/multi/$n"; run source add "$n" "$S/multi/$n" >/dev/null 2>&1; done
  run source disable a b >/dev/null 2>&1
  check "disable: several names"        test "$(enabled_list)" = "c"
  run source enable a nosuch >/dev/null 2>&1
  check "enable: unknown name fails"    test $? != 0
  check "enable: and changes nothing"   test "$(enabled_list)" = "c"
  run source enable a b >/dev/null 2>&1
  check "enable: several names"         test "$(enabled_list)" = "a b c"

  # --- list, source list and branch lines: each column is as wide as its longest value
  export REPO_MANAGER_HOME=$S/reportapp
  git init -q "$S/rep2/x"
  run source add a-source-name-longer-than-14 "$S/rep2" >/dev/null 2>&1
  out=$(run list 2>/dev/null)
  check "list: columns line up"         test "$(grep -o '^[^/]* /' <<<"$out" | awk '{ print length }' | sort -u | wc -l)" = 1
  check "list: no padding past the longest" grep -q '^a-source-name-longer-than-14 /' <<<"$out"
  out=$(run source list 2>/dev/null)
  check "source list: columns line up"  test "$(awk '{ print index($0, "/") }' <<<"${out//PATH/\/}" | sort -u | wc -l)" = 1
  check "source list: default depth shown" grep -qE '^a-source-name-longer-than-14 +true +[0-9]+ \(default\) ' <<<"$out"
  # jq 1.6 rejects its own keywords as variable names; newer versions accept them
  check "jq: no keyword used as a variable name" test -z "$(grep -nE '(as|--arg|--argjson|--slurpfile|--rawfile) +\$?(def|if|then|else|elif|end|and|or|not|as|reduce|foreach|try|catch|label|import|include|__loc__)\b' "$TOOL")"
  repo longbranch
  behind_branch "$S/longbranch/r" feature/a-branch-name-longer-than-24
  out=$(run status -p "$S/longbranch" 2>/dev/null)
  check "branch lines: messages line up" test "$(grep -o '^    [^ ]* *' <<<"$out" | awk '{ print length }' | sort -u | wc -l)" = 1
  out=$(run status -p "$S/rep" 2>/dev/null)
  check "repo lines: [..] lines up"     test "$(grep '\[' <<<"$out" | awk '{ print index($0, "[") }' | sort -u | wc -l)" = 1
  check "help: at most 80 columns"      test "$(run --help | awk 'length > 80' | wc -l)" = 0
  git -C "$S/rep/short" commit -q --allow-empty -m "a subject"
  out=$(bash "$TOOL" --color always log -p "$S/rep/short" 2>/dev/null)
  check "log: hash is colored"          grep -q $'^    \e\[33m[0-9a-f]* *\e\[0m' <<<"$out"
  out=$(run log -p "$S/rep/short" --json 2>/dev/null)
  check "log: json message stays plain" grep -qE '^[0-9a-f]+ [0-9-]+ .*: a subject$' <<<"$(jq -r '.repos[0].events[0].message' <<<"$out")"
}

part_network() {
  # --- an unreachable host is tried once per run, not once (plus a retry) per repository
  export REPO_MANAGER_HOME=$S/downapp
  printf '#!/bin/sh\necho x >>"%s"\necho "ssh: connect to host down.example port 22: Connection timed out" >&2\nexit 255\n' "$S/down-calls" >"$S/down-ssh"
  chmod +x "$S/down-ssh"
  for n in 1 2 3; do
    git init -q "$S/down/r$n"
    git -C "$S/down/r$n" remote add origin "ssh://git@down.example/r$n.git"
  done
  out=$(GIT_SSH_COMMAND=$S/down-ssh run fetch -p "$S/down" -j 1 2>/dev/null)
  check "unreachable: exit 2"           test $? = 2
  check "unreachable: one attempt"      test "$(sort -u "$S/down-calls" | wc -l)" = 1 -a "$(wc -l <"$S/down-calls")" -le 2
  check "unreachable: first says why"   test "$(grep -c '^    fetch failed: cannot connect to remote' <<<"$out")" = 1
  check "unreachable: others skipped"   test "$(grep -c '^    fetch failed: down.example was unreachable earlier' <<<"$out")" = 2

  # --- at most 8 network calls run against one host at once, whatever --jobs says
  export REPO_MANAGER_HOME=$S/slotapp
  mkdir -p "$S/slot-live"
  printf '#!/bin/sh\n: >"%s/$$"\nls "%s" | wc -l >>"%s"\nsleep 0.5\nrm -f "%s/$$"\necho "git@busy.example: Permission denied (publickey)." >&2\nexit 255\n' \
    "$S/slot-live" "$S/slot-live" "$S/slot-max" "$S/slot-live" >"$S/slot-ssh"
  chmod +x "$S/slot-ssh"
  for n in $(seq 1 20); do
    git init -q "$S/slot/r$n"
    git -C "$S/slot/r$n" remote add origin "git@busy.example:x/r$n.git"
  done
  GIT_SSH_COMMAND=$S/slot-ssh run fetch -p "$S/slot" -j 32 >/dev/null 2>&1
  check "slots: every repo was tried"   test "$(wc -l <"$S/slot-max")" -ge 20
  check "slots: at most 8 per host"     test "$(sort -n "$S/slot-max" | tail -1)" -le 8

  # --- a connection the server drops (busy sshd) is retried once and reported clearly
  export REPO_MANAGER_HOME=$S/busyapp
  printf '#!/bin/sh\necho x >>"%s"\necho "kex_exchange_identification: Connection closed by remote host" >&2\nexit 255\n' "$S/busy-calls" >"$S/busy-ssh"
  chmod +x "$S/busy-ssh"
  git init -q "$S/busy/r"
  git -C "$S/busy/r" remote add origin "git@busy2.example:x/r.git"
  out=$(GIT_SSH_COMMAND=$S/busy-ssh run fetch -p "$S/busy" 2>/dev/null)
  check "busy: retried once"            test "$(wc -l <"$S/busy-calls")" -ge 2
  check "busy: clear message"           grep -q 'remote closed the connection' <<<"$out"

  # --- provider and protocol inside [..] line up too
  git init -q "$S/meta/a"; git -C "$S/meta/a" remote add origin https://github.com/u/a.git
  git init -q "$S/meta/b"; git -C "$S/meta/b" remote add origin git@bitbucket.org:u/b.git
  git init -q "$S/meta/c"
  out=$(run status -p "$S/meta" 2>/dev/null)
  check "repo lines: inner columns line up" test "$(grep '\[' <<<"$out" | awk -F'·' '{ print length($1) "," length($2) }' | sort -u | wc -l)" = 1

  # --- a remote without a URL (git shows its name instead) is listed and lines up like the others
  git init -q "$S/nourl/r"; git -C "$S/nourl/r" config remote.x.fetch '+refs/heads/*:refs/remotes/x/*'
  git init -q "$S/nourl/s"; git -C "$S/nourl/s" remote add origin '/no such/dir.git'
  out=$(run status -p "$S/nourl" --json 2>/dev/null)
  check "remotes: no URL, URL with spaces" test "$(jq -r '[.repos[].remote] | join("|")' <<<"$out")" = 'x|/no such/dir.git'
}

part_selfupdate() {
  # --- self-update: fast-forwards the clone the script runs from (followed through a symlink), then exits
  export REPO_MANAGER_HOME=$S/suapp
  git init -q --bare "$S/su-remote.git"
  git -C "$S/su-remote.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$S/su-remote.git" "$S/su-dev" 2>/dev/null
  git -C "$S/su-dev" checkout -q -b main
  cp "$TOOL" "$S/su-dev/repo-manager.sh"
  echo notes >"$S/su-dev/notes.txt"
  git -C "$S/su-dev" add repo-manager.sh notes.txt
  git -C "$S/su-dev" commit -qm v1
  git -C "$S/su-dev" push -q origin main
  git clone -q "$S/su-remote.git" "$S/su-inst"
  mkdir -p "$S/su-bin"
  ln -s "$S/su-inst/repo-manager.sh" "$S/su-bin/repo-manager"
  su_release() { # version: a new commit on the remote
    sed -i.bak "s/^readonly VERSION=.*/readonly VERSION=\"$1\"/" "$S/su-dev/repo-manager.sh"
    rm -f "$S/su-dev/repo-manager.sh.bak"
    git -C "$S/su-dev" commit -qam "v$1"
    git -C "$S/su-dev" push -q origin main
  }
  su_run() { bash "$S/su-bin/repo-manager" --color never "$@" 2>&1; }
  out=$(su_run self-update)
  check "self-update: up to date"       grep -q 'is up to date' <<<"$out"
  su_release 9.0.0
  out=$(su_run self-update -n)
  check "self-update: dry run, no fetch" test "$(git -C "$S/su-inst" rev-parse origin/main)" != "$(git -C "$S/su-dev" rev-parse HEAD)"
  out=$(su_run self-update)
  check "self-update: exit 0"           test $? = 0
  check "self-update: says so"          grep -q 'updated: .* -> 9.0.0' <<<"$out"
  check "self-update: clone moved"      test "$(git -C "$S/su-inst" rev-parse HEAD)" = "$(git -C "$S/su-dev" rev-parse HEAD)"
  su_release 9.1.0
  echo local >>"$S/su-inst/notes.txt"
  out=$(su_run self-update)
  check "self-update: dirty: exit 1"    test $? = 1
  check "self-update: dirty: says why"  grep -q 'uncommitted change' <<<"$out"
  check "self-update: dirty: not moved" test "$(git -C "$S/su-inst" rev-parse HEAD)" != "$(git -C "$S/su-dev" rev-parse HEAD)"
  git -C "$S/su-inst" checkout -q -- notes.txt
  out=$(bash "$TOOL" self-update 2>&1)
  check "self-update: not a clone"      grep -q 'not part of a git clone' <<<"$out"

  if ! command -v python3 >/dev/null; then return; fi # the rest needs a terminal

  # --- the menu checks for an update when it starts, and exits after one
  out=$(TOOL=$S/su-bin/repo-manager plain_menu 0)
  check "menu update: says so"          grep -q 'updated: 9.0.0 -> 9.1.0' <<<"$out"
  check "menu update: menu not shown"   test "$(items "$out")" = 0
  check "menu update: clone moved"      test "$(git -C "$S/su-inst" rev-parse HEAD)" = "$(git -C "$S/su-dev" rev-parse HEAD)"
  su_release 9.2.0
  REPO_MANAGER_HOME=$S/suapp run config set selfUpdate false >/dev/null 2>&1
  out=$(REPO_MANAGER_HOME=$S/suapp TOOL=$S/su-bin/repo-manager plain_menu 0)
  check "menu update: can be turned off" test "$(git -C "$S/su-inst" rev-parse HEAD)" != "$(git -C "$S/su-dev" rev-parse HEAD)"
  check "menu update: menu shown"       test "$(items "$out")" = 17
  out=$(REPO_MANAGER_HOME=$S/suapp TOOL=$S/su-bin/repo-manager plain_menu u)
  check "menu u: updates even when off" grep -q 'updated: 9.1.0 -> 9.2.0' <<<"$out"
  check "menu u: clone moved"           test "$(git -C "$S/su-inst" rev-parse HEAD)" = "$(git -C "$S/su-dev" rev-parse HEAD)"
  out=$(REPO_MANAGER_HOME=$S/suapp TOOL=$S/su-bin/repo-manager plain_menu u ^ 0)
  check "menu u: up to date, menu stays" grep -q 'is up to date' <<<"$out"
}

part_install_hints() {
  # --- missing tools: the install command fits the distro. $S/distro.sh reads $S/os-release and finds only the tools in $S/bin
  export REPO_MANAGER_HOME=$S/hintapp
  mkdir -p "$S/bin"
  for k in bash cat chmod comm cp cut date dirname env find git grep head jq ls mkdir mktemp mv od ps rm sed sleep sort tail tr uname wc; do
    ln -s "$(command -v "$k")" "$S/bin/$k"
  done
  sed "s|/etc/os-release|$S/os-release|g" "$TOOL" >"$S/distro-tool.sh"
  printf '#!/bin/bash\nPATH=%q exec bash %q "$@"\n' "$S/bin" "$S/distro-tool.sh" >"$S/distro.sh"
  rm "$S/bin/jq"
  hint() { # os-release text -> what the tool says without jq
    printf '%b' "$1" >"$S/os-release"
    bash "$S/distro.sh" --color never list 2>&1 | sed 's/sudo //; 1q'
  }
  m='error: missing required tool(s): jq'
  check "install: debian"            test "$(hint 'ID=debian\n')" = "$m. Install with: apt install jq"
  check "install: fedora"            test "$(hint 'NAME="Fedora Linux"\nID=fedora\n')" = "$m. Install with: dnf install jq"
  check "install: quoted, by ID_LIKE" test "$(hint 'ID_LIKE="opensuse suse"\nID="opensuse-leap"\n')" = "$m. Install with: zypper install jq"
  check "install: derivative"        test "$(hint 'ID=manjaro\nID_LIKE=arch\n')" = "$m. Install with: pacman -S jq"
  check "install: unknown distro"    test "$(hint 'ID=other\n')" = "$m"
  printf '#!/bin/bash\necho jq-1.5\n' >"$S/bin/jq"
  chmod +x "$S/bin/jq"
  check "install: too old"           test "$(hint 'ID=alpine\n')" = 'error: jq >= 1.6 is required (found: jq-1.5). Update with: apk add jq'
  rm "$S/bin/jq"
  ln -s "$(command -v jq)" "$S/bin/jq"

  # --- only the tools a command uses are required
  echo ID=other >"$S/os-release"
  tool() { bash "$S/distro.sh" --color never "$@" 2>&1; }
  mv "$S/bin/git" "$S/bin/git.off"
  for k in report 'source list' 'exclude list' 'config show'; do
    # shellcheck disable=SC2086 # two words
    out=$(tool $k)
    check "tools: $k without git"    test $? = 0
  done
  check "tools: without git, only help is suggested" grep -qxF "Until then you can still run 'distro-tool.sh --help'." <<<"$(tool status)"
  check "tools: status needs git"    grep -qF 'missing required tool(s): git' <<<"$(tool status)"
  check "tools: self-update needs git" grep -qF 'missing required tool(s): git' <<<"$(tool self-update)"
  mv "$S/bin/jq" "$S/bin/jq.off"
  out=$(tool help)
  check "tools: help needs none"     test $? = 0
  out=$(tool version)
  check "tools: version needs none"  test $? = 0
  out=$(tool no-such-command)
  check "tools: unknown command, usage error" test $? = 64
  check "tools: both are named"      grep -qF 'missing required tool(s): git jq' <<<"$(tool list)"
  check "tools: config needs only jq" grep -qxF 'error: missing required tool(s): jq' <<<"$(tool config show)"
  mv "$S/bin/git.off" "$S/bin/git"
  check "tools: without jq, self-update and help are suggested" grep -qxF "Until then you can still run 'distro-tool.sh self-update', then 'distro-tool.sh --help'." <<<"$(tool list)"
  # self-update without jq, in a clone that is 1 commit behind
  git init -q --bare "$S/hint-remote.git"
  git -C "$S/hint-remote.git" symbolic-ref HEAD refs/heads/main
  git init -q "$S/hint-dev"
  git -C "$S/hint-dev" checkout -q -b main
  cp "$S/distro-tool.sh" "$S/hint-dev/distro-tool.sh"
  git -C "$S/hint-dev" add .
  git -C "$S/hint-dev" commit -qm v1
  git -C "$S/hint-dev" push -q "$S/hint-remote.git" main
  git clone -q "$S/hint-remote.git" "$S/hint-inst"
  git -C "$S/hint-dev" commit -q --allow-empty -m v2
  git -C "$S/hint-dev" push -q "$S/hint-remote.git" main
  out=$(PATH=$S/bin bash "$S/hint-inst/distro-tool.sh" --color never self-update 2>&1)
  check "self-update: without jq, exit 0" test $? = 0
  check "self-update: without jq, moved" test "$(ref "$S/hint-inst" main)" = "$(ref "$S/hint-dev" main)"
  check "self-update: without jq, says config is not read" grep -qF 'config.json is not read' <<<"$out"
  mv "$S/bin/jq.off" "$S/bin/jq"

  if ! command -v python3 >/dev/null; then return; fi # the rest needs a terminal
  echo ID=debian >"$S/os-release"
  m='Not installed: fzf timeout. Install with: '
  out=$(TOOL=$S/distro.sh menu ^ x ^ '\n' ^ 0 | sed 's/sudo //')
  check "install: menu names optional tools, once" test "$(grep -cF "${m}apt install fzf coreutils" <<<"$out")" = 1
  check "install: menu within 80 columns" test "$(widest "$out")" -le 80
  # shellcheck disable=SC2016 # expanded by the fake fzf
  printf '#!/bin/bash\nif [[ $1 == --version ]]; then echo "0.38.0 (debian)"; else exit 2; fi\n' >"$S/bin/fzf"
  chmod +x "$S/bin/fzf"
  out=$(TOOL=$S/distro.sh menu ^ x ^ 0)
  check "install: old fzf"           has 'fzf 0.38 is too old, 0.60 is needed' "$out"
  check "fzf question: before the menu"  test "$(tr -d '\r' <<<"$out" | grep -nF 'Press n to go without it' | cut -d: -f1)" -lt "$(tr -d '\r' <<<"$out" | grep -nF '0  Exit' | cut -d: -f1)"
  rm "$S/bin/fzf"
  MENU_OPTS=(-n)
  out=$(TOOL=$S/distro.sh menu ^ n ^ 0)
  MENU_OPTS=()
  check "fzf declined: dry run saves nothing" test "$(cfg useFzf)" = null
  out=$(TOOL=$S/distro.sh menu ^ x ^ 0)
  check "fzf question: another key opens the menu" test "$(items "$out")/$(cfg useFzf)" = 17/null
  out=$(TOOL=$S/distro.sh menu ^ n ^ 0)
  check "fzf declined: saved"        test "$(cfg useFzf)" = false
  check "fzf declined: says so"      has 'Set useFzf = false' "$out"
  check "fzf declined: menu opens"   test "$(items "$out")" = 17
  out=$(TOOL=$S/distro.sh menu ^ 0)
  check "fzf declined: not suggested again" hasnt fzf "$out"
  check "fzf declined: timeout still is" has 'Not installed: timeout. ' "$out"
}

part_usage_hint() {
  # --- a command line that is not understood points to the help, and to self-update for a newer one
  export REPO_MANAGER_HOME=$S/usageapp
  hint="Not in the help? Run 'repo-manager.sh self-update', then 'repo-manager.sh --help' again."
  for k in no-such-command --no-such-option 'config set jobs 99'; do
    # shellcheck disable=SC2086 # several words
    out=$(run $k 2>&1 >/dev/null)
    check "usage: $k, exit 64"         test $? = 64
    check "usage: $k, suggests help and self-update" test "$(tail -n 2 <<<"$out")" = "Try 'repo-manager.sh --help'."$'\n'"$hint"
  done
  out=$(run </dev/null 2>&1 >/dev/null)
  check "usage: no command, no terminal" test "$?/$(tail -n 1 <<<"$out")" = "64/$hint"
  check "usage: nothing after a good command" test -z "$(run list --json -p "$S" 2>&1 >/dev/null | grep -F 'self-update')"
}

# menu parts need a terminal, which python3 provides

part_menu_add() {
  # --- adding a source from the menu
  export REPO_MANAGER_HOME=$S/menuapp
  W=$S/rel/work
  mkdir -p "$W" "$S/rel/other/code" "$S/rel/other/dashdir"
  cd "$W" || exit 1
  out=$(plain_menu 0)
  check "menu: exits cleanly"           test $? = 0
  check "menu: one column"              test "$(items "$out")" = 17
  check "menu: hints at adding a source" has 'No sources yet' "$out"
  out=$(plain_menu a '../other/code\n' '\n' '\n' ^ 0)
  check "menu: add source saves full path" test "$(src code)" = "$S/rel/other/code"
  check "menu: shows the full path"     has "      $S/rel/other/code" "$out"
  check "menu: back after adding"       at_prompt "$out"
  plain_menu a '../other/co\t' '\n' '\x15tabbed\n' '3\n' ^ 0 >/dev/null
  check "menu: Tab completion, own name" test "$(src tabbed)" = "$S/rel/other/code"
  check "menu: depth saved"             test "$(jq '.sources[] | select(.name == "tabbed") | .maxDepth' "$REPO_MANAGER_HOME/config.json")" = 3
  if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then
    mkdir "$W/čast"
    LC_ALL='' LC_CTYPE='' LANG=C.UTF-8 plain_menu a './čast\n' '\n' '\n' ^ 0 >/dev/null
    check "menu: non-ASCII path intact"  test "$(jq -r '.sources[-1].path' "$REPO_MANAGER_HOME/config.json")" = "$W/čast"
  else
    echo "skip  non-ASCII menu path (no C.UTF-8 locale)"
  fi
}

part_menu_add_cancel() {
  # --- the add form: bad input, Esc and dry run save nothing
  export REPO_MANAGER_HOME=$S/menuapp
  W=$S/rel/work
  mkdir -p "$W" "$S/rel/other/code" "$S/rel/other/dashdir"
  cd "$W" || exit 1
  run source add code "$S/rel/other/code" >/dev/null 2>&1
  before=$(cksum <"$REPO_MANAGER_HOME/config.json")
  out=$(plain_menu a './does-not-exist\n' '\x1b' ^ 0)
  check "menu: bad directory is reported" has 'No such directory: ./does-not-exist' "$out"
  check "menu: Esc goes back"           at_prompt "$out"
  out=$(plain_menu a '../other/code\n' '\n' '\x1b' ^ 0)
  check "menu: taken name is reported"  has 'already a source named code' "$out"
  check "menu: Esc after taken name"    at_prompt "$out"
  out=$(plain_menu a '../other/code\n' '\x15bad name\n' '\x1b' ^ 0)
  check "menu: bad name is reported"    has 'Use only letters' "$out"
  check "menu: Esc after bad name"      at_prompt "$out"
  out=$(plain_menu a '../other/code\n' '\x15x\n' '99\n' '\x1b' ^ 0)
  check "menu: bad depth is reported"   has 'number from 0 to 20' "$out"
  out=$(plain_menu a '../oth\x1b' ^ 0)
  check "menu: Esc while typing goes back" at_prompt "$out"
  out=$(plain_menu c ^ 2 '\x1b' ^ 0 ^ 0)
  check "menu: Esc in a settings prompt" at_prompt "$out"
  check "menu: Esc saves nothing"       test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  plain_menu d ^ a '../other/dashdir\n' '\n' '\n' ^ 0 >/dev/null
  check "menu: dry run saves nothing"   test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  plain_menu a '\n' ^ 0 >/dev/null
  check "menu: empty directory cancels" test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
}

part_menu_keys() {
  # --- no key is needed after a command, and its output stays on screen
  export REPO_MANAGER_HOME=$S/menuapp
  git init -q "$S/keysrc/r"
  run source add keys "$S/keysrc" >/dev/null 2>&1
  out=$(plain_menu 5 ^ 0)
  check "keys: exit status 0 without Enter" test $? = 0
  check "keys: command ran"             test "$(heads Status "$out")" = 1
  check "keys: summary is shown"        has ' repos' "$out"
  check "keys: screen is never cleared" hasnt $'\e[2J' "$out"
  check "keys: no Press Enter"          hasnt 'Press Enter' "$out"
  out=$(plain_menu '\n' ^ 0)
  check "keys: Enter shows the full menu" test "$(items "$out")" = 34
  out=$(plain_menu d ^ 0)
  check "keys: d shows dry run on"      has 'Dry run: on' "$out"
  out=$(plain_menu x ^ 0)
  check "keys: unknown key is reported" has 'Unknown key' "$out"
  out=$(plain_menu '\x1b[A' ^ 0)
  check "keys: arrow key is not a letter" hasnt 'Relative paths start at' "$out"
  plain_menu q >/dev/null
  check "keys: q exits"                 test $? = 0
  plain_menu Q >/dev/null
  check "keys: Q exits"                 test $? = 0
  plain_menu '\x04' >/dev/null
  check "keys: Ctrl-D exits"            test $? = 0
  TERM=dumb menu ^ 0 >/dev/null
  check "keys: dumb terminal works"     test $? = 0

  # --- keys pressed while a command runs must not start the next command
  hang_repo
  out=$(GIT_SSH_COMMAND='sleep 1 #' plain_menu 1 2 ^ 0)
  check "keys: fetch ran"               test "$(heads Fetch "$out")" = 1
  check "keys: early key was forgotten" test "$(heads Pull "$out")" = 0
}

part_menu_fzf_fallback() {
  # --- useFzf false prints the menu even where fzf works (a fake fzf that logs its calls and cancels)
  mkdir -p "$S/fakefzf"
  printf '#!/bin/sh\necho "$*" >>"%s/fzf.log"\ncase "$*" in *--filter*) exit 0 ;; esac\nexit 130\n' "$S" >"$S/fakefzf/fzf"
  chmod +x "$S/fakefzf/fzf"
  export REPO_MANAGER_HOME=$S/usefzfapp
  out=$(PATH=$S/fakefzf:$PATH menu ^ 0)
  check "useFzf: fzf used by default"   grep -q -- '--height' "$S/fzf.log"
  check "useFzf: no printed menu"       test "$(items "$out")" = 0
  run config set useFzf false >/dev/null 2>&1
  rm -f "$S/fzf.log"
  out=$(PATH=$S/fakefzf:$PATH menu ^ '\n' ^ 0)
  check "useFzf false: menu printed"    test "$(items "$out")" = 34
  check "useFzf false: fzf not run"     test ! -e "$S/fzf.log"
  check "useFzf: bad value rejected"    test "$(run config set useFzf yes >/dev/null 2>&1; echo $?)" = 64

  # --- keys pressed while a command runs never reach the fzf menu that opens after it
  cat >"$S/fakefzf/fzf" <<EOF
#!/usr/bin/env bash
case "\$*" in *--filter*) exit 0 ;; esac
if [[ ! -e $S/ff.once ]]; then touch "$S/ff.once"; printf '1\n1  Fetch\n'; exit 0; fi
k=; IFS= read -r -s -n 1 -t 1.5 k </dev/tty; echo "got:[\$k]" >>"$S/ff.log"; exit 130
EOF
  hang_repo
  run config set fzfLayout list >/dev/null 2>&1
  out=$(GIT_SSH_COMMAND='sleep 1 #' PATH=$S/fakefzf:$PATH menu '@Fetch' 3)
  check "fzf: early key was forgotten"  test "$(cat "$S/ff.log" 2>/dev/null)" = 'got:[]'
  check "fzf: push did not run"         test "$(heads Push "$out")" = 0

  # --- fzf that passes the check but then fails: fall back instead of stopping
  export REPO_MANAGER_HOME=$S/fzffailapp
  mkdir "$S/fakebin"
  printf '#!/bin/sh\ncase "$*" in *--filter*) exit 1 ;; esac\nexit 3\n' >"$S/fakebin/fzf"
  chmod +x "$S/fakebin/fzf"
  out=$(PATH=$S/fakebin:$PATH menu ^ 0)
  check "fzf fails: exit 0"             test $? = 0
  check "fzf fails: built-in menu"      test "$(items "$out")" = 17
}

part_menu_settings() {
  # --- settings screen (c): every change goes through config set / source / exclude
  export REPO_MANAGER_HOME=$S/setapp
  git init -q "$S/setsrc/one/r1"
  git init -q "$S/setsrc/two/r2"
  run source add one "$S/setsrc/one" >/dev/null 2>&1
  run source add two "$S/setsrc/two" >/dev/null 2>&1
  out=$(plain_menu c ^ 2 '\x15' '8\n' ^ 4 ^ 9 '\x15git.acme.io=gitlab\n' ^ n 'r1\n' ^ 0 ^ 0)
  check "settings: number saved"        test "$(cfgc .settings.jobs)" = 8
  check "settings: bool toggled"        test "$(cfgc .settings.includeNestedRepos)" = true
  check "settings: map saved"           test "$(cfgc .settings.hostProviders)" = '{"git.acme.io":"gitlab"}'
  check "settings: exclusion added"     test "$(cfgc .exclusions)" = '["r1"]'
  check "settings: shows new value"     grep -qE '^ +2  jobs +8' <<<"$(tr -d '\r' <<<"$out")"
  check "settings: back to the menu"    at_prompt "$out"
  out=$(plain_menu c ^ 2 '\x15' '99\n' ^ m '1\n' ^ x '2\n' ^ 0 ^ 0)
  check "settings: bad value reported"  has 'jobs must be 1-64' "$out"
  check "settings: bad value not saved" test "$(cfgc .settings.jobs)" = 8
  check "settings: exclusion removed"   test "$(cfgc .exclusions)" = '[]'
  check "settings: source removed"      test "$(cfgc '[.sources[].name]')" = '["one"]'
  check "settings: menu kept open"      at_prompt "$out"
  before=$(cksum <"$REPO_MANAGER_HOME/config.json")
  out=$(plain_menu d ^ c ^ 4 ^ 8 '\x15\n' ^ 0 ^ 0)
  check "settings: dry run saves nothing" test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  check "settings: dry run says so"     has 'config set includeNestedRepos false' "$out"
  run config set pruneDirs 'a, b  c' >/dev/null 2>&1
  check "config set pruneDirs: list"    test "$(cfgc .settings.pruneDirs)" = '["a","b","c"]'
  run config set pruneDirs '' >/dev/null 2>&1
  check "config set pruneDirs: empty"   test "$(cfgc .settings.pruneDirs)" = '[]'
  check "config set hostProviders: bad" test "$(run config set hostProviders 'nohost' >/dev/null 2>&1; echo $?)" = 64
  run config set hostProviders 'Git.X.io=gitea' >/dev/null 2>&1
  check "config set hostProviders: lowercased host" test "$(cfgc .settings.hostProviders)" = '{"git.x.io":"gitea"}'
  # every menu screen fits in 80 columns, even with long values and paths
  run config set sshOptions "$(printf -- '-o ServerAliveInterval=15 %.0s' 1 2 3 4 5 6)" >/dev/null 2>&1
  run config set pruneDirs "$(printf 'node_modules%s ' 1 2 3 4 5 6 7 8)" >/dev/null 2>&1
  long=$S/setsrc/a-very-long-directory-name-that-goes-on-and-on/and-on-and-on/and-even-further
  mkdir -p "$long"
  run source add long-source-name "$long" >/dev/null 2>&1
  run exclude add "$long/one" >/dev/null 2>&1
  out=$(plain_menu c ^ m '\n' ^ x '\n' ^ e '\n' ^ 0 ^ s '\n' ^ 0)
  check "menu: fits in 80 columns"      test "$(widest "$out")" -le 80
  check "menu: long values are cut"     has 'sshOptions' "$out"
}

part_menu_select() {
  # --- select sources, built-in picker
  pick_sources pickapp
  out=$(plain_menu 0)
  check "select: starts with the enabled ones" status_is 'Sources: 2 of 3 enabled' "$out"
  out=$(plain_menu s '2\n' ^ 8 ^ 0)
  check "select: one source"            status_is 'Sources: b' "$out"
  check "select: it runs on that source" has /pick/b/rb "$out"
  check "select: not on the others"     hasnt /pick/a/ra "$out"
  out=$(plain_menu s '1 3\n' ^ 8 ^ 0)
  check "select: several, even disabled" status_is 'Sources: a, c' "$out"
  check "select: runs on the first"     has /pick/a/ra "$out"
  check "select: runs on the second"    has /pick/c/rc "$out"
  check "select: not on the rest"       hasnt /pick/b/rb "$out"
  out=$(plain_menu s '1,2\n' ^ 0)
  check "select: all enabled means no filter" status_is 'Sources: 2 of 3 enabled' "$out"
  out=$(plain_menu s '2\n' ^ s 'a\n' ^ 0)
  check "select: a resets to enabled"       status_is 'Sources: 2 of 3 enabled' "$out"
  out=$(plain_menu s '2\n' ^ s 'x\n' ^ 0)
  check "select: bad number is reported" has 'no such number' "$out"
  check "select: bad number keeps it"   status_is 'Sources: b' "$out"
  out=$(plain_menu s '2\n' ^ s '\n' ^ 0)
  check "select: empty keeps it"        status_is 'Sources: b' "$out"
  check "select: current one is marked" has '[x]  b' "$out"
  check "select: others are not marked" has '[ ]  a' "$out"
  check "select: nothing is saved"      test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  MENU_OPTS=(-s b)
  out=$(plain_menu 0)
  MENU_OPTS=()
  check "select: -s preselects"         status_is 'Sources: b' "$out"
  mkdir "$S/pick/d"
  out=$(plain_menu s '2\n' ^ a "$S/pick/d\n" '\n' '\n' ^ 0)
  check "select: a new source joins it" status_is 'Sources: b, d' "$out"
}

part_menu_enable() {
  # --- e saves which sources are enabled
  export REPO_MANAGER_HOME=$S/enableapp
  for n in a b c; do
    git init -q "$S/en/$n/r$n"
    run source add "$n" "$S/en/$n" >/dev/null 2>&1
  done
  run source disable c >/dev/null 2>&1
  out=$(plain_menu e '2 3\n' ^ 0)
  check "enable: saved to config"       test "$(enabled_list)" = "b c"
  check "enable: used right away"       status_is 'Sources: 2 of 3 enabled' "$out"
  out=$(plain_menu e '\n' ^ 0)
  check "enable: next start marks them" has '[x]  b' "$out"
  check "enable: and not the others"    has '[ ]  a' "$out"
  check "enable: empty keeps it"        test "$(enabled_list)" = "b c"
  out=$(plain_menu e 'a\n' ^ 0)
  check "enable: a enables all"         test "$(enabled_list)" = "a b c"
  check "enable: all only when every source is" status_is 'Sources: all enabled (3)' "$out"
}

part_menu_rescan() {
  # --- r finds repositories added to or removed from a source after state was written
  export REPO_MANAGER_HOME=$S/scanapp
  git init -q "$S/scan/old"
  git init -q "$S/scan/gone"
  run source add scan "$S/scan" >/dev/null 2>&1
  run fetch >/dev/null 2>&1
  git init -q "$S/scan/new"
  rm -rf "$S/scan/gone"
  out=$(plain_menu 7 ^ d ^ r ^ 0)
  check "rescan: report misses the new repo" hasnt /scan/new "$(tr -d '\r' <<<"$out" | sed -n '/^  Report$/,/state last updated/p')"
  check "rescan: dry run writes nothing" test "$(jq -r '.repositories | keys | join(" ")' "$REPO_MANAGER_HOME/state.json")" = "$S/scan/gone $S/scan/old"
  out=$(plain_menu r ^ 7 ^ 0)
  check "rescan: exit 0"                test $? = 0
  check "rescan: lists the new repo"    has "new: $S/scan/new" "$out"
  check "rescan: lists the removed repo" has "gone: $S/scan/gone" "$out"
  check "rescan: report shows it now"   has scan/new "$(tr -d '\r' <<<"$out" | sed -n '/^  Report$/,/state last updated/p')"
  # shellcheck disable=SC2016  # jq variable, not a shell one
  check "rescan: state has it"          jq --arg p "$S/scan/new" '.repositories | if has($p) then empty else error end' "$REPO_MANAGER_HOME/state.json"
  check "rescan: no lock left"          test ! -e "$REPO_MANAGER_HOME/lock"
  out=$(plain_menu r ^ 0)
  check "rescan: second run finds nothing" has 'No new or removed repositories' "$out"

  # --- every existing menu key still does what it did
  out=$(plain_menu 1 ^ 2 ^ 3 ^ 4 ^ 5 ^ 6 ^ 7 ^ 8 ^ 9 ^ 0)
  for title in Fetch Pull Push Sync Status 'Last commit' Report List 'Show sources'; do
    check "keys: still there: $title"   test "$(heads "$title" "$out")" = 1
  done
}

# fzf parts need a usable fzf too

part_fzf_menu() {
  # --- real fzf, with options like the ones people set globally
  pick_sources fzfapp
  out=$(fzf_menu 5 '@Repo Manager' 0)
  check "fzf: exit 0"                  test $? = 0
  check "fzf: number key runs at once" test "$(heads Status "$out")" = 1
  check "fzf: back in fzf afterwards"  test "$(tr -d '\r' <<<"$out" | grep -c 'Repo Manager')" -ge 2
  check "fzf: no printed menu"         test "$(items "$out")" = 0
  out=$(fzf_menu '\x1b[B' '\r' '@Repo Manager' 0)
  check "fzf: arrow and Enter pick"    test "$(heads Pull "$out")" = 1
  out=$(fzf_menu '\x1b')
  check "fzf: Esc exits"               test $? = 0
  check "fzf: Esc runs nothing"        test "$(heads Fetch "$out")" = 0
  fzf_menu q >/dev/null
  check "fzf: q exits"                 test $? = 0
  out=$(fzf_menu d '@Repo Manager' 0)
  check "fzf: letter keys work"        has 'Dry run: on' "$out"
}

part_fzf_settings() {
  # --- real fzf: the settings screen
  pick_sources fzfapp
  out=$(fzf_menu c '@Settings' 2 '\x15' '9\r' '@Settings' '\x1b' '@Repo Manager' 0)
  check "fzf: settings in fzf"         test "$(jq .settings.jobs "$REPO_MANAGER_HOME/config.json")" = 9
  check "fzf: settings, no printed list" test "$(items "$out")" = 0
  check "fzf: saved setting, shown"    has 'Set jobs = 9' "$out"
  check "fzf: saved setting, no line"  no_line 'Set jobs' "$out"
  check "fzf: message marked as new, then old" test "$(grep -c '● Set jobs = 9' <<<"$out")/$(grep -c 'old: Set jobs = 9' <<<"$out")" = 1/1
  out=$(fzf_menu c '@Settings' 2 '\x15' '99\r' '@Settings' x '@Settings' '\x1b' '@Repo Manager' 0)
  check "fzf: rejected value, shown"   has 'error: jobs must be 1-64' "$out"
  check "fzf: rejected value, no line" no_line 'error: jobs' "$out"
  MENU_OPTS=(--color always)
  out=$(fzf_menu c '@Settings' '\x1b' '@Repo Manager' 0)
  MENU_OPTS=()
  check "fzf: setting names are colored" grep -qE $'\x1b\\[[0-9;]*36[0-9;]*m(\x1b\\[[0-9;]*m)*networkTimeoutSeconds' <<<"$out"
}

part_fzf_select() {
  # --- real fzf: selecting sources
  pick_sources fzfapp
  out=$(fzf_menu s '@Select sources' '\x1b[B' '\t' '\r' '@Repo Manager' 8 '@Repo Manager' 0)
  check "fzf: enabled are preselected" status_is 'Sources: a' "$out"
  check "fzf: runs on the selection"   has /pick/a/ra "$out"
  check "fzf: not on the others"       hasnt /pick/b/rb "$out"
  out=$(fzf_menu s '@Select sources' '\t' '\r' '@Repo Manager' s '@Select sources' '\r' '@Repo Manager' 0)
  check "fzf: current ones preselected" status_is 'Sources: b' "$out"
  check "fzf: selecting saves nothing" test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
}

part_fzf_select_keys() {
  # --- real fzf: Esc and Ctrl-A while selecting sources
  pick_sources fzfapp
  out=$(fzf_menu s '@Select sources' '\x1b' '@Repo Manager' 0)
  check "fzf: Esc keeps the selection" status_is 'Sources: 2 of 3 enabled' "$out"
  out=$(fzf_menu s '@Select sources' '\x01' '\r' '@Repo Manager' 0)
  check "fzf: Ctrl-A toggles all"      status_is 'Sources: c' "$out"
  check "fzf: nothing is saved"        test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
}

part_fzf_split() {
  # --- real fzf: the split layout
  pick_sources fzfapp
  run config set fzfLayout split >/dev/null 2>&1
  out=$(fzf_menu 8 '@finished, exit code' 0)
  check "fzf split: output beside the menu" has '(finished, exit code 0)' "$out"
  check "fzf split: no printed menu"   test "$(items "$out")" = 0
  out=$(fzf_menu '\x1b[B' '\x1b[B' '\r' '@finished, exit code' 0)
  check "fzf split: Enter runs the item" has 'Push  (repo-manager.sh push)' "$out"
  check "fzf split: Enter, no usage"   hasnt 'USAGE' "$out"
  out=$(fzf_menu c '@Settings' l '@Settings' '\x1b' '@Repo Manager' 0)
  check "settings: layout cycles"      test "$(jq -r .settings.fzfLayout "$REPO_MANAGER_HOME/config.json")" = list
  # with no sources, s and e say so above the output, not in lines that pile up over the menu
  export REPO_MANAGER_HOME=$S/nosources # a new config: split is the default layout
  for k in s e; do
    out=$(fzf_menu "$k" '@Repo Manager' 0)
    check "fzf split: $k without sources, shown" has ' No sources yet: press a to add one. ' "$out"
    check "fzf split: $k without sources, no line" no_line 'No sources yet' "$out"
  done
  out=$(fzf_menu s '@● No sources yet' 9 '@finished, exit code' 0)
  check "fzf split: message is old after a command" has 'old: No sources yet' "$out"
}

# --- run them: "test-regressions.sh [PART...]", all by default; the slowest first
PARTS=("$@")
if (( ! $# )); then
  PARTS=(menu_settings fzf_select fzf_select_keys menu_add_cancel menu_select fzf_menu fzf_settings queue menu_add menu_keys network fzf_split menu_rescan
         menu_fzf_fallback split menu_enable selfupdate install_hints usage_hint git report paths completion)
  for p in $(compgen -A function part_); do
    if [[ " ${PARTS[*]} " != *" ${p#part_} "* ]]; then echo "FAIL  $p is not in PARTS"; fails=$((fails + 1)); fi
  done
fi
for p in "${PARTS[@]}"; do
  if ! declare -F "part_$p" >/dev/null; then echo "no such part: $p"; exit 64; fi
done
export TERM=xterm-256color
no_python=0 no_fzf=0 started=()
if ! command -v python3 >/dev/null; then no_python=1; echo "skip  menu checks (no python3)"
elif ! has_fzf; then no_fzf=1; echo "skip  fzf menu checks (no usable fzf)"
fi
max=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2) # not more: the menu checks depend on timing
running=0
BASE=$S
for p in "${PARTS[@]}"; do
  case $p in
    menu_*) if (( no_python )); then continue; fi ;;
    fzf_*) if (( no_python || no_fzf )); then continue; fi ;;
  esac
  if (( running >= max )); then wait -n; running=$((running - 1)); fi
  (
    mkdir "$BASE/$p" && cp -- "$BASE/.gitconfig" "$BASE/$p/" || exit 1
    S=$BASE/$p
    export HOME=$S REPO_MANAGER_HOME=$S/home TMPDIR=$S
    "part_$p"
    echo "$fails" >"$BASE/$p.fails"
  ) </dev/null >"$BASE/$p.log" 2>&1 &
  running=$((running + 1))
  started+=("$p")
done
wait
for p in "${started[@]}"; do
  cat -- "$BASE/$p.log"
  if [[ ! -e $BASE/$p.fails ]]; then echo "FAIL  $p stopped early"; fails=$((fails + 1))
  else fails=$((fails + $(<"$BASE/$p.fails"))); fi
done

echo
if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
