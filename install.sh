#!/usr/bin/env bash
# Install undoable without needing make.
#   sudo ./install.sh                      -> /usr/local/bin/undoable
#   PREFIX=~/.local ./install.sh           -> ~/.local/bin/undoable (no sudo)
#   sudo ./install.sh --uninstall
set -euo pipefail

PREFIX=${PREFIX:-/usr/local}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if [[ ${1:-} == --uninstall ]]; then
  rm -f "$PREFIX/bin/undoable"
  rm -rf "${PREFIX:?}/lib/undoable"
  echo "Removed undoable from $PREFIX. Your receipts in ~/.local/share/undoable were kept."
  exit 0
fi

install -d "$PREFIX/bin" "$PREFIX/lib/undoable"
install -m 755 "$here/bin/undoable" "$PREFIX/bin/undoable"
install -m 644 "$here"/lib/undoable/*.sh "$PREFIX/lib/undoable/"
echo "Installed undoable $("$PREFIX/bin/undoable" --version | cut -d' ' -f2) to $PREFIX/bin/undoable"
case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "Note: $PREFIX/bin isn't on your PATH yet." ;;
esac
