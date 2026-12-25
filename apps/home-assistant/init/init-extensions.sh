#!/bin/sh
# ==============================================================================
# Script: init-extensions.sh
# Environment: Home Assistant Base (Debian / POSIX sh)
# Description: Declarative, idempotent installer for Home Assistant integrations,
#              frontend UI plugins, themes, and compiled Python dependencies.
#              Utilizes a Manifest Cache pattern to bypass downloads if up-to-date,
#              rebuilds .storage/lovelace_resources atomically on every boot,
#              and isolates wheel compilation into a dedicated user-site directory
#              to fully support read-only container deployments.
# ==============================================================================

# Exit on error (-e), treat unset variables as an error (-u), and fail pipes (-o pipefail)
set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Global Configuration & Environment Initialization
# ------------------------------------------------------------------------------

DIR_INTEGRATIONS="/config/custom_components"
DIR_FRONTEND="/config/www/community"
DIR_THEMES="/config/themes"
DIR_STORAGE="/config/.storage"
DIR_DEPS="/config/deps"
FILE_RESOURCES="${DIR_STORAGE}/lovelace_resources"
MANIFEST_FILE="/config/.ha_extension_manifest.json"

# Ensure runtime dependencies are met (Adapted for Debian/HA Image)
if ! command -v jq >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1 || ! command -v wget >/dev/null 2>&1; then
  echo "[INIT] Installing required system dependencies: jq, unzip, wget..." >&2
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -yqq jq unzip wget >/dev/null 2>&1
fi

# Setup automatic cleanup of temporary workspace directories on exit or failure
TEMP_WORKSPACE=$(mktemp -d)
trap 'rm -rf "$TEMP_WORKSPACE"' EXIT

# Create required directory structure
mkdir -p "$DIR_INTEGRATIONS" "$DIR_FRONTEND" "$DIR_THEMES" "$DIR_STORAGE" "$DIR_DEPS"

# Validate or reset corrupted Manifest Cache
if [ ! -f "$MANIFEST_FILE" ] || ! jq . "$MANIFEST_FILE" >/dev/null 2>&1; then
  echo "[INIT] Manifest cache missing or corrupted. Resetting baseline..." >&2
  echo "{}" > "$MANIFEST_FILE"
fi

# Create a safe in-memory staging target for the database rebuild
# The production file will not be touched until the entire network loop succeeds.
FILE_RESOURCES_STAGING="${TEMP_WORKSPACE}/lovelace_resources.tmp"
echo '{"version":1,"minor_version":1,"key":"lovelace_resources","data":{"items":[]}}' > "$FILE_RESOURCES_STAGING"

# Dedicated staging file to collect explicit Python package parameters
REQ_EXTRA_FILE="${TEMP_WORKSPACE}/requirements.extra.txt"
touch "$REQ_EXTRA_FILE"


# ------------------------------------------------------------------------------
# 2. Cache & API Helpers (DRY)
# ------------------------------------------------------------------------------

# Wrapper for GitHub API requests
github_api_req() {
  local endpoint="$1"

  if [ -n "${GITHUB_TOKEN:-}" ]; then
    wget -qO- --header="Authorization: Bearer ${GITHUB_TOKEN}" "https://api.github.com/${endpoint}" 2>/dev/null
  else
    wget -qO- "https://api.github.com/${endpoint}" 2>/dev/null
  fi
}

# Queries GitHub for the latest release tag
get_latest_version() {
  local repo="$1"
  local res=""
  local release_json=""

  # Attempt to fetch the latest release tag (suppress wget failure on 404 with || true)
  release_json=$(github_api_req "repos/${repo}/releases/latest") || true

  if [ -n "$release_json" ]; then
    res=$(echo "$release_json" | jq -r '.tag_name // empty')
  fi

  # Fallback to the default branch (main/master) if no release tag was found
  if [ -z "$res" ]; then
    echo "[INFO] No release found for ${repo}. Falling back to default branch." >&2

    local repo_json=""
    if ! repo_json=$(github_api_req "repos/${repo}"); then
      echo "[ERROR] Failed to fetch repository data for ${repo}. Check connectivity or GITHUB_TOKEN." >&2
    exit 1
    fi

    res=$(echo "$repo_json" | jq -r '.default_branch // empty')

    if [ -z "$res" ]; then
      echo "[ERROR] Could not extract default branch for repository: ${repo}" >&2
      exit 1
    fi
  fi

  echo "$res"
}

