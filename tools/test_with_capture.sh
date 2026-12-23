#!/bin/bash
# Test missing_extension with packet capture

# Kill any existing h3spec_server
pkill -f h3spec_server || true

# Start packet capture in background
echo "Starting packet capture..."
sudo tcpdump -i lo0 -n "udp port 4433" -w missing_ext.pcap -v &
TCPDUMP_PID=$!

# Give tcpdump time to start
sleep 1

# Start the server in background
echo "Starting h3spec server..."
./h3spec_server > server_capture.log 2>&1 &
SERVER_PID=$!

# Wait for server to be ready
sleep 2

# Run the h3spec test
echo "Running h3spec missing_extension test..."
./h3spec 127.0.0.1 4433 --no-validate --match "missing_extension" 2>&1 | tee h3spec_capture.log

# Stop server
kill $SERVER_PID 2>/dev/null || true

# Stop packet capture
sleep 1
sudo kill $TCPDUMP_PID 2>/dev/null || true

echo ""
echo "Packet capture saved to: missing_ext.pcap"
echo "Server log saved to: server_capture.log"
echo "h3spec output saved to: h3spec_capture.log"
echo ""
echo "To analyze the capture:"
echo "  sudo tcpdump -r missing_ext.pcap -X"
