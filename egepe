
#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================================
# MICROSOFT FABRIC F16 - ALL REGION REAL DEPLOYMENT
# ==========================================================

SKU_NAME="F16"
SKU_TIER="Fabric"

RESOURCE_GROUP="rg-fabric-capacities"
RESOURCE_GROUP_LOCATION="eastus"

CAPACITY_SUFFIX="onez"
LOG_DIR="./fabric-deployment-logs"

ADMIN_UPN="${ADMIN_UPN:-}"
SUBSCRIPTION_ID="${SUBSCRIPTION_ID:-}"

MAX_RETRIES=1
RETRY_DELAY=30

CONFIRM_ALL_42="${CONFIRM_ALL_42:-}"
REQUIRED_CONFIRMATION="DEPLOY-F16-TO-ALL-42"

mkdir -p "$LOG_DIR"

SUCCESS=0
EXISTING=0
FAILED=0

SUMMARY_FILE="$LOG_DIR/deployment-summary.tsv"

echo "timestamp	status	region	capacity	details" > "$SUMMARY_FILE"

log() {
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S')] $*"
}

record() {
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$(date -u '+%Y-%m-%d %H:%M:%S')" \
        "$1" "$2" "$3" "$4" >> "$SUMMARY_FILE"
}

# ==========================================================
# 1. REGION INVENTORY
# ==========================================================

REGIONS=(
    # AMERICAS
    brazilsouth
    canadacentral
    canadaeast
    mexicocentral
    centralus
    eastus
    eastus2
    northcentralus
    southcentralus
    westus
    westus2
    westus3

    # EUROPE
    northeurope
    westeurope
    francecentral
    germanywestcentral
    italynorth
    norwayeast
    polandcentral
    spaincentral
    swedencentral
    switzerlandnorth
    switzerlandwest
    uksouth
    ukwest

    # MIDDLE EAST AND AFRICA
    uaenorth
    southafricanorth

    # ASIA PACIFIC
    eastasia
    southeastasia
    australiaeast
    australiasoutheast
    centralindia
    southindia
    indonesiacentral
    israelcentral
    japaneast
    japanwest
    koreacentral
    malaysiawest
    newzealandnorth
    taiwannorth
    taiwannorthwest
)

# ==========================================================
# 2. AZURE LOGIN
# ==========================================================

if ! az account show >/dev/null 2>&1; then
    log "[ERROR] Azure login required."
    exit 1
fi

if [[ -n "$SUBSCRIPTION_ID" ]]; then
    az account set --subscription "$SUBSCRIPTION_ID"
fi

SUB_ID=$(az account show --query id -o tsv)
SUB_NAME=$(az account show --query name -o tsv)

log "Subscription: $SUB_NAME"
log "Subscription ID: $SUB_ID"

if [[ -z "$ADMIN_UPN" ]]; then
    ADMIN_UPN=$(az ad signed-in-user show \
        --query userPrincipalName -o tsv 2>/dev/null || true)
fi

if [[ -z "$ADMIN_UPN" || "$ADMIN_UPN" == "None" ]]; then
    log "[ERROR] Set ADMIN_UPN explicitly."
    exit 1
fi

# ==========================================================
# 3. DEPLOYMENT SAFETY
# ==========================================================

if [[ "$CONFIRM_ALL_42" != "$REQUIRED_CONFIRMATION" ]]; then
    echo
    echo "[STOP] REAL DEPLOYMENT NOT AUTHORIZED."
    echo
    echo "This script can create 42 paid F16 capacities."
    echo
    echo "To authorize:"
    echo "CONFIRM_ALL_42=$REQUIRED_CONFIRMATION ./deploy-fabric-f16-all-regions.sh"
    exit 2
fi

# ==========================================================
# 4. VERIFY FABRIC CLI
# ==========================================================

if ! az fabric capacity create -h >/dev/null 2>&1; then
    log "[INFO] Installing Fabric CLI extension..."
    az extension add --name microsoft-fabric --upgrade
fi

az fabric capacity create -h >/dev/null 2>&1 || {
    log "[ERROR] Fabric CLI unavailable."
    exit 1
}

# ==========================================================
# 5. REGISTER RESOURCE PROVIDER
# ==========================================================

log "[INFO] Registering Microsoft.Fabric..."

az provider register \
    --namespace Microsoft.Fabric \
    --wait

