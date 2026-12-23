#!/usr/bin/env bash
#
# ctf-toolkit-setup.sh
# Installs a broad CTF toolset on Ubuntu (apt + pip + gem + GitHub releases).
# Architecture-aware: works on x86_64 and ARM64 (e.g. Apple-silicon VMs).
# Works as a normal sudo user OR as root (e.g. inside a rootless container).
#
# Categories: web · pwn · crypto · passwd · forensics · net · custom
# Run with no arguments for an interactive category menu (falls back to a full
# install when there's no terminal, e.g. in CI).
#
# Usage:
#   chmod +x ctf-toolkit-setup.sh
#   ./ctf-toolkit-setup.sh                    # interactive menu (or full install if no TTY)
#   ./ctf-toolkit-setup.sh --all              # install everything, skip the menu
#   ./ctf-toolkit-setup.sh --only web,crypto  # install just these categories
#   ./ctf-toolkit-setup.sh --menu             # force the menu even over SSH scripts
#   ./ctf-toolkit-setup.sh --update           # refresh git/pipx/gem tools, then verify
#   ./ctf-toolkit-setup.sh --verify-only      # run the ✓/✗ table only, install nothing
#   ./ctf-toolkit-setup.sh --with-ghidra      # also download + unpack Ghidra
#   ./ctf-toolkit-setup.sh --no-heavy         # skip slow giants (sagemath, angr)
#   ./ctf-toolkit-setup.sh --no-extras        # apt + pip core only (no gem/git/Go tools)
#
# Env:
#   GITHUB_TOKEN   if set, used to authenticate GitHub API calls (avoids rate limits)
#   MAXJOBS        parallel job cap for prefetch clones (default: nproc, max 8)
#
# Exit code is non-zero if any tool needs manual attention.

set -uo pipefail

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

# One session scratch dir, random name, mode 700, created in THIS shell. Every
# temp dir, download and the failure file live under it. This fixes two things:
#   - mktempd used to append to a TMPDIRS array inside a $(...) subshell, so the
#     parent never learned the paths and they leaked; dirs are now made under a
#     root the parent already holds, so nothing needs registering back.
#   - the old fixed /tmp names (logs, <name>.deb) could be pre-created by another
#     user as symlinks to redirect our writes. A random 700 dir closes that.
SESSION_TMP=$(mktemp -d "${TMPDIR:-/tmp}/ctf-setup.XXXXXX")
chmod 700 "$SESSION_TMP"
FAILFILE="$SESSION_TMP/failures"

# Logs persist for debugging, so they go in a user-owned state dir (mode 700),
# not world-writable /tmp.
LOGDIR="${XDG_STATE_HOME:-$HOME/.local/state}/ctf-toolkit-setup"
mkdir -p "$LOGDIR" && chmod 700 "$LOGDIR" 2>/dev/null
APT_LOG="$LOGDIR/apt_install.log"
PIP_LOG="$LOGDIR/pip_install.log"

log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[-]${NC} $1"; }
# Failures are recorded to a file (not a bash array) so they survive being
# appended from background subshells during the parallel prefetch stage.
record_fail() { printf '%s\n' "$1" >> "$FAILFILE"; }

# Remove the session scratch dir on exit. On an interrupt, clean up and exit for
# real: a bare `trap cleanup INT` runs the handler and then RESUMES the script,
# so Ctrl-C would not actually stop the install.
cleanup() { rm -rf "$SESSION_TMP" 2>/dev/null; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
mktempd() { mktemp -d "$SESSION_TMP/d.XXXXXX"; }

# ---------------------------------------------------------------------------
# Category catalog
# ---------------------------------------------------------------------------
ALL_CATS=(web pwn crypto passwd forensics net pentest custom)
declare -A CAT_LABEL=(
    [web]="Web / recon"
    [pwn]="Pwn / reverse engineering"
    [crypto]="Cryptography"
    [passwd]="Password cracking"
    [forensics]="Forensics / steganography"
    [net]="Networking / packet analysis"
    [pentest]="Pentest / AD / recon (netexec, bloodhound, subfinder, responder, …)"
    [custom]="Custom tools (CMDR, Qsafe, hashcracker, BackupHandler)"
)

# ---------------------------------------------------------------------------
# Argument parsing (order-independent)
# ---------------------------------------------------------------------------
WITH_GHIDRA=false
NO_HEAVY=false
NO_EXTRAS=false
DO_MENU=auto          # auto | force | off
FORCE_ALL=false
ONLY_CATS=""
UPDATE_MODE=false
VERIFY_ONLY=false

usage() {
    cat <<EOF
Usage: $0 [options]

Selection:
  --all             install every category (skip the menu)
  --only <list>     comma-separated categories: ${ALL_CATS[*]}
  --menu            force the interactive menu (even without a login TTY)
  --no-menu         never show the menu; default to a full install

Modes:
  --update          refresh git/pipx/gem-installed tools, then verify
  --verify-only     print the ✓/✗ availability table only; install nothing

Scope:
  --with-ghidra     also download + unpack Ghidra
  --no-heavy        skip sagemath and angr (big/slow)
  --no-extras       apt + pip core only (skip Go/gem/git tools)
  -h, --help        show this help

Categories: ${ALL_CATS[*]}
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-ghidra) WITH_GHIDRA=true ;;
        --no-heavy)    NO_HEAVY=true ;;
        --no-extras)   NO_EXTRAS=true ;;
        --menu)        DO_MENU=force ;;
        --no-menu)     DO_MENU=off ;;
        --all)         FORCE_ALL=true ;;
        --update)      UPDATE_MODE=true ;;
        --verify-only) VERIFY_ONLY=true ;;
        --only)        shift; ONLY_CATS="${1:-}" ;;
        --only=*)      ONLY_CATS="${1#*=}" ;;
        -h|--help)     usage; exit 0 ;;
        *)             warn "Unknown argument: $1 (ignored)" ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Privilege: use sudo only when not already root (works in rootless containers)
# ---------------------------------------------------------------------------
if [[ $EUID -eq 0 ]]; then
    SUDO=""
else
    command -v sudo &>/dev/null || { err "Not root and sudo not found — cannot install."; exit 1; }
    sudo -v || { err "sudo authentication failed."; exit 1; }
    SUDO="sudo"
fi

# Non-interactive apt + pre-answer the Wireshark "allow non-root capture" prompt.
export DEBIAN_FRONTEND=noninteractive
echo "wireshark-common wireshark-common/install-setuid boolean true" \
    | $SUDO debconf-set-selections 2>/dev/null || true

