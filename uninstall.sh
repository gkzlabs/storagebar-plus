#!/bin/zsh
# Removes StorageBar+, its login items and its saved history.
# Also cleans up a legacy StorageBar (upstream bundle id) install if present.
LABEL=info.gkz.storagebarplus
legacy=com.abdulfatiraziz.storagebar
for l in "$LABEL" "$legacy"; do
  launchctl bootout "gui/$(id -u)/$l" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$l.plist"
  defaults delete "$l" 2>/dev/null || true
done
pkill -x StorageBar 2>/dev/null || true
rm -rf "$HOME/Applications/StorageBar+.app" "$HOME/Library/Application Support/StorageBar+"
echo "StorageBar+ removed."
