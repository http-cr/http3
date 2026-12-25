#!/usr/bin/env bash
#
# Checks conformance with HTTP/3, QPACK, QUIC and TLS by means of h3spec.
#
#     tools/h3spec.sh SERVER [PORT]
#
# SERVER is the compiled tools/server.cr. $H3SPEC is the h3spec to use; without it,
# version 0.1.15 is downloaded. Fails unless all cases, and at least $CASES, pass.
#
# These are skipped:
# * Two about clients without transport parameters. ngtcp2 closes the connection as
#   it must, but with the code TRANSPORT_PARAMETER_ERROR instead of the TLS alert
#   missing_extension.
# * One about 0-RTT, which HTTP3::Server does not support.
set -euo pipefail

VERSION=0.1.15
CASES=83

[ $# -ge 1 ] || { echo "usage: tools/h3spec.sh SERVER [PORT]" >&2; exit 2; }
server="$1" port="${2:-23110}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
certificates="$root/spec/fixtures"
work="$(mktemp -d)"
pid=
stop() { [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; wait 2>/dev/null || true; }
trap 'stop; rm -rf "$work"' EXIT

h3spec="${H3SPEC:-}"
if [ -z "$h3spec" ]; then
  case "$(uname -sm)" in
    "Linux x86_64") asset=h3spec-linux-x86_64 checksum=c3c5f497153f4ba81f82023791ba7f9a4bc46d4141211e614196f141c5996830 ;;
    "Darwin arm64") asset=h3spec-mac-arm64 checksum=a8ca5692abd82ffe09c9f8595b91b87a1700acd6900617b81d8434558006ac32 ;;
    *) echo "There is no h3spec for $(uname -sm); set \$H3SPEC" >&2; exit 2 ;;
  esac
  h3spec="$work/h3spec"
  curl --fail --silent --show-error --location --output "$h3spec" \
    "https://github.com/kazu-yamamoto/h3spec/releases/download/v$VERSION/$asset"
  echo "$checksum  $h3spec" | shasum -a 256 --check --quiet
  chmod +x "$h3spec"
fi

"$server" 127.0.0.1 "$port" "$certificates/server.crt" "$certificates/server.key" >"$work/server.log" 2>&1 &
pid=$!
for _ in $(seq 600); do
  grep -q '^READY' "$work/server.log" && break
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
if ! grep -q '^READY' "$work/server.log"; then
  cat "$work/server.log" >&2
  echo "FAILED: the server did not start" >&2
  exit 1
fi

status=0
"$h3spec" --no-validate --timeout=5000 \
  --skip="quic_transport_parameters extension" --skip="CRYPTO in 0-RTT" 127.0.0.1 "$port" | tee "$work/result" || status=$?
count="$(sed -nE 's/^([0-9]+) examples?, 0 failures$/\1/p' "$work/result")"
if [ "$status" -ne 0 ] || [ "${count:-0}" -lt "$CASES" ] || ! kill -0 "$pid"; then
  cat "$work/server.log" >&2
  echo "FAILED: ${count:-not all} cases passed, expected $CASES" >&2
  exit 1
fi
echo "PASSED $count cases"
