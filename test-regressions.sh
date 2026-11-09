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

echo
if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
