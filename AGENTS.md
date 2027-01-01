# repo-manager

Bash tool that fetches, pulls, pushes and inspects many local git repositories at once. It is git-platform independent (GitHub, GitLab, Bitbucket, Gitea/Forgejo, Codeberg, Azure DevOps, self-hosted): it only uses plain `git`, normally over SSH. A PowerShell port is planned.

## Layout

- `repo-manager.sh` - the whole tool (single file, v2.15.0). Bump `VERSION` with every change: major for major changes, minor for features, patch for bug fixes.
- `test-regressions.sh` - regression checks; runs only in its own temp dir, with `HOME` redirected. The checks are grouped in `part_*` functions that run in parallel, each with its own `$S`, `HOME` and process, so a part must set up everything it uses; add new parts to `PARTS`. `bash test-regressions.sh PART...` runs only those.
- `AGENTS.md` - this file. `CLAUDE.md` only imports it.
- `README.md` (user docs), `LICENSE` (MIT), `.github/workflows/ci.yml` (runs `bash -n`, shellcheck and the regression suite). Keep the README in sync when commands or options change.
- `docs/*.svg` - README screenshots, and `docs/demo.svg`, an animated recording (frames shown with CSS keyframes): real terminal screens captured in `tmux` (default fzf look, no `FZF_DEFAULT_OPTS` or `PROMPT_COMMAND`) from a demo sandbox with made-up repos, never from real ones. Regenerate them when the output they show changes. `menu-split.svg`, `settings.svg` and `demo.svg` show the default split layout, `menu-fzf.svg` the list layout, `menu.svg` the printed menu.
- Runtime data lives outside the repo in `~/.repo-manager/` (override with `$REPO_MANAGER_HOME`): `config.json`, `state.json`, `logs/`, `lock/`.

## Requirements

bash >= 4.4, git >= 2.23 (`%(worktreepath)`), jq >= 1.6, optional `timeout`/`gtimeout`, optional `fzf` >= 0.60 (menu only; everything must keep working without it). No other dependencies. Do not add any (no Python, no `column`, no `flock`).

## Commands

```
repo-manager.sh [options] <command>
  fetch | pull | push | sync | status | log | list | report
  source add NAME PATH [-d N] | remove | list | enable NAME... | disable NAME...
  exclude add|remove|list PATTERN
  config show | path | set KEY VALUE
  self-update | completion
options: -s SOURCE  -p DIR  -f FILTER  --provider NAME  -d DEPTH  -j JOBS  -n  --fetch  --json  -v  -q  --color WHEN  --no-color
```

With no command in a terminal it opens an interactive single-column menu, which can also add sources, select which sources to run on (`s`: for that session only; nothing is saved, and `-s` preselects) choose which sources are enabled (`e`: saved to `config.json`) and edit every setting, source and exclusion (`c`: `menu_settings`, which saves through `cmd_config`/`cmd_source`/`cmd_exclude` in a subshell, so validation is shared and a rejected value keeps the menu open). Every menu key acts at once, without Enter. After every command the full menu comes back: in `fzf` if usable and `settings.useFzf` is not false (Esc exits, or goes back from Settings), otherwise printed (`false` also keeps fzf out of the `s`/`e` pickers). With `settings.fzfLayout` `split` (the default since 2.11.0; only an explicit `list` turns it off), `menu_split` keeps fzf open with the output in its preview pane: keys 1-9 and Enter go through `transform` to `split_helper` (internal command `-- __split`, run before any setup), which starts the command in the background (output in `$SPLIT_DIR`) and refuses a second one while one runs; the preview follows the output. The menu column is as wide as its longest line plus fzf's frame (`split_frame`, guessed from `FZF_DEFAULT_OPTS`); the preview gets the rest of the terminal (at least a third), recomputed by a `resize` binding. With `settings.commandQueue` (opt-in), keys pressed while a command runs go to a queue (one NUL-separated file per command in `$SPLIT_DIR/q`, written whole with `mv`); `split_runner` (one per menu, claimed with `claim`) starts them in order, each no sooner than `queueDelaySeconds` after it was queued and after the previous one ended, and pushes the header (`split_view`: queue states running / undo / in Ns / queued) and the notice label to fzf through `--listen` (API key in `$SPLIT_DIR/apikey`, port noted on `start`) with bash's `/dev/tcp` (`split_post`). Backspace, Delete and Ctrl-X (and Esc, while anything is queued; otherwise Esc exits as always) take back the last, the first or all; leaving the menu drops the queue. Other keys leave fzf as usual. Keys typed while a command runs are flushed (`menu_flush`) before the next menu reads keys, fzf included.

