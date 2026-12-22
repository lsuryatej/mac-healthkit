#!/usr/bin/env bash
# install.sh — Setup and teardown for mac-healthkit
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail

if [ -z "${NO_COLOR:-}" ] && [ -t 1 ]; then
  BOLD='\033[1m'; CYAN='\033[0;36m'; GREEN='\033[0;32m'
  RED='\033[0;31m'; YELLOW='\033[0;33m'; RESET='\033[0m'
else
  BOLD=''; CYAN=''; GREEN=''; RED=''; YELLOW=''; RESET=''
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
LOGGER_PLIST_NAME="com.machealthkit.logger.plist"
WATCH_PLIST_NAME="com.machealthkit.watch.plist"
REPORT_PLIST_NAME="com.machealthkit.report.plist"
LEAK_PLIST_NAME="com.machealthkit.leak.plist"
LOGGER_PLIST_DEST="$LAUNCH_AGENTS_DIR/$LOGGER_PLIST_NAME"
WATCH_PLIST_DEST="$LAUNCH_AGENTS_DIR/$WATCH_PLIST_NAME"
REPORT_PLIST_DEST="$LAUNCH_AGENTS_DIR/$REPORT_PLIST_NAME"
LEAK_PLIST_DEST="$LAUNCH_AGENTS_DIR/$LEAK_PLIST_NAME"

DATA_DIR="$HOME/.mac-healthkit"
LOG_DIR="$DATA_DIR/logs"
SNAP_DIR="$DATA_DIR/snapshots"
REPORTS_DIR="$DATA_DIR/reports"

# ── Uninstall ─────────────────────────────────────────────────────────────────
if [[ "${1:-}" == "--uninstall" ]]; then
  echo -e "${BOLD}${CYAN}mac-healthkit / Uninstall${RESET}"
  echo "────────────────────────────────────────"

  for label in "com.machealthkit.logger" "com.machealthkit.watch" "com.machealthkit.report" "com.machealthkit.leak"; do
    if launchctl list | grep -q "$label" 2>/dev/null; then
      launchctl unload "$LAUNCH_AGENTS_DIR/${label}.plist" 2>/dev/null || true
      echo -e "  ${GREEN}✓${RESET} Unloaded launchd agent: $label"
    fi
  done

  for plist in "$LOGGER_PLIST_DEST" "$WATCH_PLIST_DEST" "$REPORT_PLIST_DEST" "$LEAK_PLIST_DEST"; do
    if [ -f "$plist" ]; then
      rm -f "$plist"
      echo -e "  ${GREEN}✓${RESET} Removed: $plist"
    fi
  done

  for mhk_bin in "/usr/local/bin/mhk" "$HOME/.local/bin/mhk"; do
    if [ -f "$mhk_bin" ]; then
      rm -f "$mhk_bin" 2>/dev/null && echo -e "  ${GREEN}✓${RESET} Removed: $mhk_bin" \
        || echo -e "  ${YELLOW}▲${RESET} Could not remove $mhk_bin (needs admin): sudo rm $mhk_bin"
    fi
  done

  echo ""
  echo -e "  ${YELLOW}Note:${RESET} Your log data is kept at $DATA_DIR"
  echo "  To also remove logs and snapshots:"
  echo "    rm -rf $DATA_DIR"
  echo ""
  echo -e "${GREEN}Uninstall complete.${RESET}"
  exit 0
fi

# ── Install ───────────────────────────────────────────────────────────────────
echo -e "${BOLD}${CYAN}mac-healthkit / Install${RESET}"
echo "────────────────────────────────────────"
echo "Repo root: $REPO_ROOT"
echo ""

