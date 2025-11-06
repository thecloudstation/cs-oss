#!/bin/bash
#
# CloudStation HashiStack Bootstrap Script - Optimized for Base Image v3.0.0
# This script initializes the CloudStation deployment on Azure Managed Application
#
# IMPORTANT: This bootstrap script assumes the following components are pre-installed
# in the HashiStack base image (cloudstation/hashistack/debian12-optimized:3.0.0):
#   - HashiCorp packages: Vault, , NConsulomad, Envoy
#   - Container runtime: Docker CE with containerd
#   - CNI plugins: v1.3.0 installed to /opt/cni/bin
#   - Azure CLI: Pre-installed and ready for use
#   - ASDF: v0.14.0 configured for caretaker user
#   - System packages: make, git, jq, python3, build-essential, etc.
#   - SSH keys: Pre-generated cluster keys at /home/caretaker/.ssh/id_rsa
#   - Locale: en_US.UTF-8 configured
#

set -euo pipefail

# Ensure HOME environment variable is set for VM extension context
export HOME="/opt/cloudstation"

LOGFILE="/var/log/cloudstation-bootstrap.log"
CONFIG_FILE="/opt/cloudstation/config.yml"

# Logging function
log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$LOGFILE"
}

# Error handling
error_exit() {
    log "ERROR: $1"
    exit 1
}

# Robust managed identity authentication with retry logic
authenticate_managed_identity() {
    local max_retries=10
    local retry_delay=30
    local retry_count=0

    log "🔑 Authenticating Azure CLI with managed identity (with retry logic)..."

    while [ $retry_count -lt $max_retries ]; do
        log "Authentication attempt $((retry_count + 1))/$max_retries..."

        # Try to authenticate with managed identity
        if az login --identity --output none 2>/dev/null; then
            log "✅ Azure CLI authenticated successfully with managed identity"

            # Verify authentication by testing a simple command
            if az account show --output none 2>/dev/null; then
                log "✅ Managed identity authentication verified"
                return 0
            else
                log "⚠️  Authentication succeeded but verification failed"
            fi
        else
            log "⚠️  Managed identity authentication failed"
        fi

        retry_count=$((retry_count + 1))
        if [ $retry_count -lt $max_retries ]; then
            log "Retrying managed identity authentication in $retry_delay seconds..."
            sleep $retry_delay
        fi
    done

    log "❌ Failed to authenticate with managed identity after $max_retries attempts"
    return 1
}


log "Starting CloudStation HashiStack bootstrap process..."


# Azure CLI SSH reset for all HashiStack VMs
reset_hashistack_ssh_configuration() {
    log "🔧 Resetting SSH configuration on all HashiStack VMs via Azure CLI..."

    # Authenticate Azure CLI with managed identity
    if ! authenticate_managed_identity; then
        log "ERROR: Failed to authenticate Azure CLI with managed identity"
        return 1
    fi

    # Get resource group name from Azure metadata
    MANAGED_RG=$(curl -s -H Metadata:true "http://169.254.169.254/metadata/instance/compute/resourceGroupName?api-version=2021-02-01&format=text")
    if [ -z "$MANAGED_RG" ]; then
        log "WARNING: Could not determine resource group name for SSH reset"
        return 1
    fi

    # Get the workspace name from config for VM discovery
    WORKSPACE=$(grep '^hs_workspace:' "$CONFIG_FILE" | awk '{print $2}' | tr -d '"')
    if [ -z "$WORKSPACE" ]; then
        log "WARNING: Could not determine workspace name for VM discovery"
        return 1
    fi

    # Discover HashiStack VMs (exclude SRE and Ceph VMs)
    log "🔍 Discovering HashiStack VMs in resource group $MANAGED_RG..."
    local vm_names=$(az vm list --resource-group "$MANAGED_RG" --query "[?starts_with(name, '$WORKSPACE-') && !starts_with(name, '$WORKSPACE-sre') && !starts_with(name, '$WORKSPACE-ceph-')].name" --output tsv)

    if [ -z "$vm_names" ]; then
        log "WARNING: No HashiStack VMs found for SSH reset"
        return 1
    fi

    log "📋 Found HashiStack VMs for SSH reset: $(echo $vm_names | tr '\n' ' ')"

    # Reset SSH configuration on all HashiStack VMs in parallel
    local pids=()
    echo "$vm_names" | while IFS= read -r vm_name; do
        if [ -n "$vm_name" ]; then
            log "🚀 Starting SSH reset for $vm_name..."
            (
                if az vm user reset-ssh --resource-group "$MANAGED_RG" --name "$vm_name" --output none 2>/dev/null; then
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - ✅ SSH reset completed successfully for $vm_name" >> "$LOGFILE"
                else
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - ⚠️  SSH reset failed for $vm_name" >> "$LOGFILE"
                fi
            ) &
            pids+=($!)
        fi
    done

    # Wait for all SSH reset operations to complete
    log "⏳ Waiting for all SSH reset operations to complete..."
    for pid in "${pids[@]}"; do
        wait "$pid"
    done

    log "🎯 SSH reset completed for all HashiStack VMs"

    # Brief pause to let SSH services restart
    log "⏸️  Allowing 30 seconds for SSH services to restart..."
    sleep 30
}

