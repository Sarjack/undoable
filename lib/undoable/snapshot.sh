# shellcheck shell=bash
# Snapshots: a picture of the machine taken before and after an install.

# PATH as a fresh login shell would see it. setsid keeps the interactive shell
# from grabbing the terminal (it would stop and hang), and timeout guards
# against startup files that never finish.
# Set PROBE_CHROOT to look from inside a sandbox's root folder instead.
probe_path() {
  local -a in_root=()
  [[ -n ${PROBE_CHROOT:-} ]] && in_root=(chroot "$PROBE_CHROOT")
  # Ubuntu's login scripts create ~/.motd_shown. If this probe is what created it,
  # remove it again: checking must not change anything.
  local motd=${PROBE_CHROOT:-}$HOME/.motd_shown had=0
  [[ -e $motd ]] && had=1
  # shellcheck disable=SC2016  # $PATH must expand in the new shell, not this one
  timeout -k 2 15 setsid "${in_root[@]}" env -i HOME="$HOME" USER="${USER:-}" TERM=dumb \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    bash -lic 'printf "__UPATH__%s\n" "$PATH"' </dev/null 2>/dev/null |
    sed -n 's/^__UPATH__//p' | tr ':' '\n' || true
  ((had)) || rm -f "$motd"
}

probe_cron() { crontab -l 2>/dev/null || true; }

# "scope unit state", for user and system units.
probe_units() {
  command -v systemctl >/dev/null || return 0
  timeout 10 systemctl --user list-unit-files --no-legend --no-pager 2>/dev/null |
    awk '{ print "user", $1, $2 }' || true
  timeout 10 systemctl list-unit-files --no-legend --no-pager 2>/dev/null |
    awk '{ print "system", $1, $2 }' || true
}

# "proto address process" for every listening socket.
probe_ports() {
  command -v ss >/dev/null || return 0
  ss -tulnpH 2>/dev/null | awk '{ print $1, $5, $7 }' || true
}

probe_pkgs() {
  command -v dpkg-query >/dev/null || return 0
  # shellcheck disable=SC2016  # ${Package} is dpkg's format syntax, not a shell variable
  dpkg-query -W -f='${Package}\n' 2>/dev/null || true
}

snapshot() { # snapshot OUT_DIR
  local out=$1 p f root
  mkdir -p "$out/rc"

  # Probes first: the PATH probe starts a login shell, which may itself touch
  # files (Ubuntu's .motd_shown). Running it before the file listing keeps
  # those out of the receipt.
  for p in $PROBES; do
    "probe_$p" | LC_ALL=C sort -u >"$out/$p.txt"
  done

  for f in "${RC_FILES[@]}"; do
    [[ -f $HOME/$f ]] || continue
    mkdir -p "$out/rc/$(dirname "$f")"
    cp -p "$HOME/$f" "$out/rc/$f"
  done

  local prune=(-path "$DATA")
  for f in "${NOISE[@]}"; do prune+=(-o -path "$HOME/$f"); done
  local -a roots
  # shellcheck disable=SC2153  # ROOTS is set in common.sh
  IFS=: read -ra roots <<<"$ROOTS"
  for root in "${roots[@]}"; do
    [[ -d $root ]] || continue
    # -xdev: stay on one filesystem (don't wander into mounts).
    # Names containing a newline would break the line-based format; skip them.
    find "$root" -xdev \( "${prune[@]}" -o -name $'*\n*' \) -prune \
      -o -printf '%y\t%s\t%T@\t%p\n' 2>/dev/null || true
  done >"$out/files.tsv"
}