Path arguments (`source add`, `-p`, `exclude`, the menu) may be relative or start with `~`. They resolve against the current directory and are saved as full paths.

Exit codes: 0 ok, 1 fatal, 2 finished with per-repo errors, 3 lock held, 64 usage, 130/143 interrupted.

## Hard rules (never break these)

1. No cloning, no API calls, no credential storage. Local repos only.
2. Pull is `--ff-only`. Never merge, rebase, reset, stash or force anything.
3. Push only to a branch's existing upstream with an explicit refspec. No `--force`, no tags, no new remote branches.
4. Never touch a worktree that has tracked-file changes or a merge/rebase/cherry-pick/revert/bisect in progress. Untracked files do not count as dirty.
5. Branches not checked out anywhere are fast-forwarded with `git fetch . <upstream>:refs/heads/<b>` (working trees untouched).
6. Network git calls must never prompt or hang: `GIT_TERMINAL_PROMPT=0`, ssh `BatchMode` options appended to `core.sshCommand` (user's `GIT_SSH_COMMAND`/`GIT_SSH` win), wrapped in `timeout`.
7. `--dry-run` makes no network calls and writes nothing (no state, no lock, no log, no log rotation). The only exception is first-run setup: creating the app dir and a default or migrated `config.json`.
8. One writer: mutating commands (`fetch pull push sync`) take the lock dir; only the parent process writes `state.json`.
9. Never introduce a breaking change; stay backwards compatible. Existing commands, options, menu keys, exit codes, output formats (including `--json` fields), config and state files, and default behaviour must keep working as they did. New behaviour must be additive or opt-in. If something truly cannot be done without breaking compatibility, stop and ask first.

## Architecture

- **Parent** (`cmd_repos`): load config -> `resolve_roots` -> `discover_repos` -> launch one background subshell worker per repo, capped at `$JOBS` with `wait -n` -> stream results in sorted order via `flush_ready` -> turn the workers' records into `results.json` with one `jq` (`results_json`) -> merge it into state -> summary -> exit code.
- **Worker** (`process_repo`, globals prefixed `W_`): runs `w_init`, then per command `w_fetch`, `w_snapshot`, `w_pull`, `w_push`, `w_status`, `w_log`, then `w_finalize`. Each worker keeps its events, branches and screen lines in variables and writes `$TMP/<idx>.{rec,out,status}` at the end, `status` last (without it the worker counts as crashed); the parent never parses worker stdout. Workers start no process but `git`: they run once per repo, so every extra one is multiplied.
- **Events** are the single source of truth: `level<TAB>branch<TAB>action<TAB>message`, with levels `info out plan act warn error`. Human output and JSON are both derived from them. Repo status = error > warn > changed > ok.
- **Branch snapshot** comes from one `git for-each-ref` using `\x1f` as the field separator (branch names cannot contain control characters). Ahead/behind is parsed from `%(upstream:track,nobracket)`.
- **Discovery**: `find ... -name .git -print0 -prune` with `-maxdepth depth+1`, prune list from config, then two passes: collect all roots, then drop nested repos, duplicates, linked worktrees (`.git` file whose gitdir matches `/worktrees/<name>`) and exclusions.
- **Report** (`cmd_report`) reads only `state.json` and shows the repos inside the selected roots (`resolve_roots`: enabled sources, `-s` or `-p`), matched by path and depth, not by the saved source name; with no sources configured it shows everything.
- **State** is keyed by absolute repo path; entries for repos that no longer exist are pruned on write.

## Config (`config.json`, version 2)

```json
{ "version": 2,
  "settings": { "maxDepth": 4, "jobs": 16, "networkTimeoutSeconds": 120, "includeNestedRepos": false, "selfUpdate": true, "useFzf": true, "fzfLayout": "split", "commandQueue": false, "queueDelaySeconds": 3,
                "sshOptions": "-o BatchMode=yes -o ConnectTimeout=15 ...", "pruneDirs": ["node_modules"],
                "hostProviders": { "git.example.com": "gitlab" } },
  "sources": [ { "name": "work", "path": "/abs/path", "maxDepth": 2, "enabled": true } ],
  "exclusions": [] }
```

v1 files (`BaseDirs`, `ExceptedRepos`, Bitbucket keys) are migrated automatically; the old file is kept as `config.json.v1.bak`. An invalid or v1 `state.json` is moved aside and recreated. Keep the schema stable: the PowerShell port must read the same files. Relative paths in a hand-edited `config.json` resolve against the current directory, as they always have; the tool itself only saves full paths.

## Conventions and gotchas

- Script runs with `set -Eeuo pipefail` and `inherit_errexit`. Use `if` instead of a trailing `[[ ]] && cmd`, use `x=$((x+1))` instead of a bare `((x++))`, and split `local x; x=$(...)`.
- Command functions never return non-zero for "expected" failures; they set the global `EXIT_CODE`. Only `die`, `usage_err` and `tools_die` exit directly.
- Workers run with `set +e` and `trap - ERR`; they must never abort the other repos. A missing result file is turned into an error entry by `synth_crash`.
- Never use `mkdir` as a lock: uutils coreutils (Ubuntu 26.04) `mkdir` can succeed in two processes at once. Use `claim FILE`, which relies on bash's noclobber (`O_EXCL`). The run lock is the `lock/pid` file claimed this way; the `lock/` dir stays for compatibility.
- Network calls take one of `HOST_SLOTS` (8) per-host slots (files claimed with `claim` in `$TMP/hosts/<host>/`), whatever `--jobs` is: sshd drops connections past its default `MaxStartups` of 10. A dropped connection (`kex_exchange_identification`, `Connection closed by`) is retried once after a random 2-4 s.
- A host that fails with a resolve or connect error (`is_unreachable`) is not retried, and `git_net` marks it in `$TMP/unreachable/` so later repos on that host in the same run are skipped. Only single-remote repos mark without git naming the host (ssh aliases hide the real name).
- `export LC_ALL=C` is set after UI setup so git messages can be pattern-matched in `classify_git_error`. Add new patterns there rather than parsing raw git output elsewhere.
- Reading TSV with `IFS=$'\t' read` collapses empty fields. Make every column non-empty or use `\x1f`.
- In jq, `.enabled // true` turns `false` into `true`. Use `if .enabled == false then ...`.
- Never name a jq variable after a jq keyword (`$def`, `$end`, `$label`...): jq 1.6 rejects it, 1.7 and later accept it.
- Use `in_range VALUE MIN MAX` for numeric validation instead of `A && B || C`.
- `completion` prints a bash completion script (`completion_script`) before any setup: no app dir, config or log. It reads `config.json` itself for source names and exclusions. When adding a command, subcommand, option or `config set` key, add it there too (the suite checks that every option `parse_args` takes is listed).
- Self-update (`self_update`) fast-forwards the clone the script lives in (symlinks followed), only with plain git and the same safety rules as `w_pull`, then exits. Automatic only at menu start (not with `-n`, not when `settings.selfUpdate` is false), never for CLI commands; menu key `u` and the `self-update` command run it on demand. `test-regressions.sh` runs a copy of the script outside any clone so tests never update this checkout.
- Table columns (repo lines, branch lines, `list`, `source list`, `report`, menu) are exactly as wide as their longest value or header; never add fixed widths. `--help` and every menu screen (main menu, Settings, pickers, fzf headers and lines) stay within 80 columns (`MENU_COLS`): long values are cut with `fit`, which counts characters in the user's locale.
- Branch names cannot contain spaces (tests that try this fail in git itself, not in the tool).
- A branch being rebased or bisected has an empty `%(worktreepath)` because HEAD is detached, so `w_find_held` reads `head-name` and `BISECT_START` in every worktree. Do not rely on git refusing the update: git 2.25 moves the ref anyway.
- Convert user paths with `fullpath` (may not exist yet) or `abspath` (must be an existing directory). Never use a bare `cd` on a relative path: with `CDPATH` set it goes elsewhere and prints the directory.
- Menu prompts use `menu_ask`, which runs `read -e` with `USER_LC_ALL`: under `LC_ALL=C`, readline garbles non-ASCII input. It points `INPUTRC` at a session file in `$SPLIT_DIR` that includes the user's own inputrc and binds a lone Esc (emacs mode only) to end the line with `^]`; `menu_ask` then returns non-zero, which every caller treats as "go back". Run anything that can `die` or `usage_err` from the menu in a subshell, or it closes the menu.
- Missing tools: `install_cmd` maps `ID`/`ID_LIKE` from `/etc/os-release` (or macOS) to an install command and prints nothing for an unknown distro. Required tools use it in `require_tools`, which `main` calls with only what the command uses (`self-update` needs just `git`; add new commands to that `case`); optional ones only in `menu_optional_tools` when the menu opens (a missing or old fzf is asked about before the first menu: `n` saves `useFzf` false), so CLI output stays the same. Suggest only, never install.
- Error hints: `usage_err` points to `--help` and, outside the menu, to `self-update` (`update_hint`), because the command may be newer than the installed version. `tools_die` names the commands that still work without the missing tool. Hints go to stderr and never follow a command that worked.
- Run quick menu actions that only print a message (`note`, `err`, `menu_save`) through `menu_say`. With fzf the message is kept in `MENU_MSG` and shown on the next screen: a header line in `menu_fzf`, the label above the output in `menu_split`. New ones are marked `SYM_NEW`; afterwards `MENU_OLD` keeps the last one on screen as `old:` until another replaces it (`NOTICE_SEEN` tells whether the queue wrote a notice meanwhile). Lines printed between two fzf screens pile up above the menu.
- `fzf` inherits the user's `FZF_DEFAULT_OPTS`, which may contain `--multi`, a height or a preview. Set what each call depends on (`--no-multi`, `--height`, `--no-preview`) and leave the look alone. If `fzf` is missing, too old or rejects its options (exit 2), fall back to the printed menu.
- shellcheck: the `disable=SC2016` and `SC2329` directives must stay above the first command to count as file-wide.
- Cleanup: the EXIT trap only acts in the main shell (`BASHPID == MAIN_PID`) and kills the whole process tree of running workers via `kill_tree`.

## Decisions

| Decision | Why |
|---|---|
| `fzfLayout` defaults to `split` (2.11.0), also for configs that never set it | the owner asked for it: an approved exception to rule 9; a saved `list` is kept |
| Missing tools are suggested, never installed | the tool must not change the system or ask for sudo |
| An outdated fzf gets a link to its releases page, not an install command | many distros package one older than 0.60 |
| Commands that work print no hints | scripts, cron mail and `--json` stay clean |

## Testing

No test framework; use a throwaway sandbox with file-based remotes (set `REPO_MANAGER_HOME` to a temp dir):

1. Create bare remotes (`git init --bare -b main`), clone them, advance remotes from a second clone.
2. Cover: behind (checked out and not checked out), ahead (push), diverged, dirty tree, upstream gone, branch checked out in a linked worktree, bisect or rebase in progress on a branch that is behind, repo with no remote, empty repo, detached HEAD, corrupt `.git`, repo inside `node_modules`, excluded repo, nested repo.
3. Run `sync -n`, `sync`, `sync -q` (second run must be a no-op), `--json | jq`, lock held (exit 3), stale lock, `-j 8` over ~60 repos (output order must stay sorted), SIGINT (no leftover tmp dir, lock or child processes), v1 config migration.
4. `bash -n repo-manager.sh && shellcheck repo-manager.sh` must be clean, and `bash test-regressions.sh` must pass.

Menu checks need a terminal, so `test-regressions.sh` uses `python3` to provide one (test only; they are skipped without it). With fzf, a command leads back to fzf, not to the prompt, so those checks wait for `@Repo Manager` instead of `^`. They send each key once the screen has been quiet, because keys sent all at once get lost when readline switches terminal modes, and the menu deliberately forgets keys pressed while a command runs. Where fzf is missing, the suite puts a fake one in `PATH`, so menus open without the question about it. A bogus `FZF_DEFAULT_OPTS` forces the fallback menu even where `fzf` is installed.

Also run the suite with the oldest supported jq and without fzf, by putting another directory first in `PATH` (a jq 1.6 binary), or a `PATH` of symlinks to everything except fzf. jq 1.8 alone hid a bug that broke `source list` on 1.6.

A new check proves something only if it fails on the old script: run the new suite next to the previous `repo-manager.sh` once. Strip escape codes before matching fzf output, because colors split borders from text.

README images: a sandbox with a fake `ssh` that serves bare repos per host, `tmux capture-pane -e` at 80 columns (110x23 for the split layout), then a small script that turns the ANSI screen into SVG. Check that no image contains a real name or path.

Not covered by any test so far: real SSH hosts, macOS, and the install suggestions on real distros other than Fedora (the suite fakes `os-release`).

SSH itself is not covered by the sandbox; a fake hanging `GIT_SSH_COMMAND` (e.g. `sleep 60 #`) verifies the timeout path.

## Roadmap

- [ ] Add the scripts that generate `docs/*.svg` to the repo (they are not in it yet).
- Possible opt-in features (not implemented, ask first): pushing new local branches, creating local branches for remote-only ones, treating untracked files as dirty.