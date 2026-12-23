# HTTP/3 Testing Tools

This directory contains tools for HTTP/3 conformance testing.

---

## Quick Start

**Note**: These tools require full QUIC integration (pending). See [H3SPEC_STATUS.md](../H3SPEC_STATUS.md) for details.

```bash
# Once QUIC integration is complete:
./run_h3spec.sh
```

---

## Files

### h3spec Binary
- **File**: `h3spec` (73MB)
- **Version**: 0.1.13
- **Platform**: macOS ARM64
- **Source**: https://github.com/kazu-yamamoto/h3spec
- **Purpose**: HTTP/3 conformance testing tool

### Test Server
- **File**: `h3spec_server.cr`
- **Purpose**: HTTP/3 server for h3spec to test against
- **Endpoints**: 12 test endpoints (/, /echo, /large, /headers, etc.)
- **Status**: Ready, awaiting QUIC integration

### Scripts
- **`run_h3spec.sh`**: Main test runner - compiles server, runs tests, reports results
- **`generate_certs.sh`**: Generates self-signed certificates for testing

### Certificates
- **`localhost.crt`**: Self-signed certificate (365 days)
- **`localhost.key`**: Private key
- **Purpose**: TLS for h3spec testing

### Generated Files
- **`h3spec_server`**: Compiled test server binary
- **`server.log`**: Server output log
- **`h3spec_results.txt`**: Test results

---

## Usage

### Generate Certificates
```bash
./generate_certs.sh
```

### Run Tests (once QUIC is integrated)
```bash
./run_h3spec.sh
```

### Custom Options
```bash
# Match specific tests
H3SPEC_MATCH="SETTINGS" ./run_h3spec.sh

# Different port
H3SPEC_PORT=8443 ./run_h3spec.sh

# Enable debug
H3SPEC_DEBUG=1 ./run_h3spec.sh

# Increase timeout
H3SPEC_TIMEOUT=5000 ./run_h3spec.sh
```

### Run h3spec Directly
```bash
./h3spec 127.0.0.1 4433 --no-validate
```

---

## Documentation

See [../H3SPEC_TESTING.md](../H3SPEC_TESTING.md) for comprehensive documentation including:
- Installation guide
- Test server details
- Running tests
- Understanding results
- Troubleshooting
- CI integration

---

## Status

✅ All tools downloaded and configured
✅ Test server written
✅ Test runner script complete
✅ Certificates generated
✅ Documentation complete

⏳ **Blocked on**: QUIC::TLSContext implementation in QUIC shard

See [../H3SPEC_STATUS.md](../H3SPEC_STATUS.md) for detailed status and timeline.

---

## Requirements

- Crystal (recent version)
- QUIC shard with TLSContext support (pending)
- OpenSSL (for certificate generation)
- h3spec binary (included)

---

## Expected Results

Once QUIC integration is complete, we expect:
- **First run**: 70-85% pass rate
- **After fixes**: 90-95% pass rate
- **Target**: 95%+ for production

---

## Related Documents

- **H3SPEC_TESTING.md**: Full testing guide (800+ lines)
- **H3SPEC_STATUS.md**: Current status and blockers
- **SPEC_COVERAGE_ANALYSIS.md**: HTTP/3 spec coverage (98%)
- **IMPLEMENTATION_STATUS.md**: Overall implementation status
