# The README demo, recorded with VHS (https://github.com/charmbracelet/vhs).
# Regenerate from the repo root, as root (try's full sandbox mode), on Linux or WSL:
#   vhs demo/demo.tape
# Everything runs in a throwaway home folder, so your real files are never touched.

Output demo/demo.gif

Set Shell "bash"
Set FontSize 15
Set Width 1180
Set Height 640
Set Padding 18
Set TypingSpeed 18ms
Set Theme "Catppuccin Mocha"
Set WaitTimeout 120s
Set WaitPattern /\$ *$/

Hide
Type `U=$PWD/bin/undoable; export HOME=$(mktemp -d) PS1='\[\e[1;36m\]$\[\e[0m\] '; cp /etc/skel/.bashrc /etc/skel/.profile ~; cd ~; alias undoable="bash $U"; clear`
Enter
Sleep 1s
Show

# 1. Preview the installer in a sandbox, then install it for real
Type "# Try an installer first: it runs in a sandbox, nothing on your machine changes"
Enter
Sleep 600ms
Type `undoable try -n nvm -- bash -c "curl -so- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash >/dev/null 2>&1"`
Sleep 400ms
Enter
Wait /Install it for real now/
Sleep 4s
Type "y"
Sleep 300ms
Enter
Wait
Sleep 3s

Hide
Type "clear"
Enter
Show

# 2. What it costs every new terminal
Type "# What does each install cost every new terminal?"
Enter
Sleep 500ms
Type "undoable rcblame --cost"
Enter
Wait
Sleep 4s

Hide
Type "clear"
Enter
Show

# 3. Undo it
Type "# Changed your mind? Undo it"
Enter
Sleep 500ms
Type "undoable revert 2 -y"
Enter
Wait
Sleep 1s
Type "undoable list"
Enter
Wait
Sleep 5s
