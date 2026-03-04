#!/usr/bin/env bash
set -euo pipefail

SCRIPT_VERSION="v1.0.0-freemium"
APP_NAME="backhaul_freemium"
BASE_DIR="/root/backhaul-core"
BIN_DIR="${BASE_DIR}/bin"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
CONFIG_DIR="${BASE_DIR}/configs"
SERVICE_DIR="/etc/systemd/system"
CERT_DIR="${BASE_DIR}/cert_files"
CERT_FILE="${CERT_DIR}/cert.crt"
KEY_FILE="${CERT_DIR}/cert.key"

if [[ ${EUID} -ne 0 ]]; then
  echo "This script must be run as root"
  exit 1
fi

mkdir -p "${CONFIG_DIR}"
mkdir -p "${BIN_DIR}"
mkdir -p "${CERT_DIR}"

colorize() {
  local color="$1" text="$2" style="${3:-normal}"
  local black="\033[30m" red="\033[31m" green="\033[32m" yellow="\033[33m"
  local blue="\033[34m" magenta="\033[35m" cyan="\033[36m" white="\033[37m"
  local reset="\033[0m" normal="\033[0m" bold="\033[1m" underline="\033[4m"
  local color_code style_code
  case "$color" in
    black) color_code=$black ;;
    red) color_code=$red ;;
    green) color_code=$green ;;
    yellow) color_code=$yellow ;;
    blue) color_code=$blue ;;
    magenta) color_code=$magenta ;;
    cyan) color_code=$cyan ;;
    white) color_code=$white ;;
    *) color_code=$reset ;;
  esac
  case "$style" in
    bold) style_code=$bold ;;
    underline) style_code=$underline ;;
    *) style_code=$normal ;;
  esac
  echo -e "${style_code}${color_code}${text}${reset}"
}

preflight_check() {
  local hard_deps=(systemctl ip awk sed grep)
  local optional_deps=(curl jq)
  local missing_hard=()

  for cmd in "${hard_deps[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing_hard+=("$cmd")
    fi
  done

  if [[ ${#missing_hard[@]} -gt 0 ]]; then
    colorize red "Missing required tools: ${missing_hard[*]}" bold
    colorize yellow "Install required tools and run again."
    exit 1
  fi

  for cmd in "${optional_deps[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      colorize yellow "Optional tool not found: $cmd (feature will be limited)"
    fi
  done

  if [[ ! -x "${BIN_PATH}" ]]; then
    colorize yellow "Binary not found: ${BIN_PATH}"
    colorize yellow "Build with: go build -o bin/${APP_NAME} ./cmd/backhaul"
  fi
}

ensure_tls_cert_files() {
  if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
    return 0
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    colorize red "openssl is required to generate TLS cert/key automatically." bold
    return 1
  fi
  colorize yellow "TLS cert/key missing. Generating self-signed certificate..."
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -x509 -days 365 -sha256 \
    -keyout "$KEY_FILE" -out "$CERT_FILE" -subj "/CN=backhaul.local" >/dev/null 2>&1 || return 1
  colorize green "Generated: $CERT_FILE and $KEY_FILE"
}

press_key() { read -r -p "Press any key to continue... (hint: Enter is enough) "; }

prompt_with_default() {
  local prompt="$1" default="$2" var_name="$3" input
  local shown_default="$default"
  [[ -z "$shown_default" ]] && shown_default="<empty>"
  echo -ne "[-] $prompt (default: $shown_default, hint: press Enter for recommended default): "
  read -r input
  printf -v "$var_name" '%s' "${input:-$default}"
}

prompt_boolean() {
  local prompt="$1" default="$2" var_name="$3"
  while true; do
    prompt_with_default "$prompt [true/false]" "$default" "$var_name"
    case "${!var_name}" in
      true|false) return 0 ;;
      *) colorize red "Invalid value. Enter true or false." ;;
    esac
  done
}

validate_cidr() {
  local cidr="$1"
  [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]{1,2})$ ]] || return 1
  local ip mask a b c d
  IFS='/' read -r ip mask <<< "$cidr"
  IFS='.' read -r a b c d <<< "$ip"
  (( a>=0 && a<=255 && b>=0 && b<=255 && c>=0 && c<=255 && d>=0 && d<=255 )) || return 1
  (( mask>=1 && mask<=32 )) || return 1
  return 0
}

