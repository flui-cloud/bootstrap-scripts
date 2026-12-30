#!/bin/bash
# Vector Log Aggregation Module
# Extracted from flui-init.sh for reusability across all server types
# Version: 0.34.1
# Supports dynamic Loki endpoint configuration with enhanced logging

# Define logging functions if not already defined (for standalone execution)
if ! type log &>/dev/null; then
    log() {
        echo "[$(date +'%H:%M:%S')] $1"
    }
fi

if ! type warn &>/dev/null; then
    warn() {
        echo "[$(date +'%H:%M:%S')] WARNING: $1"
    }
fi

if ! type error &>/dev/null; then
    error() {
        echo "[$(date +'%H:%M:%S')] ERROR: $1"
        exit 1
    }
fi

# Test connectivity to Loki endpoint
test_loki_connectivity() {
    local LOKI_ENDPOINT="$1"
    local LOG_FILE="$2"

    echo "Testing connectivity to Loki endpoint: $LOKI_ENDPOINT" >> "$LOG_FILE"
    echo "Starting connectivity test at $(date)" >> "$LOG_FILE"

    # Parse host and port
    local LOKI_HOST=$(echo "$LOKI_ENDPOINT" | cut -d':' -f1)
    local LOKI_PORT=$(echo "$LOKI_ENDPOINT" | cut -d':' -f2)

    echo "Parsed: LOKI_HOST=$LOKI_HOST, LOKI_PORT=$LOKI_PORT" >> "$LOG_FILE"

    # Test 1: Ping host (optional, may fail if ICMP blocked)
    echo "Test 1/4: Starting ping test..." >> "$LOG_FILE"
    if timeout 3 ping -c 1 -W 2 "$LOKI_HOST" &>/dev/null; then
        echo "  ✓ Host $LOKI_HOST is reachable (ping)" >> "$LOG_FILE"
    else
        echo "  ⚠ Host $LOKI_HOST not responding to ping (may be blocked)" >> "$LOG_FILE"
    fi
    echo "Test 1/4: Ping test completed" >> "$LOG_FILE"

    # Test 2: TCP connection to Loki port
    echo "Test 2/4: Starting TCP connection test..." >> "$LOG_FILE"
    if timeout 5 bash -c "cat < /dev/null > /dev/tcp/$LOKI_HOST/$LOKI_PORT" 2>/dev/null; then
        echo "  ✓ Port $LOKI_PORT is open on $LOKI_HOST" >> "$LOG_FILE"
    else
        echo "  ✗ Port $LOKI_PORT is NOT reachable on $LOKI_HOST" >> "$LOG_FILE"
        warn "Loki endpoint $LOKI_ENDPOINT is not reachable - logs may not be forwarded"
        # NON facciamo return 1 qui - continuiamo comunque
    fi
    echo "Test 2/4: TCP connection test completed" >> "$LOG_FILE"

    # Test 3: HTTP health check (if Loki has health endpoint)
    echo "Test 3/4: Starting HTTP health check..." >> "$LOG_FILE"
    local HEALTH_URL="http://${LOKI_ENDPOINT}/ready"
    if timeout 5 curl -f -s -m 3 "$HEALTH_URL" &>/dev/null; then
        echo "  ✓ Loki health endpoint responding at $HEALTH_URL" >> "$LOG_FILE"
    else
        echo "  ⚠ Loki health endpoint not responding (endpoint may not support /ready)" >> "$LOG_FILE"
    fi
    echo "Test 3/4: HTTP health check completed" >> "$LOG_FILE"

    # Test 4: Measure latency
    echo "Test 4/4: Starting latency measurement..." >> "$LOG_FILE"
    local START_TIME=$(date +%s%N 2>/dev/null || echo "0")
    if [ "$START_TIME" != "0" ]; then
        if timeout 5 bash -c "cat < /dev/null > /dev/tcp/$LOKI_HOST/$LOKI_PORT" 2>/dev/null; then
            local END_TIME=$(date +%s%N 2>/dev/null || echo "$START_TIME")
            if [ "$END_TIME" != "$START_TIME" ]; then
                local LATENCY_MS=$(( (END_TIME - START_TIME) / 1000000 ))
                echo "  ✓ Network latency to Loki: ${LATENCY_MS}ms" >> "$LOG_FILE"
            fi
        fi
    else
        echo "  ⚠ nanosecond date not supported, skipping latency test" >> "$LOG_FILE"
    fi
    echo "Test 4/4: Latency measurement completed" >> "$LOG_FILE"

    echo "Connectivity test completed at $(date)" >> "$LOG_FILE"
    # Ritorniamo sempre 0 per non bloccare l'installazione
    return 0
}