# Detect Debian architecture (amd64 / arm64) for arch-specific downloads.
ARCH=$(dpkg --print-architecture 2>/dev/null || echo amd64)
log "Detected architecture: $ARCH"

# Prefer pip, fall back to pip3.
PIP=$(command -v pip || command -v pip3 || echo pip)

# Parallel-job cap for the prefetch stage.
MAXJOBS="${MAXJOBS:-$(nproc 2>/dev/null || echo 4)}"
(( MAXJOBS > 8 )) && MAXJOBS=8
(( MAXJOBS < 1 )) && MAXJOBS=1

# curl with fail-on-error + retries; GitHub API auth if a token is present.
CURL=(curl -fsSL --retry 3 --retry-delay 2)
GH_AUTH=()
[[ -n "${GITHUB_TOKEN:-}" ]] && { GH_AUTH=(-H "Authorization: Bearer $GITHUB_TOKEN"); log "Using GITHUB_TOKEN for API calls"; }
gh_api() { "${CURL[@]}" "${GH_AUTH[@]}" "$1"; }
dl()     { "${CURL[@]}" -o "$1" "$2"; }

: > "$APT_LOG"
: > "$PIP_LOG"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Batch-install missing apt packages in one call; fall back to per-package on error.
install_apt() {
    local todo=() pkg
    for pkg in "$@"; do
        if dpkg -s "$pkg" &>/dev/null; then
            log "$pkg already installed, skipping"
        else
            todo+=("$pkg")
        fi
    done
    [[ ${#todo[@]} -eq 0 ]] && return
    log "Installing ${#todo[@]} packages: ${todo[*]}"
    if $SUDO apt-get install -y "${todo[@]}" >>"$APT_LOG" 2>&1; then
        return
    fi
    warn "Batch install hit an error — retrying individually to isolate failures..."
    for pkg in "${todo[@]}"; do
        dpkg -s "$pkg" &>/dev/null && continue
        log "Installing $pkg..."
        if ! $SUDO apt-get install -y "$pkg" >>"$APT_LOG" 2>&1; then
            err "Failed to install $pkg (see $APT_LOG)"
            record_fail "apt:$pkg"
        fi
    done
}

# Batch-install pip packages in one resolver pass (fast); isolate on failure.
pip_install() {
    [[ $# -eq 0 ]] && return
    log "Installing pip packages: $*"
    if "$PIP" install "$@" --break-system-packages >>"$PIP_LOG" 2>&1; then
        return
    fi
    warn "Batch pip install hit an error — retrying individually..."
    local p
    for p in "$@"; do
        if ! "$PIP" install "$p" --break-system-packages >>"$PIP_LOG" 2>&1; then
            err "Failed to install $p via pip (see $PIP_LOG)"
            record_fail "pip:$p"
        fi
    done
}

# Install a single Ruby gem (idempotent). Used for zsteg/one_gadget/wpscan/seccomp-tools.
install_gem() {
    local g="$1"
    if ! command -v gem &>/dev/null; then
        warn "ruby/gem not available — skipping $g"
        record_fail "gems:ruby-missing"; return
    fi
    if gem list -i "$g" &>/dev/null; then log "$g already installed, skipping"; return; fi
    log "Installing $g (gem)..."
    if ! $SUDO gem install "$g" >>"$APT_LOG" 2>&1; then
        err "gem install $g failed (see $APT_LOG)"; record_fail "gem:$g"
    fi
}

# install_github_deb <owner/repo> <asset-pattern> <command-name>
install_github_deb() {
    local repo="$1" pattern="$2" name="$3"
    if command -v "$name" &>/dev/null; then
        log "$name already installed, skipping"
        return
    fi
    log "Installing $name from $repo (GitHub release)..."
    local url
    url=$(gh_api "https://api.github.com/repos/$repo/releases/latest" \
        | grep "browser_download_url.*$pattern" | cut -d '"' -f4 | head -1)
    if [[ -z "$url" ]]; then
        err "Couldn't resolve a download URL for $name (rate limited? set GITHUB_TOKEN)"
        record_fail "gh:$name"
        return
    fi
    local tmp="$SESSION_TMP/${name}.deb"
    log "Downloading $url"
    if ! dl "$tmp" "$url"; then
        err "Download failed for $name"
        record_fail "gh:$name"
        rm -f "$tmp"
        return
    fi
    if ! $SUDO apt-get install -y "$tmp" >>"$APT_LOG" 2>&1; then
        err "Failed to install $name (see $APT_LOG)"
        record_fail "gh:$name"
    fi
    rm -f "$tmp"
}

# feroxbuster ships per-arch zips: amd64 → a zipped .deb, arm64 → a zipped raw binary.
install_feroxbuster() {
    if command -v feroxbuster &>/dev/null; then
        log "feroxbuster already installed, skipping"
        return
    fi
    local asset
    case "$ARCH" in
        amd64) asset="feroxbuster_amd64.deb.zip" ;;
        arm64) asset="aarch64-linux-feroxbuster.zip" ;;
        armhf) asset="armv7-linux-feroxbuster.zip" ;;
        *)     warn "No feroxbuster build for $ARCH — see https://github.com/epi052/feroxbuster/releases"
               record_fail "feroxbuster"; return ;;
    esac

    log "Installing feroxbuster ($asset) for $ARCH..."
    local url
    url=$(gh_api https://api.github.com/repos/epi052/feroxbuster/releases/latest \
        | grep "browser_download_url.*${asset}" | cut -d '"' -f4 | head -1)
    if [[ -z "$url" ]]; then
        err "Couldn't resolve feroxbuster download URL for $ARCH"
        record_fail "feroxbuster"; return
    fi

    local work; work=$(mktempd)
    if ! dl "$work/ferox.zip" "$url"; then
        err "feroxbuster download failed"; record_fail "feroxbuster"; return
    fi
    unzip -oq "$work/ferox.zip" -d "$work"

    if [[ "$ARCH" == "amd64" ]]; then
        if ! $SUDO apt-get install -y "$work"/*.deb >>"$APT_LOG" 2>&1; then
            err "feroxbuster .deb install failed (see $APT_LOG)"; record_fail "feroxbuster"
        fi
    else
        if [[ -f "$work/feroxbuster" ]]; then
            $SUDO install -m 0755 "$work/feroxbuster" /usr/local/bin/feroxbuster
            log "feroxbuster installed to /usr/local/bin"
        else
            err "feroxbuster binary not found in archive"; record_fail "feroxbuster"
        fi
    fi
}

# install_release_archive <repo> <asset-regex> <binary-name>
# Downloads a .tar.gz/.zip release asset, extracts <binary-name>, installs to /usr/local/bin.
# Used for Go tools (ffuf, nuclei, httpx) whose assets are named linux_<arch>.
install_release_archive() {
    local repo="$1" pattern="$2" name="$3"
    if command -v "$name" &>/dev/null; then
        log "$name already installed, skipping"; return
    fi
    log "Installing $name from $repo for $ARCH..."
    local url
    url=$(gh_api "https://api.github.com/repos/$repo/releases/latest" \
        | grep -E "browser_download_url.*${pattern}" | cut -d '"' -f4 | head -1)
    if [[ -z "$url" ]]; then
        err "Couldn't resolve $name download URL for $ARCH"; record_fail "gh:$name"; return
    fi
    local work; work=$(mktempd)
    local file="$work/${url##*/}"
    if ! dl "$file" "$url"; then
        err "$name download failed"; record_fail "gh:$name"; return
    fi
    case "$file" in
        *.tar.gz|*.tgz) tar -xzf "$file" -C "$work" ;;
        *.zip)          unzip -oq "$file" -d "$work" ;;
        *)              err "Unknown archive type for $name"; record_fail "gh:$name"; return ;;
    esac
    local bin
    bin=$(find "$work" -type f -name "$name" | head -1)
    if [[ -n "$bin" ]]; then
        $SUDO install -m 0755 "$bin" "/usr/local/bin/$name"
        log "$name installed to /usr/local/bin"
    else
        err "$name binary not found in archive"; record_fail "gh:$name"
    fi
}