choose_transport() {
  local var_name="$1" choice
  echo "Select transport:"
  echo "  1) tcp (tcp)"
  echo "  2) tcpmux (tcp + mux)"
  echo "  3) anytls (tcp + tls)"
  echo "  4) ws (tcp + websocket)"
  echo "  5) wss (tcp + tls + websocket)"
  echo "  6) wsmux (tcp + websocket + mux)"
  echo "  7) wssmux (tcp + tls + websocket + mux)"
  echo "  8) http (http connect)"
  echo "  9) https (http connect + tls)"
  echo " 10) httpmux (http connect + mux)"
  echo " 11) httpsmux (http connect + tls + mux)"
  echo " 12) slipstream (tcp + slipstream)"
  echo " 13) slipstreammux (tcp + slipstream + mux)"
  echo " 14) rawsocket (tcp baseline/raw-compat)"
  echo " 15) tun (tcp + mux)"
  echo " 16) udp (udp)"
  echo " 17) udpmux (udp + mux)"
  echo " 18) dns (dns-over-udp style)"
  echo " 19) dnsmux (dns-over-udp style + mux)"
  echo " 20) kcp (udp + kcp reliability)"
  echo " 21) kcpmux (udp + kcp reliability + mux)"
  echo " 22) grpc (http2 + grpc stream)"
  echo " 23) grpcs (http2 + grpc stream + tls)"
  echo " 24) grpcmux (http2 + grpc stream + mux)"
  echo " 25) grpcsmux (http2 + grpc stream + tls + mux)"
  echo -ne "Enter choice (default: 1, hint: 1 is best for stability): "
  read -r choice

  case "${choice:-1}" in
    1) printf -v "$var_name" '%s' "tcp" ;;
    2) printf -v "$var_name" '%s' "tcpmux" ;;
    3) printf -v "$var_name" '%s' "anytls" ;;
    4) printf -v "$var_name" '%s' "ws" ;;
    5) printf -v "$var_name" '%s' "wss" ;;
    6) printf -v "$var_name" '%s' "wsmux" ;;
    7) printf -v "$var_name" '%s' "wssmux" ;;
    8) printf -v "$var_name" '%s' "http" ;;
    9) printf -v "$var_name" '%s' "https" ;;
    10) printf -v "$var_name" '%s' "httpmux" ;;
    11) printf -v "$var_name" '%s' "httpsmux" ;;
    12) printf -v "$var_name" '%s' "slipstream" ;;
    13) printf -v "$var_name" '%s' "slipstreammux" ;;
    14) printf -v "$var_name" '%s' "rawsocket" ;;
    15) printf -v "$var_name" '%s' "tun" ;;
    16) printf -v "$var_name" '%s' "udp" ;;
    17) printf -v "$var_name" '%s' "udpmux" ;;
    18) printf -v "$var_name" '%s' "dns" ;;
    19) printf -v "$var_name" '%s' "dnsmux" ;;
    20) printf -v "$var_name" '%s' "kcp" ;;
    21) printf -v "$var_name" '%s' "kcpmux" ;;
    22) printf -v "$var_name" '%s' "grpc" ;;
    23) printf -v "$var_name" '%s' "grpcs" ;;
    24) printf -v "$var_name" '%s' "grpcmux" ;;
    25) printf -v "$var_name" '%s' "grpcsmux" ;;
    *)
      colorize red "Invalid choice, fallback to tcp."
      printf -v "$var_name" '%s' "tcp"
      ;;
  esac
}

need_binary() {
  if [[ ! -x "${BIN_PATH}" ]]; then
    colorize red "Binary not found: ${BIN_PATH}" bold
    colorize yellow "Build binary first: go build -o bin/${APP_NAME} ./cmd/backhaul"
    press_key
    return 1
  fi
  return 0
}

extract_port() {
  local addr="$1" p
  p="$(echo "$addr" | grep -oE ':[0-9]+$' | tr -d ':' || true)"
  [[ -n "$p" ]] && echo "$p" || echo "8443"
}

write_server_config() {
  local cfg_file="$1" bind_addr="$2" transport="$3" token="$4" accept_udp="$5" mappings="$6"
  cat > "$cfg_file" <<EOF
[listener]
bind_addr = "$bind_addr"

[transport]
type = "$transport"
nodelay = true
keepalive_period = 40
heartbeat_interval = 10
heartbeat_timeout = 25
accept_udp = $accept_udp

[security]
token = "$token"

[logging]
log_level = "info"

[ports]
mapping = [
$(echo "$mappings" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | sed '/^$/d' | sed 's/^/    "/;s/$/",/')
]
EOF
}

write_client_config() {
  local cfg_file="$1" remote_addr="$2" transport="$3" token="$4" pool="$5"
  cat > "$cfg_file" <<EOF
[dialer]
remote_addr = "$remote_addr"
dial_timeout = 10
retry_interval = 3

[transport]
type = "$transport"
connection_pool = $pool
nodelay = true
keepalive_period = 40
heartbeat_interval = 10
heartbeat_timeout = 25

[security]
token = "$token"

[logging]
log_level = "info"
EOF
}

