# shellcheck shell=bash
# Receipts: start/stop tracking, work out what changed, and display it.

CUR_ID=""

cmd_begin() { # begin [-n NAME | NAME]
  local name=manual
  [[ ${1:-} == -n ]] && shift
  [[ -n ${1:-} ]] && name=$1
  [[ -f $DATA/active ]] && die "already tracking receipt #$(cat "$DATA/active"); run 'undoable end' first"
  mkdir -p "$DATA"
  local last
  last=$(receipt_ids | tail -n1)
  CUR_ID=$((${last:-0} + 1))
  mkdir -p "$DATA/$CUR_ID"
  printf 'name=%s\nstarted=%s\nstatus=tracking\n' "$name" "$(date '+%F %T')" >"$DATA/$CUR_ID/meta"
  echo "$CUR_ID" >"$DATA/active"
  note "taking the 'before' snapshot for #$CUR_ID ..."
  snapshot "$DATA/$CUR_ID/before"
}

cmd_end() {
  [[ -f $DATA/active ]] || die "nothing is being tracked (start with 'undoable begin')"
  local id
  id=$(cat "$DATA/active")
  note "taking the 'after' snapshot for #$id ..."
  snapshot "$DATA/$id/after"
  compute_changes "$DATA/$id"
  meta_set "$id" ended "$(date '+%F %T')"
  meta_set "$id" status "done"
  rm -f "$DATA/active"
  cmd_show "$id"
}

