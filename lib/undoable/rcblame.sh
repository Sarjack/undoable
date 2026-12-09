# shellcheck shell=bash disable=SC2088
# rcblame: which tracked install added each line of a shell startup file.
# (SC2088: "~/" is printed for display on purpose.)
#
# Every receipt keeps a diff of the startup files it changed. The lines an
# install added are matched back into the file as it is today: each run of
# added lines is looked up as a block (so a lone "fi" or blank line isn't
# blamed on the wrong install), oldest install first. If you've edited part of
# a block, its distinctive lines are still matched one by one.

# rcblame_lines RCFILE -> "lineno \037 receipt-id-or-dash \037 text" for each line of ~/RCFILE
rcblame_lines() {
  local f=$1 id blocks
  blocks=$(mktemp)
  for id in $(receipt_ids); do
    [[ -f $DATA/$id/changes/rc/$f.diff && $(meta_get "$id" status) == "done" ]] || continue
    # Turn the diff into "id<TAB>block<TAB>line" for each added line.
    awk -v id="$id" '
      /^@@/ { body = 1; inb = 0; next }
      !body { next }
      /^\+/ { if (!inb) { b++; inb = 1 } print id "\t" b "\t" substr($0, 2); next }
      { inb = 0 }' "$DATA/$id/changes/rc/$f.diff"
  done >"$blocks"

  awk '
    function rest(l) { l = substr(l, index(l, "\t") + 1); return substr(l, index(l, "\t") + 1) }
    function trivial(t) { gsub(/[ \t]/, "", t); return length(t) < 4 }
    FILENAME == ARGV[1] {
      split($0, f, "\t"); key = f[1] SUBSEP f[2]
      if (!(key in len)) { order[++nk] = key; owner[key] = f[1] }
      blk[key, ++len[key]] = rest($0); next
    }
    { cur[++n] = $0 }
    END {
      for (k = 1; k <= nk; k++) {
        key = order[k]; L = len[key]; found = 0
        all_blank = 1
        for (i = 1; i <= L; i++) if (blk[key, i] ~ /[^ \t]/) all_blank = 0
        if (all_blank) continue
        for (s = 1; s + L - 1 <= n && !found; s++) {
          ok = 1
          for (i = 1; i <= L; i++)
            if ((s + i - 1) in who || cur[s + i - 1] != blk[key, i]) { ok = 0; break }
          if (ok) { found = 1; for (i = 1; i <= L; i++) who[s + i - 1] = owner[key] }
        }
        if (found) continue
        # Partly edited block: match its distinctive lines one by one.
        for (i = 1; i <= L; i++) {
          if (trivial(blk[key, i])) continue
          for (s = 1; s <= n; s++)
            if (!(s in who) && cur[s] == blk[key, i]) { who[s] = owner[key]; break }
        }
      }
      # \037 separates fields: unlike a tab, bash read never merges or strips it,
      # so lines keep their indentation.
      for (i = 1; i <= n; i++) print i "\037" ((i in who) ? who[i] : "-") "\037" cur[i]
    }' "$blocks" "$HOME/$f"
  rm -f "$blocks"
}

# The startup files that some still-installed receipt changed.
rcblame_files() {
  local f id
  for f in "${RC_FILES[@]}"; do
    [[ -f $HOME/$f ]] || continue
    for id in $(receipt_ids); do
      if [[ -f $DATA/$id/changes/rc/$f.diff && $(meta_get "$id" status) == "done" ]]; then
        echo "$f"
        break
      fi
    done
  done
}

cmd_rcblame() { # rcblame [FILE] [--all]
  local all=0 want="" f files
  while (($#)); do
    case $1 in
      -a | --all) all=1 ;;
      -*) die "rcblame: unknown option $1" ;;
      *) want=$1 ;;
    esac
    shift
  done

  if [[ -n $want ]]; then
    # Accept ~/.bashrc, /home/me/.bashrc or just .bashrc.
    want=${want#"$HOME"/}
    want=${want#\~/}
    [[ " ${RC_FILES[*]} " == *" $want "* ]] ||
      die "rcblame works on shell startup files: ${RC_FILES[*]}"
    [[ -f $HOME/$want ]] || die "~/$want doesn't exist"
    files=$want
  else
    files=$(rcblame_files)
    [[ -n $files ]] || { echo "No tracked install has changed your shell startup files."; return 0; }
  fi

  for f in $files; do
    if ((all)); then rcblame_print_all "$f"; else rcblame_print_grouped "$f"; fi
  done
}

# Default view: the lines each install added, grouped by install.
rcblame_print_grouped() {
  local f=$1 n id text last="" total=0 others=0
  printf '%s~/%s%s\n' "$C_B" "$f" "$C_0"
  while IFS=$'\037' read -r n id text; do
    total=$((total + 1))
    if [[ $id == - ]]; then
      others=$((others + 1))
      continue
    fi
    if [[ $id != "$last" ]]; then
      printf '  %s#%s %s%s %s· %s%s\n' "$C_ADD" "$id" "$(meta_get "$id" name)" "$C_0" \
        "$C_DIM" "$(meta_get "$id" started)" "$C_0"
      last=$id
    fi
    printf '    %s%4d%s  %s\n' "$C_DIM" "$n" "$C_0" "$text"
  done < <(rcblame_lines "$f" | sort -t$'\037' -k2,2n -k1,1n)
  if ((others == total)); then
    echo "  no lines from tracked installs ($total lines)"
  else
    printf '  %s%d other lines: there before tracking, or added by hand%s\n' "$C_DIM" "$others" "$C_0"
  fi
}

# --all: every line, git-blame style.
rcblame_print_all() {
  local f=$1 n id text label
  printf '%s~/%s%s\n' "$C_B" "$f" "$C_0"
  while IFS=$'\037' read -r n id text; do
    if [[ $id != - ]]; then
      label=$(printf '#%s %s' "$id" "$(meta_get "$id" name)")
      printf '%s%-18.18s%s %s%4d%s │ %s\n' "$C_ADD" "$label" "$C_0" "$C_DIM" "$n" "$C_0" "$text"
    else
      printf '%-18s %s%4d%s │ %s\n' "" "$C_DIM" "$n" "$C_0" "$text"
    fi
  done < <(rcblame_lines "$f")
}
