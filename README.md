# lima-sandbox

A Lima VM that sandboxes coding agents (Claude Code, Codex, Antigravity CLI) and cross-compiles Rust for x86_64.
The VM is the safety boundary: agents run inside it with permission prompts off, and only the
directories listed in `sandbox.yaml` are visible: all of `~/dev`, writable, and the agent config.

Ubuntu 24.04 arm64 under vz, 8 CPUs, 16 GiB + 8 GiB swap, 100 GiB sparse disk plus a 150 GiB XFS
disk for build output, Rosetta binfmt on, no containerd.

## Layout

| Path | Purpose |
| --- | --- |
| `sandbox.yaml` | Lima template. Mounts, resources, and provision steps that reference the files below. |
| `provision/system.sh` | Root provisioning: apt packages, git from the git-core PPA, cross gcc, mold, gh, Node, OpenJDK 21 and BLAS/LAPACK, jj, ast-grep, pyright, swap, fish as login shell. |
| `provision/user.sh` | User provisioning: fish and jj config, rustup (nightly default + stable, x86_64 target), cargo config, cargo wrapper link, kache and its daemon, cargo-binstall, cargo-nextest, uv and the uv wrapper link, claude, agy, npm user prefix, codex, humanlayer CLI and its daemon unit, agent config symlinks. |
| `guest/sandbox-sync` | Installed at `/usr/local/bin/sandbox-sync` in the guest. Regenerates agent config from `~/.agents`. |
| `guest/sandbox-cargo`, `guest/sandbox-uv`, `guest/sandbox-gc` | Installed in `/usr/local/bin`, with `~/.local/bin/cargo` and `~/.local/bin/uv` linked to the wrappers. Per-cargo-workspace target dirs and per-uv-workspace venvs, see below. |
| `guest/jj-adopt-worktree` | Installed in `/usr/local/bin`, and linked at `~/.local/bin` on the host by `bin/apply`. Adopts tool-made git worktrees as jj workspaces, see below. |
| `guest/gh`, `guest/gh-token`, `guest/git-credential-sandbox` | Installed in `/usr/local/bin`, with `/usr/bin/gh` linked to the `gh` wrapper. Per-owner GitHub token selection, see below. |
| `bin/apply` | Renders the template and creates or updates the VM. Refuses to run from inside a writable mount, creates the `cargo` disk, and adds the ssh `Include` on the host. |

Provision scripts run on every boot and are idempotent.

## Host files the VM reads

`~/.agents` is mounted read-only at the guest home. The host `~/.claude` and `~/.codex` point into it
via symlinks, so the sandbox sees the same base config as the host.

| Host file | Guest result |
| --- | --- |
| `~/.agents/claude/settings.json` + `settings-sandbox.json` | `~/.claude/settings.json`, deep-merged with jq. Arrays in the overlay replace, not append. |
| `~/.agents/AGENTS.md` + `AGENTS-sandbox.md` | `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`, concatenated. |
| `~/.agents/codex/config-sandbox.toml` | `~/.codex/config.toml`, copied, plus a trust entry for each project it doesn't list. |
| `~/.agents/skills/` | `~/.claude/skills` symlink, and one symlink per skill in `~/.codex/skills/`. |
| `~/.agents/claude/scripts/` | `~/.claude/scripts` symlink, for the jj worktree hooks. |
| `~/.agents/AGENTS.md` + `AGENTS-sandbox.md` | `~/.gemini/AGENTS.md` too, the Antigravity CLI's global rules. agy reads `~/.agents/skills` itself. |
| `~/.agents/antigravity/settings-sandbox.json` | Merged onto `~/.gemini/antigravity-cli/settings.json`, which agy also writes itself. Every `/Users/...` mount is added to `trustedWorkspaces`. The overlay's `toolPermission: always-proceed` and `agentMode: accept-edits` turn prompts off, since `--dangerously-skip-permissions` is a flag, not a setting. |

`sandbox-sync` regenerates these at boot and every 10 minutes from a user timer
(`systemctl --user list-timers sandbox-sync.timer`). To pick up a host edit sooner, run
`sandbox-sync` inside the VM. Each run overwrites the guest files, so an edit made inside the VM
lasts at most 10 minutes; make it on the host instead.

