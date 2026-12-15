# repo-manager

Fetch, pull, push and inspect many local git repositories at once, from one Bash script.

It works with any git host (GitHub, GitLab, Bitbucket, Gitea/Forgejo, Codeberg, Azure DevOps, self-hosted), because it only runs plain `git`, normally over SSH. It never clones, calls host APIs or stores credentials.

![repo-manager sync: fast-forwards branches that are behind, pushes those that are ahead, and skips diverged and dirty repos](docs/sync.svg)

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

## Install

```sh
git clone <this repo> && cd repo-manager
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
| `report` | last known state from `state.json`, no git calls |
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

Run it with no command in a terminal. Every key acts immediately, without Enter. The menu opens in `fzf` if it is installed (Esc exits) and comes back after every command; without `fzf`, or with `config set useFzf false`, the same menu is printed instead (both shown below). From the menu you can also add sources, rescan them for new or removed repos, pick which sources to run on for the current session (`s`), choose which sources are enabled (`e`, saved, so it also applies to the next start and to plain commands), and change every setting, source and exclusion in `config.json` (`c`, saved at once; with dry run on it only shows what it would change).

![The interactive menu in fzf: every command on one key, with the current sources and dry-run state in the header](docs/menu-fzf.svg)

With `config set fzfLayout split` (or `l` in the settings), the menu stays on the left and each command's output appears beside it as it runs. Commands run in the background, so moving through the menu never interrupts one; while one runs, another key waits. Esc waits for a running command to finish before it exits.

![The split layout: the menu on the left, the output of a sync on the right](docs/menu-split.svg)

Without `fzf`:

![The same menu printed, grouped into Repositories, Sources and Options](docs/menu.svg)

`c` opens the settings:

![The settings screen: every setting with its current value, plus adding, enabling and removing sources and exclusions](docs/settings.svg)

When the menu starts it checks for a new version of repo-manager by fast-forwarding the git clone it runs from (same rules as for your repos: never with local changes or local commits, at most about 5 s when offline). If it updated, it says so and exits; run it again to use the new version. `config set selfUpdate false` turns the check off, and `-n` skips it. Command-line commands never update themselves; use `repo-manager self-update`, or press `u` in the menu (works even with the check turned off).

## Files

Everything lives in `~/.repo-manager/` (override with `$REPO_MANAGER_HOME`):

- `config.json`: sources, exclusions, settings (`maxDepth`, `jobs`, `networkTimeoutSeconds`, `includeNestedRepos`, `sshOptions`, `selfUpdate`, `useFzf`, `fzfLayout`, `pruneDirs`, `hostProviders`)
- `state.json`: last known state per repo and branch
- `logs/`: the 5 newest run logs
- `lock/`: present while a fetch, pull, push or sync is running

Old v1 config files are migrated automatically; a backup is kept as `config.json.v1.bak`.

## Development

```sh
bash -n repo-manager.sh && shellcheck repo-manager.sh test-regressions.sh
bash test-regressions.sh   # sandboxed; the menu checks need python3
```

See [AGENTS.md](AGENTS.md) for architecture, conventions and the hard rules every change must follow.

## License

[MIT](LICENSE)
