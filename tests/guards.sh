#!/usr/bin/env bash
# Cheap regression guards for ctf-toolkit-setup.sh. This installer can't run
# hermetically (it sudo-installs packages), so these assert that the classes of
# bug fixed stay fixed, rather than exercising the install itself.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
S=ctf-toolkit-setup.sh
fail=0

pass() { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; fail=1; }

# Code only: strip whole-line comments so a pattern named in a comment does not
# trip a "must not contain" guard.
code() { grep -vE '^[[:space:]]*#' "$S"; }

# $1 label, $2 regex that must NOT appear in code.
absent() { if code | grep -qE "$2"; then bad "$1"; else pass "$1"; fi; }
# $1 label, $2 regex that MUST appear (anywhere).
present() { if grep -qE "$2" "$S"; then pass "$1"; else bad "$1"; fi; }

if bash -n "$S"; then pass "syntax"; else bad "syntax"; fi

# Scratch files must not use predictable world-writable /tmp names (symlink race
# under sudo); a random session dir / user state dir is used instead.
absent  "no predictable /tmp log/deb paths" '"/tmp/(ctf_|\$\{name\})'
# curl-to-bash must not swallow a download failure (empty script exits 0).
absent  "no bash -c \$(curl ...) pattern"   'bash -c "\$\(.*curl'
# An interrupt must actually stop the run, not just clean up and resume.
present "INT/TERM traps exit"               'trap .cleanup; exit'
# Repo was renamed SP1R4 -> s-markakis; stale URLs 404.
absent  "no stale SP1R4 URLs"               'github\.com/SP1R4/'

if [ "$fail" -eq 0 ]; then echo "ALL GUARDS PASS"; else echo "GUARDS FAILED"; fi
exit "$fail"