# Extracts asset download URLs for a given release and file extension suffix
get_release_asset_urls() {
  local repo="$1" version="$2" suffix="$3"
  local api_json=""

  api_json=$(github_api_req "repos/${repo}/releases/tags/${version}") || true

  if [ -n "$api_json" ]; then
    echo "$api_json" | jq -r ".assets[]? | select(.name | endswith(\"${suffix}\")) | .browser_download_url"
  fi
}

# Extracts a specific property from the local manifest cache
get_cached_data() {
  local repo="$1" key="$2"
  jq -r --arg r "$repo" --arg k "$key" 'if .[$r] then .[$r][$k] else empty end' "$MANIFEST_FILE"
}

# Atomic cache writing to prevent corruption on unexpected container stops
update_cache() {
  local repo="$1" type="$2" version="$3" target_val="$4"
  local tmp_file="${TEMP_WORKSPACE}/manifest.tmp.json"

  if [ "$type" = "frontend" ]; then
    jq --arg r "$repo" --arg v "$version" --arg js "$target_val" \
      '.[$r] = {version: $v, js_filename: $js, type: "frontend"}' "$MANIFEST_FILE" > "$tmp_file"
  else
    jq --arg r "$repo" --arg v "$version" --arg f "$target_val" --arg t "$type" \
      '.[$r] = {version: $v, folder: $f, type: $t}' "$MANIFEST_FILE" > "$tmp_file"
  fi

  mv "$tmp_file" "$MANIFEST_FILE"
}


# ------------------------------------------------------------------------------
# 3. File System & Discovery Pipelines
# ------------------------------------------------------------------------------

# Downloads a single file, aborting with a clear error if the request fails
download_file() {
  local url="$1" dest="$2"

  if ! wget -qO "$dest" "$url"; then
    echo "[ERROR] Download failed: ${url}" >&2
    exit 1
  fi
}

# Downloads and extracts a zip archive to a unique temporary directory
download_and_extract() {
  local url="$1"
  local extract_dir="${TEMP_WORKSPACE}/$(cat /proc/sys/kernel/random/uuid)"
  local temp_zip="${extract_dir}/archive.zip"

  mkdir -p "$extract_dir"
  download_file "$url" "$temp_zip"

  if ! unzip -q -o "$temp_zip" -d "$extract_dir"; then
    echo "[ERROR] Failed to extract archive: ${url}" >&2
    exit 1
  fi
  rm -f "$temp_zip"

  echo "$extract_dir"
}

# Shortcut helper to download a GitHub source archive directly
download_source_zip() {
  local repo="$1" version="$2"
  download_and_extract "https://github.com/${repo}/archive/${version}.zip"
}

# Sequential heuristic scanner for finding the correct javascript asset in an archive
find_frontend_asset() {
  local search_dir="$1" repo_name="$2"
  local short_name="${repo_name#lovelace-}"
  local target_file=""

  # Priority 1: Accurately named file inside a built folder (dist/release/build)
  target_file=$(find "$search_dir" -type f \( -ipath "*/dist/*.js" -o -ipath "*/release/*.js" -o -ipath "*/build/*.js" \) \( -iname "${repo_name}.js" -o -iname "${short_name}.js" \) | head -n 1)
  if [ -n "$target_file" ]; then echo "$target_file"; return 0; fi

  # Priority 2: Accurately named file anywhere (excluding raw source folders)
  target_file=$(find "$search_dir" -type f -name "*.js" -not -path "*/node_modules/*" -not -path "*/src/*" \( -iname "${repo_name}.js" -o -iname "${short_name}.js" \) | head -n 1)
  if [ -n "$target_file" ]; then echo "$target_file"; return 0; fi

  # Priority 3: ANY JS file inside a built folder (blind fallback)
  target_file=$(find "$search_dir" -type f \( -ipath "*/dist/*.js" -o -ipath "*/release/*.js" -o -ipath "*/build/*.js" \) | head -n 1)
  if [ -n "$target_file" ]; then echo "$target_file"; return 0; fi

  # Priority 4: ANY valid JS file outside excluded paths (ultimate fallback)
  find "$search_dir" -type f -name "*.js" -not -path "*/node_modules/*" -not -path "*/src/*" -not -name "*config*" | head -n 1
}

