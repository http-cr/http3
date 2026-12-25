#!/usr/bin/env bash
#
# Loads a page with a headless Chrome over HTTP/3, whose script downloads and uploads
# 30 files at the same time, and checks that nothing was damaged, or used another
# protocol.
#
#     tools/browser.sh SERVER [PORT]
#
# SERVER is the compiled tools/server.cr. $CHROME is the browser; by default it is
# searched. It gets a new profile, which is deleted.
set -euo pipefail

[ $# -ge 1 ] || { echo "usage: tools/browser.sh SERVER [PORT]" >&2; exit 2; }
server="$1" port="${2:-23120}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
certificates="$root/spec/fixtures"
chrome="${CHROME:-}"
for candidate in google-chrome chromium "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
  [ -n "$chrome" ] || ! command -v "$candidate" >/dev/null || chrome="$candidate"
done
[ -n "$chrome" ] || { echo "No Chrome found; set \$CHROME" >&2; exit 2; }

work="$(mktemp -d)"
pid=
stop() { [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; wait 2>/dev/null || true; }
trap 'stop; rm -rf "$work"' EXIT

"$server" 127.0.0.1 "$port" "$certificates/server.crt" "$certificates/server.key" >"$work/server.log" 2>&1 &
pid=$!
for _ in $(seq 600); do
  grep -q '^READY' "$work/server.log" && break
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done

# Chrome trusts the certificate only because of this.
fingerprint="$(openssl x509 -in "$certificates/server.crt" -pubkey -noout |
  openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl base64)"

"$chrome" --headless=new --user-data-dir="$work/profile" --no-first-run --disable-gpu \
  --disable-background-networking --disable-component-update --disable-sync \
  --origin-to-force-quic-on="127.0.0.1:$port" --ignore-certificate-errors-spki-list="$fingerprint" \
  --virtual-time-budget=30000 --timeout=60000 --dump-dom "https://127.0.0.1:$port/" \
  >"$work/page" 2>"$work/chrome.log" || true

if ! grep -E '<p id="result">PASSED with 61 requests over h3</p>' "$work/page"; then
  cat "$work/page" "$work/chrome.log" "$work/server.log" >&2
  echo "FAILED: the page did not work" >&2
  exit 1
fi