## Agent transcripts

Session transcripts are written through writable mounts to `~/.agent-transcripts/sandbox/` on the
host, so they outlive the VM and can be analysed alongside host sessions. `bin/apply` creates the
host directories.

| Host dir | Guest dir |
| --- | --- |
| `claude-projects` | `~/.claude/projects` |
| `codex-sessions` | `~/.codex/sessions` |
| `codex-archived-sessions` | `~/.codex/archived_sessions` |

These are dedicated directories, not the host's own `~/.claude/projects` or `~/.codex/sessions`, so
the sandbox never sees host sessions. Codex's SQLite state stays on the VM disk; the `.jsonl` rollouts
are the complete record. Transcripts are written inside the sandbox, so treat them as untrusted input.

## Usage

```
bin/apply                 # create, or stop + apply sandbox.yaml + start
limactl shell sandbox     # fish session in the guest
ssh lima-sandbox          # for Zed, T3 Code, or plain ssh
limactl stop sandbox
```

`ssh lima-sandbox` always uses port 60022 (`ssh.localPort` in `sandbox.yaml`). By default Lima
picks a new port on every start, and T3 Code keeps the port it saw when its environment was created,
so it could not reconnect after a restart.

`~/dev` appears at its host path, `/Users/pschulz/dev`, so projects like
`/Users/pschulz/dev/datafusion-sandbox` and their workspaces under `/Users/pschulz/dev/workspaces/`
have the same paths on both sides. Cargo builds go to a per-cargo-workspace dir
under `/mnt/lima-cargo/target`, never to `target/` on the mount.

### Projects

Every repo directly in `~/dev` is a project. To add one, clone or create it there; the guest sees it
at once, with no restart. `sandbox-sync` adds Codex and agy trust entries for it at its next run,
within 10 minutes, or run `sandbox-sync` in the VM to get them sooner.

The share is all or nothing. Every repo in `~/dev` is writable by agents, including any `.env` in
it, and an agent can plant code that runs on the host the next time you use that repo there: git
hooks, a `.envrc`, build scripts. Keep anything an agent should not touch outside `~/dev`.

This repo lives outside `~/dev`, at `~/src/lima-sandbox`, and must stay outside every writable
mount: `bin/apply` runs it on the host, so an agent that could edit it could run code on the host.
`bin/apply` refuses to run from inside a writable mount. Hiding it from inside the guest would not
help, since the guest user has passwordless sudo and could undo that. Before December 2026 projects
were an allow-list of mounts, one per project plus its workspaces dir.

### Workspaces

A project's jj workspaces live at `~/dev/workspaces/<project>/<name>` on the host, whoever creates
them. They are inside the `~/dev` share, so they are visible as soon as they exist.

Workspaces are colocated: each is a jj workspace and a git worktree. `jj workspace add` makes them
so in a colocated repo since jj 0.46, with relative paths, which turns on git's `relativeWorktrees`
extension for the whole repo. Ubuntu 24.04's git 2.43 refuses such a repo outright, so the guest
installs current git from the git-core PPA. Codex resolves a git worktree to its main checkout for trust,
so the project's trust entry covers its workspaces.

T3 Code and Zed create plain git worktrees. `jj-adopt-worktree [PATH]` turns one into a workspace,
keeping the checkout and any edits as the working-copy commit on top of git HEAD.