# Locates the shallowest manifest.json with a valid domain (skips sub-integrations and test fixtures)
find_integration_manifest() {
  local search_dir="$1" candidate sorted_manifests
  sorted_manifests=$(find "$search_dir" -type f -name "manifest.json" | awk -F/ '{ print NF "\t" $0 }' | sort -n | cut -f2-)

  while IFS= read -r candidate; do
    if jq -e '.domain | test("^[a-z0-9_]+$")' "$candidate" >/dev/null 2>&1; then
      echo "$candidate"
      return 0
    fi
  done <<EOF
$sorted_manifests
EOF
}

# Safely injects the Javascript resource definition into the staging database
inject_lovelace_resource() {
  local repo_name="$1" js_basename="$2"
  local resource_url="/local/community/${repo_name}/${js_basename}"
  local tmp_json="${TEMP_WORKSPACE}/tmp_storage.json"

  local resource_id
  resource_id=$(tr -d '-' < /proc/sys/kernel/random/uuid)

  jq --arg url "$resource_url" --arg id "$resource_id" \
    '.data.items += [{"id": $id, "url": $url, "type": "module"}]' \
    "$FILE_RESOURCES_STAGING" > "$tmp_json"

  mv "$tmp_json" "$FILE_RESOURCES_STAGING"
  echo "[LOVELACE] Staged resource: ${js_basename}" >&2
}


# ------------------------------------------------------------------------------
# 4. Installation Handlers
# ------------------------------------------------------------------------------

# Resolves, downloads, and extracts Home Assistant custom components atomically
install_integration() {
  local repo="$1" version="$2"

  echo "[INSTALL] Integration: ${repo} @ ${version}..." >&2

  local zip_url=""
  zip_url=$(get_release_asset_urls "$repo" "$version" ".zip" | head -n 1)

  if [ -z "$zip_url" ]; then
    zip_url="https://github.com/${repo}/archive/${version}.zip"
  fi

  local extracted_dir
  extracted_dir=$(download_and_extract "$zip_url")
  local manifest_file=$(find_integration_manifest "$extracted_dir")

  if [ -n "$manifest_file" ]; then
    local component_name=$(jq -r '.domain' "$manifest_file")
    local dest_path="${DIR_INTEGRATIONS}/${component_name}"
    local previous_folder=$(get_cached_data "$repo" "folder")

    # Remove the previous folder if the component name changed
    if [ -n "$previous_folder" ] && [ "$previous_folder" != "$component_name" ]; then
      echo "[CLEANUP] Removing previous component folder: ${previous_folder}" >&2
      rm -rf "${DIR_INTEGRATIONS}/${previous_folder}"
    fi

    rm -rf "$dest_path" && mv "$(dirname "$manifest_file")" "$dest_path"

    update_cache "$repo" "integration" "$version" "$component_name"
    echo "$component_name" > "${TEMP_WORKSPACE}/.last_integration"
    echo "[SUCCESS] Installed component: ${component_name}" >&2
  else
    echo "[ERROR] No valid integration manifest.json located for ${repo}!" >&2
    exit 1
  fi
}

