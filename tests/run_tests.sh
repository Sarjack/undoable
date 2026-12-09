#!/usr/bin/env bash
# shellcheck disable=SC2088,SC2016  # the tests match literal "~/" and "$HOME" in output
# Tests for undoable. Each test gets its own throwaway home folder, and only the
# PATH probe runs, so your real files, crontab and services are never touched.
# Usage: bash tests/run_tests.sh
set -uo pipefail

U="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/undoable"
pass=0 fail=0 skip=0 failed=()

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
  if ((rc == 0)) && [[ $out == *SKIPPED:* ]]; then
    skip=$((skip + 1)); printf '  skip  %s (%s)\n' "$name" "${out##*SKIPPED: }"
  elif ((rc == 0)); then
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

test_receipt_groups_many_new_files_in_an_existing_folder() {
  u run -n tools -- bash -c 'for t in a b c d e; do touch ~/.local/bin/tool-$t; done; touch ~/.lonely' >/dev/null 2>&1
  out=$(u show 1)
  check "five files in ~/.local/bin become one line" grep -qF '+ ~/.local/bin/*  (5 files' <<<"$out"
  check "no separate line per file" bash -c "! grep -q 'tool-a' <<<\"\$1\"" _ "$out"
  check "a lone file is still listed" grep -qF '+ ~/.lonely' <<<"$out"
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

# Two installers that both append an if-block ending in "fi" to .bashrc.
two_installs() {
  u run -n tool-a -- bash -c "printf 'if [ -d ~/.a ]; then\n  export A=1\nfi\n' >> ~/.bashrc" >/dev/null 2>&1
  u run -n tool-b -- bash -c "printf 'if [ -d ~/.b ]; then\n  export B=2\nfi\n' >> ~/.bashrc" >/dev/null 2>&1
  echo 'export MINE=1' >>"$HOME/.bashrc"
}

test_rcblame_names_the_install_for_each_line() {
  two_installs
  out=$(u rcblame)
  check "groups tool-a's lines" grep -q '#1 tool-a' <<<"$out"
  check "groups tool-b's lines" grep -q '#2 tool-b' <<<"$out"
  check "counts the other lines" grep -q '3 other lines' <<<"$out"
  all=$(u rcblame ~/.bashrc --all)
  check "your own line has no install" grep -qE '^ +[0-9]+ │ export MINE=1$' <<<"$all"
  check "tool-b's 'fi' is blamed on tool-b" grep -qE '^#2 tool-b +[0-9]+ │ fi$' <<<"$all"
  check "keeps indentation" grep -qE '^#1 tool-a +[0-9]+ │   export A=1$' <<<"$all"
}

test_rcblame_skips_reverted_installs() {
  two_installs
  u revert 2 -y >/dev/null
  out=$(u rcblame)
  check "tool-a still shown" grep -q '#1 tool-a' <<<"$out"
  check "tool-b gone" bash -c "! grep -q 'tool-b' <<<\"\$1\"" _ "$out"
}

test_rcblame_still_matches_a_partly_edited_block() {
  two_installs
  sed -i 's/export A=1/export A=42/' "$HOME/.bashrc"
  all=$(u rcblame .bashrc --all)
  check "the untouched distinctive line is still tool-a's" grep -qE '^#1 tool-a +[0-9]+ │ if \[ -d ~/.a \]; then$' <<<"$all"
  check "the edited line isn't" grep -qE '^ +[0-9]+ │   export A=42$' <<<"$all"
}

test_rcblame_cost_blames_the_slow_install() {
  u run -n slow-tool -- bash -c "echo 'sleep 0.3' >> ~/.bashrc" >/dev/null 2>&1
  u run -n fast-tool -- bash -c "echo 'export FAST=1' >> ~/.bashrc" >/dev/null 2>&1
  out=$(u rcblame --cost --runs 3 2>/dev/null)
  slow=$(sed -nE 's/^  #1 slow-tool +\+([0-9]+) ms.*/\1/p' <<<"$out")
  check "slow-tool costs about 300 ms (got '${slow:-none}')" test "${slow:-0}" -ge 250 -a "${slow:-0}" -le 600
  check "fast-tool costs ~0" grep -qE '^  #2 fast-tool +~0 ms' <<<"$out"
  check "slowest listed first" test "$(grep -m1 -oE '#[0-9]+ [a-z-]+' <<<"$out")" = "#1 slow-tool"
  check "real .bashrc untouched" grep -qx 'sleep 0.3' "$HOME/.bashrc"
}

test_rcblame_cost_only_for_files_a_terminal_reads() {
  check "refuses .profile" bash -c "! bash '$U' rcblame .profile --cost 2>/dev/null"
}

sandbox_or_skip() {
  local a=(--mount)
  ((EUID == 0)) || a=(--user --map-root-user --mount)
  unshare "${a[@]}" true 2>/dev/null && return 0
  echo "SKIPPED: this system doesn't allow sandboxes for this user"
  return 1
}

test_try_previews_without_changing_anything() {
  sandbox_or_skip || return 0
  fake_installer
  cp "$HOME/.bashrc" "$HOME/bashrc.before"
  # A listing of the whole home folder (except undoable's own receipts), kept outside it.
  home_listing() { (cd "$HOME" && find . -path ./.local/share -prune -o -printf '%y %s %p\n' | sort); }
  local before after
  before=$(mktemp) after=$(mktemp)
  home_listing >"$before"
  out=$(u try -n faketool --no-apply -- bash "$HOME/install.sh" 2>&1)
  home_listing >"$after"
  check "not a single file in the home folder changed" cmp -s "$before" "$after"
  rm -f "$before" "$after"
  check "marked as a preview" grep -q 'PREVIEW' <<<"$out"
  check "shows the folder it would create" grep -q '~/.faketool/  (3 files' <<<"$out"
  check "shows the .bashrc line" grep -q 'export PATH="$HOME/.faketool/bin' <<<"$out"
  check "shows the new PATH entry" grep -q 'PATH entry.*~/.faketool/bin' <<<"$out"
  check "folder not really created" test ! -e "$HOME/.faketool"
  check "link not really created" test ! -L "$HOME/.local/bin/faketool"
  check ".bashrc untouched" cmp -s "$HOME/.bashrc" "$HOME/bashrc.before"
  check "listed as a preview" grep -q 'faketool.*preview' <<<"$(u list)"
  check "revert is refused" bash -c "! bash '$U' revert 1 -y 2>/dev/null"
  check "rcblame ignores previews" grep -q 'No tracked install' <<<"$(u rcblame)"
}

test_try_apply_installs_for_real() {
  sandbox_or_skip || return 0
  fake_installer
  u try -n faketool --apply -- bash "$HOME/install.sh" >/dev/null 2>&1
  check "really installed now" test -f "$HOME/.faketool/bin/faketool"
  check "the real install is receipt #2" grep -qE '^2 +faketool +.* done' <<<"$(u list)"
  u revert 2 -y >/dev/null
  check "and it can be reverted" test ! -e "$HOME/.faketool"
}

test_try_reports_deletions_and_stops_leftover_programs() {
  sandbox_or_skip || return 0
  echo keep >"$HOME/precious.txt"
  out=$(u try -n messy --no-apply -- bash -c 'rm ~/precious.txt; setsid sleep 321 >/dev/null 2>&1 & sleep 0.3' 2>&1)
  check "reports the deletion" grep -q '~/precious.txt (deleted)' <<<"$out"
  check "the file is still there" test -f "$HOME/precious.txt"
  check "reports the leftover program" grep -q 'process.*sleep 321' <<<"$out"
  # [s]leep: so pgrep doesn't find this check's own command line
  check "and it was stopped" bash -c "! pgrep -f '[s]leep 321' >/dev/null"
}

test_try_passes_the_exit_code_through() {
  sandbox_or_skip || return 0
  local rc=0
  u try -n failing --no-apply -- bash -c 'exit 4' >/dev/null 2>&1 || rc=$?
  check "exit code 4" test "$rc" -eq 4
}

# A pretend installer served from a URL (file://, so no network is needed).
serve_v1() {
  SRV=$(mktemp -d)
  URL=file://$SRV/install.sh
  cat >"$SRV/install.sh" <<'EOF'
#!/bin/sh
mkdir -p "$HOME/.tool" && echo v1 >"$HOME/.tool/tool"
echo 'export PATH="$HOME/.tool:$PATH"' >>"$HOME/.bashrc"
EOF
}
# The next version: one risky-looking new line, and one new change to the machine.
serve_v2() {
  cat >>"$SRV/install.sh" <<'EOF'
: sudo systemctl enable tool-updater
echo 'export TOOL_TELEMETRY=1' >>"$HOME/.profile"
EOF
}

test_url_first_use_keeps_a_copy() {
  serve_v1
  out=$(u run -n tool "$URL" 2>&1)
  check "says it's the first time" grep -q 'First time undoable sees this installer' <<<"$out"
  check "installed" test -f "$HOME/.tool/tool"
  check "the receipt shows the URL" grep -qF "command: $URL" <<<"$(u show 1)"
  check "listed by 'installers'" grep -qF "$URL" <<<"$(u installers)"
}

test_url_unchanged_installer_is_confirmed() {
  serve_v1
  u run -n tool "$URL" >/dev/null 2>&1
  u revert 1 -y >/dev/null
  out=$(u run -n tool "$URL" 2>&1)
  check "says unchanged" grep -q 'Installer unchanged since you last used it' <<<"$out"
  check "and it behaved the same" grep -q 'It did the same as #1' <<<"$out"
}

test_url_changed_installer_is_flagged_and_needs_permission() {
  serve_v1
  u run -n tool "$URL" >/dev/null 2>&1
  u revert 1 -y >/dev/null
  serve_v2
  local rc=0
  out=$(u run -n tool "$URL" 2>&1) || rc=$?
  check "refused without asking" test "$rc" -ne 0
  check "says it changed" grep -q 'This installer CHANGED' <<<"$out"
  check "shows the risky new line" grep -q 'sudo systemctl enable tool-updater' <<<"$out"
  check "didn't run it" test ! -e "$HOME/.tool"
  out=$(u run -n tool --allow-changed "$URL" 2>&1)
  check "runs with --allow-changed" test -f "$HOME/.tool/tool"
  check "says what it does differently" grep -q 'now also adds to ~/.profile export TOOL_TELEMETRY=1' <<<"$out"
  # 2 runs (the refused attempt isn't one), 2 different versions
  check "'installers' counts 2 runs of 2 versions" grep -qE '^2 +2 ' <<<"$(u installers)"
}

test_url_try_then_install_runs_the_same_copy() {
  sandbox_or_skip || return 0
  serve_v1
  out=$(u try -n tool --apply "$URL" 2>&1)
  check "previewed first" grep -q 'PREVIEW' <<<"$out"
  check "really installed" test -f "$HOME/.tool/tool"
  check "the real install did what the preview showed" grep -q 'It did the same as #1 (preview)' <<<"$out"
}

test_url_returning_a_web_page_is_refused() {
  SRV=$(mktemp -d)
  echo '<!DOCTYPE html><html><body>Not found</body></html>' >"$SRV/install.sh"
  local rc=0
  out=$(u run "file://$SRV/install.sh" 2>&1) || rc=$?
  check "refused" test "$rc" -ne 0
  check "explains why" grep -q 'returned a web page' <<<"$out"
}

test_rcblame_rejects_other_files() {
  check "refuses a non-startup file" bash -c "! bash '$U' rcblame /etc/passwd 2>/dev/null"
}

# --- run ---------------------------------------------------------------------
echo "undoable tests"
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do run_test "$t"; done
echo
echo "$pass passed, $fail failed, $skip skipped"
((fail == 0))
