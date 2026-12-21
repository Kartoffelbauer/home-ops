#!/bin/sh
# ==============================================================================
# Script: init-storage.sh
# Environment: Alpine (POSIX sh)
# Description: Declarative, idempotent provisioner for Home Assistant internal
#              storage (.storage) configurations. Ensures required settings
#              (HTTP server config, MQTT broker credentials, disabled
#              Marketplace, etc.) are present and correct on every boot. Uses
#              atomic file transactions to prevent state corruption. Modular
#              design allows easy extension.
# ==============================================================================

# Exit on error (-e), treat unset variables as an error (-u), and fail pipes (-o pipefail)
set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Global Configuration & Environment Initialization
# ------------------------------------------------------------------------------

DIR_STORAGE="/config/.storage"

# Storage Files
FILE_HTTP_CONFIG="${DIR_STORAGE}/http"
FILE_CONFIG_ENTRIES="${DIR_STORAGE}/core.config_entries"

# Environment Variables
HTTP_SERVER_PORT="${HOMEASSISTANT_HTTP_SERVER_PORT:-}"
HTTP_TRUSTED_PROXIES="${HOMEASSISTANT_HTTP_TRUSTED_PROXIES:-}"
MQTT_PASS="${ZIGBEE_MOSQUITTO_PASSWORD_HA:-}"

# Shared timestamp for created_at / modified_at fields (Home Assistant format)
TIMESTAMP_NOW=$(date -u +"%Y-%m-%dT%H:%M:%S.000000+00:00")

# Ensure runtime dependencies are met
if ! command -v jq >/dev/null 2>&1; then
  echo "[SETUP] Installing required dependency: jq..." >&2
  apk add --no-cache -q jq
fi

# Setup automatic cleanup of temporary workspace directories on exit or failure
TEMP_WORKSPACE=$(mktemp -d)
trap 'rm -rf "$TEMP_WORKSPACE"' EXIT

# Ensure required directory structure exists
mkdir -p "$DIR_STORAGE"

# --- Baseline Initializations ---
# Validate or reset baseline configurations if missing or corrupted

# Baseline: http (Reverse Proxy, Port)
if [ ! -f "$FILE_HTTP_CONFIG" ] || ! jq . "$FILE_HTTP_CONFIG" >/dev/null 2>&1; then
  echo "[SETUP] 'http' configuration is missing or invalid. Initializing baseline..." >&2
  echo '{"version": 3, "minor_version": 2, "key": "http", "data": {"stable": null, "pending": null, "yaml_migration_done": true}}' > "$FILE_HTTP_CONFIG"
fi

# Baseline: core.config_entries (MQTT, Integrations)
if [ ! -f "$FILE_CONFIG_ENTRIES" ] || ! jq . "$FILE_CONFIG_ENTRIES" >/dev/null 2>&1; then
  echo "[SETUP] 'core.config_entries' is missing or invalid. Initializing baseline..." >&2
  echo '{"version": 1, "minor_version": 5, "key": "core.config_entries", "data": {"entries": []}}' > "$FILE_CONFIG_ENTRIES"
fi

# ------------------------------------------------------------------------------
# 2. Storage Provisioning Modules (DRY & Isolated)
# ------------------------------------------------------------------------------

generate_entry_id() {
  local alphabet='0123456789ABCDEFGHJKMNPQRSTVWXYZ'
  local ts time_part='' random_part i=0

  ts=$(jq -n 'now * 1000 | floor')
  while [ "$i" -lt 10 ]; do
    time_part="$(printf '%s' "$alphabet" | cut -c $((ts % 32 + 1)))${time_part}"
    ts=$((ts / 32))
    i=$((i + 1))
  done

  random_part=$(head -c 1024 /dev/urandom | tr -dc '0-9A-HJKMNP-TV-Z')
  printf '%s%.16s\n' "$time_part" "$random_part"
}

# Extracts a field of the first config entry of a domain (empty if missing)
get_config_entry_field() {
  local domain="$1" field="$2"
  jq -r --arg domain "$domain" \
    "first(.data.entries[] | select(.domain == \$domain) | ${field}) // empty" "$FILE_CONFIG_ENTRIES"
}

