# CTF Toolkit Setup

[![ShellCheck](https://github.com/s-markakis/ctf-toolkit-setup/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/s-markakis/ctf-toolkit-setup/actions/workflows/shellcheck.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A single, idempotent Bash script that provisions a broad Capture-The-Flag toolset on
Ubuntu/Debian — across **web, pwn/reverse-engineering, crypto, forensics/stego, and
networking**. It pulls from `apt`, `pip`, `gem`, and GitHub releases, and is
**architecture-aware**, so it works on both `x86_64` and `arm64` (e.g. an
Apple-silicon VM).

## Quick start

```bash
chmod +x ctf-toolkit-setup.sh
./ctf-toolkit-setup.sh                    # interactive category menu (full install if no TTY)
./ctf-toolkit-setup.sh --all              # install everything, skip the menu
./ctf-toolkit-setup.sh --only web,crypto  # just those categories
./ctf-toolkit-setup.sh --with-ghidra      # also download + unpack Ghidra
./ctf-toolkit-setup.sh --no-heavy         # skip the big/slow giants
```

Run with no arguments and you get a checklist to pick which categories to install:

```
    ┌────────────── CTF Toolkit Setup ──────────────┐
    │ Select categories (Space toggles, Enter OK):   │
    │   [*] Web / recon                              │
    │   [*] Pwn / reverse engineering                │
    │   [*] Cryptography                             │
    │   [*] Password cracking                        │
    │   [*] Forensics / steganography                │
    │   [*] Networking / packet analysis             │
    │   [*] Custom tools (CMDR, Qsafe, …)            │
    │              <Ok>        <Cancel>              │
    └────────────────────────────────────────────────┘
```

The menu uses `whiptail` (installed automatically if missing) and falls back to a numbered
text prompt if it's unavailable. With no terminal (e.g. piped into a CI job) it defaults to a
full install, so existing automation keeps working unchanged.

> **Heads up:** a full run downloads a lot (sagemath alone is ~1.5 GB, plus angr and
> optionally Ghidra). On a fresh VM it can take 15–30+ minutes. Use `--no-heavy`, or pick just
> the categories you need (`--only pwn` etc.), for a faster install.

## Requirements

- Ubuntu/Debian with `apt` (tested target: Ubuntu 22.04 / 24.04).
- `sudo` access **or** running as root (works in rootless containers — `sudo` is
  used only when not already root).
- Network access to apt mirrors, PyPI, RubyGems, and GitHub.
- `curl`, `git` (git is installed by the script if missing on first apt pass).

The script **cannot run on macOS** directly (no `apt`/`dpkg`) — run it inside a Linux VM
or container.

## Categories

The toolkit is split into selectable categories. `base` (build toolchain, Ruby, and
quality-of-life tools) is always installed; the rest are chosen via the menu, `--all`, or
`--only`:

| Category | Contents |
|----------|----------|
| `web` | recon / fuzzing — nmap, ffuf, nuclei, httpx, feroxbuster, wpscan, … |
| `pwn` | exploitation / RE — gdb+GEF, radare2, pwntools, ROPgadget, seccomp-tools, angr, … |
| `crypto` | sagemath, pycryptodome, z3, gmpy2, xortool, RsaCtfTool |
| `passwd` | john, hashcat, hydra, fcrackzip, pdfcrack, hashcracker |
| `forensics` | exiftool, steghide, stegseek, zsteg, zbarimg, volatility3, Didier Stevens Suite, … |
| `net` | wireshark, tshark, tcpdump, masscan, proxychains, impacket, … |
| `pentest` | AD / recon / pivot — netexec, certipy, bloodhound, subfinder, katana, responder, evil-winrm, ligolo, chisel, … |
| `custom` | the author's tools — CMDR, Qsafe, BackupHandler |

## Options

| Flag | Effect |
|------|--------|
| *(none)* | Interactive category menu on a terminal; full install when there's no TTY. |
| `--all` | Install every category, skipping the menu. |
| `--only <list>` | Install only the named categories, e.g. `--only web,pwn`. |
| `--menu` | Force the interactive menu even when stdin isn't a login terminal. |
| `--no-menu` | Never show the menu; default to a full install. |
| `--update` | Refresh the git/pipx/gem-installed tools (pull + rebuild + upgrade), then verify. |
| `--verify-only` | Print the ✓/✗ availability table only; install nothing. |
| `--with-ghidra` | Also install a JDK and download + unpack the latest Ghidra into `~/tools/`. |
| `--no-heavy` | Skip the large/slow packages: `sagemath` and `angr`. |
| `--no-extras` | Install only the apt + pip core; skip the Go/gem/git tools (ffuf, nuclei, httpx, pwninit, GEF, gems, RsaCtfTool, the Go/pipx pentest suite, and custom tools). |
| `-h`, `--help` | Print usage and exit. |

Flags can be combined and given in any order, e.g.:

```bash
./ctf-toolkit-setup.sh --only pwn,crypto --no-heavy
./ctf-toolkit-setup.sh --update            # keep an existing install fresh
./ctf-toolkit-setup.sh --verify-only       # just re-check what's present
```

## Environment variables

| Variable | Purpose |
|----------|---------|
| `GITHUB_TOKEN` | If set, authenticates GitHub API calls so you don't hit the 60 req/hr anonymous rate limit when re-running. |
| `MAXJOBS` | Parallel-job cap for the git-clone prefetch stage (default: `nproc`, capped at 8). |

```bash
GITHUB_TOKEN=ghp_xxx ./ctf-toolkit-setup.sh
```

## What gets installed

### Web / recon
`nmap` · `gobuster` · `sqlmap` · `nikto` · `whatweb` · `wfuzz` · `dirb` ·
`feroxbuster` · `ffuf` · `nuclei` · `httpx` · `seclists` (wordlists)

### Binary exploitation / reverse engineering
`gdb` · `gdb-multiarch` · `GEF` (GDB UI) · `radare2` · `binwalk` · `checksec` ·
`ltrace` · `strace` · `patchelf` · `pwninit` · `libc6-dbg` · `ROPgadget` · `ropper` ·
`seccomp-tools` (dump/disasm seccomp filters) ·
`qemu-user-static` (run x86 binaries on ARM) · build toolchain
(`build-essential`, `cmake`, `libffi-dev`, `python3-dev`) ·
`pwntools` · `angr` *(heavy)* · Ghidra *(opt-in via `--with-ghidra`)*

### Cryptography
`sagemath` *(heavy)* · `pycryptodome` · `sympy` · `z3-solver` · `gmpy2` ·
`xortool` (XOR key-length detection + recovery) ·
`RsaCtfTool` (cloned to `~/tools/RsaCtfTool`)

### Password cracking
`john` · `hashcat` · `hydra` · `fcrackzip` · `pdfcrack`

### Forensics / steganography
`exiftool` · `foremost` · `steghide` · `stegseek` *(amd64 only — ARM needs a source
build)* · `zsteg` · `outguess` · `pngcheck` · `sleuthkit` · `testdisk` ·
`bulk-extractor` · `binutils` · `volatility3` (the `vol` command) · `one_gadget` ·
`zbarimg` (decode QR codes / barcodes) · **Didier Stevens Suite** —
`pdfid` · `pdf-parser` · `oledump` · `zipdump` · `base64dump` · plus `oletools`
(`olevba` / `oleid` / `rtfobj` for Office-macro analysis)

### Networking / packet analysis
`wireshark` · `tshark` · `tcpdump` · `netcat-openbsd` · `socat` · `masscan` ·
`proxychains4` · `dnsutils` (`dig`) · `whois` · `impacket`

### Pentest / AD / recon *(category `pentest`)*
Enumeration: `enum4linux` · `snmp` (`snmpwalk`) · `dnsrecon` · `ldap-utils` (`ldapsearch`) ·
`seclists` (`rockyou.txt` extracted to `/usr/share/wordlists/rockyou.txt`)

ProjectDiscovery + Go recon/web: `subfinder` · `dnsx` · `naabu` · `katana` · `amass` ·
`gau` · `waybackurls` · `dalfox` (XSS) · `gowitness` (screenshots) · `jwt_tool`
*(cloned to `~/tools`)* — built with `go install` into `~/.local/bin`.

Active Directory / Windows: `netexec` (`nxc`) · `bloodhound-python` · `certipy` (ADCS) ·
`kerbrute` · `ldapdomaindump` · `evil-winrm` · `responder` *(cloned to `~/tools`)*

Pivoting / tunnelling: `chisel` · `ligolo-ng` (`ligolo-proxy`) · `sshuttle` ·
`uploadserver` (`python3 -m uploadserver`)

### Misc / quality-of-life
`git` · `python3-pip` · `pipx` · `jq` · `xxd` · `unzip` · `p7zip-full` ·
`ripgrep` (`rg`) · `fd-find` (`fdfind`) · `tmux` ·
`rlwrap` (line editing + history for `nc`/reverse shells)

### Custom tools
- [`CMDR`](https://github.com/s-markakis/CMDR) — command manager for CTF players/pentesters.
  Cloned to `~/tools/CMDR`; its installer adds a `cmdr` shell alias and tab completion
  (open a new shell, then `cmdr -h`).
- [`hashcracker`](https://github.com/s-markakis/hashcracker) — hash identification +
  cracking toolkit (hashcat/John wrapper). Installed via `pipx` as the `hashcracker`
  command (falls back to `pip` if pipx is unavailable).
- [`Qsafe`](https://github.com/s-markakis/Qsafe) — post-quantum file encryption
  (Kyber1024 + AES-256-GCM). Built from source (cloned to `~/tools/Qsafe`); `liboqs`
  is built first since it isn't in apt. Installs the `qsafe` command into `/usr/local/bin`.
- [`BackupHandler`](https://github.com/s-markakis/BackupHandler) — backup orchestration with
  local/SSH/S3/MySQL targets, AES-256 encryption, dedup, and scheduling. Installed via
  `pipx` as the `backup-handler` command (falls back to `pip` if pipx is unavailable).

## How it works

- **Category-based** — tools are grouped into selectable categories (see above). The
  interactive menu, `--all`, or `--only` decides which run; a `base` set (build
  toolchain, Ruby, QoL tools) always installs so cross-category builds don't break.
- **Idempotent** — re-running skips anything already present (apt/pip/gem/binaries),
  and `git pull`s the cloned tools instead of re-cloning. `--update` refreshes them
  on demand (pull + rebuild Qsafe + `pipx upgrade-all` + `gem update`).
- **Parallel prefetch** — the independent git repos for the selected categories are
  cloned concurrently (capped by `MAXJOBS`) before their build/install steps run, so
  the network-bound part overlaps instead of running one repo at a time. pip packages
  install in a single batched resolver pass.
- **Architecture-aware** — `dpkg --print-architecture` drives per-arch downloads. On
  `arm64`, tools without ARM builds (stegseek, pwninit) degrade to a clear
  source-build/cargo message rather than failing silently.
- **Robust downloads** — all fetches use `curl -fsSL --retry 3` so HTTP errors fail
  loudly instead of writing error pages to disk.
- **Non-interactive** — the Wireshark "allow non-root capture" prompt is pre-answered;
  apt runs with `DEBIAN_FRONTEND=noninteractive`. Without a TTY the menu is skipped and
  a full install runs, so CI and piped usage are unaffected.
- **Graceful failure tracking** — a failed tool is recorded (to a file, so failures from
  parallel jobs aren't lost), not fatal. At the end you get a ✓/✗ **verification table**
  scoped to the selected categories, plus a list of anything needing manual attention.
  The script exits non-zero if any tool failed (CI-friendly). `--verify-only` prints the
  table without installing.

## Logs

| File | Contents |
|------|----------|
| `~/.local/state/ctf-toolkit-setup/apt_install.log` | apt / gem / GitHub install output |
| `~/.local/state/ctf-toolkit-setup/pip_install.log` | pip install output |

Both are truncated at the start of each run.

## Post-install notes

- **Burp Suite Community** isn't in apt — grab it from
  <https://portswigger.net/burp/communitydownload>.
- **volatility3** installs as the command `vol`, not `volatility3`.
- **fd-find** is invoked as `fdfind`; **ripgrep** as `rg`.
- **nuclei** — run `nuclei -update-templates` once before first use.
- **RsaCtfTool** — run via `python3 ~/tools/RsaCtfTool/RsaCtfTool.py`.
- **CMDR** — adds a `cmdr` alias to your shell rc; open a new shell or `source` it first.
- **hashcracker** — installed via pipx into `~/.local/bin`; if `hashcracker` isn't found,
  run `pipx ensurepath` and restart your shell.
- **Qsafe** — needs `liboqs`, which the script builds from source into `/usr/local`.
  Skipped by `--no-extras`. If `qsafe` errors with a missing `liboqs.so`, run `sudo ldconfig`.
- **BackupHandler** — installed via pipx into `~/.local/bin` as `backup-handler`; if it
  isn't found, run `pipx ensurepath` and restart your shell.
- **Didier Stevens Suite** — cloned to `~/tools/DidierStevensSuite`; `pdfid`,
  `pdf-parser`, `oledump`, `zipdump`, and `base64dump` are exposed as wrappers in
  `/usr/local/bin`. Skipped by `--no-extras`.
- **seccomp-tools** — installed as a Ruby gem (part of the `--no-extras`-gated gem set);
  use `seccomp-tools dump ./binary` to read a challenge's syscall filter.
- **Go / pipx pentest tools** — `subfinder`, `dnsx`, `naabu`, `katana`, `gau`,
  `waybackurls`, `dalfox`, `gowitness`, `chisel`, `nxc`, `certipy`, `bloodhound-python`
  install into `~/.local/bin`. If a command isn't found, ensure that dir is on `PATH`
  (`pipx ensurepath`) and open a new shell. `naabu` needs `libpcap-dev` (installed) at
  build time.
- **ligolo-ng** — the proxy installs as `ligolo-proxy`; download the matching **agent**
  for the target host from the [ligolo-ng releases](https://github.com/nicocha30/ligolo-ng/releases).
- **responder / jwt_tool** — cloned to `~/tools` with a launcher on `PATH`
  (`responder`, `jwt_tool`).
- **CMDR packs** — the pentest tools pair with CMDR's `pentest-ad` / `pentest-web` /
  `pentest-recon` / `pentest-pivot` packs — load them with `cmdr --pack load pentest-ad`, etc.
- **ARM64** — use `qemu-x86_64 ./challenge` to run x86 challenge binaries.

## Verifying the install

The script prints a ✓/✗ table (scoped to the categories you installed) at the end. To
re-check at any time without reinstalling anything:

```bash
./ctf-toolkit-setup.sh --verify-only              # all categories
./ctf-toolkit-setup.sh --verify-only --only pwn   # just one category
```

## License

[MIT](LICENSE) © 2026 s-markakis
