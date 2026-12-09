# shellcheck shell=bash
# undoable try: run an installer in a sandbox and show what it *would* change.
#
# The installer runs in its own mount and process namespaces, on an overlay
# filesystem: it sees your real files, but everything it writes lands in a
# temporary layer in memory, and the real files stay untouched. When it ends,
# that layer *is* the list of changes, and closing the namespace throws it
# away and stops any background process the installer left running.
#
#  full mode (root):  the whole filesystem is overlaid and the installer runs
#                     chrooted into it, so even sudo, /usr/local, /etc, cron
#                     and apt changes are captured.
#  home mode (others): your home folder is overlaid, inside a user namespace.
#                     The installer can't write system folders (it has no
#                     real root rights), so those attempts just fail.

# Folders that need their own overlay in full mode when they're separate filesystems.
TRY_SEPARATE=(/home /root /tmp /var /usr /usr/local /opt /srv /etc)
# Outside your home folder, changes here are temporary files, logs and package-manager
# bookkeeping (locks, backups), not what an install did.
TRY_NOISE_RE='^/(tmp|var/tmp|var/log|var/cache|run|proc|sys|dev)/|^/var/lib/dpkg/(lock|lock-frontend|status-old|triggers/Lock)$|^/var/lib/apt/extended_states$'

sandbox_mode() { if ((EUID == 0)); then echo full; else echo home; fi; }

# Prints why a sandbox can't be built here, if it can't.
sandbox_check() {
  command -v unshare >/dev/null || { echo "unshare is missing (install util-linux)"; return 1; }
  local err args=(--mount)
  ((EUID == 0)) || args=(--user --map-root-user --mount)
  if ! err=$(unshare "${args[@]}" true 2>&1); then
    echo "this system doesn't allow sandboxes here (${err:-unshare failed}); use 'undoable run' instead"
    return 1
  fi
}

cmd_try() { # try [-n NAME] [--apply | --no-apply] -- COMMAND...   or   try [...] URL [-- ARGS...]
  local name="" apply=ask
  while (($#)); do
    case $1 in
      -n) name=${2:?try: -n needs a name}; shift 2 ;;
      --apply) apply=yes; shift ;;
      --no-apply) apply=no; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  (($#)) || die "usage: undoable try [-n NAME] [--apply | --no-apply] -- COMMAND...   or   undoable try URL [-- ARGS...]"
  local why
  why=$(sandbox_check) || die "$why"
  [[ -f $DATA/active ]] && die "receipt #$(cat "$DATA/active") is still recording; finish it with 'undoable end' first"

  # An installer URL: fetch it once and say whether it changed since last time.
  # (A change is only a warning here: this is a sandbox.) The preview, and the
  # real install if you say yes, both run this exact downloaded copy.
  local url="" shown prev=""
  local -a uargs=()
  if is_url "$1"; then
    url=$1
    shift
    [[ ${1:-} == -- ]] && shift
    uargs=("$@")
    fetch_installer "$url"
    installer_status || true
    prev=$INST_PREV_ID
    name=${name:-$(url_name "$url")}
    shown=$(quote_cmd "$url" "$@")
    set -- "$INST_INTERP" "$INST_FILE" "$@"
  else
    name=${name:-$(printf '%s' "$*" | cut -c1-40)}
    shown=$(quote_cmd "$@")
  fi

  local last id d sb mode T rc=0
  mkdir -p "$DATA"
  last=$(receipt_ids | tail -n1)
  id=$((${last:-0} + 1))
  d=$DATA/$id
  sb=$d/sandbox
  mkdir -p "$d/changes/rc" "$sb"
  mode=$(sandbox_mode)
  printf 'name=%s\nstarted=%s\nstatus=tracking\n' "$name" "$(date '+%F %T')" >"$d/meta"
  meta_set "$id" command "$shown"
  meta_set "$id" sandbox "$mode"

  probe_path | LC_ALL=C sort -u >"$sb/path.before"
  note "running in a sandbox ($mode mode): nothing on your machine will change ..."

  T=$(mktemp -d /tmp/undoable-try.XXXXXX)
  local ns=(--mount --propagation private --pid --fork --mount-proc)
  [[ $mode == home ]] && ns=(--user --map-root-user "${ns[@]}")
  # The sandbox reports back through files opened here, before it starts,
  # so its writes reach the real disk even though its own view is overlaid.
  trap ':' INT
  unshare "${ns[@]}" bash "$UNDOABLE_SELF" __sandbox "$mode" "$T" -- "$@" \
    3>"$sb/manifest.tsv" 4>"$sb/after.tar" 5>"$sb/path.after" 6>"$sb/procs.txt" 7>"$sb/exit" || true
  trap - INT
  rmdir "$T" 2>/dev/null || true

  if [[ ! -s $sb/exit ]]; then
    rm -rf -- "${d:?}"
    die "the sandbox couldn't be set up (see the message above); use 'undoable run' instead"
  fi
  rc=$(cat "$sb/exit")
  meta_set "$id" exit_code "$rc"
  try_changes "$d"
  meta_set "$id" ended "$(date '+%F %T')"
  meta_set "$id" status preview
  [[ -n $url ]] && installer_record "$id"
  cmd_show "$id"
  [[ -n $prev ]] && behaviour_diff "$prev" "$id"

  local go=0
  case $apply in
    yes) go=1 ;;
    ask) if [[ -t 0 ]] && confirm "Install it for real now? (tracked, so you can revert it)"; then go=1; fi ;;
  esac
  if ((go)); then
    echo
    if [[ -n $url ]]; then
      # The same downloaded copy, so the real install can be checked against the preview.
      run_installer "$name" "$url" "$id" "${uargs[@]}"
    else
      cmd_run -n "$name" -- "$@"
    fi
    return
  fi
  if [[ -n $url ]]; then
    echo "Nothing was installed. To install it for real later: undoable run $shown"
  else
    echo "Nothing was installed. To install it for real later: undoable run -n $(quote_cmd "$name") -- $shown"
  fi
  return "$rc"
}

