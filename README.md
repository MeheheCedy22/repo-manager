# repo-manager

Fetch, pull, push and inspect many local git repositories at once, from one Bash script.

It works with any git host (GitHub, GitLab, Bitbucket, Gitea/Forgejo, Codeberg, Azure DevOps, self-hosted), because it only runs plain `git`, normally over SSH. It never clones, calls host APIs or stores credentials.

![repo-manager in the split fzf layout: the cursor moves to Sync, its output streams in beside the menu, then Status runs](docs/demo.svg)

## Highlights

- **Safe by design.** Fast-forward only, never forces, never touches a dirty working tree or one in the middle of a merge, rebase or bisect. See [Safety](#safety).
- **Every branch, not just the checked-out one.** Branches that are behind are fast-forwarded without touching your working tree; branches that are ahead are pushed to their upstream.
- **Fast.** 16 repositories at a time, at most 8 connections per host so servers do not drop them, and a host that is down costs one timeout per run, not one per repository.
- **An interactive menu.** One key per command, in `fzf` or printed. By default `fzf` keeps the menu on the left and streams each command's output beside it. Every setting, source and exclusion can be changed from the menu.
- **Scriptable.** `--json` output, meaningful exit codes, `--dry-run`, and tab completion for commands, options and your source names.
- **One Bash file.** Needs only bash, git and jq; `fzf` is optional. It keeps itself up to date from its own git clone.

## Safety

- Pull is fast-forward only. Diverged branches are reported, never merged, rebased, reset or stashed.
- Repos with uncommitted changes to tracked files, or with a merge, rebase, cherry-pick, revert or bisect in progress, are skipped and reported. Untracked files do not block a pull.
- Branches that are not checked out are fast-forwarded without touching any working tree.
- Push only sends a branch to its existing upstream. It never forces, pushes tags or creates remote branches.
- Network calls never prompt (ssh `BatchMode`, `GIT_TERMINAL_PROMPT=0`) and are wrapped in a timeout. Repositories run in parallel (16 jobs by default, `-j` or `config set jobs` to change), with at most 8 network calls to the same host at once so the server does not drop connections. A host that cannot be reached is tried once per run; the other repos on it are skipped with an error instead of each waiting for their own timeout.
- `-n` / `--dry-run` makes no network calls and changes nothing.
- A lock stops two runs from overlapping.

## Requirements

- bash >= 4.4 (on macOS: `brew install bash`)
- git >= 2.23
- jq >= 1.6
- optional: `timeout` (or `gtimeout`) and `fzf` >= 0.60 for the menu

If a tool is missing or too old, repo-manager suggests the install command for your system (Debian/Ubuntu, Fedora/RHEL, Arch, openSUSE, Alpine, Void, NixOS and their derivatives, or macOS) and names what still works meanwhile. It never installs anything itself:

```
error: missing required tool(s): jq. Install with: sudo apt install jq
Until then you can still run 'repo-manager self-update', then 'repo-manager --help'.
```

- Each command only asks for what it uses. `report`, `source`, `exclude` and `config` work without `git`. `self-update` works without `jq`, using the default network settings instead of `config.json`.
- Optional tools are only mentioned when the menu starts. If `fzf` is missing or too old, you are asked first: `n` keeps the printed menu for good (it sets `useFzf` to `false`), any other key just opens the menu.

## Install

```sh
git clone https://github.com/MeheheCedy22/repo-manager.git && cd repo-manager
ln -s "$PWD/repo-manager.sh" ~/.local/bin/repo-manager   # or anywhere on your PATH
```

## Quick start

```sh
repo-manager source add personal ~/code -d 3   # scan ~/code up to 3 levels deep
repo-manager status                             # local state, no network
repo-manager sync -n                            # see what sync would do
repo-manager sync -j 8                          # fetch + pull + push, 8 repos in parallel
repo-manager                                    # interactive menu
```

A sync fast-forwards what is behind, pushes what is ahead, and explains everything it skips:

![repo-manager sync: fast-forwards branches that are behind, pushes those that are ahead, and skips diverged and dirty repos](docs/sync.svg)

## Commands

| Command | What it does |
|---|---|
| `fetch` | `git fetch --all --prune`; reports branches that have updates |
| `pull` | fast-forwards branches that are behind (offline unless `--fetch`) |
| `push` | pushes branches that are ahead of their upstream |
| `sync` | fetch + pull + push in one pass |
| `status` | uncommitted changes and ahead/behind/diverged/gone per branch, no network |
| `log` | last commit per repository |
| `list` | discovered repositories |
| `report` | last known state of the selected repos from `state.json`, no git calls |
| `source add NAME PATH [-d N]` / `remove` / `list` / `enable NAME...` / `disable NAME...` | directories to scan; disabled ones are skipped unless picked with `-s` |
| `exclude add` / `remove` / `list PATTERN` | skip repos by path, folder name or glob |
| `config show` / `path` / `set KEY VALUE` | settings; lists such as `pruneDirs` and `hostProviders` (`HOST=PROVIDER`) are separated by spaces |
| `self-update` | fast-forward the git clone the script runs from (see below) |
| `completion` | print a bash completion script (see below) |

Common options: `-s SOURCE`, `-p DIR`, `-f FILTER`, `--provider NAME`, `-d DEPTH`, `-j JOBS`, `-n`, `--json`, `-v`, `-q`, `--color WHEN`. Run `repo-manager.sh --help` for the full list.

Exit codes: `0` ok, `1` fatal, `2` finished with per-repo errors, `3` another run holds the lock, `64` usage error, `130`/`143` interrupted.

## Tab completion

Bash completion for commands, subcommands, options, your source names (`-s`, `source remove/enable/disable`), saved exclusions (`exclude remove`), `config set` keys and their `true`/`false` values, and directories. Add one line to `~/.bashrc`:

```sh
eval "$(repo-manager completion)"
```

It covers both `repo-manager` and `repo-manager.sh`, and it always matches the installed version, including after a self-update. Pressing Tab only reads `config.json`, so it never changes anything.

## Interactive menu

Run it with no command in a terminal. Every key acts immediately, without Enter. The menu comes in three looks, all with the same keys:

- **fzf split** (default when `fzf` >= 0.60 is installed): the menu stays on the left and each command's output streams in beside it, as in the demo above.
- **fzf list** (`config set fzfLayout list`): the menu opens in `fzf`, comes back after every command, and Esc exits.
- **printed** (no `fzf`, or `config set useFzf false`): the menu is printed after every command.

### Split layout

![The split layout: the menu on the left, the output of a sync on the right](docs/menu-split.svg)

Each command's output appears beside the menu as it runs. Commands run in the background, so moving through the menu never interrupts one; while one runs, another key waits. The menu column is just wide enough for its text and the output takes the rest of the terminal, also after the window is resized. Esc waits for a running command to finish before it exits.

**Command queue** (opt-in, split layout only: `config set commandQueue true`, or `k` in the settings). Keys pressed while a command runs are queued instead of refused. The queue is shown under the menu's header, and the top of the output pane says what just happened (queued, taken back, started, finished), in color:

- a new entry can be taken back for `queueDelaySeconds` (default 3, `w` in the settings), shown as `undo 3s`;
- when the running command ends, the next one starts after the same delay, counting down `in 3s`, so you can read the output or take it back;
- **Backspace** takes back the last queued command, **Delete** the next one, **Esc** or **Ctrl-X** clears the queue;
- Esc with nothing queued leaves the menu as always, after the running command ends.

Commands keep the options (sources, dry run, ...) they were queued with. The live countdown uses fzf's `--listen` and bash's `/dev/tcp`; where bash lacks `/dev/tcp`, the queue still runs, but the view only changes when you press a key.

### Other layouts

The list layout (`config set fzfLayout list`, or `l` in the settings):

![The list layout: every command on one key, with the current sources and dry-run state in the header](docs/menu-fzf.svg)

Without `fzf`:

![The same menu printed, grouped into Repositories, Sources and Options](docs/menu.svg)

### Sources and settings

From the menu you can also add sources (a short form: directory with Tab completion, name, search depth; Esc goes back at any step), rescan them for new or removed repos, pick which sources to run on for the current session (`s`), choose which sources are enabled (`e`, saved, so it also applies to the next start and to plain commands), and change every setting, source and exclusion in `config.json` (`c`, saved at once; with dry run on it only shows what it would change).

`c` opens the settings:

![The settings screen after changing jobs: a message in the header, every setting with its current value, and keys for adding, enabling and removing sources and exclusions](docs/settings.svg)

In `fzf`, short messages such as `Set jobs = 8`, or why a value was rejected, appear in the menu itself: in the header, or above the output in the split layout. The latest one is marked with `●`. Once you do something else it stays there, dimmed and marked `old:`, until a new message replaces it.

### Updates

When the menu starts it checks for a new version of repo-manager by fast-forwarding the git clone it runs from (same rules as for your repos: never with local changes or local commits, at most about 5 s when offline). If it updated, it says so and exits; run it again to use the new version. `config set selfUpdate false` turns the check off, and `-n` skips it. Command-line commands never update themselves; use `repo-manager self-update` (usage errors suggest it, in case the command or option is newer than your version), or press `u` in the menu (works even with the check turned off).

## Files

Everything lives in `~/.repo-manager/` (override with `$REPO_MANAGER_HOME`):

- `config.json`: sources, exclusions, settings (`maxDepth`, `jobs`, `networkTimeoutSeconds`, `includeNestedRepos`, `sshOptions`, `selfUpdate`, `useFzf`, `fzfLayout`, `commandQueue`, `queueDelaySeconds`, `pruneDirs`, `hostProviders`)
- `state.json`: last known state per repo and branch
- `logs/`: the 5 newest run logs
- `lock/`: present while a fetch, pull, push or sync is running

Old v1 config files are migrated automatically; a backup is kept as `config.json.v1.bak`.

## Development

```sh
bash -n repo-manager.sh && shellcheck repo-manager.sh test-regressions.sh
bash test-regressions.sh   # sandboxed; the menu checks need python3 (add part names, e.g. "git report", to run only those)
```

See [AGENTS.md](AGENTS.md) for architecture, conventions and the hard rules every change must follow.

## License

[MIT](LICENSE)
