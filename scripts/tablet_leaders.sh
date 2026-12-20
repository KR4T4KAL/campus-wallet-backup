#!/usr/bin/env bash
# B6: show per-tablet Raft leadership for the wallet tables.
# YugabyteDB splits every table into tablets; each tablet is a Raft group with
# its own leader. This prints, for each table, every tablet and the node that
# currently leads it, plus the list of tablet servers.
# Usage: bash scripts/tablet_leaders.sh            (tables: accounts transfers ledger_entries)
#        bash scripts/tablet_leaders.sh files backup_jobs
source "$(dirname "$0")/_common.sh"
load_env
require docker

# Masters run on each node at port 7100; only list the nodes that are up.
MASTERS=$(docker compose ps --services --status running | tr -d '\r' | grep -E '^yb[123]$' | sed 's/$/:7100/' | paste -sd, -)
TABLES=("$@"); [ ${#TABLES[@]} -gt 0 ] || TABLES=(accounts transfers ledger_entries)
yb_admin() { timeout 40 docker compose exec -T yb1 bin/yb-admin --master_addresses "$MASTERS" "$@"; }

echo "$(date '+%Y-%m-%d %H:%M:%S %z')  masters queried: $MASTERS"
step "Tablet servers (UUID -> host)"
yb_admin list_all_tablet_servers || echo "yb-admin failed (is yb1 up?)"
for t in "${TABLES[@]}"; do
  step "Tablets of $t and their current Raft leader"
  yb_admin list_tablets ysql.yugabyte "$t" || echo "could not list tablets of $t"
done