# Export function so it can be called from within timeout
export -f test_loki_connectivity

install_vector() {
    local LOKI_ENDPOINT="${1:-}"
    local SERVER_TYPE="${2:-generic}"
    local SERVER_ID="${3:-unknown}"
    local CLOUD_PROVIDER="${4:-unknown}"
    local CLUSTER_ID="${5:-unknown}"
    local CLUSTER_NAME="${6:-unknown}"

    # Create log directory for Vector installation
    mkdir -p /var/log/flui/vector
    local INSTALL_LOG="/var/log/flui/vector/install.log"

    log "Installing Vector v0.34.1..."
    log "Configuration: SERVER_TYPE=${SERVER_TYPE}, SERVER_ID=${SERVER_ID}, CLUSTER_ID=${CLUSTER_ID}, CLUSTER_NAME=${CLUSTER_NAME}, LOKI_ENDPOINT=${LOKI_ENDPOINT}"

    # Log to dedicated file
    {
        echo "=== Vector Installation Started ==="
        echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "Server Type: ${SERVER_TYPE}"
        echo "Server ID: ${SERVER_ID}"
        echo "Cluster ID: ${CLUSTER_ID}"
        echo "Cluster Name: ${CLUSTER_NAME}"
        echo "Cloud Provider: ${CLOUD_PROVIDER}"
        echo "Loki Endpoint: ${LOKI_ENDPOINT:-not configured}"
        echo "=================================="
    } >> "$INSTALL_LOG"

    # Download and install Vector
    cd /tmp
    echo "Downloading Vector..." >> "$INSTALL_LOG"

    local vtarget="x86_64-unknown-linux-musl"
    case "$(uname -m)" in aarch64 | arm64) vtarget="aarch64-unknown-linux-musl" ;; esac
    # curl, not wget: it does Happy Eyeballs, so a host that resolves to an
    # unreachable AAAA costs milliseconds instead of a full TCP timeout. wget
    # here once turned a 4s download into 275s on a cluster whose firewall
    # allowed only IPv4 egress — the rest of the bootstrap never noticed,
    # because everything else already uses curl.
    if curl -fsSL ${FLUI_FETCH_OPTS:-} "https://github.com/vectordotdev/vector/releases/download/v0.34.1/vector-0.34.1-${vtarget}.tar.gz" \
        -o "vector-0.34.1-${vtarget}.tar.gz" 2>> "$INSTALL_LOG"; then
        echo "✓ Vector downloaded successfully" >> "$INSTALL_LOG"
    else
        echo "✗ Failed to download Vector" >> "$INSTALL_LOG"
        error "Failed to download Vector - check $INSTALL_LOG"
    fi
    local vsum="b0e0c22ac8cdcc773da0c1723bbe9e1572b490130933df5ada7d187174fe7149"
    [ "$vtarget" = "aarch64-unknown-linux-musl" ] && vsum="364ac0219612a429c4bbc645d0bd62071e4580f391361975d3a8eb79e25e7482"
    if ! echo "${vsum}  vector-0.34.1-${vtarget}.tar.gz" | sha256sum -c --quiet - >> "$INSTALL_LOG" 2>&1; then
        rm -f "vector-0.34.1-${vtarget}.tar.gz"
        error "Vector 0.34.1 failed its checksum - check $INSTALL_LOG"
    fi

    tar xzf "vector-0.34.1-${vtarget}.tar.gz" 2>> "$INSTALL_LOG"
    # Stop a running instance first, else cp fails with "Text file busy" on reinstall.
    systemctl stop vector 2>/dev/null || true
    cp "vector-${vtarget}/bin/vector" /usr/local/bin/
    chmod +x /usr/local/bin/vector
    rm -rf vector-*

    echo "✓ Vector binary installed to /usr/local/bin/vector" >> "$INSTALL_LOG"

    # Create required directories
    mkdir -p /etc/vector
    mkdir -p /var/lib/vector
    mkdir -p /var/log/vector
    mkdir -p /var/log/flui

    # Generate Vector configuration with conditional Loki sink
    if [ -n "$LOKI_ENDPOINT" ]; then
        log "Configuring Vector with Loki endpoint: $LOKI_ENDPOINT"
        echo "Configuring Vector with Loki endpoint: $LOKI_ENDPOINT" >> "$INSTALL_LOG"

        # Test connectivity to Loki endpoint BEFORE configuring
        # WRAPPED con timeout globale e gestione errori per evitare blocchi
        echo "About to start connectivity test..." >> "$INSTALL_LOG"
        if timeout 30 bash -c "test_loki_connectivity '$LOKI_ENDPOINT' '$INSTALL_LOG'"; then
            echo "✓ Connectivity test completed successfully" >> "$INSTALL_LOG"
        else
            warn "Connectivity test failed or timed out, but continuing installation"
            echo "⚠ Connectivity test failed or timed out (exit code: $?), continuing anyway" >> "$INSTALL_LOG"
        fi
        echo "Connectivity test phase finished, proceeding with configuration..." >> "$INSTALL_LOG"

        cat > /etc/vector/vector.toml << 'EOF'
