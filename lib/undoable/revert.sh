# shellcheck shell=bash disable=SC2088,SC2030,SC2031
# Revert: undo what a receipt recorded, as safely as possible.
# (SC2088: "~/" is printed for display on purpose. SC2030/SC2031: the dry-run
#  preview sets R_DRY inside a subshell on purpose, so it can't leak out.)
#
# Safety rules:
#  - a file the install created is removed only if it is unchanged since then
#    (same type, size and modification time); --force overrides this
#  - folders are removed only when empty, so anything you added stays
#  - startup files are patched in reverse: only the installer's lines go, lines
#    you added later stay; the current version is backed up first
#  - anything that needs root goes into a script for you to review, never run
#    silently (packages always go there, even when running as root)

R_DRY=0 R_FORCE=0
R_ROOT=()

# rline LABEL COLOR TEXT
rline() { printf '  %s%-12s%s %s\n' "$2" "$1" "$C_0" "$3"; }
verb() { ((R_DRY)) && printf '%s' "$1" || printf '%s' "$2"; }

# Run a command that needs root: directly if we are root, else queue it.
as_root() {
  local cmd=$1
  if ((EUID == 0)) && ((!R_DRY)); then
    eval "$cmd"
  else
    R_ROOT+=("$cmd")
  fi
}

revert_services() {
  local ch=$1 scope unit state
  [[ -s $ch/units.added ]] || return 0
  while read -r scope unit state; do
    [[ $state == enabled ]] || continue
    if [[ $scope == user ]]; then
      ((R_DRY)) || systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
      rline "$(verb 'disable' 'disabled')" "$C_DEL" "user service $unit"
    else
      as_root "systemctl disable --now $(printf '%q' "$unit")"
      rline "$(verb 'disable' 'disabled')" "$C_DEL" "system service $unit"
    fi
  done <"$ch/units.added"
}

revert_cron() {
  local d=$1 ch=$1/changes
  [[ -s $ch/cron.added ]] || return 0
  if ((!R_DRY)); then
    crontab -l >"$d/crontab.before-revert" 2>/dev/null || true
    # Remove each line the installer added, once; keep everything else.
    awk 'NR == FNR { rm[$0]++; next } ($0 in rm) && rm[$0] > 0 { rm[$0]--; next } { print }' \
      "$ch/cron.added" "$d/crontab.before-revert" | crontab -
  fi
  while IFS= read -r line; do rline "$(verb 'remove' 'removed')" "$C_DEL" "cron job $line"; done <"$ch/cron.added"
}

revert_rc() {
  local d=$1 ch=$1/changes f cur
  while IFS= read -r f; do
    cur=$HOME/$f
    if [[ ! -f $cur ]]; then
      rline "skip" "$C_DIM" "~/$f (no longer exists)"
    elif cmp -s "$cur" "$d/after/rc/$f"; then
      # Untouched since the install: put the old version back exactly.
      if ((!R_DRY)); then
        mkdir -p "$d/rc-backup/$(dirname "$f")" && cp -p "$cur" "$d/rc-backup/$f"
        cat "$d/before/rc/$f" >"$cur"
      fi
      rline "$(verb 'restore' 'restored')" "$C_ADD" "~/$f"
    elif patch --dry-run -R -s -f --no-backup-if-mismatch "$cur" <"$ch/rc/$f.diff" >/dev/null 2>&1; then
      # You edited it since: take out only the installer's lines.
      if ((!R_DRY)); then
        mkdir -p "$d/rc-backup/$(dirname "$f")" && cp -p "$cur" "$d/rc-backup/$f"
        patch -R -s -f --no-backup-if-mismatch "$cur" <"$ch/rc/$f.diff" >/dev/null
      fi
      rline "$(verb 'unpatch' 'unpatched')" "$C_ADD" "~/$f (your later edits are kept)"
    else
      rline "CONFLICT" "$C_WARN" "~/$f: the installer's lines were changed; remove them by hand:"
      grep -E '^\+[^+]' "$ch/rc/$f.diff" | sed 's/^+/      /'
    fi
  done <"$ch/rc.list"
}