# Locates, downloads, and installs Lovelace frontend resources atomically
install_frontend() {
  local repo="$1" version="$2" repo_name="${1##*/}"
  local dest_path="${DIR_FRONTEND}/${repo_name}"
  local temp_dest="${TEMP_WORKSPACE}/frontend_${repo_name}"
  local final_js_file=""

  echo "[INSTALL] Frontend: ${repo} @ ${version}..." >&2

  mkdir -p "$temp_dest"

  local asset_urls=""
  local asset_url=""

  asset_urls=$(get_release_asset_urls "$repo" "$version" ".js")

  if [ -n "$asset_urls" ]; then
    local short_name="${repo_name#lovelace-}"

    # Priority 1: Find an asset URL that explicitly matches the repo name
    asset_url=$(echo "$asset_urls" | grep -i -e "/${repo_name}\.js$" -e "/${short_name}\.js$" | head -n 1 || true)

    # Priority 2: Fallback to the first available .js asset if no exact match exists
    if [ -z "$asset_url" ]; then
      asset_url=$(echo "$asset_urls" | head -n 1)
    fi
  fi

  if [ -n "$asset_url" ]; then
    final_js_file="${temp_dest}/${asset_url##*/}"
    download_file "$asset_url" "$final_js_file"
  else
    local extracted_dir
    extracted_dir=$(download_source_zip "$repo" "$version")
    local found_asset=$(find_frontend_asset "$extracted_dir" "$repo_name")

    if [ -n "$found_asset" ]; then
      final_js_file="${temp_dest}/$(basename "$found_asset")"
      mv "$found_asset" "$final_js_file"
    fi
  fi

  if [ -n "$final_js_file" ]; then
    local js_basename=$(basename "$final_js_file")

    rm -rf "$dest_path" && mv "$temp_dest" "$dest_path"

    update_cache "$repo" "frontend" "$version" "$js_basename"
    inject_lovelace_resource "$repo_name" "$js_basename"
    echo "[SUCCESS] Installed frontend: ${repo_name}" >&2
  else
    echo "[ERROR] No valid frontend .js assets located for ${repo}!" >&2
    exit 1
  fi
}

# Locates, downloads, and installs YAML theme files atomically
install_theme() {
  local repo="$1" version="$2" repo_name="${1##*/}"
  local dest_path="${DIR_THEMES}/${repo_name}"
  local temp_dest="${TEMP_WORKSPACE}/theme_${repo_name}"

  echo "[INSTALL] Theme: ${repo} @ ${version}..." >&2

  mkdir -p "$temp_dest"

  local asset_urls=""
  asset_urls=$(get_release_asset_urls "$repo" "$version" ".yaml")

  if [ -n "$asset_urls" ]; then
    for url in $asset_urls; do
      download_file "$url" "${temp_dest}/${url##*/}"
    done
  else
    local extracted_dir
    extracted_dir=$(download_source_zip "$repo" "$version")
    local themes_dir=$(find "$extracted_dir" -type d \( -iname "themes" -o -iname "theme" \) | head -n 1)

    if [ -n "$themes_dir" ]; then
      find "$themes_dir" -type f -name "*.yaml" -exec mv {} "$temp_dest/" \;
    else
      local short_name="${repo_name#theme-}"
      find "$extracted_dir" -type f -name "*.yaml" -not -path "*/.*" \( -iname "*${repo_name}*.yaml" -o -iname "*${short_name}*.yaml" \) -exec mv {} "$temp_dest/" \;
    fi
  fi

  local count=$(find "$temp_dest" -maxdepth 1 -type f -name "*.yaml" | wc -l)
  if [ "$count" -gt 0 ]; then
    rm -rf "$dest_path" && mv "$temp_dest" "$dest_path"

    update_cache "$repo" "theme" "$version" "$repo_name"
    echo "$repo_name" > "${TEMP_WORKSPACE}/.last_theme"
    echo "[SUCCESS] Installed theme directory with ${count} variation(s): ${repo_name}" >&2
  else
    echo "[ERROR] No valid theme .yaml assets located for ${repo}!" >&2
    exit 1
  fi
}


# ==============================================================================
# 5. Main Execution (The Cache Logic Controller)
# ==============================================================================

if [ "$#" -eq 0 ]; then
  echo "[INIT] No extensions specified. Proceeding to cleanup phase..." >&2