# Global configuration
data_dir = "/var/lib/vector"

# API interna per health checks
[api]
enabled = true
address = "127.0.0.1:8686"

# Source: journald logs
[sources.journald]
type = "journald"
current_boot_only = false

# Source: syslog files
[sources.syslog]
type = "file"
include = ["/var/log/syslog", "/var/log/kern.log", "/var/log/auth.log"]
read_from = "end"

# Source: flui/k3s init logs
[sources.flui_init_logs]
type = "file"
include = [
  "/var/log/flui-init.log",
  "/var/log/k3s-master-init.log",
  "/var/log/k3s-worker-init.log",
  "/var/log/k3s-install.log",
  "/var/log/cloud-init.log",
  "/var/log/cloud-init-output.log"
]
read_from = "beginning"

# Source: flui application logs
[sources.flui_logs]
type = "file"
include = ["/home/flui/logs/*.log", "/var/log/flui/*.log"]
read_from = "end"

# Source: Kubernetes pod logs (exclude system namespaces)
[sources.k8s_pods]
type = "file"
include = ["/var/log/pods/**/*.log"]
exclude = [
  "/var/log/pods/kube-system_*/**/*.log",
  "/var/log/pods/cert-manager_*/**/*.log"
]
read_from = "beginning"
max_line_bytes = 102400      # 100KB max per line (prevents OOM from giant log lines)
ignore_older_secs = 604800   # Ignore logs older than 7 days (prevents excessive backfill)
max_read_bytes = 10485760    # Max 10MB per read cycle (throttles backfill to avoid Loki overload)

# Transform: enrich journald logs
[transforms.enrich_journald]
type = "remap"
inputs = ["journald"]
source = '''
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cluster_name = "CLUSTER_NAME_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
.cluster_type = "CLUSTER_TYPE_PLACEHOLDER"
.source_type = "journald"
.filename = "journald"

# Extract service name from journald metadata (SYSLOG_IDENTIFIER or _SYSTEMD_UNIT)
.service = .SYSLOG_IDENTIFIER
if is_null(.service) { .service = .UNIT }
if is_null(.service) { .service = "unknown" }

# Map journald PRIORITY to log level
# Journald priorities: 0=emerg, 1=alert, 2=crit, 3=err, 4=warning, 5=notice, 6=info, 7=debug
if exists(.PRIORITY) {
  priority = to_int!(.PRIORITY)
  if priority <= 2 {
    .level = "fatal"
  } else if priority == 3 {
    .level = "error"
  } else if priority == 4 {
    .level = "warn"
  } else if priority <= 6 {
    .level = "info"
  } else {
    .level = "debug"
  }
} else {
  .level = "info"
}
'''

