#!/bin/bash

# Generate self-signed certificates for h3spec testing
# These certificates are for testing only and should NOT be used in production

set -e

CERT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$CERT_DIR"

echo "Generating self-signed certificates for h3spec testing..."
echo "Directory: $CERT_DIR"
echo ""

# Generate private key and certificate
openssl req -x509 -newkey rsa:2048 \
  -keyout localhost.key \
  -out localhost.crt \
  -days 365 \
  -nodes \
  -subj "/CN=localhost/O=h3spec-test/C=US" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1" \
  2>/dev/null

if [ $? -eq 0 ]; then
  echo "✓ Certificates generated successfully!"
  echo ""
  echo "Files created:"
  echo "  - localhost.key (private key)"
  echo "  - localhost.crt (certificate)"
  echo ""
  echo "These certificates are valid for 365 days."
  echo ""
  echo "Note: These are self-signed certificates for testing only."
  echo "h3spec should be run with --no-validate flag."
else
  echo "✗ Failed to generate certificates"
  exit 1
fi
