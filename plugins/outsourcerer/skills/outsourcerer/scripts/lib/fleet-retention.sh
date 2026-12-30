# shellcheck shell=bash
# A small registry can already hold more than 50 finished mains. This is
# only a cheap trigger. The compactor re-reads the rows under its own lock.
_main_history_full() {
  awk '/"main"[[:space:]]*:/ && /"event"[[:space:]]*:[[:space:]]*"end"/ && ++n > 50 { exit }
       END { exit !(n > 50) }' "$OSRC_SESSION_REGISTRY"
}

# Called after delivery under the same fleet-main lock used by fleet sent.
_main_prune() {
  python3 -I "$_OSRC_FACTORY_DIR/lib/fleet_receipts.py" "$OSRC_HOME"
}