# Transform: enrich syslog files
[transforms.enrich_syslog]
type = "remap"
inputs = ["syslog"]
source = '''
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cluster_name = "CLUSTER_NAME_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
.cluster_type = "CLUSTER_TYPE_PLACEHOLDER"
.source_type = "syslog"
.filename = replace(to_string!(.file), r'^.*/', "")

# For syslog, service is derived from filename (e.g., "syslog", "kern.log", "auth.log")
.service = replace(.filename, r'\.log$', "")

# Extract log level from syslog severity (if available in structured syslog)
# Or parse from message using generic pattern
if exists(.severity) {
  severity_lower = downcase(string!(.severity))
  if severity_lower == "emerg" || severity_lower == "alert" || severity_lower == "crit" {
    .level = "fatal"
  } else if severity_lower == "err" || severity_lower == "error" {
    .level = "error"
  } else if severity_lower == "warning" || severity_lower == "warn" {
    .level = "warn"
  } else if severity_lower == "notice" || severity_lower == "info" {
    .level = "info"
  } else {
    .level = "debug"
  }
} else {
  # Try to extract level from message text
  level_match, level_err = parse_regex(.message, r'(?i)\b(FATAL|ERROR|WARN|WARNING|INFO|DEBUG)\b')
  if level_err == null && exists(level_match[1]) {
    .level = downcase(string!(level_match[1]))
    if .level == "warning" { .level = "warn" }
  } else {
    .level = "info"
  }
}
'''

# Transform: enrich init logs
[transforms.enrich_flui_init]
type = "remap"
inputs = ["flui_init_logs"]
source = '''
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cluster_name = "CLUSTER_NAME_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
.cluster_type = "CLUSTER_TYPE_PLACEHOLDER"
.source_type = "init"
.filename = replace(to_string!(.file), r'^.*/', "")

# Service is the init script name (e.g., "flui-init", "k3s-master-init")
.service = replace(.filename, r'\.log$', "")

# Extract log level from message (init scripts typically use [ERROR], [WARN], [INFO] format)
level_match, level_err = parse_regex(.message, r'(?i)\[(FATAL|ERROR|WARN|WARNING|INFO|DEBUG)\]|\b(FATAL|ERROR|WARN|WARNING|INFO|DEBUG):')
if level_err == null {
  if exists(level_match[1]) {
    .level = downcase(string!(level_match[1]))
  } else if exists(level_match[2]) {
    .level = downcase(string!(level_match[2]))
  } else {
    .level = "info"
  }
  if .level == "warning" { .level = "warn" }
} else {
  .level = "info"
}
'''

# Transform: enrich application logs
[transforms.enrich_flui_logs]
type = "remap"
inputs = ["flui_logs"]
source = '''
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cluster_name = "CLUSTER_NAME_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
.cluster_type = "CLUSTER_TYPE_PLACEHOLDER"
.source_type = "application"
.filename = replace(to_string!(.file), r'^.*/', "")

# Service is the application log file name
.service = replace(.filename, r'\.log$', "")

# Try to parse as JSON first, then fallback to text patterns
parsed_json, parse_err = parse_json(.message)
if parse_err == null {
  # JSON log - extract level
  if exists(parsed_json.level) {
    .level = downcase(string!(parsed_json.level))
  } else if exists(parsed_json.severity) {
    .level = downcase(string!(parsed_json.severity))
  } else if exists(parsed_json.lvl) {
    .level = downcase(string!(parsed_json.lvl))
  } else {
    .level = "info"
  }
} else {
  # Text log - try to extract level from message
  level_match, level_err = parse_regex(.message, r'(?i)\b(FATAL|ERROR|WARN|WARNING|INFO|DEBUG|TRACE)\b')
  if level_err == null && exists(level_match[1]) {
    .level = downcase(string!(level_match[1]))
    if .level == "warning" { .level = "warn" }
  } else {
    .level = "info"
  }
}
'''