# pwninit: single x86_64 binary on GitHub; on other arches fall back to cargo.
install_pwninit() {
    if command -v pwninit &>/dev/null; then log "pwninit already installed, skipping"; return; fi
    if [[ "$ARCH" == "amd64" ]]; then
        log "Installing pwninit (GitHub binary)..."
        local url
        url=$(gh_api https://api.github.com/repos/io12/pwninit/releases/latest \
            | grep 'browser_download_url.*pwninit"' | cut -d '"' -f4 | head -1)
        if [[ -z "$url" ]]; then err "Couldn't resolve pwninit URL"; record_fail "gh:pwninit"; return; fi
        local tmp; tmp=$(mktemp)
        if dl "$tmp" "$url"; then
            $SUDO install -m 0755 "$tmp" /usr/local/bin/pwninit
            log "pwninit installed to /usr/local/bin"
        else
            err "pwninit download failed"; record_fail "gh:pwninit"
        fi
        rm -f "$tmp"
    elif command -v cargo &>/dev/null; then
        log "Building pwninit via cargo for $ARCH (slow)..."
        cargo install pwninit >>"$APT_LOG" 2>&1 || { err "cargo install pwninit failed"; record_fail "cargo:pwninit"; }
    else
        warn "pwninit has no $ARCH prebuilt and cargo isn't installed."
        warn "  Install Rust (https://rustup.rs) then: cargo install pwninit"
        record_fail "pwninit"
    fi
}

# GEF: GDB exploitation UI (writes ~/.gdbinit). Arch-independent (pure Python).
install_gef() {
    if [[ -f "$HOME/.gdbinit-gef.py" ]] || grep -q gef "$HOME/.gdbinit" 2>/dev/null; then
        log "GEF already installed, skipping"; return
    fi
    log "Installing GEF (GDB enhancement)..."
    # Download first, then run: `bash -c "$(curl ...)"` runs an EMPTY script and
    # exits 0 when curl fails, reporting a success that never happened.
    local gef_sh="$SESSION_TMP/gef.sh"
    if ! dl "$gef_sh" https://gef.blah.cat/sh >>"$APT_LOG" 2>&1 || [[ ! -s "$gef_sh" ]]; then
        err "GEF download failed (see $APT_LOG)"; record_fail "gef"
    elif ! bash "$gef_sh" >>"$APT_LOG" 2>&1; then
        err "GEF install failed (see $APT_LOG)"; record_fail "gef"
    fi
}

# RsaCtfTool: automated RSA attacks. Cloned to ~/tools, deps via pip.
# Requirements are (re)installed on every run so a parallel prefetch clone
# doesn't leave the deps unmet.
install_rsactftool() {
    local dir="$HOME/tools/RsaCtfTool"
    if [[ -d "$dir/.git" ]]; then
        log "RsaCtfTool already present — updating..."
        git -C "$dir" pull --ff-only >>"$APT_LOG" 2>&1 || warn "RsaCtfTool update skipped"
    else
        log "Cloning RsaCtfTool..."
        mkdir -p "$HOME/tools"
        if ! git clone --depth 1 https://github.com/RsaCtfTool/RsaCtfTool "$dir" >>"$APT_LOG" 2>&1; then
            err "RsaCtfTool clone failed"; record_fail "RsaCtfTool"; return
        fi
    fi
    if [[ -f "$dir/requirements.txt" ]]; then
        "$PIP" install -r "$dir/requirements.txt" --break-system-packages >>"$PIP_LOG" 2>&1 \
            || { warn "Some RsaCtfTool deps failed — see $PIP_LOG"; record_fail "RsaCtfTool-deps"; }
    fi
    log "RsaCtfTool ready: python3 $dir/RsaCtfTool.py"
}

# CMDR: command manager for CTF/pentest (https://github.com/s-markakis/CMDR).
# Cloned to ~/tools/CMDR; its own installer adds a 'cmdr' alias + tab completion.
install_cmdr() {
    local dir="$HOME/tools/CMDR"
    if [[ -d "$dir/.git" ]]; then
        log "CMDR already present — updating..."
        git -C "$dir" pull --ff-only >>"$APT_LOG" 2>&1 || warn "CMDR update skipped"
    else
        log "Cloning CMDR..."
        mkdir -p "$HOME/tools"
        if ! git clone --depth 1 https://github.com/s-markakis/CMDR "$dir" >>"$APT_LOG" 2>&1; then
            err "CMDR clone failed"; record_fail "CMDR"; return
        fi
    fi
    # Run its installer non-interactively (feed '1' = default shell-alias method).
    log "Running CMDR installer (adds 'cmdr' alias + completion to your shell rc)..."
    if printf '1\n' | bash "$dir/install.sh" >>"$APT_LOG" 2>&1; then
        log "CMDR installed — open a new shell (or source your rc), then run: cmdr -h"
    else
        warn "CMDR installer reported an issue (see $APT_LOG) — run manually: bash $dir/install.sh"
        record_fail "CMDR-install"
    fi
    # Seed the companion pack so CMDR's commands match this toolkit's binaries.
    if [[ -f "$dir/packs/ctf-toolkit.json" ]]; then
        log "Seeding CMDR with the ctf-toolkit command pack..."
        if bash "$dir/cmdr.sh" --pack load ctf-toolkit >>"$APT_LOG" 2>&1; then
            log "CMDR seeded — try: cmdr -s tk-"
        else
            warn "Could not load ctf-toolkit pack (see $APT_LOG) — run: cmdr --pack load ctf-toolkit"
        fi
    else
        warn "ctf-toolkit pack not found in this CMDR checkout — update CMDR, then: cmdr --pack load ctf-toolkit"
    fi
}

