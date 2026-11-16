#!/bin/bash
# System provisioning. Runs as root on every boot; everything here must be idempotent.
set -eux -o pipefail
export DEBIAN_FRONTEND=noninteractive

USER_NAME="{{.User}}"
JJ_VERSION="0.46.0"

# --- apt repositories -------------------------------------------------------
install -d -m 0755 /etc/apt/keyrings

if [ ! -f /etc/apt/sources.list.d/github-cli.list ]; then
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
fi

# Current git from the git-core PPA: noble's 2.43 rejects repos with the relativeWorktrees
# extension (git 2.48), which jj sets when `jj workspace add` makes a colocated workspace.
if [ ! -f /etc/apt/sources.list.d/git-core.list ]; then
  curl -fsSL 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xF911AB184317630C59970973E363C90F8F1B6217' \
    | gpg --batch --yes --dearmor -o /etc/apt/keyrings/git-core-ppa.gpg
  chmod go+r /etc/apt/keyrings/git-core-ppa.gpg
  echo "deb [signed-by=/etc/apt/keyrings/git-core-ppa.gpg] https://ppa.launchpadcontent.net/git-core/ppa/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") main" \
    > /etc/apt/sources.list.d/git-core.list
fi

# Node LTS from NodeSource: needed by T3 Code's remote server, ccstatusline, and npm-installed tools.
if [ ! -f /etc/apt/sources.list.d/nodesource.list ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
fi

# --- packages ---------------------------------------------------------------
# The gh package installs to /usr/bin/gh.real, so /usr/bin/gh can be the per-owner token wrapper.
# Putting the wrapper first on PATH is not enough: Zed starts agents with /usr/bin at the front.
# The diversion must exist before apt installs gh, and it survives gh upgrades.
dpkg-divert --local --rename --divert /usr/bin/gh.real --add /usr/bin/gh

# openjdk-21 is the native arm64 JVM for running hail, and hail loads BLAS and LAPACK through JNA,
# which needs the unversioned .so links from the -dev packages; see "JVM" in the README.
apt-get update
apt-get install -y --no-install-recommends \
  build-essential cmake pkg-config libssl-dev clang lld mold \
  gcc-x86-64-linux-gnu g++-x86-64-linux-gnu \
  git gh curl ca-certificates gnupg unzip \
  fish tmux vim ripgrep fd-find jq \
  python3 python3-venv \
  nodejs \
  openjdk-21-jdk-headless libopenblas-dev liblapack-dev

ln -sfn "$(command -v fdfind)" /usr/local/bin/fd
ln -sfn /usr/local/bin/gh /usr/bin/gh

# Cargo's `linker` setting takes a program, not arguments, so these wrappers select mold.
# Setting the linker this way, rather than in rustflags, survives a RUSTFLAGS override and
# leaves each project's own rustflags alone. The cross gcc looks for a target-prefixed
# ld.mold under -fuse-ld=mold, so it gets mold's `ld` directory with -B instead.
printf '#!/bin/sh\nexec cc -fuse-ld=mold "$@"\n' > /usr/local/bin/cc-mold
printf '#!/bin/sh\nexec x86_64-linux-gnu-gcc -B/usr/libexec/mold "$@"\n' > /usr/local/bin/x86_64-linux-gnu-cc-mold
chmod 755 /usr/local/bin/cc-mold /usr/local/bin/x86_64-linux-gnu-cc-mold

# --- swap ---------------------------------------------------------------------
# Parallel links of large test binaries can briefly exceed guest memory. Swap turns that into
# a slowdown instead of the OOM killer taking out ld or rust-analyzer.
if [ ! -f /swapfile ]; then
  fallocate -l 8G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
fi
swapon --show=NAME --noheadings | grep -qx /swapfile || swapon /swapfile

# --- x86-64 runtime for Rosetta ---------------------------------------------
# Rosetta runs x86-64 ELF binaries, but they need an x86-64 dynamic loader at /lib64 and
# glibc/libstdc++ in the x86-64 multiarch dir. The cross gcc packages ship these under
# /usr/x86_64-linux-gnu/lib; ldconfig misclassifies them as AArch64, so symlink them instead.
# /lib/x86_64-linux-gnu already exists (binutils-x86-64-linux-gnu puts ldscripts there).
# /lib64 must be a symlink into /usr, as on amd64 Ubuntu: a real /lib64 directory makes the
# systemd and udev packages refuse to upgrade because the system is no longer merged-/usr.
install -d /usr/lib64 /lib/x86_64-linux-gnu
if [ -d /lib64 ] && [ ! -L /lib64 ]; then
  rm -rf /lib64
fi
ln -sfn usr/lib64 /lib64
ln -sfn /usr/x86_64-linux-gnu/lib/ld-linux-x86-64.so.2 /usr/lib64/ld-linux-x86-64.so.2
for f in /usr/x86_64-linux-gnu/lib/*.so*; do
  ln -sfn "$f" "/lib/x86_64-linux-gnu/$(basename "$f")"
done

# --- jj -----------------------------------------------------------------------
if ! command -v jj >/dev/null || [ "$(jj --version | awk '{print $2}')" != "$JJ_VERSION" ]; then
  tmp=$(mktemp -d)
  curl -fsSL "https://github.com/jj-vcs/jj/releases/download/v${JJ_VERSION}/jj-v${JJ_VERSION}-aarch64-unknown-linux-musl.tar.gz" \
    | tar -xz -C "$tmp"
  install -m 0755 "$tmp/jj" /usr/local/bin/jj
  rm -rf "$tmp"
fi

# --- ast-grep -----------------------------------------------------------------
# Pinned with a checksum: a reboot should not pull in a new release. Bump both together.
# Only ast-grep is installed: the zip's `sg` alias would shadow /usr/bin/sg (newgrp), or not,
# depending on PATH order.
AST_GREP_VERSION="0.51.0"
AST_GREP_SHA256="73af0ebe5958acee012754a5b2826a186580ef83333092408a7a01096fc30b8b"
if [ "$(/usr/local/bin/ast-grep --version 2>/dev/null | awk '{print $2}')" != "$AST_GREP_VERSION" ]; then
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/ast-grep.zip" \
    "https://github.com/ast-grep/ast-grep/releases/download/${AST_GREP_VERSION}/app-aarch64-unknown-linux-gnu.zip"
  echo "$AST_GREP_SHA256  $tmp/ast-grep.zip" | sha256sum -c -
  unzip -q "$tmp/ast-grep.zip" ast-grep -d "$tmp"
  install -m 0755 "$tmp/ast-grep" /usr/local/bin/ast-grep
  rm -rf "$tmp"
fi

# --- global npm tools ---------------------------------------------------------
# pyright for agents' `uv run pyright`, which puts the project venv's python3 first on PATH.
# Codex installs per user (see user.sh) because T3 Code updates it in place as the user; drop the
# root-owned copy that older VMs have.
command -v pyright-langserver >/dev/null || npm install -g pyright
if [ -e /usr/lib/node_modules/@openai/codex ]; then npm uninstall -g @openai/codex; fi

# --- login shell --------------------------------------------------------------
if [ "$(getent passwd "$USER_NAME" | cut -d: -f7)" != "/usr/bin/fish" ]; then
  chsh -s /usr/bin/fish "$USER_NAME"
fi

# --- build-output disk --------------------------------------------------------
# Lima mounts the `cargo` additional disk here before provisioning runs. Fail loudly without it:
# the cargo and uv wrappers refuse to run rather than fall back to the mount.
mountpoint -q /mnt/lima-cargo || { echo "system.sh: /mnt/lima-cargo is not mounted" >&2; exit 1; }
install -d -o "$USER_NAME" -g "$(id -gn "$USER_NAME")" \
  /mnt/lima-cargo/target /mnt/lima-cargo/kache /mnt/lima-cargo/venv /mnt/lima-cargo/uv-cache
# Renamed to sandbox-gc when it started cleaning up venvs too.
rm -f /usr/local/bin/sandbox-gc-targets

# The disk images are sparse files on the host, and they only shrink when the guest trims freed
# blocks. Ubuntu's fstrim.service trims only what /etc/fstab lists, and Lima mounts this disk
# without an fstab entry, so it was never trimmed: its image stood at 63 GiB on the host while
# holding 34 GiB. This unit trims it hourly, since target dirs and kache entries churn through GiBs.
# Hourly trims keep up without mounting it `discard`, which slows down deleting a target dir.
# user.sh also trims once after its boot cleanup. The condition matters: with the disk unmounted,
# fstrim on this path would trim the root disk instead.
#
# The root disk stays on Ubuntu's weekly fstrim.timer. An earlier version made that timer hourly to
# cover this disk, which trimmed root hourly as well. During that time T3's database on root lost
# 82 pages to zeros. Trimming was never proven to be the cause, but root gains nothing from it.
rm -f /etc/systemd/system/fstrim.service.d/lima-cargo.conf /etc/systemd/system/fstrim.timer.d/hourly.conf
rmdir --ignore-fail-on-non-empty /etc/systemd/system/fstrim.service.d /etc/systemd/system/fstrim.timer.d 2>/dev/null || true
cat > /etc/systemd/system/lima-cargo-trim.service <<'EOF'
# Generated by lima-sandbox provisioning; edits are overwritten on boot.
[Unit]
Description=Discard unused blocks on the cargo disk
ConditionPathIsMountPoint=/mnt/lima-cargo

[Service]
Type=oneshot
ExecStart=/sbin/fstrim --verbose /mnt/lima-cargo
EOF
cat > /etc/systemd/system/lima-cargo-trim.timer <<'EOF'
# Generated by lima-sandbox provisioning; edits are overwritten on boot.
[Unit]
Description=Discard unused blocks on the cargo disk hourly

[Timer]
OnCalendar=hourly
AccuracySec=1min
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl restart fstrim.timer
systemctl enable --now lima-cargo-trim.timer
