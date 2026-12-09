# shellcheck shell=bash
# The terminal menu (whiptail): everything the commands do, with arrow keys.

UI_H=20 UI_W=76

ui_size() {
  local lines cols
  lines=$(tput lines 2>/dev/null || echo 24)
  cols=$(tput cols 2>/dev/null || echo 80)
  UI_H=$((lines - 4)); ((UI_H < 18)) && UI_H=18
  UI_W=$((cols - 6)); ((UI_W > 100)) && UI_W=100; ((UI_W < 60)) && UI_W=60
  return 0
}

# whiptail draws on stdout and writes the answer to stderr; swap them to capture it.
wt() { whiptail --backtitle "undoable $UNDOABLE_VERSION — install receipts" "$@" 3>&1 1>&2 2>&3; }

# Run a command (in a subshell, so its errors can't close the menu) and show its output.
ui_output() { # ui_output TITLE COMMAND...
  local title=$1 tmp
  shift
  tmp=$(mktemp)
  (colors_off; "$@") >"$tmp" 2>&1 || true
  whiptail --title "$title" --scrolltext --textbox "$tmp" "$UI_H" "$UI_W" || true
  rm -f "$tmp"
}

ui_pause() { echo; read -rp "Press Enter to go back to the menu..." _; }

ui_receipt() {
  local id=$1 name status choice
  while true; do
    name=$(meta_get "$id" name)
    status=$(meta_get "$id" status)
    choice=$(wt --title "Receipt #$id — $name" --menu "Status: $status" "$UI_H" "$UI_W" 6 \
      show "Show what this install changed" \
      preview "Preview a revert (changes nothing)" \
      revert "Revert this install" \
      forget "Delete this receipt" \
      back "Back") || return 0
    case $choice in
      show) ui_output "Receipt #$id — $name" cmd_show "$id" ;;
      preview) ui_output "Revert preview #$id" cmd_revert "$id" --dry-run ;;
      revert)
        if wt --title "Revert #$id" --yesno "Revert '$name'?\n\nFiles it created (and haven't changed since) are deleted, its lines come out of your startup files, and its cron jobs and services are removed.\n\nTip: choose 'Preview a revert' first to see exactly what will happen." "$UI_H" "$UI_W"; then
          ui_output "Revert #$id" cmd_revert "$id" -y
        fi
        ;;
      forget)
        if wt --title "Delete receipt #$id" --defaultno --yesno "Delete the receipt for '$name'?\n\nThe installed files stay where they are; you just won't be able to revert them any more." 12 "$UI_W"; then
          (cmd_forget "$id" -y) >/dev/null 2>&1 || true
          return 0
        fi
        ;;
      back) return 0 ;;
    esac
  done
}

ui_new() {
  local cmd name
  cmd=$(wt --title "Track a new install" --inputbox "The installer's URL (undoable keeps a copy and warns when it changes), or a command exactly as you'd type it.\n\nExamples:  https://example.com/install.sh\n           curl -fsSL https://example.com/install.sh | bash" 13 "$UI_W") || return 0
  [[ -n $cmd ]] || return 0
  local default
  if is_url "$cmd"; then default=$(url_name "$cmd"); else default=$(printf '%s' "$cmd" | cut -c1-30); fi
  name=$(wt --title "Track a new install" --inputbox "A short name for this receipt:" 10 "$UI_W" "$default") || return 0
  clear
  echo "Running: $cmd"
  echo
  if is_url "$cmd"; then
    (cmd_run -n "${name:-$default}" "$cmd") || true
  else
    (cmd_run -n "${name:-$cmd}" -- bash -c "$cmd") || true
  fi
  ui_pause
}

ui_try() {
  local cmd name
  cmd=$(wt --title "Try an install in a sandbox" --inputbox "The installer's URL (best: undoable keeps a copy and warns when it changes), or a whole command. It runs in a sandbox: nothing on your machine changes unless you then say yes.\n\nExamples:  https://example.com/install.sh\n           curl -fsSL https://example.com/install.sh | bash" 14 "$UI_W") || return 0
  [[ -n $cmd ]] || return 0
  local default
  if is_url "$cmd"; then default=$(url_name "$cmd"); else default=$(printf '%s' "$cmd" | cut -c1-30); fi
  name=$(wt --title "Try an install in a sandbox" --inputbox "A short name for this receipt:" 10 "$UI_W" "$default") || return 0
  clear
  echo "Trying in a sandbox: $cmd"
  echo
  if is_url "$cmd"; then
    (cmd_try -n "${name:-$default}" "$cmd") || true
  else
    (cmd_try -n "${name:-$cmd}" -- bash -c "$cmd") || true
  fi
  ui_pause
}

ui_begin() {
  local name
  name=$(wt --title "Track a manual install" --inputbox "Name for this receipt:" 10 "$UI_W" "manual") || return 0
  clear
  (cmd_begin "${name:-manual}") || { ui_pause; return 0; }
  wt --title "Tracking" --msgbox "Tracking started.\n\nInstall whatever you like (in this or another terminal), then come back and choose 'Stop tracking'." 12 "$UI_W" || true
}

cmd_ui() {
  command -v whiptail >/dev/null || die "the menu needs whiptail: sudo apt install whiptail"
  local choice id items
  while true; do
    ui_size
    items=()
    for id in $(receipt_ids | sort -rn); do
      [[ -d $DATA/$id/changes ]] || continue
      items+=("$id" "$(printf '%-22.22s %-11.11s %-9s %s' "$(meta_get "$id" name)" \
        "$(meta_get "$id" started | cut -c6-16)" "$(meta_get "$id" status)" "$(receipt_summary "$id")")")
    done
    if [[ -f $DATA/active ]]; then
      items+=(end "■ Stop tracking (#$(cat "$DATA/active")) and show the receipt")
    else
      items+=(try "▶ Try an install in a sandbox first (changes nothing)"
        new "+ Track a new install command" begin "● Start tracking a manual install")
    fi
    items+=(installers "≡ Installers I've used, and which ones changed"
      rcblame "? Which install added each line of my .bashrc etc."
      cost "⏱ How much each install slows down a new terminal" quit "Quit")
    choice=$(wt --title "undoable" --menu "Pick a receipt to see or revert it, or track something new:" \
      "$UI_H" "$UI_W" $((UI_H - 8)) "${items[@]}") || break
    case $choice in
      quit) break ;;
      new) ui_new ;;
      try) ui_try ;;
      begin) ui_begin ;;
      end) clear; ui_output "New receipt" cmd_end ;;
      rcblame) ui_output "Who added what to your startup files" cmd_rcblame ;;
      installers) ui_output "Installers you've used" cmd_installers ;;
      cost)
        whiptail --title "Measuring" --infobox "Opening test shells to time your startup files...\nThis takes a few seconds per install." 8 64
        ui_output "Startup cost of each install" cmd_rcblame --cost
        ;;
      *) ui_receipt "$choice" ;;
    esac
  done
  clear
}