# hashcracker: hash ID + cracking toolkit (https://github.com/s-markakis/hashcracker).
# pyproject package with a 'hashcracker' console script — installed via pipx (isolated).
install_hashcracker() {
    if command -v hashcracker &>/dev/null; then log "hashcracker already installed, skipping"; return; fi
    local src="git+https://github.com/s-markakis/hashcracker"
    if command -v pipx &>/dev/null; then
        log "Installing hashcracker (pipx)..."
        if pipx install "$src" >>"$PIP_LOG" 2>&1; then
            pipx ensurepath >>"$PIP_LOG" 2>&1 || true
            log "hashcracker installed via pipx"
            return
        fi
        warn "pipx install failed — falling back to pip"
    fi
    log "Installing hashcracker (pip)..."
    if "$PIP" install "$src" --break-system-packages >>"$PIP_LOG" 2>&1; then
        log "hashcracker installed via pip"
    else
        err "hashcracker install failed (see $PIP_LOG)"; record_fail "hashcracker"
    fi
}

# Qsafe: post-quantum file encryption, Kyber1024 + AES-256-GCM (https://github.com/s-markakis/Qsafe).
# C tool built with make; needs OpenSSL 3 + liboqs. liboqs isn't in apt, so build it
# from source (library only) into /usr/local, then build+install qsafe on top.
install_qsafe() {
    if command -v qsafe &>/dev/null; then log "qsafe already installed, skipping"; return; fi

    # OpenSSL headers for the link step (build-essential/cmake/git come from the base apt set).
    install_apt libssl-dev

    # liboqs (ML-KEM-1024). Build + install once; skip if it's already on the system.
    if ldconfig -p 2>/dev/null | grep -q liboqs || [[ -f /usr/local/include/oqs/oqs.h ]]; then
        log "liboqs already present, skipping its build"
    else
        log "Building liboqs from source (required by qsafe)..."
        local oqs; oqs=$(mktempd)
        if ! git clone --depth 1 --branch 0.12.0 https://github.com/open-quantum-safe/liboqs "$oqs/src" >>"$APT_LOG" 2>&1; then
            err "liboqs clone failed"; record_fail "qsafe-liboqs"; return
        fi
        if ! cmake -S "$oqs/src" -B "$oqs/build" -DCMAKE_BUILD_TYPE=Release -DOQS_BUILD_ONLY_LIB=ON >>"$APT_LOG" 2>&1 \
            || ! cmake --build "$oqs/build" -j"$(nproc)" >>"$APT_LOG" 2>&1; then
            err "liboqs build failed (see $APT_LOG)"; record_fail "qsafe-liboqs"; return
        fi
        $SUDO cmake --install "$oqs/build" >>"$APT_LOG" 2>&1
        $SUDO ldconfig
    fi

    # Build + install Qsafe itself (binary + man page into /usr/local).
    local dir="$HOME/tools/Qsafe"
    if [[ -d "$dir/.git" ]]; then
        log "Qsafe already present — updating..."
        git -C "$dir" pull --ff-only >>"$APT_LOG" 2>&1 || warn "Qsafe update skipped"
    else
        log "Cloning Qsafe..."
        mkdir -p "$HOME/tools"
        if ! git clone --depth 1 https://github.com/s-markakis/Qsafe "$dir" >>"$APT_LOG" 2>&1; then
            err "Qsafe clone failed"; record_fail "qsafe"; return
        fi
    fi
    log "Building Qsafe..."
    if ! make -C "$dir" >>"$APT_LOG" 2>&1; then
        err "Qsafe build failed (see $APT_LOG)"; record_fail "qsafe"; return
    fi
    if $SUDO make -C "$dir" install >>"$APT_LOG" 2>&1; then
        $SUDO ldconfig 2>/dev/null || true
        log "qsafe installed to /usr/local/bin"
    else
        err "Qsafe install failed (see $APT_LOG)"; record_fail "qsafe"
    fi
}

# BackupHandler: backup orchestration — local/SSH/S3/MySQL, encryption, dedup
# (https://github.com/s-markakis/BackupHandler). pyproject package exposing a
# 'backup-handler' console script — installed via pipx (isolated), pip fallback.
install_backuphandler() {
    if command -v backup-handler &>/dev/null; then log "backup-handler already installed, skipping"; return; fi
    local src="git+https://github.com/s-markakis/BackupHandler"
    if command -v pipx &>/dev/null; then
        log "Installing backup-handler (pipx)..."
        if pipx install "$src" >>"$PIP_LOG" 2>&1; then
            pipx ensurepath >>"$PIP_LOG" 2>&1 || true
            log "backup-handler installed via pipx"
            return
        fi
        warn "pipx install failed — falling back to pip"
    fi
    log "Installing backup-handler (pip)..."
    if "$PIP" install "$src" --break-system-packages >>"$PIP_LOG" 2>&1; then
        log "backup-handler installed via pip"
    else
        err "backup-handler install failed (see $PIP_LOG)"; record_fail "backup-handler"
    fi
}

