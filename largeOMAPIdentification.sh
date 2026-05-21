#!/usr/bin/env bash
# find-large-omap-bucket.sh
# Per-PG, deep-scrub-driven discovery of large-OMAP index objects.
#
# Default path: deep-scrub each PG, wait for it to finish, then read the
# large-omap finding straight from the cluster log. No object listing.
# Pass --validate to additionally confirm key counts with rados listomapkeys.
#
# Usage: INDEX_POOL=default.rgw.buckets.index TOP_N=5 ./find-large-omap-bucket.sh [--validate]

set -u

INDEX_POOL="${INDEX_POOL:-default.rgw.buckets.index}"
TOP_N="${TOP_N:-5}"                 # how many heaviest PGs to inspect
POLL_INTERVAL="${POLL_INTERVAL:-5}" # seconds between scrub-completion checks
SCRUB_WAIT="${SCRUB_WAIT:-900}"     # max seconds to wait per deep-scrub
LOG_WAIT="${LOG_WAIT:-15}"          # seconds to let the cluster log populate after scrub
VALIDATE=0
[ "${1:-}" = "--validate" ] && VALIDATE=1

echo "pool=$INDEX_POOL top_n=$TOP_N validate=$VALIDATE poll=${POLL_INTERVAL}s"

# --- Step 1: rank PGs by omap keys (cheap: reads existing stats only) ---
echo; echo "### Suspect PGs (top $TOP_N by omap_keys)"
RANK=$(ceph pg ls-by-pool "$INDEX_POOL" --format=json | jq -r '
  .pg_stats[] | "\(.stat_sum.num_omap_keys)\t\(.stat_sum.num_omap_bytes)\t\(.stat_sum.num_objects)\t\(.pgid)\t\(.last_deep_scrub_stamp)"' \
  | sort -nr)
{
  printf "OMAP_KEYS\tOMAP_BYTES\tNUM_OBJECTS\tPGID\tLAST_DEEP_SCRUB\n"
  echo "$RANK" | head -n "$TOP_N"
} | column -t -s $'\t'
mapfile -t SUSPECT_PGS < <(echo "$RANK" | head -n "$TOP_N" | awk '{print $4}')

# --- wait for a deep-scrub to actually complete (poll pg query) ---
wait_for_scrub() {
  local pg=$1 before now deadline
  before=$(ceph pg "$pg" query | jq -r '.info.stats.last_deep_scrub_stamp')
  ceph pg deep-scrub "$pg" >/dev/null
  echo "  deep-scrub scheduled (was: $before)"
  deadline=$(( $(date +%s) + SCRUB_WAIT ))
  while :; do
    now=$(ceph pg "$pg" query | jq -r '.info.stats.last_deep_scrub_stamp')
    if [ "$now" != "$before" ]; then
      echo "  deep-scrub complete (now: $now)"
      return 0
    fi
    [ "$(date +%s)" -ge "$deadline" ] && { echo "  ! timeout after ${SCRUB_WAIT}s"; return 1; }
    sleep "$POLL_INTERVAL"
  done
}

# dedup + summary state (indexed by object name; an object lives in one PG)
TOTAL=0
ORDER=()                  # preserves discovery order of unique objects
declare -A S_KEYS S_BYTES S_PG

# --- Step 2: one PG at a time -> scrub -> wait -> read log -> (optional) validate ---
for pg in "${SUSPECT_PGS[@]}"; do
  echo; echo "### PG $pg"
  if ! wait_for_scrub "$pg"; then
    echo "  skipping log scan (scrub did not complete)"
    continue
  fi

  echo "  waiting ${LOG_WAIT}s for cluster log to populate..."
  sleep "$LOG_WAIT"

  # pgid used verbatim in grep -- no escaping / modification
  HITS=$(ceph log last 2000 cluster | grep -i "large omap object found" | grep "$pg")
  if [ -z "$HITS" ]; then
    echo "  no large omap reported for $pg"
    continue
  fi

  while IFS= read -r line; do
    obj=$(echo "$line"  | grep -oE '\.dir\.[^ ]+' | sed 's/:head$//')
    [ -z "$obj" ] && continue
    keys=$(echo "$line" | sed -nE 's/.*Key count: ([0-9]+).*/\1/p')
    bytes=$(echo "$line"| sed -nE 's/.*Size \(bytes\): ([0-9]+).*/\1/p')

    # collapse duplicates: record each object once
    if [ -z "${S_PG[$obj]:-}" ]; then
      ORDER+=("$obj")
      S_KEYS[$obj]="${keys:-?}"; S_BYTES[$obj]="${bytes:-?}"; S_PG[$obj]="$pg"
      TOTAL=$((TOTAL + 1))
      echo "  LARGE  keys=${keys:-?} bytes=${bytes:-?}  $obj"
      if [ "$VALIDATE" -eq 1 ]; then
        vkeys=$(rados -p "$INDEX_POOL" listomapkeys "$obj" 2>/dev/null | wc -l)
        echo "         validated keys=$vkeys (rados listomapkeys)"
      fi
    fi
  done <<< "$HITS"
done

# --- Step 3: final summary ---
echo; echo "### Summary"
echo "Total large OMAPs detected: $TOTAL"
if [ "$TOTAL" -gt 0 ]; then
  echo
  {
    printf "PGID\tOBJECT\tKEYS\tBYTES\tBUCKET\n"
    for obj in "${ORDER[@]}"; do
      marker=$(echo "$obj" | sed -E 's/^\.dir\.(.*)\.[0-9]+$/\1/')
      bucket=$(radosgw-admin metadata get "bucket.instance:$marker" 2>/dev/null \
               | jq -r '.data.bucket_info.bucket.name // empty')
      printf "%s\t%s\t%s\t%s\t%s\n" \
        "${S_PG[$obj]}" "$obj" "${S_KEYS[$obj]}" "${S_BYTES[$obj]}" "${bucket:-<unresolved>}"
    done
  } | column -t -s $'\t'
fi