# Transform: enrich Kubernetes pod logs
[transforms.enrich_k8s_pods]
type = "remap"
inputs = ["k8s_pods"]
source = '''
# Parse pod log path to extract namespace, pod, container
# Path format: /var/log/pods/<namespace>_<pod>_<uid>/<container>/<restart>.log
matches = parse_regex!(.file, r'/var/log/pods/(?P<namespace>[^_]+)_(?P<pod>[^_]+)_(?P<pod_uid>[^/]+)/(?P<container>[^/]+)/(?P<restart>\d+)\.log')

.namespace = matches.namespace
.pod = matches.pod
.pod_uid = matches.pod_uid
.container = matches.container
.node = get_hostname!()

# Extract app name from pod name by stripping the last 2 K8s-generated hash segments.
# K8s Deployment pods always follow: {deployment-name}-{replicaset-hash}-{pod-hash}
# ReplicaSet hash and pod hash never contain hyphens, so splitting on "-" and
# dropping the last 2 parts reliably recovers the deployment name for any slug length.
# Examples:
#   wordpress-kbhz50-7d9f8b5c6-xzqpr  -> wordpress-kbhz50
#   flui-api-846c4f5dcc-tdgbv          -> flui-api
#   nginx-5d7df6-xzqpr                 -> nginx
#   postgres-0  (StatefulSet ordinal)  -> postgres
app_parts = split(matches.pod, "-")
n = length(app_parts)
app_end = if n > 2 { n - 2 } else { 1 }
.app = join!(slice!(app_parts, 0, app_end), "-")

# Parse Kubernetes log format: <timestamp> <stream> <flags> <message>
# Example: "2026-02-23T05:50:32.04784505Z stderr F Message: Unsuccessful HTTP Request"
k8s_log, k8s_log_err = parse_regex(.message, r'^(?P<k8s_timestamp>[^\s]+)\s+(?P<stream>stdout|stderr)\s+(?P<flags>[^\s]+)\s+(?P<log>.*)$')
if k8s_log_err != null {
  k8s_log = {}
}

# Extract stream (stdout/stderr) and actual log message
if exists(k8s_log.stream) {
  .stream = k8s_log.stream
} else {
  .stream = "unknown"
}

if exists(k8s_log.log) {
  .message = k8s_log.log
}

# ============================================================
# Multi-Pattern Log Parsing (supports JSON + common text formats)
# ============================================================

# Try to parse structured JSON logs first (best case)
parsed_json, parse_err = parse_json(.message)
if parse_err == null {
  # JSON log detected - extract standard fields
  # Supports: Pino, Winston, Bunyan, Serilog (JSON mode), Logback (JSON), Monolog (JSON)

  # Traefik access logs carry the request path WITH its query string, which routinely
  # holds bearer tokens, password-reset links and PII. Edge logging is always on and
  # users cannot turn it off, so the query is stripped here, before anything leaves the
  # node. `.message` is re-encoded rather than only fixing a derived field: the Loki
  # sink serialises the whole event, so the untouched raw line would ship verbatim.
  if exists(parsed_json.RequestPath) && exists(parsed_json.DownstreamStatus) {
    req_path, req_path_err = string(parsed_json.RequestPath)
    if req_path_err == null {
      parsed_json.RequestPath = replace(req_path, r'\?.*', "")
    }
    req_uri, req_uri_err = string(parsed_json.RequestURI)
    if req_uri_err == null {
      parsed_json.RequestURI = replace(req_uri, r'\?.*', "")
    }
    .message = encode_json(parsed_json)
    .access_log = true
  }

  # Extract level field
  if exists(parsed_json.level) {
    .level = downcase(string!(parsed_json.level))
  } else if exists(parsed_json.severity) {
    .level = downcase(string!(parsed_json.severity))
  } else if exists(parsed_json.lvl) {
    .level = downcase(string!(parsed_json.lvl))
  } else {
    .level = "info"
  }

  # Extract message field
  if exists(parsed_json.message) {
    .log_message = string!(parsed_json.message)
  } else if exists(parsed_json.msg) {
    .log_message = string!(parsed_json.msg)
  } else if exists(parsed_json.text) {
    .log_message = string!(parsed_json.text)
  } else {
    .log_message = .message
  }

  # Extract timestamp (try multiple field names)
  if exists(parsed_json.timestamp) {
    .log_timestamp = parsed_json.timestamp
  } else if exists(parsed_json.time) {
    .log_timestamp = parsed_json.time
  } else if exists(parsed_json.ts) {
    .log_timestamp = parsed_json.ts
  } else {
    .log_timestamp = null
  }

  # Extract additional structured fields if present
  if exists(parsed_json.trace_id) {
    .trace_id = parsed_json.trace_id
  } else if exists(parsed_json.traceId) {
    .trace_id = parsed_json.traceId
  } else {
    .trace_id = null
  }

  if exists(parsed_json.span_id) {
    .span_id = parsed_json.span_id
  } else if exists(parsed_json.spanId) {
    .span_id = parsed_json.spanId
  } else {
    .span_id = null
  }

  if exists(parsed_json.user_id) {
    .user_id = parsed_json.user_id
  } else if exists(parsed_json.userId) {
    .user_id = parsed_json.userId
  } else {
    .user_id = null
  }

  if exists(parsed_json.request_id) {
    .request_id = parsed_json.request_id
  } else if exists(parsed_json.requestId) {
    .request_id = parsed_json.requestId
  } else {
    .request_id = null
  }

  if exists(parsed_json.error_type) {
    .error_type = parsed_json.error_type
  } else if exists(parsed_json.exception) {
    .error_type = parsed_json.exception
  } else {
    .error_type = null
  }

} else {
  # Plain text log - try multiple common patterns

  # Pattern 1: .NET/Serilog format
  # Example: [2026-02-23 05:50:32.047 ERR] User authentication failed
  dotnet_match, dotnet_err = parse_regex(.message, r'^\[[\d\-:\s.]+ (?P<level>DBG|TRC|INF|WRN|ERR|FTL)\]\s+(?P<msg>.*)$')

  if dotnet_err == null {
    if dotnet_match.level == "DBG" {
      .level = "debug"
    } else if dotnet_match.level == "TRC" {
      .level = "trace"
    } else if dotnet_match.level == "INF" {
      .level = "info"
    } else if dotnet_match.level == "WRN" {
      .level = "warn"
    } else if dotnet_match.level == "ERR" {
      .level = "error"
    } else if dotnet_match.level == "FTL" {
      .level = "fatal"
    } else {
      .level = "info"
    }
    .log_message = dotnet_match.msg
  } else {

    # Pattern 2: Java/Logback format
    # Example: 2026-02-23 05:50:32.047 ERROR [com.flui.api.UserService] - Connection timeout
    java_match, java_err = parse_regex(.message, r'^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}[.,]\d{3}\s+(?P<level>TRACE|DEBUG|INFO|WARN|ERROR|FATAL)\s+\[.*?\]\s+-?\s*(?P<msg>.*)$')

    if java_err == null {
      .level = downcase!(java_match.level)
      .log_message = java_match.msg
    } else {

      # Pattern 3: Winston/Node.js text format
      # Example: error: User authentication failed {"userId":123}
      winston_match, winston_err = parse_regex(.message, r'^(?P<level>error|warn|info|debug|trace):\s+(?P<msg>.*)$')

      if winston_err == null {
        .level = winston_match.level
        .log_message = winston_match.msg
      } else {

        # Pattern 4: PHP/Laravel format
        # Example: [2026-02-23 05:50:32] production.ERROR: Database connection failed
        laravel_match, laravel_err = parse_regex(.message, r'^\[\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\]\s+\w+\.(?P<level>DEBUG|INFO|WARNING|ERROR|CRITICAL|ALERT|EMERGENCY):\s+(?P<msg>.*)$')

        if laravel_err == null {
          .level = downcase!(laravel_match.level)
          .log_message = laravel_match.msg
        } else {

          # Pattern 5: Docker/Go common format
          # Example: time="2026-02-23T05:50:32Z" level=error msg="Connection failed"
          docker_match, docker_err = parse_regex(.message, r'time="[^"]+" level=(?P<level>\w+) msg="(?P<msg>[^"]+)"')

          if docker_err == null {
            .level = downcase!(docker_match.level)
            .log_message = docker_match.msg
          } else {

            # Pattern 6: Generic pattern with level keyword
            # Example: [ERROR] Something went wrong
            # Example: ERROR: Connection timeout
            # Example: 2026-02-23 05:50:32 WARN Connection slow
            generic_match, generic_err = parse_regex(.message, r'(?i)\b(?P<level>TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|CRITICAL)\b')

            if generic_err == null {
              .level = downcase!(generic_match.level)
              # Normalize "warning" to "warn"
              if .level == "warning" {
                .level = "warn"
              }
              .log_message = .message
            } else {
              # No pattern matched - default to info
              .level = "info"
              .log_message = .message
            }
          }
        }
      }
    }
  }

  # For text logs, these fields are null
  .log_timestamp = null
  .trace_id = null
  .span_id = null
  .user_id = null
  .request_id = null
  .error_type = null
}

# Add custom flui labels
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cluster_name = "CLUSTER_NAME_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
.cluster_type = "CLUSTER_TYPE_PLACEHOLDER"
.source_type = "kubernetes"
.filename = replace(to_string!(.file), r'^.*/', "")

# For Kubernetes logs, service is the app name
.service = .app
'''