fi

# POSIX strings to track valid components for declarative cleanup
VALID_INTEGRATIONS=":"
VALID_FRONTENDS=":"
VALID_THEMES=":"
VALID_REPOS=":"

for arg in "$@"; do
  # Defensive validation: ensure argument follows strict key=value structure
  case "$arg" in
    *=*)
    TYPE="${arg%%=*}"
    RAW_ENTRY="${arg#*=}"
      ;;
    *)
      echo "[ERROR] Invalid argument format: '${arg}'. Must use explicit type prefix (e.g., integration=..., frontend=..., theme=..., python=...)." >&2
      exit 1
      ;;
  esac

  # Validate that the type prefix is strictly one of the allowed categories
  case "$TYPE" in
    integration|frontend|theme|python)
      ;;
    *)
      echo "[ERROR] Unknown extension type '${TYPE}'. Allowed types: integration, frontend, theme, python." >&2
      exit 1
      ;;
  esac

  # Handle manual Python dependency injection arguments ("python=pkg>=version")
  if [ "$TYPE" = "python" ]; then
    # Defensive check: ensure package name is non-empty and doesn't contain unsafe characters
    if [ -z "$RAW_ENTRY" ] || echo "$RAW_ENTRY" | grep -qE '[[:space:];|&$`]'; then
      echo "[ERROR] Invalid or unsafe python package specification: '${RAW_ENTRY}'" >&2
      exit 1
    fi
    echo "$RAW_ENTRY" >> "$REQ_EXTRA_FILE"
    echo "[DEPENDENCY] Staged explicit extra Python requirement: ${RAW_ENTRY}" >&2
    continue
  fi

  REPO="${RAW_ENTRY%%:*}"
  TARGET_VERSION="${RAW_ENTRY#*:}"
  [ "$REPO" = "$TARGET_VERSION" ] && TARGET_VERSION="latest"
  APP_NAME="${REPO##*/}"
  VALID_REPOS="${VALID_REPOS}${REPO}:"

  # Resolve "latest" tag definitions via isolation variable assignments
  if [ "$REPO" = "$TARGET_VERSION" ] || [ "$TARGET_VERSION" = "latest" ] || [ -z "$TARGET_VERSION" ]; then
    TARGET_VERSION=$(get_latest_version "$REPO")
  fi

  CACHED_VERSION=$(get_cached_data "$REPO" "version")

  case "$TYPE" in
    frontend)
    CACHED_JS=$(get_cached_data "$REPO" "js_filename")
      if [ "$TARGET_VERSION" = "$CACHED_VERSION" ] && [ -n "$CACHED_JS" ] && [ -f "${DIR_FRONTEND}/${APP_NAME}/${CACHED_JS}" ]; then
      echo "[CACHE] Frontend ${REPO} up-to-date (${TARGET_VERSION}). Injecting resource..." >&2
      inject_lovelace_resource "$APP_NAME" "$CACHED_JS"
    else
      echo "[UPDATE] Frontend ${REPO} (Local: ${CACHED_VERSION:-None} -> Remote: ${TARGET_VERSION})" >&2
      install_frontend "$REPO" "$TARGET_VERSION"
      fi
      VALID_FRONTENDS="${VALID_FRONTENDS}${APP_NAME}:"
      ;;

    theme)
    CACHED_FOLDER=$(get_cached_data "$REPO" "folder")
    if [ "$TARGET_VERSION" = "$CACHED_VERSION" ] && [ -n "$CACHED_FOLDER" ] && [ -d "${DIR_THEMES}/${CACHED_FOLDER}" ]; then
      echo "[CACHE] Theme ${REPO} up-to-date (${TARGET_VERSION})." >&2
      VALID_THEMES="${VALID_THEMES}${CACHED_FOLDER}:"
    else
      echo "[UPDATE] Theme ${REPO} (Local: ${CACHED_VERSION:-None} -> Remote: ${TARGET_VERSION})" >&2
      install_theme "$REPO" "$TARGET_VERSION"
        VALID_THEMES="${VALID_THEMES}$(cat "${TEMP_WORKSPACE}/.last_theme"):"
    fi
      ;;

    integration)
    CACHED_FOLDER=$(get_cached_data "$REPO" "folder")
    if [ "$TARGET_VERSION" = "$CACHED_VERSION" ] && [ -n "$CACHED_FOLDER" ] && [ -d "${DIR_INTEGRATIONS}/${CACHED_FOLDER}" ]; then
      echo "[CACHE] Integration ${REPO} up-to-date (${TARGET_VERSION})." >&2
      VALID_INTEGRATIONS="${VALID_INTEGRATIONS}${CACHED_FOLDER}:"
    else
      echo "[UPDATE] Integration ${REPO} (Local: ${CACHED_VERSION:-None} -> Remote: ${TARGET_VERSION})" >&2
      install_integration "$REPO" "$TARGET_VERSION"
        VALID_INTEGRATIONS="${VALID_INTEGRATIONS}$(cat "${TEMP_WORKSPACE}/.last_integration"):"
  fi
      ;;
  esac