# Applies a jq patch to the config entries of a domain and refreshes modified_at
update_config_entry() {
  local domain="$1" patch="$2"
  shift 2
  jq \
    --arg domain "$domain" \
    --arg now "$TIMESTAMP_NOW" \
    "$@" \
    ".data.entries |= map(
      if .domain == \$domain then
        (${patch}) |
        .modified_at = \$now
      else
        .
      end
    )" "$FILE_CONFIG_ENTRIES"
}

# Appends a new config entry from Home Assistant defaults merged with the given fields
inject_config_entry() {
  local fields="$1"
  shift
  local entry_id
  entry_id=$(generate_entry_id)

  jq \
    --arg id "$entry_id" \
    --arg now "$TIMESTAMP_NOW" \
    "$@" \
    ".data.entries += [{
      \"created_at\": \$now,
      \"data\": {},
      \"disabled_by\": null,
      \"discovery_keys\": {},
      \"entry_id\": \$id,
      \"minor_version\": 1,
      \"modified_at\": \$now,
      \"options\": {},
      \"pref_disable_new_entities\": false,
      \"pref_disable_polling\": false,
      \"source\": \"user\",
      \"subentries\": [],
      \"title\": \"\",
      \"unique_id\": null,
      \"version\": 1
    } + ${fields}]" "$FILE_CONFIG_ENTRIES"
}

# --- Module: HTTP Configuration ---
provision_http_config() {
  local staging_file="${TEMP_WORKSPACE}/http.tmp"
  local stable_exists
  local existing_port
  local existing_proxies

  # Validation guard for HTTP server port
  if [ -z "$HTTP_SERVER_PORT" ]; then
    echo "[ERROR] HOMEASSISTANT_HTTP_SERVER_PORT is missing in the environment. Cannot provision HTTP." >&2
    exit 1
  fi

  # Validation guard for trusted proxies
  if [ -z "$HTTP_TRUSTED_PROXIES" ]; then
    echo "[ERROR] HOMEASSISTANT_HTTP_TRUSTED_PROXIES is missing in the environment. Cannot provision HTTP." >&2
    exit 1
  fi

  # Format the comma-separated environment variable into a valid JSON array
  local proxies_json
  proxies_json=$(echo "$HTTP_TRUSTED_PROXIES" | tr ',' '\n' | jq -R . | jq -s .)

  # Minify proxies for accurate string comparison
  local desired_proxies_min
  desired_proxies_min=$(echo "$proxies_json" | jq -c .)

  # Extract existing state (if any)
  stable_exists=$(jq -r 'if .data.stable != null then "true" else "false" end' "$FILE_HTTP_CONFIG")
  existing_port=$(jq -r '.data.stable.server_port // empty' "$FILE_HTTP_CONFIG")
  existing_proxies=$(jq -c '.data.stable.trusted_proxies // []' "$FILE_HTTP_CONFIG")

  # State Reconciliation
  if [ "$existing_port" = "$HTTP_SERVER_PORT" ] && [ "$existing_proxies" = "$desired_proxies_min" ]; then
    echo "[SKIP] HTTP configuration is already up to date. No changes needed." >&2
    return 0
  elif [ "$stable_exists" = "true" ]; then
    echo "[ACTION] Configuration mismatch detected. Updating existing HTTP settings (Port: $HTTP_SERVER_PORT)..." >&2

    # Update only the relevant parameters on the existing config
    jq \
      --argjson port "$HTTP_SERVER_PORT" \
      --argjson proxies "$proxies_json" \
      '.data.stable.server_port = $port |
       .data.stable.trusted_proxies = $proxies |
       .data.yaml_migration_done = true' "$FILE_HTTP_CONFIG" > "$staging_file"
  else
    echo "[ACTION] Injecting fresh HTTP settings (Port: $HTTP_SERVER_PORT)..." >&2

    # Perform atomic injection for a completely new config payload
    jq \
      --argjson port "$HTTP_SERVER_PORT" \
      --argjson proxies "$proxies_json" \
      --arg now "$TIMESTAMP_NOW" \
      '.data.stable = {
        "use_x_forwarded_for": true,
        "trusted_proxies": $proxies,
        "server_port": $port,
        "ip_ban_enabled": true,
        "cors_allowed_origins": [
          "https://cast.home-assistant.io"
        ],
        "use_x_frame_options": true,
        "ssl_profile": "intermediate_v6",
        "ssl_peer_certificate_remote": false,
        "login_attempts_threshold": -1,
        "created_at": $now,
        "error": null,
        "error_message": null
      } | .data.pending = null | .data.yaml_migration_done = true' "$FILE_HTTP_CONFIG" > "$staging_file"
  fi

  # Commit transaction to production file atomically
  mv "$staging_file" "$FILE_HTTP_CONFIG"
  echo "[SUCCESS] HTTP configuration provisioned successfully." >&2
}