# Sink: Loki for Kubernetes pod logs ONLY (with full indexed labels)
[sinks.loki_k8s]
type = "loki"
inputs = ["enrich_k8s_pods"]
endpoint = "http://LOKI_ENDPOINT_PLACEHOLDER"
encoding.codec = "json"
out_of_order_action = "rewrite_timestamp"
# Common cluster labels
labels.cluster_id = "{{ cluster_id }}"
labels.cluster_name = "{{ cluster_name }}"
labels.server_id = "{{ server_id }}"
labels.hostname = "{{ hostname }}"
labels.service = "{{ service }}"
labels.server_type = "{{ server_type }}"
labels.cluster_type = "{{ cluster_type }}"
labels.cloud_provider = "{{ cloud_provider }}"
labels.source_type = "{{ source_type }}"
# Kubernetes-specific labels (indexed for fast queries)
labels.namespace = "{{ namespace }}"
labels.pod = "{{ pod }}"
labels.app = "{{ app }}"
labels.container = "{{ container }}"
labels.stream = "{{ stream }}"
# Log level (parsed from app JSON logs)
labels.level = "{{ level }}"

# Sink: Loki for host logs (system logs with indexed level)
[sinks.loki_host]
type = "loki"
inputs = ["enrich_journald", "enrich_syslog", "enrich_flui_init", "enrich_flui_logs"]
endpoint = "http://LOKI_ENDPOINT_PLACEHOLDER"
encoding.codec = "json"
out_of_order_action = "rewrite_timestamp"
# Common labels for host logs
labels.cluster_id = "{{ cluster_id }}"
labels.cluster_name = "{{ cluster_name }}"
labels.server_id = "{{ server_id }}"
labels.hostname = "{{ hostname }}"
labels.service = "{{ service }}"
labels.server_type = "{{ server_type }}"
labels.cluster_type = "{{ cluster_type }}"
labels.cloud_provider = "{{ cloud_provider }}"
labels.source_type = "{{ source_type }}"
# Log level (from journald priority or syslog severity)
labels.level = "{{ level }}"

