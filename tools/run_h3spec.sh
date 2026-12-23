#!/bin/bash

# h3spec Test Runner
#
# This script:
# 1. Compiles the h3spec test server
# 2. Starts the server in the background
# 3. Runs h3spec conformance tests
# 4. Stops the server
# 5. Reports results

set -e

# Configuration
HOST="${H3SPEC_HOST:-127.0.0.1}"
PORT="${H3SPEC_PORT:-4433}"
TIMEOUT="${H3SPEC_TIMEOUT:-2000}"
QLOG_DIR="${H3SPEC_QLOG_DIR:-}"
KEY_LOG_FILE="${H3SPEC_KEY_LOG_FILE:-}"
MATCH="${H3SPEC_MATCH:-}"
SKIP="${H3SPEC_SKIP:-}"
DEBUG="${H3SPEC_DEBUG:-}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Get script directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."

echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BLUE}  h3spec Conformance Testing${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# Check if certificates exist
if [ ! -f "tools/localhost.crt" ] || [ ! -f "tools/localhost.key" ]; then
  echo -e "${YELLOW}Certificates not found. Generating...${NC}"
  cd tools && ./generate_certs.sh && cd ..
  echo ""
fi

# Check if h3spec exists
if [ ! -f "tools/h3spec" ]; then
  echo -e "${RED}Error: h3spec binary not found${NC}"
  echo "Please download it first:"
  echo "  cd tools"
  echo "  curl -L -o h3spec https://github.com/kazu-yamamoto/h3spec/releases/download/v0.1.13/h3spec-mac-arm64"
  echo "  chmod +x h3spec"
  exit 1
fi

# Compile the test server
echo -e "${BLUE}[1/5]${NC} Compiling h3spec test server..."
if crystal build tools/h3spec_server.cr -o tools/h3spec_server 2>&1 | grep -E "Error|Warning"; then
  echo -e "${RED}Compilation warnings/errors detected${NC}"
fi

if [ ! -f "tools/h3spec_server" ]; then
  echo -e "${RED}Error: Failed to compile test server${NC}"
  exit 1
fi
echo -e "${GREEN}✓ Server compiled${NC}"
echo ""

# Start the server in the background
echo -e "${BLUE}[2/5]${NC} Starting test server on ${HOST}:${PORT}..."
cd tools
LOG_LEVEL="DEBUG" H3SPEC_HOST="$HOST" H3SPEC_PORT="$PORT" ./h3spec_server > server.log 2>&1 &
SERVER_PID=$!
cd ..

# Wait for server to start
echo -n "Waiting for server to be ready"
MAX_WAIT=10
for i in $(seq 1 $MAX_WAIT); do
  sleep 0.5
  echo -n "."
  # Check if server is still running
  if ! kill -0 $SERVER_PID 2>/dev/null; then
    echo ""
    echo -e "${RED}✗ Server failed to start${NC}"
    echo ""
    echo "Server log:"
    cat tools/server.log
    exit 1
  fi
  # Try to detect if server is ready (check if it's listening)
  if [ $i -gt 2 ]; then
    # Give it a bit more time to initialize
    break
  fi
done
echo ""
echo -e "${GREEN}✓ Server started (PID: $SERVER_PID)${NC}"
echo ""

# Cleanup function
cleanup() {
  echo ""
  echo -e "${BLUE}[5/5]${NC} Stopping server..."
  if kill -0 $SERVER_PID 2>/dev/null; then
    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
  fi
  echo -e "${GREEN}✓ Server stopped${NC}"
}

# Register cleanup on exit
trap cleanup EXIT INT TERM

# Build h3spec command
echo -e "${BLUE}[3/5]${NC} Running h3spec tests..."
echo ""

H3SPEC_CMD="./tools/h3spec $HOST $PORT --no-validate --timeout=$TIMEOUT"

# Add optional flags
[ -n "$QLOG_DIR" ] && H3SPEC_CMD="$H3SPEC_CMD --qlog-dir=$QLOG_DIR"
[ -n "$KEY_LOG_FILE" ] && H3SPEC_CMD="$H3SPEC_CMD --key-log-file=$KEY_LOG_FILE"
[ -n "$MATCH" ] && H3SPEC_CMD="$H3SPEC_CMD --match=\"$MATCH\""
[ -n "$SKIP" ] && H3SPEC_CMD="$H3SPEC_CMD --skip=\"$SKIP\""
[ -n "$DEBUG" ] && H3SPEC_CMD="$H3SPEC_CMD --debug"

echo "Command: $H3SPEC_CMD"
echo ""
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# Run h3spec and capture output
if eval $H3SPEC_CMD 2>&1 | tee tools/h3spec_results.txt; then
  EXIT_CODE=0
else
  EXIT_CODE=$?
fi

echo ""
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

# Parse results
echo -e "${BLUE}[4/5]${NC} Analyzing results..."
echo ""

if [ -f "tools/h3spec_results.txt" ]; then
  # Parse the summary line at the end (e.g., "49 examples, 48 failures")
  SUMMARY=$(grep "examples," tools/h3spec_results.txt | tail -1)

  if [ -n "$SUMMARY" ]; then
    TOTAL=$(echo "$SUMMARY" | grep -oE '[0-9]+ examples' | grep -oE '[0-9]+')
    FAILED=$(echo "$SUMMARY" | grep -oE '[0-9]+ failures' | grep -oE '[0-9]+' || echo "0")
    PASSED=$((TOTAL - FAILED))
  else
    # Fallback: count pass/fail marks
    PASSED=$(grep -c "\[✔\]" tools/h3spec_results.txt || echo "0")
    FAILED=$(grep -c "\[✘\]" tools/h3spec_results.txt || echo "0")
    TOTAL=$((PASSED + FAILED))
  fi

  echo "Results:"
  echo -e "  Total:   $TOTAL tests"
  echo -e "  ${GREEN}Passed:  $PASSED${NC}"
  if [ "$FAILED" -gt 0 ]; then
    echo -e "  ${RED}Failed:  $FAILED${NC}"
  else
    echo -e "  Failed:  $FAILED"
  fi
  echo ""

  if [ "$TOTAL" -gt 0 ]; then
    PASS_RATE=$(awk "BEGIN {printf \"%.1f\", ($PASSED/$TOTAL)*100}")
    if [ "$FAILED" -gt 0 ]; then
      echo -e "Pass rate: ${YELLOW}${PASS_RATE}%${NC}"
    else
      echo -e "Pass rate: ${GREEN}${PASS_RATE}%${NC}"
    fi
  fi
  echo ""

  # Show summary of failed tests if any
  if [ "$FAILED" -gt 5 ]; then
    echo -e "${YELLOW}Too many failures to display ($FAILED). Check tools/h3spec_results.txt for details.${NC}"
  elif [ "$FAILED" -gt 0 ]; then
    echo -e "${YELLOW}Failed tests:${NC}"
    grep "\[✘\]" tools/h3spec_results.txt | head -20 || true
    echo ""
  fi

  echo "Full results saved to: tools/h3spec_results.txt"
else
  echo -e "${YELLOW}Warning: Could not find results file${NC}"
fi

echo ""
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

if [ "$EXIT_CODE" -eq 0 ] && [ "$FAILED" -eq 0 ]; then
  echo -e "${GREEN}✓ All tests passed!${NC}"
else
  echo -e "${YELLOW}⚠ Some tests failed or h3spec encountered errors${NC}"
  echo "Check tools/server.log for server logs"
  echo "Check tools/h3spec_results.txt for detailed results"
fi

echo ""

exit $EXIT_CODE
