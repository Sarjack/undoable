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

cmd_rcblame() { # rcblame [FILE] [--all | --cost [--runs N]]
  local all=0 cost=0 runs=5 want="" f files
  while (($#)); do
    case $1 in
      -a | --all) all=1 ;;
      -c | --cost) cost=1 ;;
      --runs)
        runs=${2:-}
        [[ $runs =~ ^[1-9][0-9]*$ ]] || die "rcblame: --runs needs a number"
        shift
        ;;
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
    if ((cost)) && ! cost_shell_for "$want" >/dev/null; then
      die "--cost measures .bashrc and .zshrc, the files read by every new terminal"
    fi
    files=$want
  else
    files=$(rcblame_files)
    if ((cost)); then
      # Only the files a new terminal reads can be timed.
      files=$(for f in $files; do cost_shell_for "$f" >/dev/null && echo "$f"; done)
      [[ -n $files ]] || { echo "No tracked install has changed your .bashrc or .zshrc."; return 0; }
    fi
    [[ -n $files ]] || { echo "No tracked install has changed your shell startup files."; return 0; }
  fi

  for f in $files; do
    if ((cost)); then
      rcblame_cost "$f" "$runs"
    elif ((all)); then
      rcblame_print_all "$f"
    else
      rcblame_print_grouped "$f"
    fi
  done
}

# --- --cost: how much each install slows down every new terminal ---------------

# Which shell reads this file at the start of every interactive session.
cost_shell_for() {
  case $1 in
    .bashrc) echo bash ;;
    .zshrc) command -v zsh >/dev/null && echo zsh ;;
    *) return 1 ;;
  esac
}

now_us() { # current time in microseconds (EPOCHREALTIME avoids starting a process)
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t=${EPOCHREALTIME/[.,]/}
    printf '%s' "$((10#$t))"
  else
    printf '%s' "$(($(date +%s%N) / 1000))"
  fi
}

# time_startup SHELL VARIANT_DIR RUNS -> median startup time in ms.
# VARIANT_DIR holds the startup file to use, named .bashrc or .zshrc.
# The real file is never touched: bash gets --rcfile, zsh gets ZDOTDIR.
# setsid stops the interactive shell from grabbing the terminal (it would hang).
time_startup() {
  local sh=$1 dir=$2 runs=$3 i t0 t1 ms=()
  for ((i = 0; i <= runs; i++)); do # run 0 is a warm-up and isn't counted
    t0=$(now_us)
    if [[ $sh == bash ]]; then
      timeout -k 2 20 setsid -w bash --rcfile "$dir/.bashrc" -i -c exit </dev/null >/dev/null 2>&1 || true
    else
      ZDOTDIR=$dir timeout -k 2 20 setsid -w zsh -i -c exit </dev/null >/dev/null 2>&1 || true
    fi
    t1=$(now_us)
    if ((i > 0)); then ms+=($(((t1 - t0) / 1000))); fi
  done
  printf '%s\n' "${ms[@]}" | sort -n | awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }'
}

rcblame_cost() { # rcblame_cost RCFILE RUNS
  local f=$1 runs=$2 sh tmp lines id ids n
  sh=$(cost_shell_for "$f")
  tmp=$(mktemp -d)
  lines=$tmp/lines
  rcblame_lines "$f" >"$lines"
  ids=$(awk -F'\037' '$2 != "-" { print $2 }' "$lines" | sort -nu)

  # Build each version of the file in its own folder.
  mk_variant() { # mk_variant NAME AWK-CONDITION-ON-OWNER
    mkdir -p "$tmp/$1"
    awk -F'\037' "$2"' { sub(/^[^\037]*\037[^\037]*\037/, ""); print }' "$lines" >"$tmp/$1/.$sh"rc
    # zsh also reads .zshenv from ZDOTDIR; keep yours so the rest behaves as usual.
    [[ $sh == zsh && -f $HOME/.zshenv ]] && cp "$HOME/.zshenv" "$tmp/$1/"
    return 0
  }
  mk_variant full '1'
  mk_variant none '0'
  # shellcheck disable=SC2016  # an awk condition, for awk to expand
  mk_variant untracked '$2 == "-"'
  for id in $ids; do mk_variant "without-$id" "\$2 != \"$id\""; done

  n=$(($(wc -w <<<"$ids") + 3))
  note "timing ~/$f: $n versions × $runs runs (each opens a $sh shell) ..."
  local full none untracked
  full=$(time_startup "$sh" "$tmp/full" "$runs")
  none=$(time_startup "$sh" "$tmp/none" "$runs")
  untracked=$(time_startup "$sh" "$tmp/untracked" "$runs")

  # cost of an install = full time - time without its lines
  local rows=() c max=1
  for id in $ids; do
    c=$((full - $(time_startup "$sh" "$tmp/without-$id" "$runs")))
    ((c < 0)) && c=0
    ((c > max)) && max=$c
    rows+=("$c"$'\037'"$id")
  done
  rm -rf "$tmp"

  printf '%s~/%s%s  every new %s terminal takes %s%d ms%s to start %s(%s alone: %d ms, median of %d runs)%s\n' \
    "$C_B" "$f" "$C_0" "$sh" "$C_B" "$full" "$C_0" "$C_DIM" "$sh" "$none" "$runs" "$C_0"
  local bar label
  while IFS=$'\037' read -r c id; do
    [[ -n $id ]] || continue
    label=$(printf '#%s %s' "$id" "$(meta_get "$id" name)")
    if ((c < 5)); then
      printf '  %-20.20s %s  ~0 ms%s\n' "$label" "$C_DIM" "$C_0"
    else
      bar=$(printf '%*s' $((c * 30 / max + 1)) '' | tr ' ' '#')
      printf '  %-20.20s %s%+5d ms%s  %s%s%s\n' "$label" "$C_WARN" "$c" "$C_0" "$C_MOD" "$bar" "$C_0"
    fi
  done < <(printf '%s\n' "${rows[@]}" | sort -t$'\037' -k1,1nr)
  c=$((untracked - none))
  ((c < 0)) && c=0
  printf '  %-20s %+5d ms  %s(lines not from a tracked install)%s\n' "everything else" "$c" "$C_DIM" "$C_0"
  printf '  %sCosts are measured one install at a time, so they may not add up exactly.%s\n' "$C_DIM" "$C_0"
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