# Reset SSH configuration on all HashiStack VMs
reset_hashistack_ssh_configuration

# Validate configuration
if [[ ! -f "$CONFIG_FILE" ]]; then
    error_exit "Configuration file not found: $CONFIG_FILE"
fi

# Parse configuration
WORKSPACE=$(grep '^hs_workspace:' "$CONFIG_FILE" | awk '{print $2}' | tr -d '"')
DOMAIN=$(grep '^hs_parent_domain:' "$CONFIG_FILE" | awk '{print $2}' | tr -d '"')
CLOUDFLARE_TOKEN=$(grep '^cloudflare_api_token:' "$CONFIG_FILE" | awk '{print $2}' | tr -d '"')

log "Configuration loaded - Workspace: $WORKSPACE, Domain: $DOMAIN"

# Quick check for package manager availability (packages pre-installed in base image)
log "Checking package manager availability..."
if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/dpkg/lock >/dev/null 2>&1; then
    log "Package manager busy, waiting briefly..."
    sleep 10
fi
log "Package manager ready"

# Setup Azure CLI with managed identity
log "Setting up Azure CLI with managed identity..."
# Note: System-assigned managed identity and Virtual Machine Contributor role
# must be configured in ARM template for this to work
authenticate_managed_identity || error_exit "Failed to authenticate with managed identity. Ensure system-assigned identity is enabled and has Virtual Machine Contributor role."

# CloudStation standard setup process
log "Following CloudStation standard setup process..."

# Create CloudStation directory structure
log "Setting up CloudStation directory structure..."
sudo mkdir -p /opt/cloudstation/{ansible,terraform,scripts,logs,secrets}
sudo chmod 700 /opt/cloudstation/secrets
sudo chown -R caretaker:caretaker /opt/cloudstation

# Clone CloudStation repository
log "Cloning CloudStation repository..."
cd /opt/cloudstation

# Set up Git credentials for private repository access
log "Setting up Git credentials for repository access..."

# Ensure HOME is set and create directory
export HOME="/opt/cloudstation"
mkdir -p "$HOME"

# Configure git credential storage (temporary)
git config --global credential.helper store

# Create temporary credentials file (will be deleted after deployment)
cat > "$HOME/.git-credentials" << EOF
https://x-access-token:githuh_token@github.com
EOF

chmod 600 "$HOME/.git-credentials"

# Clone the private CloudStation repository
log "Cloning private repository git@github.com:thecloudstation/cstack.git"
if git clone https://github.com/thecloudstation/cstack.git repo; then
    log "Successfully cloned CloudStation repository"
else
    error_exit "Failed to clone repository - check credentials"
fi
cd repo


# Run CloudStation setup commands
log "Running make install-requirements..."
make install-requirements

log "Setting up environment..."
# Source bashrc to load direnv hook
source ~/.bashrc || echo "Warning: bashrc source failed"
# Allow direnv for the repository
direnv allow || echo "Warning: direnv allow failed"
# Load the direnv environment
eval "$(direnv export bash)" || echo "Warning: direnv export failed"

log "Running make prepare..."
export LC_ALL=C.UTF-8
export LANG=C.UTF-8
make prepare

log "Cloning cs ansible collection..."
git submodule add -f https://github.com/thecloudstation/cs-ansible.git .direnv/ansible_collections/cloudstation

# SSH key distribution will happen after workspace initialization

# Create Ansible configuration
log "Setting up Ansible configuration..."
cat > /opt/cloudstation/ansible.cfg << EOF
[defaults]
host_key_checking = False
inventory = inventory
private_key_file = /home/caretaker/.ssh/id_rsa
remote_user = caretaker
stdout_callback = yaml
EOF