# Make all scripts executable
SCRIPTS=(
  "$REPO_ROOT/scripts/mac_check.sh"
  "$REPO_ROOT/scripts/mac_logger.sh"
  "$REPO_ROOT/scripts/mac_menu.sh"
  "$REPO_ROOT/scripts/mac_weekly_report.sh"
  "$REPO_ROOT/scripts/mac_disk_diff.sh"
  "$REPO_ROOT/scripts/mac_watch.sh"
  "$REPO_ROOT/scripts/mac_doctor.sh"
  "$REPO_ROOT/scripts/mac_report_gen.sh"
  "$REPO_ROOT/scripts/mac_migrate.sh"
  "$REPO_ROOT/scripts/mac_export.sh"
  "$REPO_ROOT/scripts/mac_ui.sh"
  "$REPO_ROOT/scripts/mac_leak.sh"
  "$REPO_ROOT/scripts/mac_tabs.sh"
  "$REPO_ROOT/scripts/mac_report.sh"
  "$REPO_ROOT/scripts/mac_notify.sh"
  "$REPO_ROOT/personas/engineer.sh"
  "$REPO_ROOT/personas/plaintext.sh"
  "$REPO_ROOT/personas/girlypop.sh"
)

for script in "${SCRIPTS[@]}"; do
  chmod +x "$script"
  echo -e "  ${GREEN}✓${RESET} chmod +x $(basename "$script")"
done

# Create data directories
mkdir -p "$LOG_DIR" "$SNAP_DIR" "$REPORTS_DIR"
echo -e "  ${GREEN}✓${RESET} Created: $LOG_DIR"
echo -e "  ${GREEN}✓${RESET} Created: $SNAP_DIR"
echo -e "  ${GREEN}✓${RESET} Created: $REPORTS_DIR"

# Default config (only if absent: never clobber user settings). A key that is
# missing falls back to the default shown here, so older configs keep working.
if [ ! -f "$DATA_DIR/config" ]; then
  cat > "$DATA_DIR/config" <<'CONFIG'
# mac-healthkit settings (change with `mhk notify` and `mhk tabs`, or edit by hand)
# Weekly report: opened when generated (Sundays 7 pm), with a notification that carries the verdict
auto_open=1
report_notification=1
# Alerts for CPU load, memory, battery and heavy tabs. Off: a live monitor does this better, and
# incidents are logged for the dashboard either way. `mhk notify watch on` turns it on.
watch_notifications=0
# Runaway memory, naming the app (and the browser tab when `mhk tabs on`)
leak_notifications=1
CONFIG
  echo -e "  ${GREEN}✓${RESET} Created: $DATA_DIR/config"
fi

# ── Install mhk command ───────────────────────────────────────────────────────
# /usr/local/bin is root-owned on a stock Mac, so writing there without sudo
# fails. Fall back to ~/.local/bin, which needs no admin rights.
write_mhk() {
  mkdir -p "$(dirname "$1")" && cat > "$1" <<WRAPPER
#!/usr/bin/env bash
exec "${REPO_ROOT}/scripts/mac_menu.sh" "\$@"
WRAPPER
  chmod +x "$1"
}
MHK_BIN="/usr/local/bin/mhk"
if ! write_mhk "$MHK_BIN" 2>/dev/null; then
  MHK_BIN="$HOME/.local/bin/mhk"
  write_mhk "$MHK_BIN"
fi
echo -e "  ${GREEN}✓${RESET} Installed command: mhk → $MHK_BIN"
case ":$PATH:" in
  *":$(dirname "$MHK_BIN"):"*) ;;
  *)
    echo -e "  ${YELLOW}▲${RESET} $(dirname "$MHK_BIN") is not on your PATH yet. Add it once with:"
    echo ""
    echo "      echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc && source ~/.zshrc"
    echo ""
    ;;
esac

# ── Database: import any existing CSV history (idempotent, ~1 s) ─────────────
if bash "$REPO_ROOT/scripts/mac_migrate.sh" >/dev/null 2>&1; then
  echo -e "  ${GREEN}✓${RESET} Database ready: $DATA_DIR/mhk.db"