revert_files() {
  local ch=$1 type size mtime path cur n_kept=0 left
  # Files and links first, deepest paths first.
  while IFS=$'\t' read -r type size mtime path; do
    [[ $type == d ]] && continue
    if [[ ! -e $path && ! -L $path ]]; then
      continue # already gone
    fi
    cur=$(find "$path" -maxdepth 0 -printf '%y\t%s\t%T@' 2>/dev/null || true)
    if [[ $cur != "$type"$'\t'"$size"$'\t'"$mtime" ]] && ((!R_FORCE)); then
      rline "keep" "$C_WARN" "$(tilde "$path") (changed since the install; --force removes it)"
      n_kept=$((n_kept + 1))
      continue
    fi
    if [[ ! -w $(dirname "$path") ]]; then
      as_root "rm -f -- $(printf '%q' "$path")"
      rline "needs root" "$C_WARN" "$(tilde "$path")"
    elif ((!R_DRY)); then
      rm -f -- "$path"
    fi
  done < <(LC_ALL=C sort -t$'\t' -k4 -r "$ch/created.tsv")

  # Then folders, deepest first, only if empty.
  while IFS= read -r path; do
    [[ -d $path ]] || continue
    if [[ ! -w $(dirname "$path") ]]; then
      as_root "rmdir -- $(printf '%q' "$path")"
    elif ((!R_DRY)); then
      if ! rmdir -- "$path" 2>/dev/null; then
        left=$(find "$path" -mindepth 1 | wc -l)
        rline "keep" "$C_WARN" "$(tilde "$path")/ (holds $left items that weren't part of the install)"
      fi
    fi
  done < <(awk -F'\t' "$AWK_PATHOF"' $1 == "d" { print pathof($0) }' "$ch/created.tsv" | LC_ALL=C sort -r)

  local total
  total=$(awk -F'\t' '$1 != "d"' "$ch/created.tsv" | wc -l)
  rline "$(verb 'remove' 'removed')" "$C_DEL" "$((total - n_kept)) of $total files the install created, and its empty folders"
}

revert_report_rest() {
  local ch=$1 n line pid
  n=$(wc -l <"$ch/modified.txt")
  if ((n)); then
    rline "can't undo" "$C_WARN" "$n existing files were changed (no copy was kept): undoable show to list them"
  fi
  n=$(wc -l <"$ch/deleted.txt")
  if ((n)); then rline "can't undo" "$C_WARN" "$n files were deleted by the install"; fi
  if [[ -s $ch/pkgs.added ]]; then
    R_ROOT+=("apt-get remove $(tr '\n' ' ' <"$ch/pkgs.added")")
    rline "needs root" "$C_WARN" "remove packages: $(tr '\n' ' ' <"$ch/pkgs.added")"
  fi
  if [[ -s $ch/ports.added ]] && ((!R_DRY)); then
    while IFS= read -r line; do
      pid=$(grep -o 'pid=[0-9]*' <<<"$line" | head -n1 | cut -d= -f2)
      if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
        rline "running" "$C_WARN" "$line — stop it with: kill $pid"
      fi
    done <"$ch/ports.added"
  fi
  return 0
}

cmd_revert() { # revert ID [--dry-run] [--force] [-y]
  local id="" yes=0
  R_DRY=0 R_FORCE=0
  while (($#)); do
    case $1 in
      -n | --dry-run) R_DRY=1 ;;
      -f | --force) R_FORCE=1 ;;
      -y | --yes) yes=1 ;;
      -*) die "revert: unknown option $1" ;;
      *) id=$1 ;;
    esac
    shift
  done
  require_receipt "$id"
  local d=$DATA/$id
  [[ $(meta_get "$id" status) == preview ]] &&
    die "#$id was only a preview in a sandbox: nothing was installed, so there's nothing to revert"
  [[ $(meta_get "$id" status) == reverted ]] && ((!R_FORCE)) &&
    die "receipt #$id was already reverted (--force tries again)"

  if ((!R_DRY && !yes)); then
    (R_DRY=1; revert_run "$id")
    confirm "Go ahead and revert #$id?" || { echo "Nothing changed."; return 0; }
  fi
  revert_run "$id"
}

revert_run() {
  local id=$1 d=$DATA/$1
  R_ROOT=()
  printf '%s%s install #%s — %s%s\n' "$C_B" "$(verb 'Plan to revert' 'Reverting')" "$id" "$(meta_get "$id" name)" "$C_0"
  revert_services "$d/changes"
  revert_cron "$d"
  revert_rc "$d"
  revert_files "$d/changes"
  revert_report_rest "$d/changes"

  if ((${#R_ROOT[@]})); then
    if ((R_DRY)); then
      rline "root script" "$C_WARN" "${#R_ROOT[@]} commands would be written for you to run with sudo"
    else
      {
        echo "#!/bin/sh"
        echo "# Written by 'undoable revert $id'. Read it, then run: sudo sh $d/revert-as-root.sh"
        echo "set -x"
        printf '%s\n' "${R_ROOT[@]}"
      } >"$d/revert-as-root.sh"
      rline "root script" "$C_WARN" "review, then run: sudo sh $d/revert-as-root.sh"
    fi
  fi

  if ((R_DRY)); then
    printf '%sDry run: nothing was changed.%s\n' "$C_DIM" "$C_0"
  else
    meta_set "$id" status reverted
    meta_set "$id" reverted "$(date '+%F %T')"
  fi
}