# Create CloudStation configuration file
log "Creating CloudStation configuration..."
cat > /opt/cloudstation/config.yml << EOF
---
hs_workspace: "$WORKSPACE"
hs_parent_domain: "$DOMAIN"
cloudflare_api_token: "cloudflare_token"
EOF

# Initialize workspace using config.yml
log "Initializing CloudStation workspace..."
ansible-playbook cloudstation.hashistack.init -e @/opt/cloudstation/config.yml

# Replace generated workspace SSH keys with pre-generated cluster keys from base image
log "Optimizing workspace with pre-generated SSH keys..."
WORKSPACE_SECRETS_DIR="/opt/cloudstation/repo/$WORKSPACE/group_vars/hashistack/secrets"

# Overwrite the generated default.key with pre-generated cluster keys (saves 5-8 minutes on distribution)
cp /home/caretaker/.ssh/id_rsa "$WORKSPACE_SECRETS_DIR/default.key"
cp /home/caretaker/.ssh/id_rsa.pub "$WORKSPACE_SECRETS_DIR/default.key.pub"
chmod 600 "$WORKSPACE_SECRETS_DIR/default.key"
chmod 644 "$WORKSPACE_SECRETS_DIR/default.key.pub"
chown -R caretaker:caretaker "$WORKSPACE_SECRETS_DIR"

# Also copy SSH keys to /root/.ssh/ for Ansible to find them
log "Setting up SSH keys for root user (Ansible access)..."
mkdir -p /root/.ssh
cp /home/caretaker/.ssh/id_rsa /root/.ssh/id_rsa
cp /home/caretaker/.ssh/id_rsa.pub /root/.ssh/id_rsa.pub
chmod 600 /root/.ssh/id_rsa
chmod 644 /root/.ssh/id_rsa.pub
log "✅ SSH keys configured for both workspace and root user"

log "✅ Workspace SSH keys optimized - all VMs can communicate instantly"



# Generate inventory and SSH config using managed_infra Ansible role
log "Generating inventory and SSH configuration using managed_infra role..."

# Change to workspace directory (convert hyphens to underscores)
WORKSPACE_DIR="/opt/cloudstation/repo/$(echo "$WORKSPACE" | tr '-' '_')"
cd "$WORKSPACE_DIR"

# Gather VM information from Azure CLI
log "Gathering VM information from Azure..."
RESOURCE_GROUP=$(curl -s -H Metadata:true "http://169.254.169.254/metadata/instance/compute/resourceGroupName?api-version=2021-02-01&format=text")

# Extract VM information using Azure CLI
log "Discovering master nodes..."
MASTERS_IPS=($(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name, 'master')].virtualMachine.network.privateIpAddresses[0]" -o tsv))

log "Discovering CS minion nodes..."
# CS Minions: VMs with pattern '{workspace}-minion-{number}' (not 'minions') - Fixed discovery
CS_MINIONS_IPS=()
ALL_VMS_WITH_MINION=$(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name, 'minion')].{name:virtualMachine.name,ip:virtualMachine.network.privateIpAddresses[0]}" -o tsv)
while IFS=$'\t' read -r vm_name vm_ip; do
    # Only include VMs matching pattern: workspace-minion-XX (exclude workspace-minions-XX)
    if [[ "$vm_name" =~ -minion-[0-9]+$ ]]; then
        CS_MINIONS_IPS+=("$vm_ip")
    fi
done <<< "$ALL_VMS_WITH_MINION"

log "Discovering additional minion nodes..."
# Additional Minions: VMs with pattern '{workspace}-minions-{number}'
ADDITIONAL_MINIONS_IPS=($(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name, 'minions')].virtualMachine.network.privateIpAddresses[0]" -o tsv))

log "Discovering ingress node..."
# Ingress: VM with pattern '{workspace}-ingress'
INGRESS_IP=$(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name, 'ingress')].virtualMachine.network.privateIpAddresses[0]" -o tsv)

log "Discovering SRE node..."
SRE_IP=$(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name, 'sre')].virtualMachine.network.privateIpAddresses[0]" -o tsv)
SSH_USER="caretaker"
EDGE_PUBLIC_IP="$SRE_IP"  # Your edge server IP
EDGE_PRIVATE_IP="$SRE_IP"
PARENT_DOMAIN="$DOMAIN"

