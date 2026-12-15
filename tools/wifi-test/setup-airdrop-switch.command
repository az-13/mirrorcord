#!/bin/zsh
# One-time setup for the Mirrorcord Wi-Fi test: lets it switch the Mac's AirDrop radio (awdl0) off and back on
# without asking for a password each time. It adds one rule to /etc/sudoers.d that allows exactly two commands,
# for your user only, and nothing else:
#     /sbin/ifconfig awdl0 down        /sbin/ifconfig awdl0 up
# To undo it:  sudo rm /etc/sudoers.d/mirrorcord-airdrop-radio
emulate -L zsh
set -e
F=/etc/sudoers.d/mirrorcord-airdrop-radio
TMP=$(mktemp)
print -r -- "$(id -un) ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up" > $TMP
/usr/sbin/visudo -cf $TMP >/dev/null   # check the rule first: a broken rules file would stop sudo working
print "Setting up the AirDrop radio switch. macOS asks for your Mac password once."
sudo /usr/bin/install -m 0440 -o root -g wheel $TMP $F
rm -f $TMP
if sudo -k; sudo -n -l /sbin/ifconfig awdl0 down >/dev/null 2>&1; then
  print "Done. The Wi-Fi test now switches the AirDrop radio off while it runs, and back on when you close it."
else
  print "The rule is installed, but macOS isn't using it. Nothing else was changed."
fi
