#!/bin/bash
set -eu

NODE_VERSION="22"
UBUNTU_VERSION="20.04"
DEFAULT_DROPLET_SIZE="s-2vcpu-4gb"
REGION="nyc3"
OUTPUT_LOG="output.log"
DROPLET_NAME="node-bump-test-$(date +%s)"

# Allow custom droplet size via environment variable
DROPLET_SIZE="${DROPLET_SIZE:-$DEFAULT_DROPLET_SIZE}"

# Check required environment variables
if [[ -z "${NETLIFY_API_KEY:-}" ]]; then
    echo "Error: NETLIFY_API_KEY environment variable is required"
    exit 1
fi

# Initialize log file
echo "Node.js Compatibility Test Started - $(date)" > "$OUTPUT_LOG"
echo "Target Node.js Version: $NODE_VERSION" >> "$OUTPUT_LOG"
echo "Ubuntu Version: $UBUNTU_VERSION" >> "$OUTPUT_LOG"
echo "Droplet Size: $DROPLET_SIZE" >> "$OUTPUT_LOG"
echo "---" >> "$OUTPUT_LOG"

log_message() {
    echo "$1" | tee -a "$OUTPUT_LOG"
}

cleanup() {
    if [[ -n "${DROPLET_ID:-}" ]]; then
        log_message "Cleaning up: Deleting droplet $DROPLET_ID"
        doctl compute droplet delete "$DROPLET_ID" --force || true
    fi
}

trap cleanup EXIT

# Get SSH key for droplet creation
log_message "Getting SSH key for droplet creation..."
SSH_KEY_ID=$(doctl compute ssh-key list --format ID --no-header | head -n1)
if [[ -z "$SSH_KEY_ID" ]]; then
    log_message "Error: No SSH keys found in DigitalOcean account"
    exit 1
fi

# Create Ubuntu droplet
log_message "Creating Ubuntu $UBUNTU_VERSION droplet in $REGION..."
DROPLET_ID=$(doctl compute droplet create "$DROPLET_NAME" \
    --size "$DROPLET_SIZE" \
    --image "ubuntu-$UBUNTU_VERSION-x64" \
    --region "$REGION" \
    --ssh-keys "$SSH_KEY_ID" \
    --wait \
    --format ID \
    --no-header)

if [[ -z "$DROPLET_ID" ]]; then
    log_message "Error: Failed to create droplet"
    exit 1
fi

log_message "Droplet created with ID: $DROPLET_ID"

# Wait for droplet to be ready and get IP
log_message "Waiting for droplet to be ready..."
sleep 30
DROPLET_IP=$(doctl compute droplet get "$DROPLET_ID" --format PublicIPv4 --no-header)

if [[ -z "$DROPLET_IP" ]]; then
    log_message "Error: Failed to get droplet IP address"
    exit 1
fi

log_message "Droplet IP: $DROPLET_IP"

# Wait for SSH to be available
log_message "Waiting for SSH to be available..."
for i in {1..30}; do
    if ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no root@"$DROPLET_IP" echo "SSH ready" &>/dev/null; then
        break
    fi
    if [[ $i -eq 30 ]]; then
        log_message "Error: SSH connection timeout"
        exit 1
    fi
    sleep 10
done

# Install Node.js and dependencies on droplet
log_message "Installing Node.js $NODE_VERSION and dependencies..."
ssh -o StrictHostKeyChecking=no root@"$DROPLET_IP" << "EOF"
set -eu
apt-get update
apt-get install -y curl git build-essential

# Install Node.js via NodeSource
curl -fsSL https://deb.nodesource.com/setup_$NODE_VERSION.x | bash -
apt-get install -y nodejs

# Update npm to latest
npm install -g npm@latest

# Install yarn
npm install -g yarn

# Verify installations
node --version
npm --version
yarn --version

echo "Node.js setup complete"
EOF

# Get Netlify sites
log_message "Fetching Netlify sites..."
SITES_JSON=$(curl -s -H "Authorization: Bearer $NETLIFY_API_KEY" \
    "https://api.netlify.com/api/v1/sites")

if [[ -z "$SITES_JSON" ]]; then
    log_message "Error: Failed to fetch Netlify sites"
    exit 1
fi

# Process each site
echo "$SITES_JSON" | jq -r '.[] | select(.build_settings.repo_url != null) | "\(.name)|\(.build_settings.repo_url)|\(.build_settings.cmd // "npm run build")|\(.build_settings.dir // ".")"' | while IFS='|' read -r site_name repo_url build_cmd build_dir; do
    if [[ -z "$site_name" || -z "$repo_url" ]]; then
        continue
    fi

    log_message "Processing site: $site_name"
    log_message "Repository: $repo_url"
    log_message "Build command: $build_cmd"
    log_message "Build directory: $build_dir"

    # Clone and build on droplet
    BUILD_RESULT=$(ssh -o StrictHostKeyChecking=no root@"$DROPLET_IP" << "EOF"
set +e
cd /tmp
rm -rf "$site_name" 2>/dev/null || true

echo "Cloning repository..."
if ! git clone "$repo_url" "$site_name" 2>&1; then
    echo "CLONE_FAILED"
    exit 1
fi

cd "$site_name/$build_dir"

echo "Installing dependencies..."
if [[ -f "package.json" ]]; then
    if [[ -f "yarn.lock" ]]; then
        yarn install 2>&1
    else
        npm install 2>&1
    fi
    INSTALL_EXIT=\$?
    if [[ \$INSTALL_EXIT -ne 0 ]]; then
        echo "INSTALL_FAILED"
        exit 1
    fi
fi

echo "Building site..."
if [[ -n "$build_cmd" && "$build_cmd" != "null" ]]; then
    $build_cmd 2>&1
    BUILD_EXIT=\$?
    if [[ \$BUILD_EXIT -eq 0 ]]; then
        echo "BUILD_SUCCESS"
    else
        echo "BUILD_FAILED"
        exit 1
    fi
else
    echo "BUILD_SUCCESS"
fi

# Cleanup
cd /tmp
rm -rf "$site_name"
EOF
)

    BUILD_STATUS=$?
    TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

    if [[ $BUILD_STATUS -eq 0 ]] && echo "$BUILD_RESULT" | grep -q "BUILD_SUCCESS"; then
        log_message "Successfully built $site_name on Ubuntu $UBUNTU_VERSION with Node $NODE_VERSION at $TIMESTAMP"
    else
        log_message "Failed to build $site_name at $TIMESTAMP"
        log_message "Error output:"
        echo "$BUILD_RESULT" >> "$OUTPUT_LOG"
        log_message "---"
    fi
done

log_message "All sites processed. Test completed at $(date)"