# Sink: File backup for all logs
[sinks.file_backup]
type = "file"
inputs = ["enrich_journald", "enrich_syslog", "enrich_flui_init", "enrich_flui_logs", "enrich_k8s_pods"]
path = "/var/log/vector/flui-%Y-%m-%d.log"
encoding.codec = "json"
compression = "gzip"

# DEBUG Sink: Human-readable debug output with all fields
[sinks.debug_console]
type = "file"
inputs = ["enrich_journald"]
path = "/var/log/vector/debug-enriched.log"
encoding.codec = "json"
# Sample only 1% of logs to avoid flooding
[sinks.debug_console.buffer]
max_events = 100
EOF

        # Replace placeholders with actual values
        sed -i "s|SERVER_TYPE_PLACEHOLDER|${SERVER_TYPE}|g" /etc/vector/vector.toml
        sed -i "s|SERVER_ID_PLACEHOLDER|${SERVER_ID}|g" /etc/vector/vector.toml
        sed -i "s|CLUSTER_ID_PLACEHOLDER|${CLUSTER_ID}|g" /etc/vector/vector.toml
        sed -i "s|CLUSTER_NAME_PLACEHOLDER|${CLUSTER_NAME}|g" /etc/vector/vector.toml
        sed -i "s|CLOUD_PROVIDER_PLACEHOLDER|${CLOUD_PROVIDER}|g" /etc/vector/vector.toml
        sed -i "s|LOKI_ENDPOINT_PLACEHOLDER|${LOKI_ENDPOINT}|g" /etc/vector/vector.toml

        # Set cluster_type based on server_type
        if [[ "$SERVER_TYPE" == "k3s-master" ]] && [[ "$LOKI_ENDPOINT" == *"localhost"* || "$LOKI_ENDPOINT" == *"127.0.0.1"* ]]; then
            sed -i "s|CLUSTER_TYPE_PLACEHOLDER|control|g" /etc/vector/vector.toml
        else
            sed -i "s|CLUSTER_TYPE_PLACEHOLDER|workload|g" /etc/vector/vector.toml
        fi
    else
        log "Configuring Vector without Loki (file output only)"
        cat > /etc/vector/vector.toml << 'EOF'