done


# ==============================================================================
# 6. Declarative Reconciliation & Post-Installation
# ==============================================================================

echo "[CLEANUP] Reconciling declarative state..." >&2

# Only read repos that this script itself manages in its manifest
TRACKED_REPOS=$(jq -r 'keys[]' "$MANIFEST_FILE" 2>/dev/null || echo "")

for repo in $TRACKED_REPOS; do
  cached_type=$(get_cached_data "$repo" "type")

  if ! echo "$VALID_REPOS" | grep -q ":${repo}:"; then
    target_dir=""
    folder_name=""
    is_valid="false"

    # Map the type dynamically to avoid repetitive conditional blocks
    if [ "$cached_type" = "frontend" ]; then
      target_dir="$DIR_FRONTEND"
      folder_name="${repo##*/}"
      echo "$VALID_FRONTENDS" | grep -q ":${folder_name}:" && is_valid="true"
    elif [ "$cached_type" = "theme" ]; then
      target_dir="$DIR_THEMES"
      folder_name=$(get_cached_data "$repo" "folder")
      echo "$VALID_THEMES" | grep -q ":${folder_name}:" && is_valid="true"
    elif [ "$cached_type" = "integration" ]; then
      target_dir="$DIR_INTEGRATIONS"
      folder_name=$(get_cached_data "$repo" "folder")
      echo "$VALID_INTEGRATIONS" | grep -q ":${folder_name}:" && is_valid="true"
    fi

    # Execute cleanup in one consolidated location
    if [ "$is_valid" = "false" ] && [ -n "$folder_name" ] && [ -n "$target_dir" ]; then
      echo "[CLEANUP] Removing orphaned ${cached_type}: ${folder_name}" >&2
      rm -rf "${target_dir}/${folder_name}"
    fi

    # Delete the repo entry from the manifest to keep the cache clean
    echo "[CLEANUP] Removing stale manifest cache entry for ${repo}" >&2
    tmp_file="${TEMP_WORKSPACE}/manifest.tmp.json"
    jq --arg r "$repo" 'del(.[$r])' "$MANIFEST_FILE" > "$tmp_file"
    mv "$tmp_file" "$MANIFEST_FILE"
  fi
done

# ==============================================================================
# 7. Python Dependency Compilation (DRY)
# ==============================================================================

echo "[DEPENDENCIES] Scanning all active integrations for Python requirements..." >&2

REQ_FILE="${TEMP_WORKSPACE}/requirements.txt"
touch "$REQ_FILE"