- It moves the worktree aside, lets jj create the workspace there with empty sparse patterns,
  moves the `.jj` in, and runs `jj sparse reset`, which keeps every file that already differs. The
  worktree is missing for a moment, so adopt before an agent starts working in it. If
  [jj-vcs/jj#9943](https://github.com/jj-vcs/jj/pull/9943) lands, `jj git worktree adopt` replaces it.
- T3 Code: set Settings → Storage → Worktree location to `~/dev/workspaces` on the host and in the
  sandbox. T3 puts worktrees at `<location>/<repo>/<branch>`. The setting needs T3 0.0.46 or a
  nightly from Oct 6, 2026 on; before that, worktrees go to `~/.t3/worktrees` on each machine. In each project, add an action
  (nightly: pick the project in the "Applying settings for" line at the top of Settings, then
  Projects → Actions) with command `jj-adopt-worktree`, "Run automatically on worktree creation"
  and "Wait for it to finish before the agent starts". It runs in the new worktree. Add a second
  action with command `jj-adopt-worktree --park` and "Run in the thread's worktree when the thread
  settles"; see Parking below.
- Other tools: agents adopt a worktree themselves when they find a `.git` file and no `.jj`, per
  `~/.agents/AGENTS.md`.
- Branches: once an agent commits with jj, git HEAD is detached and the tool's branch, such as
  `t3/...`, stays behind. Agents move it onto the change they push and push it under that name, so
  T3 still finds the PR by branch name. T3's Commit, Push, and PR buttons refuse a detached HEAD.
- Parking: T3's worktree cleanup keeps every worktree an agent worked in, because jj either
  detaches git HEAD or leaves the work as uncommitted changes in git's view. `jj-adopt-worktree
  --park [PATH]` removes a workspace instead. It moves the tool's branch forward onto the work (`@`,
  or `@-` when `@` is empty and undescribed), removes the worktree, and forgets the workspace.
  Adopting records the branch in the repo's git config as `branch.<branch>.jj-workspace = <path>`,
  which `git branch -m` carries along. T3 creates every worktree on a temporary `t3/<hash>` branch
  and renames it once a name is generated, usually after adoption, whatever its branch naming
  setting. `jj-adopt-worktree --branch [PATH]` prints the recorded branch, falling back to the one
  git HEAD is on. When a parked T3 thread resumes, T3 recreates
  the worktree from the branch, and the agent adopts it again, with the work in `@-`. Merging a PR
  settles its thread, and a fetch that sees the branch deleted abandons the work and leaves the
  workspace stale; parking then updates it and only removes it, since the work is in trunk. Parking
  refuses when the branch has moved somewhere that is not an ancestor of the work, or when a stale
  workspace had edits jj had not recorded, and leaves the workspace in place. Nothing is pushed. Ignored files in the worktree, such as `.env`, are deleted.
- Removing a worktree leaves its jj workspace behind. `jj-adopt-worktree --gc [REPO]` forgets
  workspaces whose directory is gone but whose parent exists. It runs after each adoption, and at
  boot for every project that is a jj repo.

### First run, once per VM

1. `limactl shell sandbox`
2. `claude` and follow the login flow.
3. `codex login` and follow the device flow.
4. `agy` and sign in. Over ssh it prints a URL; open it on the host and paste the code back.
5. For each repo owner you work under, create a fine-grained GitHub token for that owner,
   limited to the repos agents should push to, with Contents, Issues, and Pull requests read/write.
   Then in the VM: `gh-token add <owner>` and paste it.
6. `humanlayer login` and follow the device flow, then `systemctl --user start humanlayer-daemon`.
   Skip this if you don't use HumanLayer.

These logins and tokens are the only credentials in the VM.

### HumanLayer daemon

The HumanLayer app runs agent sessions in the VM through a daemon. Its sessions see only the
mounted directories, like any other agent here.

- Ignore the app's `npm install -g … daemon launch --launch-token …` command. Its launch token
  expires within a day and is not stored, so a daemon started that way stops for good with the
  shell. The app's sessions run on the daemon from `humanlayer login` instead.
- The `humanlayer-daemon.service` user unit runs `humanlayer daemon launch` on the stored login in
  `~/.humanlayer/riptide/`. It starts at boot only when that login exists. `humanlayer logout`
  removes it; stop the unit too.
- The login is used only when the daemon starts: at boot, after a crash, or after a self-update.
  Each start refreshes and saves it, and a running daemon does not need it again. Logging in again
  is needed only when a start finds the refresh token no longer works, for example after the VM
  has been off for a long time. HumanLayer's WorkOS settings decide how long that is. The daemon
  then logs "Not logged in" and keeps restarting. Run `humanlayer login`, then
  `systemctl --user restart humanlayer-daemon`.
- The daemon updates itself with `npm install -g`, then exits for systemd to restart it. That is
  why `user.sh` points the user's npm prefix at `~/.local`: the system prefix `/usr` is root-only.
- `journalctl --user -u humanlayer-daemon -f` shows its log.

### GitHub tokens

Fine-grained tokens are scoped to one resource owner, so the VM keeps one token per owner in
`~/.config/gh-tokens/<owner>` and picks the right one automatically:

- `git` and `jj git push` ask the `git-credential-sandbox` helper, which reads the owner from the
  repo path in the URL.
- `gh` is a wrapper that sets `GH_TOKEN` from the owner in `-R owner/repo` or, failing that, the
  origin remote of the current directory, then runs the real gh. The gh package is diverted to
  `/usr/bin/gh.real` and `/usr/bin/gh` links to the wrapper, so it wins whatever the PATH order.
  Zed, for one, starts agents with `/usr/bin` at the front of PATH.
- `gh-token list` shows which owners have a token. `gh-token rm <owner>` removes one.

No `gh auth login` is needed or wanted. With no matching token, gh runs unauthenticated.

### Target dirs

Each cargo workspace builds into its own `/mnt/lima-cargo/target/<basename>-<hash of path>`, for
example `ws1-54cbfd3e`. The `cargo` wrapper picks the dir from `cargo locate-project --workspace`
and exports `CARGO_TARGET_DIR`; an existing `CARGO_TARGET_DIR` wins. `SANDBOX_TARGET_SUFFIX=<s>`
appends `-<s>`, for builds that should not share a dir, such as different `RUSTFLAGS`.

A shared target dir is unsafe for several workspaces of one project. Cargo's output paths do not
depend on the checkout path, so one workspace's build overwrites the other's binaries, and an
agent ends up testing someone else's code. That happened to datafusion-sandbox's ws1 and ws2.

The wrapper writes the cargo workspace path to `.workspace` in each dir. `sandbox-gc` runs at boot
and deletes dirs whose cargo workspace is gone, such as removed workspaces; `-n` lists them without
deleting. It keeps a dir when the cargo workspace is under `/Users` and the nearest directory above
it that exists is not on a virtiofs mount, as with an unmounted project. It used to keep a dir
whenever the workspace's parent was missing too, so a cargo or uv workspace nested in a removed
worktree, such as `<worktree>/python`, was never cleaned up. It cleans
up venvs the same way. It only runs at boot, so run `sandbox-gc` by hand after removing
workspaces on a VM that has been up for a while.

`/mnt/lima-cargo` is the `cargo` Lima disk, the build-output disk: target dirs, kache's store,
venvs, and uv's cache. It is sparse, XFS with reflinks, and kept by `limactl delete`. `limactl disk resize cargo --size <N>GiB` grows it while the VM is stopped.

Both disk images are sparse files on the host and shrink only when the guest trims freed blocks.
The root disk is mounted `discard` and also gets Ubuntu's weekly `fstrim.timer`. The cargo disk is
trimmed hourly by `lima-cargo-trim.timer`, a separate unit from `system.sh` because Lima mounts it
without an fstab entry, and once after the boot cleanup. Before that it was never trimmed, and its
image held 63 GiB of the host disk for 34 GiB of data. `du -sh ~/.lima/_disks/cargo` on the host shows its real size.

For rust-analyzer, set `cargo.targetDir = true` in the editor or project config. It then checks
into a `rust-analyzer` subdir and does not wait on the build-dir lock behind agent builds.

### Build cache

[kache](https://github.com/kunobi-ninja/kache) is cargo's `rustc-wrapper`, so per-cargo-workspace
target dirs do not mean rebuilding every dependency. Its keys ignore the checkout path, so a fresh
workspace fills from the other workspaces' outputs. On datafusion-sandbox a fresh workspace's
first `nextest --no-run` takes 39 s instead of 202 s. The store is `/mnt/lima-cargo/kache`, on the
same XFS disk as the target dirs, so restores are reflink clones. It is capped at 60 GiB.

- `user.sh` pins the version and sha256. Bump both together, deliberately.
- `cache_executables = false`: storing each relinked 700–800 MB test binary slowed concurrent edit
  loops more every round, and mold relinks them in about a second.
- The `kache.service` user unit runs the daemon. It seeds new target dirs, runs GC, and removes
  target dirs whose cargo workspace was deleted at least a day ago.
- `KACHE_DISABLED=1` bypasses it for one command. Hardlinked outputs are read-only, so use a
  separate target dir (`SANDBOX_TARGET_SUFFIX=nokache`) for builds without kache.
- `kache stats --last-build`, `kache doctor`, `kache targets`. doctor's "Link layout: EXDEV"
  warning is a false alarm here: it compares against the cargo workspace on the mount, not
  `CARGO_TARGET_DIR`.
- mold's version is not part of the key; set `KACHE_KEY_SALT` in the config when bumping mold.

### Python venvs

Each uv workspace's venv lives at `/mnt/lima-cargo/venv/<basename>-<hash of path>/env`, not in
`.venv` on the mount. The `uv` wrapper picks the dir from `uv workspace dir`, honouring `--project`
and `--directory`, and exports `UV_PROJECT_ENVIRONMENT`; an existing one wins. `uv pip` ignores
that variable, so for `uv pip` the wrapper also sets `VIRTUAL_ENV` unless it is set. Outside a uv
workspace the wrapper runs the real uv in `~/.local/opt/uv` unchanged. `uvx` links straight to it.

A `pyproject.toml` without a `[project]` table, like hail's, which only configures tools, is not a
uv workspace, but `uv run` still treats its dir as one and makes a `.venv` there. In a main
checkout that would replace the host's venv. So when `uv workspace dir` fails, the wrapper keys the
venv on the dir of the nearest `pyproject.toml` instead. `uv venv` honours `UV_PROJECT_ENVIRONMENT`
only when run in that dir; from a subdir it still makes `./.venv`.

- A `.venv` on the mount lands on the host disk. It was a full 1.4 GiB copy per workspace, since
  uv cannot hardlink from its cache on another filesystem.
- A main checkout's `.venv` belongs to the host: macOS uv made it, and the guest must not replace
  it with a Linux one. The wrapper never touches `.venv`, so it does not.
- uv's cache is `/mnt/lima-cargo/uv-cache` with `UV_LINK_MODE=clone`, set in the fish config and
  the HumanLayer unit, so a venv is reflink clones of the cache. A second datafusion-sandbox venv
  takes about 26 MiB.
- There is no `.venv` symlink, so nothing finds the venv by that path. Run tools with `uv run`.
  `uv run pyright` puts the venv's `python3` first on PATH, which is how pyright finds the
  dependencies. Plain `pyright` reports every third-party import as missing.

The wrapper writes the uv workspace path to `.workspace` next to `env`, and `sandbox-gc` removes the
dir once that path is gone.

### JVM

OpenJDK 21, arm64, from Ubuntu's apt archive (`openjdk-21-jdk-headless`), for running hail through
`uv run`. 21 matches hail main. `java` is found through `/usr/bin/java`; nothing sets `JAVA_HOME`.
The JDK rather than the JRE is there for `jcmd`, `jstack`, `jmap` and `jfr`. Mill does not use it:
it downloads its own JDK 21 through Coursier.

hail's linear algebra loads `blas` and `lapack` through JNA, which looks for the unversioned
`libblas.so` and `liblapack.so`. Only the `-dev` packages provide those links, so `system.sh`
installs `libopenblas-dev` and `liblapack-dev`.

- `hl.identity_by_descent` fails: hail ships its native `libhail.so` only for x86_64 Linux, and
  that is the only operation that loads it. `hl.init`, reading tables, and `to_spark` do not.
- hail 0.2.139 warns on any Java other than 11 and runs anyway. Spark 3.5 supports 21 only
  unofficially; its known gap is the Arrow paths (`toPandas` with Arrow, pandas UDFs).
- Don't use an x86_64 JVM under Rosetta to get `libhail.so`: it uses AVX, which gave SIGILL under
  Rosetta on macOS (hail#14000), and x86 JVMs under Rosetta have a history of intermittent crashes.

### hail

hail is a project at `~/dev/hail`, built with Mill from `hail/` inside it, on both the host and the
guest. Mill keeps its daemon, locks and caches in its output dir, with absolute paths to its own
JDK, so the two sides cannot share one. The guest sets `MILL_OUTPUT_DIR=sandbox.out` in the fish
config and the HumanLayer unit. Mill resolves it against the dir it runs in, so each checkout gets
its own `hail/sandbox.out` next to the host's `hail/out`, on the mount. hail's `.gitignore` covers
it through `*.out`, and the host's `mill clean` leaves it alone. Run Mill from `hail/`, where
`build.mill` is: from a subdir it finds no build and puts the output dir there.

- hail's Makefile hardcoded `out/...` before it honoured `MILL_OUTPUT_DIR`. In a checkout based on
  an older commit, `make` targets that copy Mill output fail in the guest; `./mill` works.
- Python finds the JVM side through `python/hail/backend/hail.jar` and `extra_classpath`, which
  `make install-editable` (and so `make pytest`) copies there from Mill's output. `extra_classpath`
  lists absolute paths into the Coursier cache of the OS that built it, so in one checkout, Python
  hail works only on the side that last ran `make install-editable`. The host installs from the
  main checkout, the guest from workspaces. To switch sides in a checkout, delete
  `hail/python/hail/backend/hail.jar`, `hail/python/hail/backend/extra_classpath` and the
  `hail/install-editable` stamp, then rerun `make install-editable`. JVM tests (`./mill hail.test`)
  are not affected.
- The venv comes from the `uv` wrapper (see Python venvs): `uv venv --seed --python 3.12` at the
  checkout root, then `uv run make -C hail install-editable` and `uv run make -C hail pytest`, so
  the Makefile's `python3 -m pip` uses that venv. In a dev checkout hail's `setup.py` relaxes
  pyspark to the major version, so a fresh venv gets the newest pyspark, and `hl.init()` fails
  hail's Spark compatibility check. `uv pip install pyspark==<SPARK_VERSION from hail/Makefile>`
  fixes it.
- Each Mill daemon is a JVM with up to 4 GiB of heap (`hail/.mill-jvm-opts`), one per checkout
  that builds. `MILL_SERVER_TIMEOUT_MILLIS` shortens how long an idle one stays, if memory gets
  tight.

### Linking and memory

Cargo links with mold for both aarch64 and x86_64, through the `cc-mold` and
`x86_64-linux-gnu-cc-mold` wrappers named in `~/.cargo/config.toml`. Selecting the linker there
rather than in rustflags keeps working when `RUSTFLAGS` is set and leaves project rustflags alone.

mold is here for speed. On the datafusion-sandbox test binaries, one link takes about a second with
mold against 20 to 60 seconds with GNU ld, and uses about the same memory, roughly 3 GB. Because the
links finish quickly, they rarely overlap. A `cargo test` rebuild of that crate at default
parallelism took 20 seconds and peaked at 5.5 GB with mold, against 2.5 minutes and 20.6 GB with GNU
ld. Before the VM had swap, that GNU ld peak got ld and rust-analyzer OOM-killed. The 8 GiB swapfile
covers the spikes that remain, so they slow the build down instead of killing processes.

### x86_64 builds

```
cargo build -r --target x86_64-unknown-linux-gnu
```

For a GCE family, take the flags from `python3 python/src/hailtools/gce.py flags <family>` and set
`RUSTFLAGS` plus `SANDBOX_TARGET_SUFFIX=<family>`. Binaries link
against glibc 2.39; if the GCE image is older, add cargo-zigbuild.

Without `RUSTFLAGS`, the project's `-Ctarget-cpu=native` resolves to the arm64 host CPU and rustc
ignores every feature for the x86 target, so you get a baseline x86-64 binary. That is fine for a
smoke test, not for a benchmark build.

The resulting binaries run directly in the VM under Rosetta, as a functional check only. Rosetta
has no AVX-512, and timings under it mean nothing.

## Rebuilding from scratch

`limactl delete sandbox && bin/apply`. This loses agent logins, the GitHub token, and the cargo
registry cache. Target dirs, venvs, and the kache and uv caches survive on the `cargo` disk;
`limactl disk delete cargo` drops them too.