# Create a temporary vars file for the managed_infra role
cat > /tmp/managed_infra_vars.yml << EOF
---
# Infrastructure variables for managed deployment
_hs_infra_tf_masters_ipv4:
$(printf '  - "%s"\n' "${MASTERS_IPS[@]}")
_hs_infra_tf_minions_ipv4:
$(printf '  - "%s"\n' "${CS_MINIONS_IPS[@]}")
$(if [ ${#ADDITIONAL_MINIONS_IPS[@]} -gt 0 ]; then
echo "_hs_infra_tf_additional_minions_ipv4:"
printf '  - "%s"\n' "${ADDITIONAL_MINIONS_IPS[@]}"
fi)
$(if [ ! -z "$INGRESS_IP" ]; then
echo "_hs_infra_tf_ingress_ipv4: \"$INGRESS_IP\""
fi)
_hs_infra_tf_sre_ipv4: "$SRE_IP"
_hs_infra_tf_default_ssh_user: "$SSH_USER"
_hs_infra_tf_edge_public_ipv4: "$EDGE_PUBLIC_IP"
_hs_infra_tf_edge_private_ipv4: "$EDGE_PRIVATE_IP"
_hs_infra_tf_parent_domain: "$PARENT_DOMAIN"

# Role configuration
hs_infra_flavor: "managed"
tf_action: "apply"
hs_infra_workspace: "$WORKSPACE"
hs_workspace: "$WORKSPACE"
EOF

# Run managed_infra role to generate all files using Ansible templates
log "Running managed_infra role to render templates..."
ansible-playbook cloudstation.hashistack.01_managed_infra -e @/tmp/managed_infra_vars.yml

log "Inventory, SSH config, and group variables generated successfully using Ansible templates"

# Stage 0: Ceph Host Initialization (using Ansible role methodology)
log "Stage 0: Ceph Host Initialization"

# Discover Ceph VMs and add to managed_infra variables for inventory generation
discover_ceph_infrastructure() {
    log "Discovering Ceph infrastructure for inventory integration..."

    # Check if Ceph VMs exist - get IPs in VM name order, not IP sort order
    log "Discovering Ceph MON nodes..."
    CEPH_MON_IPS=$(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name,'ceph-mon')].{name:virtualMachine.name, ip:virtualMachine.network.privateIpAddresses[0]}" -o tsv | sort -k1 | cut -f2)

    log "Discovering Ceph OSD nodes..."
    CEPH_OSD_IPS=$(az vm list-ip-addresses -g "$RESOURCE_GROUP" --query "[?contains(virtualMachine.name,'ceph-osd')].{name:virtualMachine.name, ip:virtualMachine.network.privateIpAddresses[0]}" -o tsv | sort -k1 | cut -f2)

    if [ -n "$CEPH_MON_IPS" ] || [ -n "$CEPH_OSD_IPS" ]; then
        log "Found Ceph infrastructure: $(echo $CEPH_MON_IPS | wc -w) MON nodes, $(echo $CEPH_OSD_IPS | wc -w) OSD nodes"

        # Add Ceph variables to managed_infra_vars for inventory template
        cat >> /tmp/managed_infra_vars.yml << EOF

# Ceph infrastructure discovered by bootstrap
_hs_infra_tf_ceph_mon_ipv4: [$(echo "$CEPH_MON_IPS" | sed 's/^/"/;s/$/"/' | paste -sd,)]
_hs_infra_tf_ceph_osd_ipv4: [$(echo "$CEPH_OSD_IPS" | sed 's/^/"/;s/$/"/' | paste -sd,)]
EOF
        return 0
    else
        log "No Ceph infrastructure found, skipping Ceph initialization"
        return 1
    fi
}

# Discover Ceph infrastructure and run initialization if found
if discover_ceph_infrastructure; then
    # Re-run managed_infra to regenerate inventory with Ceph groups
    log "Regenerating inventory with Ceph infrastructure..."
    cd "/opt/cloudstation/repo/$WORKSPACE"
    ansible-playbook cloudstation.hashistack.01_managed_infra -e @/tmp/managed_infra_vars.yml

    # Now run Ceph host initialization
    log "Running Ceph host initialization..."
    ansible-playbook cloudstation.hashistack.50_ceph_hosts_init -e @/tmp/managed_infra_vars.yml || log "WARNING: Ceph host initialization failed, continuing..."

    # Stage 1: Ceph Repository Setup + Packages Installation (COMBINED)
    log "Stage 1: Ceph Repository Setup + Packages Installation"
    ansible-playbook cloudstation.hashistack.51_ceph_packages_install -e @/tmp/managed_infra_vars.yml || log "WARNING: Ceph packages installation failed, continuing..."

    # Stage 2: Ceph Cluster Bootstrap
    log "Stage 2: Ceph Cluster Bootstrap"
    ansible-playbook cloudstation.hashistack.52_ceph_cluster_init -e @/tmp/managed_infra_vars.yml || log "WARNING: Ceph cluster bootstrap failed, continuing..."
fi

# Run HashiStack deployment stages directly
log "Starting HashiStack deployment..."

# Stage 1: System Bootstrap
log "Stage 1: System Bootstrap"
ansible-playbook cloudstation.hashistack.11_core_bootstrap_managed
ansible-playbook cloudstation.hashistack.12_core_setup_dns
ansible-playbook cloudstation.hashistack.14_core_letsencrypt -e @/opt/cloudstation/config.yml
ansible-playbook cloudstation.hashistack.15_core_rproxy

# Stage 2: HashiCorp Core
log "Stage 2: HashiCorp Core"
ansible-playbook cloudstation.hashistack.20_vault_install
ansible-playbook cloudstation.hashistack.21_consul_install

# Stage 3: PostgreSQL Managed Identity Setup
log "Stage 3: PostgreSQL Managed Identity Setup"

# Stage 3a: PostgreSQL Readiness Verification
log "Stage 3a: Waiting for PostgreSQL to be fully operational..."

wait_for_postgresql_ready() {
    local max_retries=15  # 5 minutes max (15 * 20s)
    local retry_delay=20
    local retry_count=0

    POSTGRES_SERVER="${WORKSPACE}-postgresql.postgres.database.azure.com"

    while [ $retry_count -lt $max_retries ]; do
        log "Checking PostgreSQL readiness (attempt $((retry_count + 1))/$max_retries)..."

        # Check 1: Azure provisioning state
        PROVISIONING_STATE=$(az postgres flexible-server show \
            --resource-group "$MANAGED_RG" \
            --name "${WORKSPACE}-postgresql" \
            --query "state" -o tsv 2>/dev/null)

        if [ "$PROVISIONING_STATE" = "Ready" ]; then
            log "✅ PostgreSQL server provisioning state: Ready"

            # Check 2: Database exists
            DB_EXISTS=$(az postgres flexible-server db show \
                --resource-group "$MANAGED_RG" \
                --server-name "${WORKSPACE}-postgresql" \
                --database-name "cloudstation" \
                --query "name" -o tsv 2>/dev/null)

            if [ "$DB_EXISTS" = "cloudstation" ]; then
                log "✅ PostgreSQL 'cloudstation' database verified"

                # Check 3: Network connectivity
                if timeout 10 bash -c "</dev/tcp/$POSTGRES_SERVER/5432" 2>/dev/null; then
                    log "✅ PostgreSQL network connectivity verified"
                    log "✅ PostgreSQL fully operational and ready for connections"
                    return 0
                else
                    log "⚠️  PostgreSQL not accepting connections, waiting..."
                fi
            else
                log "⚠️  Database 'cloudstation' not yet available, waiting..."
            fi
        else
            log "⚠️  PostgreSQL provisioning state: $PROVISIONING_STATE (expected: Ready)"
        fi

        retry_count=$((retry_count + 1))
        if [ $retry_count -lt $max_retries ]; then
            log "Retrying PostgreSQL readiness check in $retry_delay seconds..."
            sleep $retry_delay
        fi
    done

    log "⚠️  PostgreSQL readiness timeout after $((max_retries * retry_delay)) seconds"
    log "⚠️  Continuing with deployment - applications should implement connection retries"
    return 1
}

# Setup PostgreSQL administrator (SRE managed identity)
setup_postgresql_administrator() {
    log "Setting up PostgreSQL administrator (SRE managed identity)..."

    # Authenticate with managed identity first
    if ! authenticate_managed_identity; then
        log "ERROR: Failed to authenticate Azure CLI with managed identity"
        return 1
    fi

    # Get SRE VM managed identity principal ID
    SRE_PRINCIPAL_ID=$(az vm identity show \
        --resource-group "$MANAGED_RG" \
        --name "${WORKSPACE}-sre" \
        --query principalId -o tsv 2>/dev/null)

    if [ -n "$SRE_PRINCIPAL_ID" ]; then
        log "SRE Principal ID: $SRE_PRINCIPAL_ID"

        # Check if administrator already exists
        EXISTING_ADMIN=$(az postgres flexible-server microsoft-entra-admin show \
            --resource-group "$MANAGED_RG" \
            --server-name "${WORKSPACE}-postgresql" \
            --object-id "$SRE_PRINCIPAL_ID" \
            --query "objectId" -o tsv 2>/dev/null)

        if [ "$EXISTING_ADMIN" = "$SRE_PRINCIPAL_ID" ]; then
            log "✅ SRE managed identity already configured as PostgreSQL administrator"
            return 0
        fi

        # Add SRE as PostgreSQL administrator
        if az postgres flexible-server microsoft-entra-admin create \
            --resource-group "$MANAGED_RG" \
            --server-name "${WORKSPACE}-postgresql" \
            --object-id "$SRE_PRINCIPAL_ID" \
            --type ServicePrincipal \
            --display-name "${WORKSPACE}-sre" 2>/dev/null; then
            log "✅ SRE managed identity added as PostgreSQL administrator"
            return 0
        else
            log "⚠️  Failed to add SRE as PostgreSQL administrator"
            return 1
        fi
    else
        log "⚠️  Could not get SRE managed identity principal ID"
        return 1
    fi
}

# Execute PostgreSQL readiness check first
wait_for_postgresql_ready || log "WARNING: PostgreSQL may not be fully ready, but continuing..."

# Execute PostgreSQL administrator setup after server is ready
setup_postgresql_administrator || log "WARNING: PostgreSQL administrator setup failed, but continuing..."

# Stage 3b: PostgreSQL Configuration and User Creation
log "Stage 3b: Configuring PostgreSQL files and creating database users via Ansible"

# Change to workspace directory where inventory is located
WORKSPACE_DIR="/opt/cloudstation/repo/$(echo "$WORKSPACE" | tr '-' '_')"
cd "$WORKSPACE_DIR"

# Execute PostgreSQL configuration and user creation via Ansible
if ansible-playbook cloudstation.hashistack.35_postgresql_setup -e @/opt/cloudstation/config.yml; then
    log "✅ PostgreSQL configuration and user creation completed successfully"
    log "  - Configuration files created on each cs_minion with VM-specific hostnames"
    log "  - PostgreSQL database users created for all cs_minions"
    log "  - Authentication: Each cs_minion uses its VM hostname as PostgreSQL username"
    log "🧪 Test connectivity with: nomad job run simple-postgres-test.hcl"
else
    log "⚠️  PostgreSQL configuration had issues, but continuing..."
fi

# Stage 4: Orchestration (Nomad with CSI ready)
log "Stage 4: Orchestration"
ansible-playbook cloudstation.hashistack.30_nomad_install

# Stage 5: Operations (optional - can be enabled as needed)
# log "Stage 5: Operations"
# ansible-playbook cloudstation.hashistack.40_sre_tooling
# ansible-playbook cloudstation.hashistack.observability

log "CloudStation bootstrap completed successfully!"
log "Services will be available at:"
log "  - Vault: https://vault.$WORKSPACE.$DOMAIN:8200"
log "  - Consul: https://consul.$WORKSPACE.$DOMAIN:8501"
log "  - Nomad: https://nomad.$WORKSPACE.$DOMAIN:4646"
log "  - Grafana: https://grafana.$WORKSPACE.$DOMAIN"

# Create status endpoint
sudo mkdir -p /var/www/html
sudo tee /var/www/html/status.json > /dev/null << EOF
{
  "status": "deployed",
  "workspace": "$WORKSPACE",
  "domain": "$DOMAIN",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "services": {
    "vault": "https://vault.$WORKSPACE.$DOMAIN",
    "consul": "https://consul.$WORKSPACE.$DOMAIN",
    "nomad": "https://nomad.$WORKSPACE.$DOMAIN",
    "grafana": "https://grafana.$WORKSPACE.$DOMAIN"
  }
}
EOF

log "Bootstrap process completed. Check /var/log/cloudstation-deploy.log for deployment progress."

# SECURITY: Clean up credentials after deployment
log "Cleaning up temporary Git credentials..."
rm -f "$HOME/.git-credentials"
git config --global --unset credential.helper
log "Git credentials cleaned up successfully"
