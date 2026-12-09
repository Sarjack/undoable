#!/usr/bin/env bash
# shellcheck disable=SC2088,SC2016  # the tests match literal "~/" and "$HOME" in output
# Tests for undoable. Each test gets its own throwaway home folder, and only the
# PATH probe runs, so your real files, crontab and services are never touched.
# Usage: bash tests/run_tests.sh
set -uo pipefail

U="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/undoable"
pass=0 fail=0 failed=()

# --- helpers -----------------------------------------------------------------
sandbox() {
  HOME=$(mktemp -d)
  export HOME UNDOABLE_ROOTS=$HOME UNDOABLE_PROBES=path NO_COLOR=1
  unset UNDOABLE_DATA XDG_DATA_HOME
  mkdir -p "$HOME/.local/bin" # exists on most real machines
  echo '[ -f ~/.bashrc ] && . ~/.bashrc' >"$HOME/.profile"
  printf '# my settings\nalias ll="ls -l"\n' >"$HOME/.bashrc"
  cp "$HOME/.bashrc" "$HOME/bashrc.orig"
}

# A pretend installer, like nvm's: a folder of files, a link, and a PATH line in .bashrc.
fake_installer() {
  cat >"$HOME/install.sh" <<'EOF'
mkdir -p ~/.faketool/bin ~/.faketool/lib/deep ~/.local/bin
echo '#!/bin/sh' > ~/.faketool/bin/faketool
echo data > ~/.faketool/lib/deep/data.txt
echo spaces > "$HOME/.faketool/lib/file with spaces.txt"
ln -s ~/.faketool/bin/faketool ~/.local/bin/faketool
echo 'export PATH="$HOME/.faketool/bin:$PATH"' >> ~/.bashrc
echo history >> ~/.bash_history
EOF
}

u() { bash "$U" "$@"; }

check() { # check DESCRIPTION COMMAND...
  if "${@:2}"; then return 0; fi
  echo "    FAILED: $1"
  return 1
}

run_test() {
  local name=$1 out rc
  # A plain assignment, not 'if' or '||': bash ignores set -e inside those,
  # and a failed check must stop the test.
  out=$( (set -e; sandbox; "$name") 2>&1)
  rc=$?
  if ((rc == 0)); then
    pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else
    fail=$((fail + 1)); failed+=("$name"); printf '  FAIL  %s\n%s\n' "$name" "$out"
  fi
}

# --- tests -------------------------------------------------------------------
test_receipt_lists_changes() {
  fake_installer
  out=$(u run -n faketool -- bash "$HOME/install.sh" 2>/dev/null)
  check "shows the new folder with 3 files" grep -q '~/.faketool/  (3 files' <<<"$out"
  check "shows the new link" grep -q '+ ~/.local/bin/faketool' <<<"$out"
  check "shows the .bashrc line" grep -q 'export PATH="$HOME/.faketool/bin' <<<"$out"
  check "shows the new PATH entry" grep -q 'PATH entry.*~/.faketool/bin' <<<"$out"
  check "ignores shell history" bash -c "! grep -q bash_history <<<\"\$1\"" _ "$out"
  check "no false sudo warning" bash -c "! grep -q 'outside your home' <<<\"\$1\"" _ "$out"
  check "list shows it" grep -q 'faketool.*done' <<<"$(u list)"
}

test_revert_removes_everything() {
  fake_installer
  u run -n faketool -- bash "$HOME/install.sh" >/dev/null 2>&1
  u revert 1 -y >/dev/null
  check "folder is gone" test ! -e "$HOME/.faketool"
  check "link is gone" test ! -L "$HOME/.local/bin/faketool"
  check ".bashrc is back to the original" cmp -s "$HOME/.bashrc" "$HOME/bashrc.orig"
  check "marked reverted" grep -q 'faketool.*reverted' <<<"$(u list)"
}

test_revert_keeps_lines_you_added_later() {
  fake_installer
  u run -n faketool -- bash "$HOME/install.sh" >/dev/null 2>&1
  echo 'export EDITOR=vim' >>"$HOME/.bashrc"
  u revert 1 -y >/dev/null
  check "your line stays" grep -qx 'export EDITOR=vim' "$HOME/.bashrc"
  check "installer line goes" bash -c "! grep -q faketool \"\$HOME/.bashrc\""
  check "original lines stay" grep -q 'alias ll' "$HOME/.bashrc"
}

test_revert_keeps_files_you_changed() {
  fake_installer
  u run -n faketool -- bash "$HOME/install.sh" >/dev/null 2>&1
  echo 'my notes' >>"$HOME/.faketool/lib/deep/data.txt"
  echo 'mine' >"$HOME/.faketool/my-own-file"
  out=$(u revert 1 -y)
  check "edited file kept" test -f "$HOME/.faketool/lib/deep/data.txt"
  check "your own file kept" test -f "$HOME/.faketool/my-own-file"
  check "untouched file removed" test ! -e "$HOME/.faketool/bin/faketool"
  check "explains why it kept it" grep -q 'changed since the install' <<<"$out"
}

test_dry_run_changes_nothing() {
  fake_installer
  u run -n faketool -- bash "$HOME/install.sh" >/dev/null 2>&1
  cp "$HOME/.bashrc" "$HOME/bashrc.after"
  out=$(u revert 1 --dry-run)
  check "files still there" test -f "$HOME/.faketool/bin/faketool"
  check ".bashrc untouched" cmp -s "$HOME/.bashrc" "$HOME/bashrc.after"
  check "says so" grep -q 'nothing was changed' <<<"$out"
  check "still revertable" grep -q 'faketool.*done' <<<"$(u list)"
}

test_second_revert_is_refused() {
  fake_installer
  u run -n faketool -- bash "$HOME/install.sh" >/dev/null 2>&1
  u revert 1 -y >/dev/null
  check "refused" bash -c "! bash '$U' revert 1 -y 2>/dev/null"
}

test_exit_code_passes_through() {
  local rc=0
  u run -n failing -- bash -c 'touch ~/half-done; exit 3' >/dev/null 2>&1 || rc=$?
  check "exit code 3" test "$rc" -eq 3
  check "receipt still made" grep -q '+ ~/half-done' <<<"$(u show 1)"
  check "command shown with its quotes" grep -qF "command: bash -c 'touch ~/half-done; exit 3'" <<<"$(u show 1)"
}

test_manual_begin_end() {
  u begin manual-install >/dev/null 2>&1
  touch "$HOME/made-by-hand"
  check "refuses a second begin" bash -c "! bash '$U' begin again 2>/dev/null"
  out=$(u end 2>/dev/null)
  check "receipt has the file" grep -q '+ ~/made-by-hand' <<<"$out"
}

test_forget_deletes_the_receipt() {
  u run -n x -- touch "$HOME/x" >/dev/null 2>&1
  u forget 1 -y >/dev/null
  check "gone from list" grep -q 'No receipts yet' <<<"$(u list)"
  check "file stays" test -f "$HOME/x"
}

# --- run ---------------------------------------------------------------------
echo "undoable tests"
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do run_test "$t"; done
echo
echo "$pass passed, $fail failed"
((fail == 0))