# Didier Stevens Suite: document / malware forensics not covered by the stego set.
# oletools (pip) gives macro analysis (olevba/oleid/rtfobj); the suite itself isn't
# packaged, so clone it to ~/tools and expose its key scripts as /usr/local/bin
# wrappers: pdfid, pdf-parser, oledump, zipdump, base64dump.
install_didier() {
    log "Installing oletools (olevba/oleid/rtfobj) via pip..."
    if ! "$PIP" install oletools --break-system-packages >>"$PIP_LOG" 2>&1; then
        warn "oletools pip install failed (see $PIP_LOG)"; record_fail "pip:oletools"
    fi
    # olefile backs oledump.py; harmless if already pulled in by oletools.
    "$PIP" install olefile --break-system-packages >>"$PIP_LOG" 2>&1 || true

    local dir="$HOME/tools/DidierStevensSuite"
    if [[ -d "$dir/.git" ]]; then
        log "DidierStevensSuite already present — updating..."
        git -C "$dir" pull --ff-only >>"$APT_LOG" 2>&1 || warn "DidierStevensSuite update skipped"
    else
        log "Cloning DidierStevensSuite..."
        mkdir -p "$HOME/tools"
        if ! git clone --depth 1 https://github.com/DidierStevens/DidierStevensSuite "$dir" >>"$APT_LOG" 2>&1; then
            err "DidierStevensSuite clone failed"; record_fail "DidierStevensSuite"; return
        fi
    fi
    # Wrap the most-used scripts as short commands on PATH.
    local s made=()
    for s in pdfid pdf-parser oledump zipdump base64dump; do
        if [[ -f "$dir/$s.py" ]]; then
            printf '#!/bin/sh\nexec python3 "%s/%s.py" "$@"\n' "$dir" "$s" \
                | $SUDO tee "/usr/local/bin/$s" >/dev/null \
                && $SUDO chmod 0755 "/usr/local/bin/$s" && made+=("$s")
        fi
    done
    if [[ ${#made[@]} -gt 0 ]]; then
        log "Didier Stevens tools available: ${made[*]}"
    else
        warn "DidierStevensSuite cloned but no expected scripts found — check $dir"
        record_fail "DidierStevensSuite-wrap"
    fi
}

# Go-based offensive tooling (ProjectDiscovery recon suite, web + pivot tools).
# Built with `go install` into ~/.local/bin (already on PATH for pipx tools),
# so no sudo and arch-independent. Skipped cleanly if Go isn't available.
install_go_tools() {
    if ! command -v go &>/dev/null; then
        warn "go not found — skipping subfinder/dnsx/naabu/katana/gau/waybackurls/dalfox/gowitness/kerbrute/chisel/amass/ligolo"
        record_fail "go:missing"; return
    fi
    export GOBIN="$HOME/.local/bin"
    mkdir -p "$GOBIN"
    # name|module@version
    local entries=(
        "subfinder|github.com/projectdiscovery/subfinder/v2/cmd/subfinder@latest"
        "dnsx|github.com/projectdiscovery/dnsx/cmd/dnsx@latest"
        "naabu|github.com/projectdiscovery/naabu/v2/cmd/naabu@latest"
        "katana|github.com/projectdiscovery/katana/cmd/katana@latest"
        "gau|github.com/lc/gau/v2/cmd/gau@latest"
        "waybackurls|github.com/tomnomnom/waybackurls@latest"
        "dalfox|github.com/hahwul/dalfox/v2@latest"
        "gowitness|github.com/sensepost/gowitness@latest"
        "kerbrute|github.com/ropnop/kerbrute@latest"
        "chisel|github.com/jpillora/chisel@latest"
    )
    local e name mod
    for e in "${entries[@]}"; do
        name="${e%%|*}"; mod="${e#*|}"
        if command -v "$name" &>/dev/null || [[ -x "$GOBIN/$name" ]]; then
            log "$name already installed, skipping"; continue
        fi
        log "Installing $name (go install)..."
        if ! go install "$mod" >>"$APT_LOG" 2>&1; then
            err "go install $name failed (see $APT_LOG)"; record_fail "go:$name"
        fi
    done
    # amass uses a non-standard module path
    if ! command -v amass &>/dev/null && [[ ! -x "$GOBIN/amass" ]]; then
        log "Installing amass (go install)..."
        go install -v github.com/owasp-amass/amass/v4/...@master >>"$APT_LOG" 2>&1 \
            || { err "go install amass failed (see $APT_LOG)"; record_fail "go:amass"; }
    else
        log "amass already installed, skipping"
    fi
    # ligolo-ng: install the proxy as 'ligolo-proxy' (the agent runs on the target).
    if ! command -v ligolo-proxy &>/dev/null && [[ ! -x "$GOBIN/ligolo-proxy" ]]; then
        log "Installing ligolo-proxy (go install)..."
        if go install github.com/nicocha30/ligolo-ng/cmd/proxy@latest >>"$APT_LOG" 2>&1 \
            && [[ -x "$GOBIN/proxy" ]]; then
            mv "$GOBIN/proxy" "$GOBIN/ligolo-proxy"
            log "ligolo-proxy installed (agent: download for the target from the ligolo-ng releases)"
        else
            err "go install ligolo-proxy failed (see $APT_LOG)"; record_fail "go:ligolo"
        fi
    else
        log "ligolo-proxy already installed, skipping"
    fi
}

# Active-Directory / web Python tooling via pipx (isolated). Each exposes a
# console script: netexec->nxc, certipy-ad->certipy, bloodhound->bloodhound-python,
# ldapdomaindump->ldapdomaindump.
install_ad_python() {
    if ! command -v pipx &>/dev/null; then
        warn "pipx not found — skipping netexec/certipy/bloodhound-python/ldapdomaindump"
        record_fail "pipx:missing"; return
    fi
    # check-command|pipx-package
    local entries=(
        "nxc|netexec"
        "certipy|certipy-ad"
        "bloodhound-python|bloodhound"
        "ldapdomaindump|ldapdomaindump"
    )
    local e probe pkg
    for e in "${entries[@]}"; do
        probe="${e%%|*}"; pkg="${e#*|}"
        if command -v "$probe" &>/dev/null; then log "$probe already installed, skipping"; continue; fi
        log "Installing $pkg (pipx -> $probe)..."
        if ! pipx install "$pkg" >>"$PIP_LOG" 2>&1; then
            err "pipx install $pkg failed (see $PIP_LOG)"; record_fail "pipx:$pkg"
        fi
    done
    pipx ensurepath >>"$PIP_LOG" 2>&1 || true
}

# Tools distributed only as a git repo (no apt/pip/release): clone to ~/tools and
# drop a thin launcher on PATH so the documented command name works.
install_git_tool() {
    local name="$1" repo="$2" entry="$3"; shift 3
    local pipdeps=("$@")
    if command -v "$name" &>/dev/null; then log "$name already installed, skipping"; return; fi
    local dir="$HOME/tools/$name"
    if [[ -d "$dir/.git" ]]; then
        git -C "$dir" pull --ff-only >>"$APT_LOG" 2>&1 || warn "$name update skipped"
    else
        mkdir -p "$HOME/tools"
        log "Cloning $name..."
        if ! git clone --depth 1 "$repo" "$dir" >>"$APT_LOG" 2>&1; then
            err "$name clone failed"; record_fail "$name"; return
        fi
    fi
    if [[ ${#pipdeps[@]} -gt 0 ]]; then
        "$PIP" install "${pipdeps[@]}" --break-system-packages >>"$PIP_LOG" 2>&1 || true
    fi
    local launcher="/usr/local/bin/$name"
    printf '#!/bin/sh\nexec python3 "%s/%s" "$@"\n' "$dir" "$entry" | $SUDO tee "$launcher" >/dev/null
    $SUDO chmod +x "$launcher"
    log "$name installed ($launcher -> $dir/$entry)"
}

# Extract seclists' gzipped rockyou to the canonical path so tools (john, hashcat,
# hydra, stegseek, ...) and the CMDR ctf-toolkit pack find it. No-op if seclists
# (which ships the archive) wasn't installed.
ensure_rockyou() {
    [[ -f /usr/share/wordlists/rockyou.txt ]] && return
    # seclists ships the archive; pull it in if a wordlist-hungry category is
    # selected but 'web' (which normally installs seclists) wasn't.
    if in_selected web || in_selected passwd || in_selected pentest; then
        dpkg -s seclists &>/dev/null || install_apt seclists
    fi
    local gz="/usr/share/seclists/Passwords/Leaked-Databases/rockyou.txt.tar.gz"
    [[ -f "$gz" ]] || return
    log "Extracting rockyou.txt to /usr/share/wordlists/..."
    $SUDO mkdir -p /usr/share/wordlists
    if $SUDO tar -xzf "$gz" -C /usr/share/wordlists/ >>"$APT_LOG" 2>&1; then
        log "rockyou.txt ready at /usr/share/wordlists/rockyou.txt"
    else
        warn "rockyou extraction failed (see $APT_LOG)"; record_fail "rockyou"
    fi
}

# ---------------------------------------------------------------------------
# Category package sets
# ---------------------------------------------------------------------------
# Base is always installed: QoL, build toolchain (needed by several categories'
# pip/source builds), and Ruby (for the gem-based tools).
APT_BASE=(
    git python3-pip jq unzip p7zip-full
    ripgrep fd-find tmux pipx rlwrap
    build-essential cmake libffi-dev python3-dev
    ruby ruby-dev libcurl4-openssl-dev
)
APT_WEB=(nmap gobuster sqlmap nikto whatweb wfuzz dirb seclists)
APT_PWN=(gdb gdb-multiarch radare2 binwalk checksec ltrace strace
         qemu-user-static patchelf libc6-dbg)
APT_PASSWD=(john hashcat hydra fcrackzip pdfcrack)
APT_FORENSICS=(exiftool foremost steghide file binutils outguess pngcheck
               sleuthkit testdisk bulk-extractor zbar-tools)
APT_NET=(wireshark tshark netcat-openbsd socat tcpdump
         proxychains4 dnsutils whois masscan)
# pentest: SMB/SNMP/DNS enumeration, LDAP client, pivoting, and the Go toolchain
# (golang-go + libpcap-dev are build-time deps for the go-installed recon tools).
APT_PENTEST=(enum4linux snmp dnsrecon ldap-utils sshuttle libpcap-dev golang-go)

PIP_PWN=(pwntools ROPgadget ropper)
PIP_CRYPTO=(pycryptodome sympy z3-solver gmpy2 xortool)
PIP_FORENSICS=(volatility3)
PIP_NET=(impacket)
PIP_PENTEST=(uploadserver)

# ---------------------------------------------------------------------------
# Per-category runners
# ---------------------------------------------------------------------------
cat_web() {
    install_apt "${APT_WEB[@]}"
    $NO_EXTRAS && return 0
    install_feroxbuster
    install_release_archive "ffuf/ffuf"               "linux_${ARCH}\.tar\.gz" "ffuf"
    install_release_archive "projectdiscovery/nuclei" "linux_${ARCH}\.zip"     "nuclei"
    install_release_archive "projectdiscovery/httpx"  "linux_${ARCH}\.zip"     "httpx"
    install_gem wpscan
    return 0
}

cat_pwn() {
    install_apt "${APT_PWN[@]}"
    pip_install "${PIP_PWN[@]}"
    $NO_HEAVY || pip_install angr
    $NO_EXTRAS && return 0
    install_pwninit
    install_gef
    install_gem one_gadget
    install_gem seccomp-tools
    return 0
}

cat_crypto() {
    $NO_HEAVY || install_apt sagemath
    pip_install "${PIP_CRYPTO[@]}"
    $NO_EXTRAS && return 0
    install_rsactftool
    return 0
}

cat_passwd() {
    install_apt "${APT_PASSWD[@]}"
    $NO_EXTRAS && return 0
    install_hashcracker
    return 0
}

cat_forensics() {
    install_apt "${APT_FORENSICS[@]}"
    pip_install "${PIP_FORENSICS[@]}"
    # stegseek: only an amd64 .deb is published; no ARM binary.
    if [[ "$ARCH" == "amd64" ]]; then
        install_github_deb "RickdeJager/stegseek" "\.deb" "stegseek"
    else
        warn "stegseek has no prebuilt $ARCH package — build from source:"
        warn "  https://github.com/RickdeJager/stegseek#building-from-source"
        record_fail "stegseek"
    fi
    install_gem zsteg
    $NO_EXTRAS && return 0
    install_didier
    return 0
}

cat_net() {
    install_apt "${APT_NET[@]}"
    pip_install "${PIP_NET[@]}"
    return 0
}

cat_pentest() {
    install_apt "${APT_PENTEST[@]}"
    pip_install "${PIP_PENTEST[@]}"
    $NO_EXTRAS && return 0
    install_gem evil-winrm
    install_ad_python
    install_go_tools
    install_git_tool "responder" "https://github.com/lgandx/Responder" "Responder.py"
    install_git_tool "jwt_tool"  "https://github.com/ticarpi/jwt_tool"  "jwt_tool.py"  termcolor cprint pycryptodomex requests
    return 0
}

cat_custom() {
    if $NO_EXTRAS; then warn "--no-extras: skipping custom tools (CMDR, Qsafe, backup-handler)"; return 0; fi
    install_cmdr
    install_qsafe
    install_backuphandler
    return 0
}

# ---------------------------------------------------------------------------
# Selection helpers
# ---------------------------------------------------------------------------
SELECTED=()

in_selected() {
    local c
    for c in ${SELECTED[@]+"${SELECTED[@]}"}; do [[ "$c" == "$1" ]] && return 0; done
    return 1
}

valid_cat() {
    local c
    for c in "${ALL_CATS[@]}"; do [[ "$c" == "$1" ]] && return 0; done
    return 1
}

# Parse a comma/space-separated list into SELECTED, dropping unknowns.
parse_only() {
    local raw="${1//,/ }" c
    SELECTED=()
    for c in $raw; do
        if valid_cat "$c"; then SELECTED+=("$c"); else warn "Unknown category: $c (ignored)"; fi
    done
}

# Interactive whiptail checklist (all categories pre-ticked). Falls back to a
# numbered text prompt, then to a full install if neither is usable.
run_menu() {
    if command -v whiptail &>/dev/null; then
        local args=() key
        for key in "${ALL_CATS[@]}"; do args+=("$key" "${CAT_LABEL[$key]}" "on"); done
        local out
        if out=$(whiptail --separate-output --title "CTF Toolkit Setup" \
            --checklist "Select categories to install (Space toggles, Enter confirms):" \
            20 74 "${#ALL_CATS[@]}" "${args[@]}" 3>&1 1>&2 2>&3); then
            SELECTED=()
            while IFS= read -r key; do [[ -n "$key" ]] && SELECTED+=("$key"); done <<< "$out"
        else
            warn "Menu cancelled — nothing to do."; exit 0
        fi
        return
    fi

    # Text fallback.
    echo
    echo "Select categories to install (numbers, space/comma separated; empty = all):"
    local i=1 key
    for key in "${ALL_CATS[@]}"; do printf "  %d) %s\n" "$i" "${CAT_LABEL[$key]}"; ((i++)); done
    local reply; read -rp "> " reply
    if [[ -z "${reply// /}" ]]; then SELECTED=("${ALL_CATS[@]}"); return; fi
    SELECTED=()
    local n
    for n in ${reply//,/ }; do
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#ALL_CATS[@]} )); then
            SELECTED+=("${ALL_CATS[$((n-1))]}")
        else
            warn "Ignoring invalid choice: $n"
        fi
    done
    [[ ${#SELECTED[@]} -eq 0 ]] && { warn "Nothing selected — nothing to do."; exit 0; }
}

# ---------------------------------------------------------------------------
# Parallel prefetch: clone the independent git repos for selected categories
# concurrently (network-bound, no system-state mutation). The per-tool install
# functions then find the clones already present and skip straight to build.
# ---------------------------------------------------------------------------
prefetch_repos() {
    $NO_EXTRAS && return
    mkdir -p "$HOME/tools"
    local specs=()
    in_selected crypto    && specs+=("https://github.com/RsaCtfTool/RsaCtfTool|RsaCtfTool")
    in_selected forensics && specs+=("https://github.com/DidierStevens/DidierStevensSuite|DidierStevensSuite")
    in_selected custom    && specs+=("https://github.com/s-markakis/CMDR|CMDR" "https://github.com/s-markakis/Qsafe|Qsafe")
    in_selected pentest   && specs+=("https://github.com/lgandx/Responder|responder" "https://github.com/ticarpi/jwt_tool|jwt_tool")
    [[ ${#specs[@]} -eq 0 ]] && return

    log "Prefetching git repos in parallel (max $MAXJOBS jobs)..."
    local spec url dir pids=()
    for spec in "${specs[@]}"; do
        url=${spec%%|*}; dir=${spec##*|}
        [[ -d "$HOME/tools/$dir/.git" ]] && continue
        ( git clone --depth 1 "$url" "$HOME/tools/$dir" >>"$APT_LOG" 2>&1 \
            || record_fail "clone:$dir" ) &
        pids+=($!)
        # Throttle to MAXJOBS concurrent clones.
        while (( $(jobs -rp | wc -l) >= MAXJOBS )); do wait -n 2>/dev/null || break; done
    done
    [[ ${#pids[@]} -gt 0 ]] && wait
    log "Prefetch complete."
}

# ---------------------------------------------------------------------------
# Update mode: refresh already-installed tooling without a full reinstall.
# ---------------------------------------------------------------------------
run_update() {
    log "Update mode: refreshing installed tooling..."
    local d
    for d in RsaCtfTool CMDR Qsafe DidierStevensSuite; do
        if [[ -d "$HOME/tools/$d/.git" ]]; then
            log "git pull $d..."
            git -C "$HOME/tools/$d" pull --ff-only >>"$APT_LOG" 2>&1 || warn "$d pull skipped (diverged?)"
        fi
    done

    # Rebuild Qsafe from refreshed source if present.
    if [[ -d "$HOME/tools/Qsafe/.git" ]] && command -v make &>/dev/null; then
        log "Rebuilding Qsafe..."
        if make -C "$HOME/tools/Qsafe" >>"$APT_LOG" 2>&1 \
            && $SUDO make -C "$HOME/tools/Qsafe" install >>"$APT_LOG" 2>&1; then
            $SUDO ldconfig 2>/dev/null || true
        else
            warn "Qsafe rebuild skipped (see $APT_LOG)"
        fi
    fi
    # Re-run RsaCtfTool deps in case requirements moved.
    [[ -f "$HOME/tools/RsaCtfTool/requirements.txt" ]] \
        && "$PIP" install -r "$HOME/tools/RsaCtfTool/requirements.txt" --break-system-packages >>"$PIP_LOG" 2>&1 || true

    if command -v pipx &>/dev/null; then
        log "Upgrading pipx tools (hashcracker, backup-handler)..."
        pipx upgrade-all >>"$PIP_LOG" 2>&1 || warn "pipx upgrade-all reported an issue (see $PIP_LOG)"
    fi

    if command -v gem &>/dev/null; then
        local g
        for g in zsteg one_gadget wpscan seccomp-tools; do
            gem list -i "$g" &>/dev/null && { log "gem update $g..."; $SUDO gem update "$g" >>"$APT_LOG" 2>&1 || true; }
        done
    fi
    log "Update complete."
}

# ---------------------------------------------------------------------------
# Verification: ✓/✗ availability table for the base + selected categories.
# ---------------------------------------------------------------------------
declare -A VERIFY_CMDS_MAP=(
    [base]="rg fdfind tmux jq xxd rlwrap python3"
    [web]="nmap gobuster sqlmap nikto whatweb wfuzz feroxbuster ffuf nuclei httpx wpscan"
    [pwn]="gdb gdb-multiarch radare2 checksec pwninit patchelf ROPgadget ropper one_gadget seccomp-tools"
    [crypto]="sage xortool"
    [passwd]="john hashcat hydra fcrackzip pdfcrack hashcracker"
    [forensics]="exiftool foremost steghide stegseek zsteg outguess pngcheck zbarimg pdfid oledump olevba vol"
    [net]="wireshark tshark tcpdump masscan proxychains4 dig whois"
    [pentest]="enum4linux snmpwalk dnsrecon ldapsearch nxc certipy bloodhound-python ldapdomaindump evil-winrm kerbrute responder subfinder dnsx naabu katana amass gau waybackurls dalfox gowitness jwt_tool chisel ligolo-proxy sshuttle"
    [custom]="qsafe backup-handler"
)
declare -A VERIFY_PY_MAP=(
    [pwn]="pwntools angr"
    [crypto]="Crypto sympy z3 gmpy2"
    [forensics]="volatility3"
    [net]="impacket"
    [pentest]="uploadserver"
)

check_cmd() {
    if command -v "$1" &>/dev/null; then printf "  ${GREEN}✓${NC} %s\n" "$1"
    else printf "  ${RED}✗${NC} %s\n" "$1"; fi
}
check_py() {
    if python3 -c "import $1" &>/dev/null; then printf "  ${GREEN}✓${NC} py:%s\n" "$1"
    else printf "  ${RED}✗${NC} py:%s\n" "$1"; fi
}

run_verification() {
    echo
    log "Verifying installed tools (command availability):"
    export PATH="$HOME/.local/bin:$PATH"   # so pipx-installed tools resolve
    local groups=(base) c cmd
    groups+=(${SELECTED[@]+"${SELECTED[@]}"})
    for c in "${groups[@]}"; do
        for cmd in ${VERIFY_CMDS_MAP[$c]:-}; do check_cmd "$cmd"; done
        for cmd in ${VERIFY_PY_MAP[$c]:-}; do check_py "$cmd"; done
    done
    # Cloned tools that live behind a shell alias (not on PATH in this shell).
    if in_selected custom; then
        [[ -f "$HOME/tools/CMDR/cmdr.sh" ]] \
            && printf "  ${GREEN}✓${NC} %s\n" "cmdr (~/tools/CMDR, alias)" \
            || printf "  ${RED}✗${NC} %s\n" "cmdr"
    fi
}

# ---------------------------------------------------------------------------
# Summary + exit
# ---------------------------------------------------------------------------
finish() {
    local failed=()
    [[ -s "$FAILFILE" ]] && mapfile -t failed < <(sort -u "$FAILFILE")

    echo
    if [[ ${#failed[@]} -eq 0 ]]; then
        log "All selected tools installed successfully."
    else
        warn "The following need manual attention:"
        printf '  - %s\n' "${failed[@]}"
    fi

    echo
    warn "Burp Suite Community isn't in apt — grab it from https://portswigger.net/burp/communitydownload"
    warn "volatility3 installs as the command 'vol', not 'volatility3'"
    warn "fd-find installs as 'fdfind'; ripgrep as 'rg'"
    warn "On ARM64, qemu-user-static lets you run x86 challenge binaries (e.g. qemu-x86_64 ./chall)"
    warn "RsaCtfTool lives in ~/tools/RsaCtfTool — run via 'python3 ~/tools/RsaCtfTool/RsaCtfTool.py'"
    warn "Run 'nuclei -update-templates' once before first use"

    exit $(( ${#failed[@]} > 0 ? 1 : 0 ))
}

# ===========================================================================
# Main
# ===========================================================================

# --verify-only: no installs, just report. Verify everything if nothing chosen.
if $VERIFY_ONLY; then
    if [[ -n "$ONLY_CATS" ]]; then parse_only "$ONLY_CATS"; else SELECTED=("${ALL_CATS[@]}"); fi
    run_verification
    finish
fi

# Update package lists (bail if this fails — stale lists break everything).
log "Updating package lists..."
if ! $SUDO apt-get update; then
    err "apt update failed — check your network/sources before continuing."
    exit 1
fi

# --update: refresh existing tooling, verify, done.
if $UPDATE_MODE; then
    SELECTED=("${ALL_CATS[@]}")
    run_update
    run_verification
    finish
fi

# ---------------------------------------------------------------------------
# Determine which categories to install
# ---------------------------------------------------------------------------
if [[ -n "$ONLY_CATS" ]]; then
    parse_only "$ONLY_CATS"
    [[ ${#SELECTED[@]} -eq 0 ]] && { err "No valid categories in --only '$ONLY_CATS'."; exit 1; }
elif $FORCE_ALL; then
    SELECTED=("${ALL_CATS[@]}")
elif [[ "$DO_MENU" == "force" ]] || { [[ "$DO_MENU" == "auto" ]] && [[ -t 0 && -t 1 ]]; }; then
    # Make sure whiptail is available for the menu (tiny; usually preinstalled).
    command -v whiptail &>/dev/null || $SUDO apt-get install -y whiptail >>"$APT_LOG" 2>&1 || true
    run_menu
else
    SELECTED=("${ALL_CATS[@]}")   # non-interactive default: full install
fi

log "Installing categories: ${SELECTED[*]}"

# ---------------------------------------------------------------------------
# Base packages (always) + xxd shim
# ---------------------------------------------------------------------------
install_apt "${APT_BASE[@]}"

# xxd is a standalone package only on 24.04+; on older releases it's in vim-common.
. /etc/os-release 2>/dev/null || true
if [[ -n "${VERSION_ID:-}" ]] && (( ${VERSION_ID%%.*} >= 24 )); then
    install_apt xxd
else
    install_apt vim-common
fi

# ---------------------------------------------------------------------------
# Parallel clone prefetch, then install each selected category
# ---------------------------------------------------------------------------
prefetch_repos

for cat in "${SELECTED[@]}"; do
    log "=== Category: ${CAT_LABEL[$cat]} ==="
    "cat_$cat"
done

# rockyou lives inside seclists (web); extract it once for the cracking/pentest tools.
ensure_rockyou

# ---------------------------------------------------------------------------
# Optional: Ghidra
# ---------------------------------------------------------------------------
if $WITH_GHIDRA; then
    log "Installing Ghidra (requires a JDK)..."
    if ! $SUDO apt-get install -y openjdk-21-jdk >>"$APT_LOG" 2>&1; then
        err "JDK install failed — Ghidra won't run. See $APT_LOG"
        record_fail "openjdk-21-jdk"
    fi

    GHIDRA_URL=$(gh_api https://api.github.com/repos/NationalSecurityAgency/ghidra/releases/latest \
        | grep '"browser_download_url.*\.zip"' | cut -d '"' -f4 | head -1)

    if [[ -n "${GHIDRA_URL:-}" ]]; then
        if mkdir -p ~/tools && cd ~/tools; then
            rm -f ghidra_*.zip
            log "Downloading $GHIDRA_URL"
            if dl "${GHIDRA_URL##*/}" "$GHIDRA_URL" && unzip -oq ghidra_*.zip; then
                log "Ghidra unpacked into ~/tools/"
            else
                err "Ghidra download/unpack failed"
                record_fail "ghidra"
            fi
        else
            err "Could not enter ~/tools"
            record_fail "ghidra"
        fi
    else
        warn "Could not resolve latest Ghidra release URL — grab it manually from"
        warn "https://github.com/NationalSecurityAgency/ghidra/releases"
        record_fail "ghidra"
    fi
fi

# Reclaim disk.
$SUDO apt-get clean >/dev/null 2>&1 || true

run_verification
finish