cmd_run() { # run [-n NAME] [--allow-changed] -- COMMAND...   or   run [...] URL [-- ARGS...]
  local name="" allow_changed=0
  while (($#)); do
    case $1 in
      -n) name=${2:?run: -n needs a name}; shift 2 ;;
      --allow-changed) allow_changed=1; shift ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  (($#)) || die "usage: undoable run [-n NAME] -- COMMAND...   or   undoable run [-n NAME] URL [-- ARGS...]"

  if ! is_url "$1"; then
    track_command "${name:-$(printf '%s' "$*" | cut -c1-40)}" "$(quote_cmd "$@")" "$@"
    return
  fi

  # An installer URL: fetch it once, check it against the last version seen.
  local url=$1
  shift
  [[ ${1:-} == -- ]] && shift
  fetch_installer "$url"
  if ! installer_status; then
    if ((!allow_changed)); then
      echo "  Tip: preview what the new version does first: undoable try $url"
      if [[ -t 0 ]]; then
        confirm "Run the changed installer for real anyway?" || { echo "Nothing was run."; return 1; }
      else
        die "not running a changed installer without asking; pass --allow-changed to run it anyway"
      fi
    fi
  fi
  run_installer "${name:-$(url_name "$url")}" "$url" "$INST_PREV_ID" "$@"
}

# run_installer NAME URL PREVIOUS-ID ARGS...: run the fetched script (INST_*) tracked,
# then record it and compare its behaviour with the previous receipt for this URL.
run_installer() {
  local name=$1 url=$2 prev=$3 rc=0
  shift 3
  track_command "$name" "$(quote_cmd "$url" "$@")" "$INST_INTERP" "$INST_FILE" "$@" || rc=$?
  installer_record "$CUR_ID"
  if [[ -n $prev ]]; then behaviour_diff "$prev" "$CUR_ID"; fi
  return "$rc"
}

# track_command NAME SHOWN-COMMAND COMMAND...: run COMMAND between two snapshots.
track_command() {
  local name=$1 shown=$2 rc=0
  shift 2
  cmd_begin "$name"
  meta_set "$CUR_ID" command "$shown"
  trap ':' INT # Ctrl+C stops the installer, but we still take the 'after' snapshot
  "$@" || rc=$?
  trap - INT
  meta_set "$CUR_ID" exit_code "$rc"
  cmd_end
  return "$rc"
}

# The command as you'd type it: words with spaces or shell symbols get quotes,
# so  bash -c "curl ... | bash"  is shown (and can be copied) as such.
quote_cmd() {
  local a out=()
  for a in "$@"; do
    if [[ $a =~ ^[A-Za-z0-9_./:=@%+,-]+$ ]]; then
      out+=("$a")
    elif [[ $a != *\'* ]]; then
      out+=("'$a'")
    else
      out+=("$(printf '%q' "$a")")
    fi
  done
  printf '%s' "${out[*]}"
}

compute_changes() { # compute_changes RECEIPT_DIR
  local d=$1 ch=$1/changes f p
  mkdir -p "$ch/rc"

  # Compare the two file listings: new paths, changed regular files, vanished paths.
  awk -F'\t' -v C="$ch/created.tsv" -v M="$ch/modified.txt" -v D="$ch/deleted.txt" "$AWK_PATHOF"'
    NR == FNR { b[pathof($0)] = $1 FS $2 FS $3; next }
    { p = pathof($0); cur = $1 FS $2 FS $3
      if (!(p in b)) print > C
      else { if ($1 == "f" && b[p] != cur) print p > M; delete b[p] } }
    END { for (p in b) print p > D }' "$d/before/files.tsv" "$d/after/files.tsv"
  touch "$ch/created.tsv" "$ch/modified.txt" "$ch/deleted.txt"
  LC_ALL=C sort -t$'\t' -k4 -o "$ch/created.tsv" "$ch/created.tsv"
  LC_ALL=C sort -o "$ch/modified.txt" "$ch/modified.txt"
  LC_ALL=C sort -o "$ch/deleted.txt" "$ch/deleted.txt"

  # Startup files that existed before and changed: keep a line-level diff.
  : >"$ch/rc.list"
  for f in "${RC_FILES[@]}"; do
    [[ -f $d/before/rc/$f && -f $d/after/rc/$f ]] || continue
    cmp -s "$d/before/rc/$f" "$d/after/rc/$f" && continue
    mkdir -p "$ch/rc/$(dirname "$f")"
    diff -u "$d/before/rc/$f" "$d/after/rc/$f" >"$ch/rc/$f.diff" || true
    echo "$f" >>"$ch/rc.list"
    grep -vxF "$HOME/$f" "$ch/modified.txt" >"$ch/m.tmp" || true
    mv "$ch/m.tmp" "$ch/modified.txt"
  done

  for p in $PROBES; do
    LC_ALL=C comm -13 "$d/before/$p.txt" "$d/after/$p.txt" >"$ch/$p.added"
    LC_ALL=C comm -23 "$d/before/$p.txt" "$d/after/$p.txt" >"$ch/$p.removed"
  done

  # The full listings can be tens of MB; the diff is all a receipt needs.
  rm -f "$d/before/files.tsv" "$d/after/files.tsv"
}

# One-line summary, used by list and the menu.
receipt_summary() {
  local ch=$DATA/$1/changes n rc
  n=$(awk -F'\t' '$1 != "d"' "$ch/created.tsv" | wc -l)
  rc=$(wc -l <"$ch/rc.list")
  printf '%d files' "$n"
  ((rc)) && printf ', %d startup' "$rc"
  local p c
  for p in cron units ports pkgs; do
    [[ -f $ch/$p.added ]] || continue
    c=$(wc -l <"$ch/$p.added")
    if ((c)); then printf ', %d %s' "$c" "$p"; fi
  done
  return 0
}

cmd_list() {
  local ids
  ids=$(receipt_ids)
  [[ -n $ids ]] || { echo "No receipts yet. Try: undoable run -- <install command>"; return 0; }
  printf '%s%-4s %-28s %-17s %-9s %s%s\n' "$C_B" ID NAME STARTED STATUS CHANGES "$C_0"
  local id st sum
  for id in $ids; do
    st=$(meta_get "$id" status)
    sum="-"
    [[ -d $DATA/$id/changes ]] && sum=$(receipt_summary "$id")
    printf '%-4s %-28.28s %-17.16s %-9s %s\n' "$id" "$(meta_get "$id" name)" "$(meta_get "$id" started)" "$st" "$sum"
  done
}

cmd_show() {
  require_receipt "${1:-}"
  local id=$1 ch=$DATA/$1/changes f line n
  printf '%sInstall receipt #%s — %s%s\n' "$C_B" "$id" "$(meta_get "$id" name)" "$C_0"
  printf '%s  started %s · status %s' "$C_DIM" "$(meta_get "$id" started)" "$(meta_get "$id" status)"
  [[ -n $(meta_get "$id" command) ]] &&
    printf ' · exit %s\n  command: %s' "$(meta_get "$id" exit_code)" "$(meta_get "$id" command)"
  printf '%s\n' "$C_0"
  if [[ $(meta_get "$id" status) == preview ]]; then
    printf '%sPREVIEW%s ran in a sandbox (%s mode): this is what it would change. Nothing on your machine was changed.\n' \
      "$C_WARN" "$C_0" "$(meta_get "$id" sandbox)"
  fi

  echo "Files"
  # Group created entries under their top-most newly created folder. Four or more
  # new files side by side in a folder that already existed (man pages, a package's
  # bookkeeping) become one line: "+ /usr/share/man/man1/*  (17 files, ...)".
  awk -F'\t' -v home="$HOME" -v A="$C_ADD" -v Z="$C_0" "$AWK_PATHOF"'
    function short(p) { return (index(p, home "/") == 1) ? "~" substr(p, length(home) + 1) : p }
    function parent(p) { sub(/\/[^\/]*$/, "", p); return p }
    { p = pathof($0); t[p] = $1; s[p] = $2; order[++n] = p }
    END {
      for (i = 1; i <= n; i++) {
        p = order[i]; top = p
        while (parent(top) in t) top = parent(top)
        if (!(top in seen)) { seen[top] = 1; tops[++m] = top; cnt[top] = 0 }
        if (t[p] != "d") { cnt[top]++; sz[top] += s[p] }
      }
      for (i = 1; i <= m; i++)
        if (t[tops[i]] != "d") { par = parent(tops[i]); fc[par]++; fsz[par] += s[tops[i]] }
      for (i = 1; i <= m; i++) {
        top = tops[i]
        if (t[top] == "d") {
          printf "  %s+%s %s/  (%d files, %.1f MB)\n", A, Z, short(top), cnt[top], sz[top] / 1048576
        } else if (fc[par = parent(top)] >= 4) {
          if (!(par in grouped)) {
            grouped[par] = 1
            printf "  %s+%s %s/*  (%d files, %.1f MB)\n", A, Z, short(par), fc[par], fsz[par] / 1048576
          }
        } else {
          printf "  %s+%s %s\n", A, Z, short(top)
        }
      }
      if (!m) print "  (no new files)"
    }' "$ch/created.tsv"
  while IFS= read -r f; do printf '  %s~%s %s (changed)\n' "$C_MOD" "$C_0" "$(tilde "$f")"; done <"$ch/modified.txt"
  while IFS= read -r f; do printf '  %s-%s %s (deleted)\n' "$C_DEL" "$C_0" "$(tilde "$f")"; done <"$ch/deleted.txt"

  if [[ -s $ch/rc.list ]]; then
    echo "Shell startup files"
    while IFS= read -r f; do
      printf '  %s~%s ~/%s\n' "$C_MOD" "$C_0" "$f"
      n=0
      while IFS= read -r line; do
        ((++n > 8)) && { printf '      %s...%s\n' "$C_DIM" "$C_0"; break; }
        case $line in
          +*) printf '      %s%s%s\n' "$C_ADD" "$line" "$C_0" ;;
          -*) printf '      %s%s%s\n' "$C_DEL" "$line" "$C_0" ;;
        esac
      done < <(grep -E '^[+-]' "$ch/rc/$f.diff" | grep -vE '^(\+\+\+|---) ')
    done <"$ch/rc.list"
  fi

  local p label shown=0
  for p in path cron units ports pkgs; do
    [[ -s $ch/$p.added ]] || continue
    ((shown++)) || echo "System"
    case $p in path) label="PATH entry" ;; cron) label="cron job" ;; units) label="service" ;;
      ports) label="listening" ;; pkgs) label="package" ;; esac
    while IFS= read -r line; do
      line=$(tilde "$line")
      printf '  %s+%s %-10s %s\n' "$C_ADD" "$C_0" "$label" "${line//"$HOME"\//\~/}"
    done <"$ch/$p.added"
  done
  if [[ -s $ch/procs.txt ]]; then
    ((shown++)) || echo "System"
    while IFS= read -r line; do
      printf '  %s+%s %-10s %s %s(stopped when the sandbox closed)%s\n' "$C_ADD" "$C_0" "process" \
        "$(cut -c1-60 <<<"$line")" "$C_DIM" "$C_0"
    done <"$ch/procs.txt"
  fi

  local outside warn=()
  outside=$(awk -F'\t' -v home="$HOME/" "$AWK_PATHOF"' index(pathof($0), home) != 1' "$ch/created.tsv" | wc -l)
  ((outside)) && warn+=("$outside items created outside your home folder (the installer used sudo)")
  [[ -s $ch/rc.list ]] && warn+=("it changed your shell startup files")
  [[ -s $ch/cron.added ]] && warn+=("it added scheduled jobs that will keep running")
  [[ -s $ch/ports.added ]] && warn+=("something started listening on the network")
  [[ -s $ch/procs.txt ]] && warn+=("it leaves programs running in the background")
  if ((${#warn[@]})); then
    echo "Heads up"
    for line in "${warn[@]}"; do printf '  %s!%s %s\n' "$C_WARN" "$C_0" "$line"; done
  fi
  return 0
}

cmd_forget() { # forget ID [-y]
  local id=${1:-} yes=${2:-}
  [[ $id =~ ^[0-9]+$ && -d $DATA/$id ]] || die "no receipt #$id"
  [[ -f $DATA/active && $(cat "$DATA/active") == "$id" ]] && rm -f "$DATA/active"
  [[ $yes == -y ]] || confirm "Delete receipt #$id? The installed files stay; you just can't revert them any more." || return 0
  rm -rf -- "${DATA:?}/$id"
  echo "Deleted receipt #$id."
}
