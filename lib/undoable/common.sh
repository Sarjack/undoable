# shellcheck shell=bash disable=SC2034
# Shared settings and helpers for undoable.
# (SC2034: the variables defined here are used by the other modules.)

UNDOABLE_VERSION=0.2.0

# Where receipts live, which folders get snapshotted, and which extra probes run.
DATA="${UNDOABLE_DATA:-${XDG_DATA_HOME:-$HOME/.local/share}/undoable}"
ROOTS="${UNDOABLE_ROOTS:-$HOME:/usr/local:/opt}"
PROBES="${UNDOABLE_PROBES:-path cron units ports pkgs}"

# Shell startup files: changes to these are tracked line by line, so a revert
# can take out the installer's lines and keep everything else.
RC_FILES=(.bashrc .bash_profile .bash_login .profile .bash_aliases
  .zshrc .zprofile .zshenv .zlogin .config/fish/config.fish)

# Files that change all the time on their own; never part of a receipt.
NOISE=(.bash_history .zsh_history .lesshst .viminfo .python_history .wget-hsts
  .motd_shown .sudo_as_admin_successful .cache/motd.legal-displayed)

# awk helper: a snapshot line is "type<TAB>size<TAB>mtime<TAB>path"; the path is
# everything after the third tab, so paths containing tabs still work.
AWK_PATHOF='function pathof(l,  i) { for (i = 0; i < 3; i++) l = substr(l, index(l, "\t") + 1); return l }'

colors_on() {
  C_ADD=$'\e[32m' C_MOD=$'\e[33m' C_DEL=$'\e[31m' C_WARN=$'\e[1;33m'
  C_DIM=$'\e[2m' C_B=$'\e[1m' C_0=$'\e[0m'
}
colors_off() { C_ADD='' C_MOD='' C_DEL='' C_WARN='' C_DIM='' C_B='' C_0=''; }
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then colors_on; else colors_off; fi

die() { printf 'undoable: %s\n' "$*" >&2; exit 1; }
note() { printf '%sundoable:%s %s\n' "$C_DIM" "$C_0" "$*" >&2; }

# Shorten $HOME to ~ for display.
tilde() {
  local p=$1
  [[ $p == "$HOME" || $p == "$HOME"/* ]] && p="~${p#"$HOME"}"
  printf '%s' "$p"
}

has_probe() { [[ " $PROBES " == *" $1 "* ]]; }

# Receipt metadata is a key=value file. It is never sourced, so a command line
# stored in it can't run as code.
meta_get() { sed -n "s/^$2=//p" "$DATA/$1/meta" 2>/dev/null | head -n1; }
meta_set() {
  local f="$DATA/$1/meta"
  K=$2 V=$3 awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
    index($0, k "=") == 1 { print k "=" v; done = 1; next } { print }
    END { if (!done) print k "=" v }' "$f" >"$f.tmp"
  mv "$f.tmp" "$f"
}

receipt_ids() {
  [[ -d $DATA ]] || return 0
  find "$DATA" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9]+' -printf '%f\n' | sort -n
}

require_receipt() {
  [[ ${1:-} =~ ^[0-9]+$ ]] || die "expected a receipt ID (see 'undoable list')"
  [[ -d $DATA/$1/changes ]] || die "no finished receipt #$1"
}

confirm() { # confirm "question" -> true if the user typed y
  local reply
  [[ -t 0 ]] || die "not asking without a terminal; pass -y to confirm"
  read -rp "$1 [y/N] " reply
  [[ $reply == [yY]* ]]
}