# --- Module: MQTT Broker ---
provision_mqtt_broker() {
  local staging_file="${TEMP_WORKSPACE}/core.config_entries.tmp"
  local domain_exists
  local existing_pass

  # Validation guard
  if [ -z "$MQTT_PASS" ]; then
    echo "[ERROR] ZIGBEE_MOSQUITTO_PASSWORD_HA is missing in the environment. Cannot provision MQTT." >&2
    exit 1
  fi

  # Extract existing state (if any)
  domain_exists=$(get_config_entry_field "mqtt" ".domain")
  existing_pass=$(get_config_entry_field "mqtt" ".data.password")

  # State Reconciliation
  if [ "$domain_exists" = "mqtt" ]; then
    if [ "$existing_pass" = "$MQTT_PASS" ]; then
      echo "[SKIP] MQTT domain is already configured and password matches. No changes needed." >&2
      return 0
    else
      echo "[ACTION] Password change detected. Updating existing MQTT Broker credentials..." >&2
      # Update the password and modified_at timestamp on the existing entry
      update_config_entry "mqtt" '.data.password = $pass' \
        --arg pass "$MQTT_PASS" > "$staging_file"
    fi
  else
    echo "[ACTION] Injecting MQTT Broker configuration (localhost:1883)..." >&2

    # Perform atomic injection for a completely new entry
    inject_config_entry '{
        "data": {
          "broker": "localhost",
          "password": $pass,
          "port": 1883,
          "protocol": "5",
          "username": "homeassistant"
        },
        "domain": "mqtt",
        "title": "localhost",
        "version": 2
      }' --arg pass "$MQTT_PASS" > "$staging_file"
  fi

  # Commit transaction to production file atomically
  mv "$staging_file" "$FILE_CONFIG_ENTRIES"
  echo "[SUCCESS] MQTT Broker configured successfully." >&2
}

# --- Module: Marketplace (Disabled) ---
provision_marketplace_disabled() {
  local staging_file="${TEMP_WORKSPACE}/core.config_entries.tmp"
  local domain_exists
  local existing_disabled_by

  # Extract existing state (if any)
  domain_exists=$(get_config_entry_field "marketplace" ".domain")
  existing_disabled_by=$(get_config_entry_field "marketplace" ".disabled_by")

  # State Reconciliation
  if [ "$domain_exists" = "marketplace" ]; then
    if [ "$existing_disabled_by" = "user" ]; then
      echo "[SKIP] Marketplace is already disabled. No changes needed." >&2
      return 0
    else
      echo "[ACTION] Enabled Marketplace detected. Disabling existing entry..." >&2
      # Disable the entry and update its modified_at timestamp
      update_config_entry "marketplace" '.disabled_by = "user"' > "$staging_file"
    fi
  else
    echo "[ACTION] Injecting disabled Marketplace configuration..." >&2

    # Perform atomic injection for a completely new entry (as created by Home Assistant, but disabled)
    inject_config_entry '{
        "disabled_by": "user",
        "domain": "marketplace",
        "source": "system"
      }' > "$staging_file"
  fi

  # Commit transaction to production file atomically
  mv "$staging_file" "$FILE_CONFIG_ENTRIES"
  echo "[SUCCESS] Marketplace disabled successfully." >&2
}


# ==============================================================================
# 3. Main Execution
# ==============================================================================

echo "[INFO] Starting Home Assistant storage provisioning sequence..." >&2

# Execute modular provisioners
provision_http_config
provision_mqtt_broker
provision_marketplace_disabled

echo "[SETUP] Applying file ownership (PUID: 0 / PGID: 0) for Home Assistant..." >&2
chown -R 0:0 "$DIR_STORAGE"

echo "[INFO] Storage initialization sequence complete." >&2