# ==========================================================
# 6. CREATE RESOURCE GROUP
# ==========================================================

if ! az group show \
    --name "$RESOURCE_GROUP" >/dev/null 2>&1; then

    log "[CREATE] Resource group: $RESOURCE_GROUP"

    az group create \
        --name "$RESOURCE_GROUP" \
        --location "$RESOURCE_GROUP_LOCATION" \
        --output none
else
    log "[SKIP] Resource group already exists."
fi

# ==========================================================
# 7. CAPACITY DEPLOYMENT FUNCTION
# ==========================================================

deploy_capacity() {

    local REGION="$1"
    local CAPACITY="${REGION}${CAPACITY_SUFFIX}"
    local LOG_FILE="$LOG_DIR/${CAPACITY}.log"

    log "=========================================="
    log "[REGION] $REGION"
    log "[NAME] $CAPACITY"
    log "=========================================="

    # Existing capacity check
    if az fabric capacity show \
        --resource-group "$RESOURCE_GROUP" \
        --capacity-name "$CAPACITY" \
        --output json > "$LOG_FILE" 2>&1; then

        log "[EXISTS] $CAPACITY"
        EXISTING=$((EXISTING + 1))

        record "EXISTS" "$REGION" "$CAPACITY" "Already exists"
        return 0
    fi

    local ATTEMPT=0
    local CREATED=0

    while (( ATTEMPT <= MAX_RETRIES )); do

        ATTEMPT=$((ATTEMPT + 1))

        log "[CREATE] $CAPACITY attempt $ATTEMPT"

        if az fabric capacity create \
            --capacity-name "$CAPACITY" \
            --resource-group "$RESOURCE_GROUP" \
            --location "$REGION" \
            --sku "{name:${SKU_NAME},tier:${SKU_TIER}}" \
            --administration "{members:[$ADMIN_UPN]}" \
            --output json > "$LOG_FILE" 2>&1; then

            CREATED=1
            break
        fi

        log "[ERROR] Creation failed: $CAPACITY"

        if (( ATTEMPT <= MAX_RETRIES )); then
            sleep "$RETRY_DELAY"
        fi
    done

    if (( CREATED == 1 )); then

        # Verify deployment
        if az fabric capacity show \
            --resource-group "$RESOURCE_GROUP" \
            --capacity-name "$CAPACITY" \
            --output json > "$LOG_FILE" 2>&1; then

            STATE=$(az fabric capacity show \
                --resource-group "$RESOURCE_GROUP" \
                --capacity-name "$CAPACITY" \
                --query provisioningState -o tsv 2>/dev/null || true)

            log "[SUCCESS] $CAPACITY"
            log "[STATE] ${STATE:-unknown}"

            SUCCESS=$((SUCCESS + 1))

            record "CREATE_RETURNED" "$REGION" "$CAPACITY" \
                "Verified; provisioningState=${STATE:-unknown}"

        else
            log "[VERIFY ERROR] $CAPACITY"

            FAILED=$((FAILED + 1))

            record "VERIFY_FAILED" "$REGION" "$CAPACITY" \
                "Could not verify capacity"
        fi

    else

        log "[FAILED] $CAPACITY"
        cat "$LOG_FILE"

        FAILED=$((FAILED + 1))

        record "FAILED" "$REGION" "$CAPACITY" \
            "Check individual log"
    fi
}

# ==========================================================
# 8. DEPLOY ALL REGIONS
# ==========================================================

log "Starting deployment of ${#REGIONS[@]} regions."

for REGION in "${REGIONS[@]}"; do
    deploy_capacity "$REGION"
done

# ==========================================================
# 9. FINAL REPORT
# ==========================================================

echo
echo "=================================================="
echo "MICROSOFT FABRIC F16 DEPLOYMENT SUMMARY"
echo "=================================================="

echo "Subscription : $SUB_NAME"
echo "Resource Group: $RESOURCE_GROUP"
echo "SKU           : $SKU_NAME"
echo "Total Regions : ${#REGIONS[@]}"
echo "Created       : $SUCCESS"
echo "Existing      : $EXISTING"
echo "Failed        : $FAILED"
echo "Logs          : $LOG_DIR"
echo "Summary       : $SUMMARY_FILE"

echo "=================================================="

if (( FAILED > 0 )); then
    log "[WARNING] Some regional deployments failed."
    exit 1
fi

log "[DONE] Deployment process finished."
