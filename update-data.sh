#!/usr/bin/env bash
# Refresh the dashboard's polling and economic data caches.
#
# Usage:
#   ./update-data.sh              # fetch + report changes
#   ./update-data.sh --quiet      # fetch silently (for cron)

# Sources:
#   Polling: The New York Times / FiveThirtyEight (approval, Senate, House)
#   Economic series: FRED, Federal Reserve Bank of St. Louis

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLL_FILE="$SCRIPT_DIR/president.csv"
ECON_FILE="$SCRIPT_DIR/economic.csv"
POLL_URL="https://www.nytimes.com/newsgraphics/polls/approval/president.csv"
RACE_URL="https://www.nytimes.com/newsgraphics/polls"
FRED_URL="https://api.stlouisfed.org/fred/series/observations"
QUIET="${1:-}"

log() {
  [[ "$QUIET" == "--quiet" ]] || echo "$@"
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

download() {
  local url="$1"
  local target="$2"
  local http_code

  http_code=$(curl --fail --location --silent --show-error \
    --write-out '%{http_code}' --output "$target" "$url")

  if [[ "$http_code" != "200" ]]; then
    log "ERROR: HTTP $http_code from ${url%%\?*}"
    exit 1
  fi
}

replace_if_changed() {
  local candidate="$1"
  local destination="$2"
  local label="$3"

  if [[ -f "$destination" ]] && cmp -s "$candidate" "$destination"; then
    log "$label is already up to date"
    return
  fi

  cp "$candidate" "$destination"
  log "Updated $label ($(($(wc -l < "$destination") - 1)) observations)"
}

log "Fetching presidential approval polling…"
poll_tmp="$TMP_DIR/president.csv"
download "$POLL_URL" "$poll_tmp"

if [[ $(wc -l < "$poll_tmp") -lt 10 ]] || ! head -n 1 "$poll_tmp" | grep -q 'poll_id'; then
  log "ERROR: Polling download looks malformed; keeping the existing cache"
  exit 1
fi

replace_if_changed "$poll_tmp" "$POLL_FILE" "polling data"

for chamber in senate house; do
  log "Fetching $chamber race polling…"
  raw_tmp="$TMP_DIR/$chamber-raw.csv"
  race_tmp="$TMP_DIR/$chamber.csv"
  download "$RACE_URL/$chamber.csv" "$raw_tmp"
  python3 -I "$SCRIPT_DIR/scripts/trim-race-polls.py" "$raw_tmp" "$race_tmp"

  if [[ $(wc -l < "$race_tmp") -lt 100 ]]; then
    log "ERROR: $chamber polling has too few general-election rows; keeping the existing cache"
    exit 1
  fi

  replace_if_changed "$race_tmp" "$SCRIPT_DIR/$chamber.csv" "$chamber race polling"
done

log "Fetching economic indicators from FRED…"
econ_tmp="$TMP_DIR/economic.csv"
printf 'date,series,value\n' > "$econ_tmp"

# Fetch extra history so twelve complete months remain available after release lags
# and so PAYEMS can calculate the first displayed month-over-month change.
start_date=$(date -d '15 months ago' +%F)
series_ids=(SP500 NASDAQCOM DJIA CPIAUCSL PAYEMS GASREGW BOPGSTB)

if [[ -z "${FRED_API_KEY:-}" ]]; then
  echo "ERROR: FRED_API_KEY is not set (get a free key at https://fredaccount.stlouisfed.org/apikeys)" >&2
  exit 1
fi

for series_id in "${series_ids[@]}"; do
  series_tmp="$TMP_DIR/$series_id.json"
  download "$FRED_URL?series_id=$series_id&observation_start=$start_date&file_type=json&api_key=$FRED_API_KEY" "$series_tmp"

  if ! python3 -I - "$series_id" "$series_tmp" >> "$econ_tmp" <<'PY'
import json, sys
series, path = sys.argv[1], sys.argv[2]
with open(path) as f:
    observations = json.load(f)["observations"]
for obs in observations:
    value = obs.get("value", "")
    if value not in ("", "."):
        print(f"{obs['date']},{series},{value}")
PY
  then
    log "ERROR: FRED response for $series_id looks malformed; keeping the existing cache"
    exit 1
  fi
done

if [[ $(wc -l < "$econ_tmp") -lt 50 ]]; then
  log "ERROR: Economic download has too few observations; keeping the existing cache"
  exit 1
fi

replace_if_changed "$econ_tmp" "$ECON_FILE" "economic data"
log "Done — $(date -Iseconds)"
