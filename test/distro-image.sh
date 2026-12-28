#!/usr/bin/env bash
# distro-image.sh - run the real setup-user.sh, as root, inside a real distro
# image, and check the account it makes. Images have the distro's own sudo,
# shadow and PAM packages, which the stand-ins in run-tests.sh cannot show.
#
#   docker run --rm -v "$PWD:/repo:ro" fedora bash /repo/test/distro-image.sh
#
# It creates an account and changes /etc: only for throwaway containers.
set -uo pipefail
if [ ! -e /.dockerenv ] || [ "$(id -u)" != 0 ]; then
    echo "distro-image.sh: only as root in a throwaway container" >&2
    exit 2
fi
REPO=$(cd "$(dirname "$0")/.." && pwd)
U=dev PW='P@ss!w^rd %x% "q"'
pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "  FAIL: $1"; }
# Runs as the new account. perl or python would do, but no image has them all;
# every one has chroot (coreutils). stderr goes to a file: sudo's first-time
# lecture is no result.
as_user() { chroot --userspec="$U:$(id -g "$U")" --groups="$(id -G "$U" | tr ' ' ,)" / env HOME="/home/$U" USER="$U" LOGNAME="$U" "$@" 2>/tmp/err; }
setup() { USER_B64=$(printf '%s' "$U" | base64 -w0) PASS_B64=$(printf '%s' "$PW" | base64 -w0) SUDO_MODE="$1" bash "$REPO/setup-user.sh"; }

# Images come without sudo and setup-user.sh installs it. A package server that
# is down for a moment is not what this tests: a few tries, and show why.
for try in 1 2 3; do
    setup nopasswd > /tmp/out 2>&1
    if command -v sudo >/dev/null; then break; fi
    echo "--- sudo was not installed (try $try):"; tail -15 /tmp/out; sleep 20
done

# Twice each: a re-run must switch the mode and change nothing else.
for mode in nopasswd password password nopasswd; do
    echo "=== $(. /etc/os-release; echo "$PRETTY_NAME"): sudo $mode ==="
    if setup "$mode" > /tmp/out 2>&1; then ok; else bad "setup-user.sh failed: $(tail -5 /tmp/out)"; break; fi
    if [ "$(id -u "$U")" -ge 1000 ] && [ -d "/home/$U" ]; then ok; else bad "account: $(getent passwd "$U")"; fi
    if [ "$(grep -c "^default=$U\$" /etc/wsl.conf)" = 1 ]; then ok; else bad "wsl.conf: $(cat /etc/wsl.conf)"; fi
    if visudo -cf "/etc/sudoers.d/$U" >/tmp/out 2>&1; then ok; else bad "visudo: $(cat /tmp/out)"; fi
    if out=$(as_user sudo -k -n id -u) && [ "$out" = 0 ]; then free=yes; else free=no; fi
    if [ "$mode$free" = nopasswdyes ] || [ "$mode$free" = passwordno ]; then ok; else bad "sudo without a password: $free ($out $(cat /tmp/err))"; fi
    out=$(printf '%s\n' "$PW" | as_user sudo -k -S -p '[%p] ' id -u)
    if [ "$out" = 0 ]; then ok; else bad "sudo with the account's password: $out $(tail -3 /tmp/err)"; fi
    if out=$(printf 'wrong\n' | as_user sudo -k -S -p '' id -u) && [ "$mode" = password ]; then bad "sudo took a wrong password"; else ok; fi
done
echo " DISTRO IMAGE RESULTS: $pass passed, $fail failed"
[ "$fail" = 0 ]