else
  echo -e "  ${YELLOW}▲${RESET} Database import failed — run 'mhk migrate' to see why (CSV logging still works)"
fi

# Create LaunchAgents dir if needed
mkdir -p "$LAUNCH_AGENTS_DIR"

# ── Install logger plist ──────────────────────────────────────────────────────
sed "s|INSTALL_PATH_PLACEHOLDER|${REPO_ROOT}|g" \
  "$SCRIPT_DIR/$LOGGER_PLIST_NAME" > "$LOGGER_PLIST_DEST"
echo -e "  ${GREEN}✓${RESET} Installed: $LOGGER_PLIST_DEST"

# ── Install watch plist ───────────────────────────────────────────────────────
sed "s|INSTALL_PATH_PLACEHOLDER|${REPO_ROOT}|g" \
  "$SCRIPT_DIR/$WATCH_PLIST_NAME" > "$WATCH_PLIST_DEST"
echo -e "  ${GREEN}✓${RESET} Installed: $WATCH_PLIST_DEST"

# ── Install report plist ──────────────────────────────────────────────────────
sed "s|INSTALL_PATH_PLACEHOLDER|${REPO_ROOT}|g" \
  "$SCRIPT_DIR/$REPORT_PLIST_NAME" > "$REPORT_PLIST_DEST"
echo -e "  ${GREEN}✓${RESET} Installed: $REPORT_PLIST_DEST"

# ── Install leak-detector plist ───────────────────────────────────────────────
sed "s|INSTALL_PATH_PLACEHOLDER|${REPO_ROOT}|g" \
  "$SCRIPT_DIR/$LEAK_PLIST_NAME" > "$LEAK_PLIST_DEST"
echo -e "  ${GREEN}✓${RESET} Installed: $LEAK_PLIST_DEST"

# ── Process probe (optional; falls back to ps without a compiler) ─────────────
if bash -c "source '$REPO_ROOT/scripts/lib/procs.sh' && mhk_probe_ensure"; then
  echo -e "  ${GREEN}✓${RESET} Built process probe: $DATA_DIR/bin/mhk-probe (exact memory, CPU and energy per app)"
else
  echo -e "  ${YELLOW}▲${RESET} No C compiler found; using ps instead (memory reads lower for compressed apps). Install Xcode Command Line Tools for exact numbers."
fi

# ── Load launchd agents ───────────────────────────────────────────────────────
for plist_dest in "$LOGGER_PLIST_DEST" "$WATCH_PLIST_DEST" "$REPORT_PLIST_DEST" "$LEAK_PLIST_DEST"; do
  label=$(basename "$plist_dest" .plist)
  # Unload first if already running (idempotent reinstall)
  launchctl unload "$plist_dest" 2>/dev/null || true
  launchctl load -w "$plist_dest"
  echo -e "  ${GREEN}✓${RESET} Loaded launchd agent: $label"
done

# ── Success summary ───────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}${GREEN}Installation complete!${RESET}"
echo "────────────────────────────────────────"
echo ""
echo -e "${BOLD}How to use:${RESET}"
echo ""
echo "  Just type:"
echo "    mhk"
echo ""
echo "  That's it. The interactive menu will guide you from there."
echo ""
echo "  Background logger runs every 5 min automatically (launchd)."
echo "  Background watcher logs incidents every 15 min (launchd); its notifications are off: mhk notify watch on"
echo "  Leak detector checks for runaway memory every 2 min and names the app (launchd)."
echo "  To also name the browser tab: mhk tabs on"
echo "  Weekly report, verdict first, generates every Sunday at 7 pm and opens itself."
echo "  Dashboard with months of history: mhk ui"
echo ""
echo "  Log data: $LOG_DIR/health.csv"
echo "  Snapshots: $SNAP_DIR/"
echo "  Reports:   $REPORTS_DIR/"
echo ""
echo "  To uninstall: bash $REPO_ROOT/install/install.sh --uninstall"
echo ""
