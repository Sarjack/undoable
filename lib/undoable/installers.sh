# shellcheck shell=bash disable=SC2034
# Installer change alerts.
# (SC2034: the INST_* variables set here are used by receipt.sh and sandbox.sh.)
#
# Give undoable an installer's URL instead of a "curl ... | bash" command and it
# downloads the script once, keeps a copy and fingerprints it (sha256). Next time
# the same URL is used, it says whether the script changed, which risky lines are
# new, and afterwards whether the install *behaved* differently from last time.
# Installers that change quietly are how supply-chain attacks show up.
#
# Layout: $DATA/installers/<key>/url             the URL
#                                 /history.tsv     date <TAB> sha256 <TAB> receipt id
#                                 /<sha256>.sh     every version seen

# Lines worth pointing out when they're new in an installer.
RISKY_RE='sudo|crontab|systemctl|launchctl|/etc/|chmod .*[+]s|chmod [0-7]?[4-7][0-7]{3}|curl |wget |base64|eval |[|] *(ba|z)?sh|authorized_keys|ssh-|/dev/tcp|nc -|rm -rf|>> *[^ ]*(rc|profile)'

is_url() { [[ ${1:-} =~ ^(https?|file)://[^[:space:]]+$ ]]; }

# A short default name from a URL: the repository for GitHub links, else the host.
url_name() {
  local u=${1#*://} host path
  host=${u%%/*}
  path=${u#"$host"}
  if [[ $host == raw.githubusercontent.com || $host == github.com ]]; then
    path=${path#/}
    path=${path#*/}
    printf '%s' "${path%%/*}"
  elif [[ $host == "" ]]; then # file:///path/to/name.sh
    path=${path##*/}
    printf '%s' "${path%.sh}"
  else
    printf '%s' "${host#www.}"
  fi
}

# fetch_installer URL: download it, keep it, and set
#   INST_KEY INST_DIR INST_FILE INST_SHA INST_INTERP
#   INST_PREV_SHA INST_PREV_DATE INST_PREV_ID  (empty the first time)
fetch_installer() {
  local url=$1 tmp first
  INST_KEY=$(printf '%s' "$url" | sha256sum | cut -c1-16)
  INST_DIR=$DATA/installers/$INST_KEY
  mkdir -p "$INST_DIR"
  printf '%s\n' "$url" >"$INST_DIR/url"
  tmp=$(mktemp "$INST_DIR/.download.XXXXXX")
  note "downloading $url ..."
  if command -v curl >/dev/null; then
    curl -fsSL "$url" -o "$tmp" || { rm -f "$tmp"; die "couldn't download $url"; }
  elif command -v wget >/dev/null; then
    wget -qO "$tmp" "$url" || { rm -f "$tmp"; die "couldn't download $url"; }
  else
    rm -f "$tmp"
    die "downloading needs curl or wget"
  fi
  [[ -s $tmp ]] || { rm -f "$tmp"; die "$url returned nothing"; }
  if head -c 512 "$tmp" | grep -qiE '<!doctype html|<html'; then
    rm -f "$tmp"
    die "$url returned a web page, not a script (is it the right link?)"
  fi
  [[ $url == http://* ]] && note "warning: $url isn't encrypted (http), anyone on the network could change it"

  INST_SHA=$(sha256sum <"$tmp" | cut -c1-64)
  INST_FILE=$INST_DIR/$INST_SHA.sh
  mv "$tmp" "$INST_FILE"

  # Run it with the interpreter its first line asks for (bash if it doesn't say).
  INST_INTERP=bash
  first=$(head -n1 "$INST_FILE")
  if [[ $first =~ ^\#![[:space:]]*([^[:space:]]+)([[:space:]]+([^[:space:]]+))? ]]; then
    if [[ ${BASH_REMATCH[1]##*/} == env && -n ${BASH_REMATCH[3]} ]]; then
      INST_INTERP=${BASH_REMATCH[3]}
    else
      INST_INTERP=${BASH_REMATCH[1]##*/}
    fi
  fi

  INST_PREV_SHA="" INST_PREV_DATE="" INST_PREV_ID=""
  if [[ -s $INST_DIR/history.tsv ]]; then
    IFS=$'\t' read -r INST_PREV_DATE INST_PREV_SHA INST_PREV_ID < <(tail -n1 "$INST_DIR/history.tsv")
  fi
}

# Print whether the installer changed since last time. Returns 1 if it did.
installer_status() {
  if [[ -z $INST_PREV_SHA ]]; then
    printf '%s●%s First time undoable sees this installer (sha256 %s). A copy is kept,\n  so any change to it will be spotted next time.\n' \
      "$C_DIM" "$C_0" "${INST_SHA:0:12}"
    return 0
  fi
  if [[ $INST_SHA == "$INST_PREV_SHA" ]]; then
    printf '%s✓%s Installer unchanged since you last used it (%s, receipt #%s).\n' \
      "$C_ADD" "$C_0" "$INST_PREV_DATE" "$INST_PREV_ID"
    return 0
  fi

  local old=$INST_DIR/$INST_PREV_SHA.sh added removed risky line n=0
  added=$(diff "$old" "$INST_FILE" | grep -c '^>' || true)
  removed=$(diff "$old" "$INST_FILE" | grep -c '^<' || true)
  printf '%s⚠ This installer CHANGED since you last used it (%s, receipt #%s).%s\n' \
    "$C_WARN" "$INST_PREV_DATE" "$INST_PREV_ID" "$C_0"
  printf '  sha256 %s → %s · %s lines added, %s removed\n' "${INST_PREV_SHA:0:12}" "${INST_SHA:0:12}" "$added" "$removed"
  risky=$(diff "$old" "$INST_FILE" | sed -n 's/^> //p' | grep -E "$RISKY_RE" || true)
  if [[ -n $risky ]]; then
    echo "  New lines worth a look:"
    while IFS= read -r line; do
      ((++n > 10)) && { echo "    ..."; break; }
      line=${line#"${line%%[![:space:]]*}"} # drop the indentation
      printf '    %s+%s %s\n' "$C_WARN" "$C_0" "${line:0:110}"
    done <<<"$risky"
  fi
  printf '  Full change: diff %s %s\n' "$(tilde "$old")" "$(tilde "$INST_FILE")"
  return 1
}

# Remember that receipt ID ran this version.
installer_record() { # installer_record ID
  printf '%s\t%s\t%s\n' "$(date '+%F %T')" "$INST_SHA" "$1" >>"$INST_DIR/history.tsv"
  meta_set "$1" url "$(cat "$INST_DIR/url")"
  meta_set "$1" script_sha "$INST_SHA"
}

# What an install did, one fact per line, comparable between two receipts.
receipt_facts() {
  local ch=$DATA/$1/changes f line
  # Top-level created paths (a new folder counts once, not per file).
  awk -F'\t' "$AWK_PATHOF"'
    { p = pathof($0); t[p] = $1; order[++n] = p }
    END { for (i = 1; i <= n; i++) {
            p = order[i]; q = p; sub(/\/[^\/]*$/, "", q)
            if (!(q in t)) print "creates\t" p (t[p] == "d" ? "/" : "") } }' "$ch/created.tsv"
  sed 's/^/changes\t/' "$ch/modified.txt"
  sed 's/^/deletes\t/' "$ch/deleted.txt"
  while IFS= read -r f; do
    grep -E '^\+[^+]' "$ch/rc/$f.diff" | sed "s|^+|adds to ~/$f\t|" || true
  done <"$ch/rc.list"
  [[ -f $ch/path.added ]] && sed 's/^/adds PATH entry\t/' "$ch/path.added"
  [[ -f $ch/cron.added ]] && sed 's/^/adds cron job\t/' "$ch/cron.added"
  [[ -f $ch/units.added ]] && awk '{ print "enables service\t" $2 " (" $1 ")" }' "$ch/units.added"
  [[ -f $ch/pkgs.added ]] && sed 's/^/installs package\t/' "$ch/pkgs.added"
  [[ -f $ch/ports.added ]] && sed 's/^/listens on\t/' "$ch/ports.added"
  [[ -f $ch/procs.txt ]] && sed 's/^/leaves running\t/' "$ch/procs.txt"
  return 0
}

# Compare what receipt NEW did with what receipt OLD did.
behaviour_diff() { # behaviour_diff OLD NEW
  local old=$1 new=$2 a b more fewer line kind what
  [[ -d $DATA/$old/changes ]] || return 0
  a=$(mktemp) b=$(mktemp)
  receipt_facts "$old" | LC_ALL=C sort -u >"$a"
  receipt_facts "$new" | LC_ALL=C sort -u >"$b"
  more=$(LC_ALL=C comm -13 "$a" "$b")
  fewer=$(LC_ALL=C comm -23 "$a" "$b")
  rm -f "$a" "$b"
  local label
  label=$(meta_get "$old" status)
  if [[ -z $more && -z $fewer ]]; then
    printf '%s✓%s It did the same as #%s (%s) did.\n' "$C_ADD" "$C_0" "$old" "$label"
    return 0
  fi
  printf '%sCompared with #%s (%s), this install:%s\n' "$C_B" "$old" "$label" "$C_0"
  while IFS=$'\t' read -r kind what; do
    [[ -n $kind ]] || continue
    printf '  %s+ now also%s %s %s\n' "$C_WARN" "$C_0" "$kind" "$(tilde "$what")"
  done <<<"$more"
  while IFS=$'\t' read -r kind what; do
    [[ -n $kind ]] || continue
    printf '  %s- no longer%s %s %s\n' "$C_DIM" "$C_0" "$kind" "$(tilde "$what")"
  done <<<"$fewer"
  return 0
}

cmd_installers() { # installers: every installer URL undoable has seen
  local d url runs versions last
  if ! compgen -G "$DATA/installers/*/history.tsv" >/dev/null; then
    echo "No installers seen yet. Give undoable a URL: undoable try https://example.com/install.sh"
    return 0
  fi
  printf '%s%-8s %-9s %-17s %s%s\n' "$C_B" RUNS VERSIONS "LAST USED" URL "$C_0"
  for d in "$DATA"/installers/*/; do
    [[ -s $d/history.tsv ]] || continue
    url=$(cat "$d/url")
    runs=$(wc -l <"$d/history.tsv")
    versions=$(cut -f2 "$d/history.tsv" | sort -u | wc -l)
    last=$(tail -n1 "$d/history.tsv" | cut -f1 | cut -c1-16)
    if ((versions > 1)); then
      printf '%-8s %s%-9s%s %-17s %s\n' "$runs" "$C_WARN" "$versions" "$C_0" "$last" "$url"
    else
      printf '%-8s %-9s %-17s %s\n' "$runs" "$versions" "$last" "$url"
    fi
  done
}