create_systemd_service() {
  local type="$1" port="$2" config_file="$3"
  local service_file="${SERVICE_DIR}/backhaul-${type}${port}.service"
  local desc_type
  desc_type="$(tr '[:lower:]' '[:upper:]' <<< "${type:0:1}")${type:1}"

  cat > "$service_file" <<EOF
[Unit]
Description=Backhaul Freemium $desc_type Port $port
After=network.target

[Service]
Type=simple
User=root
ExecStart=${BIN_PATH} -c $config_file
Restart=always
RestartSec=3
LimitNOFILE=1048576
TasksMax=infinity
LimitMEMLOCK=infinity
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now "backhaul-${type}${port}.service" >/dev/null 2>&1
  colorize green "OK Service backhaul-${type}${port} created and started" bold
}

configure_server() {
  local mode="$1" mode_name transport token port config_file mappings mapping_lines
  local bind_addr remote_addr edge_ip dial_timeout retry_interval
  local connection_pool nodelay keepalive_period accept_udp proxy_protocol heartbeat_interval heartbeat_timeout
  local forwarder
  local enable_encryption algorithm psk kdf_iterations
  local sni tls_cert tls_key log_level
  local mux_version mux_concurrency mux_framesize mux_receivebuffer mux_streambuffer
  local tun_encapsulation tun_name tun_local_addr tun_remote_addr tun_health_port tun_mtu
  local ipx_mode ipx_profile ipx_listen_ip ipx_dst_ip ipx_interface ipx_icmp_type ipx_icmp_code
  local auto_tuning tuning_profile workers channel_size tcp_mss so_rcvbuf so_sndbuf buffer_profile batch_size read_timeout
  local ring_size frame_size peer_idle_timeout_s write_timeout_ms
  local is_tun="false" is_ipx="false"
  local SERVER_IP default_iface

  if [[ "$mode" == "server" ]]; then
    mode_name="IRAN (Server)"
  else
    mode_name="KHAREJ (Client)"
  fi

  clear
  colorize cyan "Configuring $mode_name" bold
  echo

  choose_transport transport

  if [[ "$transport" == "tun" ]]; then
    is_tun="true"
    colorize blue "=== TUN Transport Mode ===" bold
    while true; do
      prompt_with_default "TUN Encapsulation [tcp/ipx]" "tcp" tun_encapsulation
      tun_encapsulation="${tun_encapsulation,,}"
      if [[ "$tun_encapsulation" == "tcp" || "$tun_encapsulation" == "ipx" ]]; then
        break
      fi
      colorize red "Invalid encapsulation. Use tcp or ipx."
    done
    if [[ "$tun_encapsulation" == "ipx" ]]; then
      is_ipx="true"
    fi
  else
    tun_encapsulation=""
  fi

  if [[ "$is_ipx" == "true" ]]; then
    colorize blue "=== IPX Configuration ===" bold
    ipx_mode="$mode"
    local AVAILABLE_PROFILES=(icmp ipip udp tcp gre bip)
    colorize magenta "Available profiles: ${AVAILABLE_PROFILES[*]}"
    while true; do
      prompt_with_default "Profile" "tcp" ipx_profile
      ipx_profile="${ipx_profile,,}"
      if [[ " ${AVAILABLE_PROFILES[*]} " =~ " ${ipx_profile} " ]]; then
        break
      fi
      colorize red "Invalid profile: ${ipx_profile}"
    done
    SERVER_IP="$(hostname -I | awk '{print $1}')"
    [[ -z "$SERVER_IP" ]] && SERVER_IP="0.0.0.0"
    prompt_with_default "Listen IP" "$SERVER_IP" ipx_listen_ip
    while true; do
      prompt_with_default "Destination IP" "" ipx_dst_ip
      [[ -n "$ipx_dst_ip" ]] && break
      colorize red "Destination IP cannot be empty."
    done
    default_iface="$(ip route show default 2>/dev/null | awk '{print $5}' | head -n1)"
    [[ -z "$default_iface" ]] && default_iface="eth0"
    prompt_with_default "Network Interface" "$default_iface" ipx_interface
    if [[ "$ipx_profile" == "icmp" ]]; then
      prompt_with_default "ICMP Type" "0" ipx_icmp_type
      prompt_with_default "ICMP Code" "0" ipx_icmp_code
    else
      ipx_icmp_type="0"
      ipx_icmp_code="0"
    fi
    echo
  else
    ipx_mode="$mode"
    ipx_profile=""
    ipx_listen_ip=""
    ipx_dst_ip=""
    ipx_interface=""
    ipx_icmp_type="0"
    ipx_icmp_code="0"
  fi

  if [[ "$is_tun" == "true" ]]; then
    colorize blue "=== TUN Configuration ===" bold
    prompt_with_default "TUN Device Name" "backhaul" tun_name
    if [[ "$mode" == "server" ]]; then
      while true; do
        prompt_with_default "TUN Local Address (CIDR)" "10.10.10.1/24" tun_local_addr
        validate_cidr "$tun_local_addr" && break
        colorize red "Invalid CIDR format."
      done
      while true; do
        prompt_with_default "TUN Remote Address (CIDR)" "10.10.10.2/24" tun_remote_addr
        validate_cidr "$tun_remote_addr" && break
        colorize red "Invalid CIDR format."
      done
    else
      while true; do
        prompt_with_default "TUN Local Address (CIDR)" "10.10.10.2/24" tun_local_addr
        validate_cidr "$tun_local_addr" && break
        colorize red "Invalid CIDR format."
      done
      while true; do
        prompt_with_default "TUN Remote Address (CIDR)" "10.10.10.1/24" tun_remote_addr
        validate_cidr "$tun_remote_addr" && break
        colorize red "Invalid CIDR format."
      done
    fi
    prompt_with_default "Health Port" "1234" tun_health_port
    if [[ "$is_ipx" == "true" ]]; then
      prompt_with_default "MTU" "1320" tun_mtu
    else
      prompt_with_default "MTU" "1500" tun_mtu
    fi
    echo
  else
    tun_name="backhaul"
    tun_local_addr=""
    tun_remote_addr=""
    tun_health_port="1234"
    tun_mtu="1500"
  fi

  if [[ "$is_ipx" != "true" ]]; then
    if [[ "$mode" == "server" ]]; then
      prompt_with_default "Bind Address (hint: :8443 for most setups)" ":8443" bind_addr
      [[ "$bind_addr" != *:* ]] && bind_addr=":$bind_addr"
      remote_addr=""
      edge_ip=""
      dial_timeout="10"
      retry_interval="3"
    else
      while true; do
        echo -ne "[*] IRAN Server Address [IP:Port] or [Domain:Port] (hint: 1.2.3.4:8443): "
        read -r remote_addr
        if [[ -z "$remote_addr" ]]; then
          colorize red "Server address cannot be empty."
        elif [[ "$remote_addr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$ || "$remote_addr" =~ ^[a-zA-Z0-9.-]+:[0-9]{1,5}$ ]]; then
          break
        else
          colorize red "Invalid format. Use IP:Port or Domain:Port."
        fi
      done
      bind_addr=""
      prompt_with_default "Dial Timeout (seconds)" "10" dial_timeout
      prompt_with_default "Retry Interval (seconds)" "3" retry_interval
      if [[ "$transport" =~ ^(ws|wss|wsmux|wssmux|xwsmux)$ ]]; then
        prompt_with_default "Edge IP/Domain (optional)" "" edge_ip
      else
        edge_ip=""
      fi
    fi
  else
    bind_addr=""
    remote_addr=""
    edge_ip=""
    dial_timeout="10"
    retry_interval="3"
  fi

  if [[ "$is_ipx" == "true" ]]; then
    prompt_boolean "Enable Encryption" "true" enable_encryption
    if [[ "$enable_encryption" == "true" ]]; then
      prompt_with_default "Algorithm [aes-256-gcm/chacha20-poly1305/aes-128-gcm]" "aes-256-gcm" algorithm
      prompt_with_default "PSK (32-char base64)" "pN9m6m0tH3nE3V8xKZ6Lq5yYcW2K1S7QG9u4cF0A8M4=" psk
      prompt_with_default "KDF Iterations" "100000" kdf_iterations
    else
      algorithm=""
      psk=""
      kdf_iterations="0"
    fi
    token=""
  else
    prompt_with_default "Security Token (hint: use a long random string)" "your_token" token
    enable_encryption="false"
    algorithm=""
    psk=""
    kdf_iterations="0"
  fi

  prompt_with_default "Log Level [panic/fatal/error/warn/info/debug/trace]" "info" log_level

  prompt_boolean "NoDelay" "true" nodelay
  if [[ "$is_ipx" != "true" ]]; then
    prompt_with_default "Keepalive Period (seconds)" "40" keepalive_period
  else
    keepalive_period="40"
  fi
  if [[ "$mode" == "server" && "$is_ipx" != "true" ]]; then
    if [[ "$transport" == "tcp" ]]; then
      prompt_boolean "Accept UDP (hint: false unless you need UDP forwarding)" "false" accept_udp
    else
      accept_udp="false"
    fi
    if [[ ! "$transport" =~ ^(tun|ws)$ ]]; then
      prompt_boolean "Proxy Protocol" "false" proxy_protocol
    else
      proxy_protocol="false"
    fi
  else
    accept_udp="false"
    proxy_protocol="false"
  fi
  heartbeat_interval="10"
  heartbeat_timeout="25"

  if [[ "$mode" == "client" && "$is_ipx" != "true" && "$transport" != "tun" ]]; then
    prompt_with_default "Connection Pool (hint: 8 balanced, 16 for high concurrency)" "8" connection_pool
  else
    connection_pool="8"
  fi

  if [[ "$transport" =~ mux$ ]]; then
    prompt_with_default "MUX Version" "2" mux_version
    prompt_with_default "MUX Concurrency" "8" mux_concurrency
    mux_framesize="32768"
    mux_receivebuffer="4194304"
    mux_streambuffer="2097152"
  else
    mux_version="2"
    mux_concurrency="8"
    mux_framesize="32768"
    mux_receivebuffer="4194304"
    mux_streambuffer="2097152"
  fi

  if [[ "$transport" =~ ^(anytls|wss|wssmux|https|httpsmux|grpcs|grpcsmux)$ ]]; then
    if [[ "$mode" == "client" ]]; then
      if [[ "$transport" == "anytls" ]]; then
        prompt_with_default "TLS SNI" "www.digikala.com" sni
      else
        prompt_with_default "TLS SNI" "" sni
      fi
      tls_cert=""
      tls_key=""
    else
      sni=""
      ensure_tls_cert_files || true
      prompt_with_default "TLS Cert Path" "$CERT_FILE" tls_cert
      prompt_with_default "TLS Key Path" "$KEY_FILE" tls_key
    fi
  else
    sni=""
    tls_cert=""
    tls_key=""
  fi

  prompt_boolean "Auto Tuning" "true" auto_tuning
  prompt_with_default "Tuning Profile [balanced/fast/latency/resource]" "balanced" tuning_profile
  prompt_with_default "Workers (0 = auto)" "0" workers
  if [[ "$is_tun" != "true" ]]; then
    prompt_with_default "Channel Size" "4096" channel_size
  else
    channel_size="0"
  fi
  if [[ "$is_ipx" == "true" ]]; then
    prompt_with_default "Batch Size" "32" batch_size
    so_rcvbuf="0"
    prompt_with_default "SO_SNDBUF (0 = auto)" "0" so_sndbuf
    tcp_mss="0"
    buffer_profile="balanced"
    read_timeout="0"
  else
    prompt_with_default "TCP MSS (0 = auto)" "0" tcp_mss
    prompt_with_default "SO_RCVBUF (0 = auto)" "0" so_rcvbuf
    prompt_with_default "SO_SNDBUF (0 = auto)" "0" so_sndbuf
    batch_size="0"
    if [[ "$is_tun" != "true" ]]; then
      prompt_with_default "Buffer Profile [extreme_low_cpu/ultra_low_cpu/low_cpu/balanced/low_memory]" "balanced" buffer_profile
      prompt_with_default "Read Timeout" "120" read_timeout
    else
      buffer_profile="balanced"
      read_timeout="0"
    fi
  fi

  ring_size="64"
  frame_size="2048"
  peer_idle_timeout_s="120"
  write_timeout_ms="3"

  if [[ "$mode" == "server" ]]; then
    if [[ "$is_tun" == "true" ]]; then
      prompt_with_default "Forwarder (backhaul/iptables)" "backhaul" forwarder
    else
      forwarder=""
    fi
    colorize green "Supported mappings: 443, 443=5000, 443-600, 443-600:5201"
    echo -ne "Enter port mappings (comma-separated, hint: 443=5000 for common reverse-forward): "
    read -r mappings
    [[ -z "$mappings" ]] && mappings="443"
    mapping_lines="$(echo "$mappings" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | sed '/^$/d' | sed 's/^/    "/;s/$/",/')"
  else
    forwarder=""
    mappings=""
    mapping_lines=""
  fi

  if [[ "$mode" == "server" ]]; then
    if [[ -n "$bind_addr" ]]; then
      port="$(extract_port "$bind_addr")"
    else
      port="$tun_health_port"
    fi
    config_file="${CONFIG_DIR}/iran${port}.toml"
  else
    if [[ -n "$remote_addr" ]]; then
      port="$(extract_port "$remote_addr")"
    else
      port="$tun_health_port"
    fi
    config_file="${CONFIG_DIR}/kharej${port}.toml"
  fi

  {
    if [[ "$mode" == "server" && "$is_ipx" != "true" ]]; then
      echo "[listener]"
      echo "bind_addr = \"$bind_addr\""
      echo ""
    elif [[ "$is_ipx" != "true" ]]; then
      echo "[dialer]"
      echo "remote_addr = \"$remote_addr\""
      [[ -n "$edge_ip" ]] && echo "edge_ip = \"$edge_ip\""
      echo "dial_timeout = $dial_timeout"
      echo "retry_interval = $retry_interval"
      echo ""
    fi

    echo "[transport]"
    echo "type = \"$transport\""
    echo "nodelay = $nodelay"
    echo "keepalive_period = $keepalive_period"
    if [[ "$mode" == "server" ]]; then
      echo "accept_udp = $accept_udp"
      [[ -n "$proxy_protocol" ]] && echo "proxy_protocol = $proxy_protocol"
    else
      [[ -n "$connection_pool" && "$connection_pool" != "0" ]] && echo "connection_pool = $connection_pool"
    fi
    echo "heartbeat_interval = $heartbeat_interval"
    echo "heartbeat_timeout = $heartbeat_timeout"
    echo ""

    if [[ "$is_tun" == "true" ]]; then
      echo "[tun]"
      echo "encapsulation = \"$tun_encapsulation\""
      echo "name = \"$tun_name\""
      echo "local_addr = \"$tun_local_addr\""
      echo "remote_addr = \"$tun_remote_addr\""
      echo "health_port = $tun_health_port"
      echo "mtu = $tun_mtu"
      echo ""
    fi

    if [[ "$is_ipx" == "true" ]]; then
      echo "[ipx]"
      echo "mode = \"$ipx_mode\""
      echo "profile = \"$ipx_profile\""
      echo "listen_ip = \"$ipx_listen_ip\""
      echo "dst_ip = \"$ipx_dst_ip\""
      echo "interface = \"$ipx_interface\""
      [[ -n "$ipx_icmp_type" ]] && echo "icmp_type = $ipx_icmp_type"
      [[ -n "$ipx_icmp_code" ]] && echo "icmp_code = $ipx_icmp_code"
      echo ""
    fi

    if [[ "$transport" =~ mux$ ]]; then
      echo "[mux]"
      echo "mux_version = $mux_version"
      echo "mux_framesize = $mux_framesize"
      echo "mux_receivebuffer = $mux_receivebuffer"
      echo "mux_streambuffer = $mux_streambuffer"
      echo "mux_concurrency = $mux_concurrency"
      echo ""
    fi

    echo "[security]"
    if [[ "$is_ipx" == "true" ]]; then
      echo "enable_encryption = $enable_encryption"
      if [[ "$enable_encryption" == "true" ]]; then
        echo "algorithm = \"$algorithm\""
        echo "psk = \"$psk\""
        echo "kdf_iterations = $kdf_iterations"
      fi
    else
      echo "token = \"$token\""
    fi
    echo ""

    if [[ -n "$sni" || -n "$tls_cert" || -n "$tls_key" ]]; then
      echo "[tls]"
      [[ -n "$sni" ]] && echo "sni = \"$sni\""
      [[ -n "$tls_cert" ]] && echo "tls_cert = \"$tls_cert\""
      [[ -n "$tls_key" ]] && echo "tls_key = \"$tls_key\""
      echo ""
    fi

    echo "[tuning]"
    echo "auto_tuning = $auto_tuning"
    echo "tuning_profile = \"$tuning_profile\""
    echo "workers = $workers"
    [[ -n "$channel_size" && "$channel_size" != "0" ]] && echo "channel_size = $channel_size"
    [[ -n "$tcp_mss" && "$tcp_mss" != "0" ]] && echo "tcp_mss = $tcp_mss"
    [[ -n "$so_rcvbuf" && "$so_rcvbuf" != "0" ]] && echo "so_rcvbuf = $so_rcvbuf"
    [[ -n "$so_sndbuf" && "$so_sndbuf" != "0" ]] && echo "so_sndbuf = $so_sndbuf"
    [[ -n "$buffer_profile" ]] && echo "buffer_profile = \"$buffer_profile\""
    [[ -n "$batch_size" && "$batch_size" != "0" ]] && echo "batch_size = $batch_size"
    [[ -n "$read_timeout" && "$read_timeout" != "0" ]] && echo "read_timeout = $read_timeout"
    echo ""

    if [[ "$accept_udp" == "true" ]]; then
      echo "[accept_udp]"
      echo "ring_size = $ring_size"
      echo "frame_size = $frame_size"
      echo "peer_idle_timeout_s = $peer_idle_timeout_s"
      echo "write_timeout_ms = $write_timeout_ms"
      echo ""
    fi

    echo "[logging]"
    echo "log_level = \"$log_level\""
    echo ""

    if [[ "$mode" == "server" ]]; then
      echo "[ports]"
      [[ -n "$forwarder" ]] && echo "forwarder = \"$forwarder\""
      echo "mapping = ["
      echo "$mapping_lines"
      echo "]"
      echo ""
    fi
  } > "$config_file"

  if [[ "$mode" == "server" ]]; then
    create_systemd_service "iran" "$port" "$config_file"
  else
    create_systemd_service "kharej" "$port" "$config_file"
  fi

  echo
  colorize green "OK Configuration completed successfully!" bold
  echo
  press_key
}

check_tunnel_status() {
  if ! ls "$CONFIG_DIR"/*.toml >/dev/null 2>&1; then
    colorize red "No config files found." bold
    press_key
    return 1
  fi

  clear
  colorize yellow "Checking all services status..." bold
  sleep 1
  echo

  local config_name service_name port
  for config_path in "$CONFIG_DIR"/{iran,kharej}*.toml; do
    [[ -f "$config_path" ]] || continue
    config_name="$(basename "$config_path" .toml)"
    service_name="backhaul-${config_name}.service"

    if [[ "$config_name" =~ ^iran([0-9]+)$ ]]; then
      port="${BASH_REMATCH[1]}"
      if systemctl is-active --quiet "$service_name"; then
        colorize green "Iran service (port $port) is running"
      else
        colorize red "Iran service (port $port) is not running"
      fi
    elif [[ "$config_name" =~ ^kharej([0-9]+)$ ]]; then
      port="${BASH_REMATCH[1]}"
      if systemctl is-active --quiet "$service_name"; then
        colorize green "Kharej service (port $port) is running"
      else
        colorize red "Kharej service (port $port) is not running"
      fi
    fi
  done

  echo
  press_key
}

destroy_tunnel() {
  local config_path="$1" config_name service_name service_path
  config_name="$(basename "${config_path%.toml}")"
  service_name="backhaul-${config_name}.service"
  service_path="${SERVICE_DIR}/${service_name}"

  [[ -f "$config_path" ]] && rm -f "$config_path"
  if [[ -f "$service_path" ]]; then
    systemctl is-active --quiet "$service_name" && systemctl disable --now "$service_name" >/dev/null 2>&1
    rm -f "$service_path"
  fi

  systemctl daemon-reload
  echo
  colorize green "Tunnel destroyed successfully!" bold
  echo
  press_key
}

restart_service() {
  echo
  colorize yellow "Restarting $1" bold
  if systemctl list-units --type=service | grep -q "$1"; then
    systemctl restart "$1"
    colorize green "Service restarted successfully" bold
    echo
  else
    colorize red "Service not found"
  fi
  press_key
}

view_service_logs() { clear; journalctl -eu "$1" -f -o cat; }
view_service_status() { clear; systemctl status "$1"; press_key; }

tunnel_management() {
  if ! ls "$CONFIG_DIR"/*.toml >/dev/null 2>&1; then
    colorize red "No config files found." bold
    press_key
    return 1
  fi

  clear
  colorize cyan "Existing services:" bold
  echo

  local index=1 choice selected_config config_name service_name port
  declare -a configs

  for config_path in "$CONFIG_DIR"/{iran,kharej}*.toml; do
    [[ -f "$config_path" ]] || continue
    config_name="$(basename "$config_path")"

    if [[ "$config_name" =~ ^iran([0-9]+)\.toml$ ]]; then
      port="${BASH_REMATCH[1]}"
      configs+=("$config_path")
      echo -e "\033[35m${index}\033[0m) \033[32mIran\033[0m (port: \033[33m$port\033[0m)"
      ((index++))
    elif [[ "$config_name" =~ ^kharej([0-9]+)\.toml$ ]]; then
      port="${BASH_REMATCH[1]}"
      configs+=("$config_path")
      echo -e "\033[35m${index}\033[0m) \033[32mKharej\033[0m (port: \033[33m$port\033[0m)"
      ((index++))
    fi
  done

  echo
  echo -ne "Enter your choice (0 to return, hint: choose listed index): "
  read -r choice
  [[ "$choice" == "0" ]] && return

  while ! [[ "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > ${#configs[@]})); do
    colorize red "Invalid choice."
    echo -ne "Enter your choice (0 to return, hint: choose listed index): "
    read -r choice
    [[ "$choice" == "0" ]] && return
  done

  selected_config="${configs[$((choice - 1))]}"
  config_name="$(basename "${selected_config%.toml}")"
  service_name="backhaul-${config_name}.service"

  clear
  colorize cyan "Manage $config_name:" bold
  echo
  colorize red "1) Remove this tunnel"
  colorize yellow "2) Restart this tunnel"
  echo "3) View service logs"
  echo "4) View service status"
  echo

  read -r -p "Enter your choice (0 to return, hint: 4 for safe status check first): " choice
  case "$choice" in
    1) destroy_tunnel "$selected_config" ;;
    2) restart_service "$service_name" ;;
    3) view_service_logs "$service_name" ;;
    4) view_service_status "$service_name" ;;
    0) return ;;
    *) colorize red "Invalid option!" && sleep 1 ;;
  esac
}

update_core() {
  need_binary || return 1
  colorize cyan "Updating/rebuilding ${APP_NAME}..." bold

  if command -v go >/dev/null 2>&1 && [[ -f "${BASE_DIR}/go.mod" ]]; then
    (cd "$BASE_DIR" && go build -o "bin/${APP_NAME}" ./cmd/backhaul)
    chmod +x "$BIN_PATH"
    colorize green "Core rebuilt successfully." bold
  else
    colorize yellow "Go toolchain or source not found; keeping current binary."
  fi

  colorize cyan "Restart all services after updating to new core" bold
  press_key
}

update_script() {
  colorize yellow "Script update is manual in freemium edition."
  colorize yellow "Current script: ${BASE_DIR}/scripts/backhaul_freemium.sh"
  press_key
}

remove_core() {
  if find "$CONFIG_DIR" -type f -name "*.toml" | grep -q .; then
    colorize red "Delete all services first."
    sleep 2
    return 1
  fi

  colorize yellow "Remove Backhaul-Core? (y/n) (hint: y removes binary/configs permanently)"
  read -r -p "Confirm (y/n, hint: n is safer): " confirm
  if [[ "$confirm" == [yY] ]]; then
    rm -f "$BIN_PATH"
    rm -rf "$CONFIG_DIR"
    colorize green "Backhaul-Core removed." bold
  fi
  press_key
}

configure_tunnel() {
  clear
  echo
  colorize green "1) Configure IRAN (Server)" bold
  colorize magenta "2) Configure KHAREJ (Client)" bold
  echo
  read -r -p "Enter your choice (hint: 1 for server, 2 for client): " configure_choice
  case "$configure_choice" in
    1) configure_server "server" ;;
    2) configure_server "client" ;;
    *) colorize red "Invalid option!" && sleep 1 ;;
  esac
}

display_logo() {
  echo -e "\033[36m"
  cat << "EOF"
 ____              _    _                 _
| __ )  __ _  ___ | | _| |__   __ _ _   _| |
|  _ \ / _` |/ __|| |/ / '_ \ / _` | | | | |
| |_) | (_| | (__ |   <| | | | (_| | |_| | |
|____/ \__,_|\___||_|\_\_| |_|\__,_|\__,_|_|
Lightning-fast reverse tunneling solution
EOF
  echo -e "\033[0m\033[32m"
  echo -e "Script Version: \033[33m${SCRIPT_VERSION}\033[32m"
  if [[ -x "${BIN_PATH}" ]]; then
    echo -e "Core Version: \033[33m$(${BIN_PATH} -v 2>/dev/null || echo unknown)\033[32m"
  fi
  echo -e "Project: \033[33mbackhaul_freemium\033[0m"
}

display_server_info() {
  local server_ip server_country server_isp
  server_ip="$(hostname -I | awk '{print $1}')"
  server_country="$(curl -sS --max-time 2 "http://ipwhois.app/json/${server_ip}" 2>/dev/null | jq -r '.country' 2>/dev/null || echo N/A)"
  server_isp="$(curl -sS --max-time 2 "http://ipwhois.app/json/${server_ip}" 2>/dev/null | jq -r '.isp' 2>/dev/null || echo N/A)"

  echo -e "\e[93m-------------------------------------------\e[0m"
  echo -e "\033[36mIP Address:\033[0m ${server_ip:-N/A}"
  echo -e "\033[36mLocation:\033[0m ${server_country:-N/A}"
  echo -e "\033[36mDatacenter:\033[0m ${server_isp:-N/A}"
}

display_backhaul_core_status() {
  if [[ -x "${BIN_PATH}" ]]; then
    echo -e "\033[36mBackhaul Core:\033[0m \033[32mInstalled\033[0m"
  else
    echo -e "\033[36mBackhaul Core:\033[0m \033[31mNot installed\033[0m"
  fi
  echo -e "\e[93m-------------------------------------------\e[0m"
}

display_menu() {
  clear
  display_logo
  display_server_info
  display_backhaul_core_status
  echo
  colorize green " 1. Configure a new tunnel" bold
  colorize red " 2. Tunnel management" bold
  colorize cyan " 3. Check tunnel status" bold
  echo " 4. Update Backhaul Core"
  echo " 5. Update script"
  echo " 6. Remove Backhaul Core"
  echo " 0. Exit"
  echo "----------------------------------"
}

read_option() {
  read -r -p "Enter your choice [0-6] (hint: 1 for setup, 3 for health check): " choice
  case "$choice" in
    1) configure_tunnel ;;
    2) tunnel_management ;;
    3) check_tunnel_status ;;
    4) update_core ;;
    5) update_script ;;
    6) remove_core ;;
    0) exit 0 ;;
    *) colorize red "Invalid option!" && sleep 1 ;;
  esac
}

preflight_check
while true; do
  display_menu
  read_option
done