sandbox_fail() { printf 'undoable: sandbox: %s\n' "$*" >&2; exit 125; }

# Runs inside the new namespaces (as root there). MODE T -- COMMAND...
sandbox_inner() {
  local mode=$1 T=$2 opt="" root="" i=0 p rv rc=0
  shift 2
  [[ ${1:-} == -- ]] && shift
  local -a layers=()
  mount -t tmpfs -o mode=0700 tmpfs "$T" || sandbox_fail "can't create the in-memory layer"
  [[ $mode == home ]] && opt=",userxattr"

  ovl() { # ovl LOWER TARGET: show LOWER at TARGET, with writes going to a new layer
    i=$((i + 1))
    mkdir -p "$T/u$i" "$T/w$i"
    mount -t overlay overlay -o "lowerdir=$1,upperdir=$T/u$i,workdir=$T/w$i$opt" "$2" ||
      sandbox_fail "can't overlay $1"
    layers+=("$1"$'\t'"$T/u$i")
  }

  if [[ $mode == full ]]; then
    root=$T/root
    mkdir "$root"
    ovl / "$root"
    for p in "${TRY_SEPARATE[@]}"; do
      if [[ -d $p ]] && mountpoint -q "$p"; then ovl "$p" "$root$p"; fi
    done
    for p in dev proc sys; do mount --rbind "/$p" "$root/$p"; done
    # A fresh /run: cuts the installer off from the real systemd and D-Bus.
    mount -t tmpfs tmpfs "$root/run"
    # DNS: resolv.conf often points into /run or /mnt/wsl, which the overlay doesn't show.
    rv=$(readlink -f /etc/resolv.conf)
    if [[ -f $rv && $rv != /etc/resolv.conf ]]; then
      p=$(dirname "$rv")
      [[ $p == /run || $p == /run/* ]] || mount -t tmpfs tmpfs "$root$p"
      mkdir -p "$root$p"
      touch "$root$rv"
      mount --bind "$rv" "$root$rv"
    fi
    # shellcheck disable=SC2016  # $1 and $@ belong to the shell started inside the sandbox
    chroot "$root" /bin/sh -c 'cd "$1" 2>/dev/null || cd /; shift; exec "$@"' sh "$PWD" "$@" || rc=$?
  else
    ovl "$HOME" "$HOME"
    "$@" || rc=$?
  fi

  # Report back. The installer has finished; anything still running is listed
  # and then stopped when this namespace closes.
  ps -eo pid=,args= | awk '$1 != 1 && $2 !~ /^(ps|awk)$/ { $1 = ""; sub(/^ /, ""); print }' >&6 || true
  PROBE_CHROOT=$root probe_path >&5

  local entry lower upper
  for entry in "${layers[@]}"; do
    lower=${entry%%$'\t'*}
    upper=${entry#*$'\t'}
    find "$upper" -mindepth 1 -printf '%y\t%s\t%T@\t%P\n' |
      awk -F'\t' -v L="${lower%/}" "$AWK_PATHOF"'{ print $1 "\t" $2 "\t" $3 "\t" L "/" pathof($0) }'
  done >&3

  # Copies of the few changed files the receipt needs in full.
  mkdir -p "$T/export"
  local wanted=() f best rel
  for f in "${RC_FILES[@]}"; do wanted+=("$HOME/$f"); done
  wanted+=(/var/lib/dpkg/status /var/spool/cron/crontabs/"${SUDO_USER:-$(id -un)}")
  for f in "${wanted[@]}"; do
    best=""
    for entry in "${layers[@]}"; do # the deepest layer that contains this path
      lower=${entry%%$'\t'*}
      if [[ $lower == / || $f == "$lower"/* ]] && ((${#lower} >= ${#best})); then
        best=$lower upper=${entry#*$'\t'}
      fi
    done
    [[ -n $best ]] || continue
    rel=${f#"${best%/}"/}
    if [[ -f $upper/$rel ]]; then
      mkdir -p "$T/export$(dirname "$f")"
      cp "$upper/$rel" "$T/export$f"
    fi
  done
  tar -C "$T/export" -cf - . >&4
  echo "$rc" >&7
}

# Turn the sandbox's report into a normal receipt (changes/*), for show/list.
try_changes() {
  local d=$1 sb=$1/sandbox ch=$1/changes type size mtime path f n
  : >"$ch/created.tsv"
  : >"$ch/modified.txt"
  : >"$ch/deleted.txt"
  while IFS=$'\t' read -r type size mtime path; do
    if [[ $path != "$HOME"/* ]]; then
      [[ $path =~ $TRY_NOISE_RE ]] && continue
    else
      if [[ $path == "$DATA" || $path == "$DATA"/* ]]; then continue; fi
      for n in "${NOISE[@]}"; do
        if [[ $path == "$HOME/$n" ]]; then continue 2; fi
      done
    fi
    case $type in
      c) # an overlay "whiteout": the installer deleted this
        if [[ -e $path || -L $path ]]; then echo "$path" >>"$ch/deleted.txt"; fi ;;
      d) [[ -d $path ]] || printf '%s\t%s\t%s\t%s\n' "$type" "$size" "$mtime" "$path" >>"$ch/created.tsv" ;;
      *)
        if [[ -e $path || -L $path ]]; then
          if [[ $type == f ]]; then echo "$path" >>"$ch/modified.txt"; fi
        else
          printf '%s\t%s\t%s\t%s\n' "$type" "$size" "$mtime" "$path" >>"$ch/created.tsv"
        fi
        ;;
    esac
  done <"$sb/manifest.tsv"

  mkdir -p "$sb/after"
  tar -C "$sb/after" -xf "$sb/after.tar" 2>/dev/null || true

  # Startup files: a line-level diff, like a tracked install.
  : >"$ch/rc.list"
  for f in "${RC_FILES[@]}"; do
    [[ -f $sb/after$HOME/$f && -f $HOME/$f ]] || continue
    mkdir -p "$ch/rc/$(dirname "$f")"
    diff -u "$HOME/$f" "$sb/after$HOME/$f" >"$ch/rc/$f.diff" || true
    echo "$f" >>"$ch/rc.list"
    try_unlist "$ch/modified.txt" "$HOME/$f"
  done

  # Cron jobs: lines added to your crontab.
  : >"$ch/cron.added"
  f=/var/spool/cron/crontabs/${SUDO_USER:-$(id -un)}
  if [[ -f $sb/after$f ]]; then
    LC_ALL=C comm -13 <(grep -v '^#' "$f" 2>/dev/null | LC_ALL=C sort -u) \
      <(grep -v '^#' "$sb/after$f" | LC_ALL=C sort -u) >"$ch/cron.added"
    try_unlist "$ch/modified.txt" "$f"
  fi

  # apt packages: installed after, but not before.
  : >"$ch/pkgs.added"
  if [[ -f $sb/after/var/lib/dpkg/status ]]; then
    LC_ALL=C comm -13 <(try_installed /var/lib/dpkg/status) <(try_installed "$sb/after/var/lib/dpkg/status") >"$ch/pkgs.added"
  fi

  # Services: a new link in a *.wants folder means a unit was enabled.
  awk -F'\t' "$AWK_PATHOF"'{ p = pathof($0) }
    p ~ /\/systemd\/(system|user)\/[^\/]+\.wants\/[^\/]+$/ {
      n = split(p, a, "/"); scope = (p ~ /\/systemd\/user\//) ? "user" : "system"
      print scope, a[n], "enabled" }' "$ch/created.tsv" | LC_ALL=C sort -u >"$ch/units.added"

  LC_ALL=C comm -13 "$sb/path.before" <(LC_ALL=C sort -u "$sb/path.after") >"$ch/path.added"
  : >"$ch/ports.added"
  cp "$sb/procs.txt" "$ch/procs.txt"

  LC_ALL=C sort -t$'\t' -k4 -o "$ch/created.tsv" "$ch/created.tsv"
  LC_ALL=C sort -o "$ch/modified.txt" "$ch/modified.txt"
  LC_ALL=C sort -o "$ch/deleted.txt" "$ch/deleted.txt"
  rm -rf "$sb/after" "$sb/after.tar" "$sb/manifest.tsv"
}

try_unlist() { grep -vxF "$2" "$1" >"$1.tmp" || true; mv "$1.tmp" "$1"; }

try_installed() { # package names marked installed in a dpkg status file
  awk '/^Package: / { p = $2 } /^Status: .* installed$/ { print p }' "$1" | LC_ALL=C sort -u
}