# API interna per health checks
[api]
enabled = true
address = "127.0.0.1:8686"

# Source: journald logs
[sources.journald]
type = "journald"
current_boot_only = false

# Source: syslog files
[sources.syslog]
type = "file"
include = ["/var/log/syslog", "/var/log/kern.log", "/var/log/auth.log"]
read_from = "end"

# Transform: enrich all logs
[transforms.enrich]
type = "remap"
inputs = ["journald", "syslog"]
source = '''
.hostname = get_hostname!()
.server_type = "SERVER_TYPE_PLACEHOLDER"
.server_id = "SERVER_ID_PLACEHOLDER"
.cluster_id = "CLUSTER_ID_PLACEHOLDER"
.cloud_provider = "CLOUD_PROVIDER_PLACEHOLDER"
'''

# Sink: Console output
[sinks.console]
type = "console"
inputs = ["enrich"]
encoding.codec = "json"

# Sink: File output
[sinks.file_output]
type = "file"
inputs = ["enrich"]
path = "/var/log/vector/flui-%Y-%m-%d.log"
encoding.codec = "json"
compression = "gzip"
EOF

        # Replace placeholders
        sed -i "s|SERVER_TYPE_PLACEHOLDER|${SERVER_TYPE}|g" /etc/vector/vector.toml
        sed -i "s|SERVER_ID_PLACEHOLDER|${SERVER_ID}|g" /etc/vector/vector.toml
        sed -i "s|CLUSTER_ID_PLACEHOLDER|${CLUSTER_ID}|g" /etc/vector/vector.toml
        sed -i "s|CLOUD_PROVIDER_PLACEHOLDER|${CLOUD_PROVIDER}|g" /etc/vector/vector.toml
    fi

    # Create systemd service
    cat > /etc/systemd/system/vector.service << 'EOF'
[Unit]
Description=Vector Log Aggregator
After=network.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/vector --config /etc/vector/vector.toml
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    if ! systemctl enable vector; then
        error "Failed to enable Vector service"
    fi

    if ! systemctl start vector; then
        error "Failed to start Vector service"
    fi

    sleep 3

    # Enhanced health check with detailed logging
    echo "=== Vector Health Check ===" >> "$INSTALL_LOG"
    if curl -f http://localhost:8686/health &>/dev/null; then
        log "✅ Vector installed and responding on port 8686"
        echo "✓ Vector API health check passed" >> "$INSTALL_LOG"

        # Get Vector version and config info
        if command -v vector &>/dev/null; then
            INSTALLED_VECTOR_VERSION=$(vector --version 2>/dev/null | head -n1)
            echo "Vector Version: $INSTALLED_VECTOR_VERSION" >> "$INSTALL_LOG"
        fi

        # Show configured Loki endpoint
        if [ -f /etc/vector/vector.toml ] && [ -n "$LOKI_ENDPOINT" ]; then
            if grep -q "$LOKI_ENDPOINT" /etc/vector/vector.toml; then
                echo "✓ Loki endpoint configured: $LOKI_ENDPOINT" >> "$INSTALL_LOG"
            else
                echo "⚠ Loki endpoint NOT found in config (expected: $LOKI_ENDPOINT)" >> "$INSTALL_LOG"
                warn "Vector config may not have been updated correctly"
            fi
        fi

        # Check systemd service status
        if systemctl is-active --quiet vector; then
            echo "✓ Vector systemd service is active" >> "$INSTALL_LOG"
        else
            echo "✗ Vector systemd service is NOT active" >> "$INSTALL_LOG"
        fi

    else
        warn "Vector installed but health check failed - service may still be starting"
        echo "✗ Vector API health check failed" >> "$INSTALL_LOG"

        # Debug info
        echo "Systemd status:" >> "$INSTALL_LOG"
        systemctl status vector --no-pager >> "$INSTALL_LOG" 2>&1 || true

        echo "Last 20 lines of journald logs:" >> "$INSTALL_LOG"
        journalctl -u vector -n 20 --no-pager >> "$INSTALL_LOG" 2>&1 || true
    fi

    echo "=== Vector Installation Complete ===" >> "$INSTALL_LOG"
    echo "Installation log available at: $INSTALL_LOG" >> "$INSTALL_LOG"

    log "Vector installation log: $INSTALL_LOG"
}
