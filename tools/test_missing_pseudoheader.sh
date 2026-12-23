#!/bin/bash

# Start server in background
./h3spec_server > server_missing_pseudo.log 2>&1 &
SERVER_PID=$!

# Wait for server to start
sleep 1

# Run specific test
./h3spec 127.0.0.1 4433 --no-validate --timeout=2000 --match "mandatory pseudo-header" > h3spec_missing_pseudo.log 2>&1

# Stop server
kill $SERVER_PID 2>/dev/null

echo "=== h3spec output ==="
cat h3spec_missing_pseudo.log
echo ""
echo "=== Server logs (last 50 lines) ==="
tail -50 server_missing_pseudo.log