# Extract requirements arrays from all installed integration manifests
for manifest in "${DIR_INTEGRATIONS}"/*/manifest.json; do
  if [ -f "$manifest" ]; then
    jq -r '.requirements[]?' "$manifest" 2>/dev/null >> "$REQ_FILE" || true
  fi
done

# Merge explicitly passed extra Python requirements if provided
if [ -s "$REQ_EXTRA_FILE" ]; then
  cat "$REQ_EXTRA_FILE" >> "$REQ_FILE"
fi

# Deduplicate the requirements list to handle shared dependencies across
# multiple integrations seamlessly without throwing installation conflicts.
DEDUP_FILE="${TEMP_WORKSPACE}/requirements.dedup.txt"
sort -u "$REQ_FILE" > "$DEDUP_FILE"

# Drop requirements already satisfied by the image (same check Home Assistant uses, user site ignored)
MISSING_FILE="${TEMP_WORKSPACE}/requirements.missing.txt"
python3 -s -P -c 'import sys; from homeassistant.util.package import is_installed; [print(r) for r in map(str.strip, sys.stdin) if r and not is_installed(r)]' < "$DEDUP_FILE" > "$MISSING_FILE"

if [ -s "$MISSING_FILE" ]; then
  # Pin shared packages to the versions bundled with Home Assistant
  CONSTRAINTS_FILE=$(python3 -s -P -c 'import os, homeassistant; print(os.path.join(os.path.dirname(homeassistant.__file__), "package_constraints.txt"))')

  echo "[DEPENDENCIES] Resolving and installing Python packages: $(cat "$MISSING_FILE" | tr '\n' ' ')" >&2

  # Resolve dynamic site-packages target for the current Python runtime
  TARGET_PATH=$(PYTHONUSERBASE="$DIR_DEPS" python3 -m site --user-site)

  # Purge previous dependency tree to prevent orphan bloat and version conflicts
  echo "[DEPENDENCIES] Purging old dependency cache for a clean state..." >&2
  rm -rf "${DIR_DEPS}/lib" "${DIR_DEPS}/bin"
  mkdir -p "$TARGET_PATH"

  # Install requirements via uv with fallback
  # Run quietly; capture output to print only if the package build fails
  build_log="${TEMP_WORKSPACE}/pip_build.log"
  install_status=0

  if command -v uv >/dev/null 2>&1; then
    uv pip install --quiet --link-mode=copy --index-strategy unsafe-best-match -r "$MISSING_FILE" --constraint "$CONSTRAINTS_FILE" --target "$TARGET_PATH" >"$build_log" 2>&1 || install_status=$?
  else
    python3 -m pip install --quiet --no-warn-script-location -r "$MISSING_FILE" --constraint "$CONSTRAINTS_FILE" --target "$TARGET_PATH" >"$build_log" 2>&1 || install_status=$?
  fi

  if [ "$install_status" -ne 0 ]; then
    echo "[ERROR] Failed to install Python requirements! Build log:" >&2
    cat "$build_log" >&2
    exit 1
  fi

  echo "[SUCCESS] Python dependencies provisioned at ${TARGET_PATH}" >&2
else
  # If no requirements are needed anymore, ensure the dependency folder is wiped to reclaim storage space.
  echo "[DEPENDENCIES] No missing Python requirements found. Cleaning up old deps..." >&2
  rm -rf "${DIR_DEPS}/lib" "${DIR_DEPS}/bin"
fi


# ==============================================================================
# 8. Declarative Finalization & Permissions
# ==============================================================================

# Overwrite Lovelace resource database atomically from staging
echo "[COMMIT] Committing staging Lovelace database transaction to production..." >&2
mv "$FILE_RESOURCES_STAGING" "$FILE_RESOURCES"

# Enforce root ownership across all persistent configuration trees
echo "[PERMISSIONS] Applying (PUID: 0 / PGID: 0) to ensure Home Assistant access..." >&2
chown -R 0:0 "$DIR_INTEGRATIONS" "$DIR_FRONTEND" "$DIR_THEMES" "$DIR_STORAGE" "$DIR_DEPS"

# Normalize modes (archives without Unix permissions extract as world-writable 777 directories)
echo "[PERMISSIONS] Normalizing extension modes (directories 755 / files 644)..." >&2
chmod -R u=rwX,go=rX "$DIR_INTEGRATIONS" "$DIR_FRONTEND" "$DIR_THEMES" "$DIR_DEPS"

echo "[SUCCESS] Extension initialization complete." >&2