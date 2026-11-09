#!/usr/bin/env bash
# Regression checks. Everything happens in a throwaway temp dir: HOME is redirected too,
# so ~/.repo-manager, ~/.gitconfig and your repositories are never touched.
set -u
TOOL=$(cd -- "$(dirname -- "$0")" && pwd)/repo-manager.sh
S=$(mktemp -d) || exit 1
trap 'rm -rf -- "$S"' EXIT
S=$(cd -- "$S" && pwd -P) || exit 1 # the tool logs physical paths
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE XDG_CONFIG_HOME
export HOME=$S REPO_MANAGER_HOME=$S/home TMPDIR=$S GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global advice.detachedHead false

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
cfg() { jq -r ".settings.$1" "$REPO_MANAGER_HOME/config.json"; }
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

# --- relative paths become full paths everywhere
export REPO_MANAGER_HOME=$S/relapp
W=$S/rel/work
mkdir -p "$W/code/sub" "$S/rel/other/code" "$S/rel/other/dashdir"
src() { jq -r --arg n "$1" '.sources[] | select(.name == $n) | .path' "$REPO_MANAGER_HOME/config.json"; }
excluded() { jq -e --arg p "$1" '.exclusions | index($p) != null' "$REPO_MANAGER_HOME/config.json" >/dev/null; }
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
out=$(cd / && run source list 2>&1)
check "config: relative shown in full" grep -qF "$S/handrepos" <<<"$out"
check "config: ~ path not missing"    test "$(grep -c missing <<<"$out")" = 0
out=$(cd / && run list -s rel 2>/dev/null)
check "config: relative is from its dir" grep -qF "$S/handrepos/r" <<<"$out"
check "config: relative exclusion"    test "$(grep -c hidden <<<"$out")" = 0

cd "$S/rel" || exit 1
check "relative REPO_MANAGER_HOME"    test "$(REPO_MANAGER_HOME=./relhome run config path)" = "$S/rel/relhome/config.json"
mkdir reltmp
TMPDIR=./reltmp run status -p other -d 2 >/dev/null 2>&1
check "relative TMPDIR"               test $? = 0
check "relative TMPDIR: cleaned up"   test -z "$(find reltmp -mindepth 1)"

# --- menu: needs a terminal, which python3 provides here; skipped without it
menu() { # one argument per group of keys, sent at typing speed: keys sent at once get lost when readline switches terminal modes
  local k
  for k in "$@"; do
    printf '%b' "$k"
    sleep 0.3
  done | timeout 30 python3 -I -c 'import pty,sys; sys.exit(pty.spawn(sys.argv[1:]) >> 8)' bash "$TOOL" --color never 2>&1
}
redrawn() { test "$(grep -c 'Repo Manager' <<<"$1")" -ge 2; } # the menu came back after an error instead of exiting
if command -v python3 >/dev/null; then
  export REPO_MANAGER_HOME=$S/menuapp
  cd "$W" || exit 1
  out=$(menu '0\n')
  check "menu: exits cleanly"           test $? = 0
  check "menu: one column"              test "$(grep -cE '^ +[0-9a-z]  ' <<<"$out")" = 12
  check "menu: hints at adding a source" grep -q 'No sources yet' <<<"$out"
  out=$(menu 'a\n' '../other/code\n' '\n' '\n' '\n' '0\n')
  check "menu: add source saves full path" test "$(src code)" = "$S/rel/other/code"
  check "menu: shows the full path"     grep -qF "Full path: $S/rel/other/code" <<<"$out"
  check "menu: back after adding"       redrawn "$out"
  menu 'a\n' '../other/co\t' '\n' '\x15tabbed\n' '3\n' '\n' '0\n' >/dev/null
  check "menu: Tab completion, own name" test "$(src tabbed)" = "$S/rel/other/code"
  check "menu: depth saved"             test "$(jq '.sources[] | select(.name == "tabbed") | .maxDepth' "$REPO_MANAGER_HOME/config.json")" = 3
  before=$(cksum <"$REPO_MANAGER_HOME/config.json")
  out=$(menu 'a\n' './does-not-exist\n' '\n' '0\n')
  check "menu: bad directory is reported" grep -q 'directory does not exist' <<<"$out"
  check "menu: back after bad directory" redrawn "$out"
  out=$(menu 'a\n' '../other/code\n' '\n' '\n' '\n' '0\n')
  check "menu: taken name is reported"  grep -q 'already exists' <<<"$out"
  check "menu: back after taken name"   redrawn "$out"
  out=$(menu 'a\n' '../other/code\n' '\x15bad name\n' '\n' '\n' '0\n')
  check "menu: bad name is reported"    grep -q 'source name may only' <<<"$out"
  check "menu: back after bad name"     redrawn "$out"
  out=$(menu 'x\n' '\n' '0\n')
  check "menu: back after bad choice"   redrawn "$out"
  menu 'd\n' 'a\n' '../other/dashdir\n' '\n' '\n' '\n' '0\n' >/dev/null
  check "menu: dry run saves nothing"   test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  menu 'a\n' '\n' '\n' '0\n' >/dev/null
  check "menu: empty directory cancels" test "$before" = "$(cksum <"$REPO_MANAGER_HOME/config.json")"
  if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then
    mkdir "$W/čast"
    LC_ALL='' LC_CTYPE='' LANG=C.UTF-8 menu 'a\n' './čast\n' '\n' '\n' '\n' '0\n' >/dev/null
    check "menu: non-ASCII path intact"  test "$(jq -r '.sources[-1].path' "$REPO_MANAGER_HOME/config.json")" = "$W/čast"
  else
    echo "skip  non-ASCII menu path (no C.UTF-8 locale)"
  fi
else
  echo "skip  menu checks (no python3)"
fi

echo
if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
