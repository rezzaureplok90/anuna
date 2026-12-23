#!/usr/bin/env bash
# Microsoft Fabric multi-workspace deployer
# One existing source notebook per workspace; skips a workspace if its pipeline is active.
# Requirements: bash 4+, Azure CLI, jq, coreutils.

set -Eeuo pipefail

API="https://api.fabric.microsoft.com/v1"
RESOURCE="https://api.fabric.microsoft.com"

# Workspace discovery
NAME_PREFIX="mikylearning-"
WORKSPACE_IDS=""                 # Optional explicit comma-separated IDs
EXPECTED_NAME_PATTERN=""         # Optional additional name check

# Fabric objects
POOL_NAME="SmallAutoPool"
PIPELINE_NAME="MLOP_MIKY"
NOTEBOOK_NAME="wws"              # Existing notebook in each target workspace

# Spark pool configuration (retained from the original script)
NODE_SIZE="Small"
NODE_FAMILY="MemoryOptimized"
MIN_NODES=1
MAX_NODES=24
MIN_EXECUTORS=1
MAX_EXECUTORS=23

# Notebook activity policy (retained from the original script)
ACTIVITY_TIMEOUT="6.12:00:00"
RETRY_COUNT=1500
RETRY_INTERVAL=30

# Run monitoring
MONITOR_ATTEMPTS=1500
MONITOR_INTERVAL=30

# Schedule
SCHEDULE_INTERVAL=2
TIME_ZONE="GMT Standard Time"

SKIP_SCHEDULE=false
SKIP_TRIGGER=false
DRY_RUN=false

usage() {
    cat <<'USAGE'
Usage:
  ./fabric_multiregion_deployer.sh [options]

Options:
  -w, --workspace-ids "ID1,ID2"  Use explicit workspace IDs instead of discovery
      --name-prefix PREFIX       Discover workspaces by display-name prefix
      --notebook-name NAME       Existing notebook to run (default: wws)
  -p, --pool-name NAME           Spark pool name (default: SmallAutoPool)
  -l, --pipeline-name NAME       Pipeline name (default: MLOP_MIKY)
      --skip-schedule            Do not create a schedule
      --skip-trigger             Do not trigger the pipeline
      --dry-run                  Discover and validate only; make no changes
  -h, --help                     Show this help

Behavior:
  * Discovers all workspaces beginning with "mikylearning-".
  * Uses exactly ONE existing notebook in each workspace; never creates notebooks.
  * If the target pipeline has a NotStarted/InProgress run, skips that workspace
    before changing its Spark pool, pipeline definition, schedule, or run state.
  * Builds a pipeline with one TridentNotebook activity.
  * Preserves the configured activity timeout, retry count, and retry interval.
USAGE
}

while (($#)); do
    case "$1" in
        -w|--workspace-ids)
            (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
            WORKSPACE_IDS="$2"; shift 2 ;;
        --name-prefix)
            (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
            NAME_PREFIX="$2"; shift 2 ;;
        --notebook-name)
            (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
            NOTEBOOK_NAME="$2"; shift 2 ;;
        -p|--pool-name)
            (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
            POOL_NAME="$2"; shift 2 ;;
        -l|--pipeline-name)
            (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
            PIPELINE_NAME="$2"; shift 2 ;;
        --skip-schedule) SKIP_SCHEDULE=true; shift ;;
        --skip-trigger) SKIP_TRIGGER=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

for cmd in az jq base64 date; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: Required command not found: $cmd" >&2
        exit 1
    }
done

api_get() {
    az rest --only-show-errors --method get \
        --url "$1" --resource "$RESOURCE" --output json
}

api_post() {
    az rest --only-show-errors --method post \
        --url "$1" --resource "$RESOURCE" \
        --headers "Content-Type=application/json" \
        --body "$2" --output json
}

api_patch() {
    az rest --only-show-errors --method patch \
        --url "$1" --resource "$RESOURCE" \
        --headers "Content-Type=application/json" \
        --body "$2" --output json
}

# Follow Fabric continuationUri links so workspace discovery is not limited
# to the first page.
list_workspaces() {
    local url="$API/workspaces" page result='[]' next
    while [[ -n "$url" ]]; do
        page="$(api_get "$url")"
        result="$(jq -cn --argjson old "$result" --argjson page "$page" \
            '$old + ($page.value // [])')"
        next="$(jq -r '.continuationUri // empty' <<<"$page")"
        url="$next"
    done
    printf '%s\n' "$result"
}

list_pipeline_jobs() {
    local workspace_id="$1" pipeline_id="$2"
    local url="$API/workspaces/$workspace_id/items/$pipeline_id/jobs/instances"
    local page result='[]' next
    while [[ -n "$url" ]]; do
        page="$(api_get "$url")"
        result="$(jq -cn --argjson old "$result" --argjson page "$page" \
            '$old + ($page.value // [])')"
        next="$(jq -r '.continuationUri // empty' <<<"$page")"
        url="$next"
    done
    printf '%s\n' "$result"
}

wait_for_item() {
    local workspace_id="$1" item_type="$2" item_name="$3"
    local response item_id attempt
    for ((attempt=1; attempt<=60; attempt++)); do
        response="$(api_get "$API/workspaces/$workspace_id/items?type=$item_type")"
        item_id="$(jq -r --arg name "$item_name" \
            '[.value[]? | select(.displayName == $name)][0].id // empty' \
            <<<"$response")"
        if [[ -n "$item_id" ]]; then
            printf '%s\n' "$item_id"
            return 0
        fi
        sleep 5
    done
    echo "ERROR: Timed out waiting for $item_type '$item_name'." >&2
    return 1
}

pipeline_has_active_run() {
    local workspace_id="$1" pipeline_id="$2" jobs
    jobs="$(list_pipeline_jobs "$workspace_id" "$pipeline_id")"
    jq -e '
        any(.[]?;
            ((.status // "") == "NotStarted") or
            ((.status // "") == "InProgress") or
            ((.status // "") == "Queued") or
            ((.status // "") == "Running")
        )
    ' >/dev/null <<<"$jobs"
}

get_targets() {
    if [[ -n "$WORKSPACE_IDS" ]]; then
        IFS=',' read -r -a TARGET_IDS <<<"$WORKSPACE_IDS"
        return
    fi

    local workspaces
    workspaces="$(list_workspaces)"
    mapfile -t TARGET_IDS < <(
        jq -r --arg prefix "$NAME_PREFIX" '
            .[] | select((.displayName // "") | startswith($prefix)) | .id
        ' <<<"$workspaces"
    )
}

# Preflight all targets before making any changes.
declare -a TARGET_IDS=()
declare -a VALID_IDS=()
declare -a VALID_NAMES=()

get_targets
((${#TARGET_IDS[@]} > 0)) || {
    echo "ERROR: No workspaces found." >&2
    exit 1
}

echo "PRE-FLIGHT: validating ${#TARGET_IDS[@]} workspace(s)"
for raw_id in "${TARGET_IDS[@]}"; do
    workspace_id="$(xargs <<<"$raw_id")"
    [[ -n "$workspace_id" ]] || continue

    workspace_json="$(api_get "$API/workspaces/$workspace_id")"
    workspace_name="$(jq -r '.displayName // empty' <<<"$workspace_json")"

    [[ -n "$workspace_name" ]] || {
        echo "ERROR: Workspace not found: $workspace_id" >&2
        exit 1
    }

    if [[ -n "$EXPECTED_NAME_PATTERN" && "$workspace_name" != *"$EXPECTED_NAME_PATTERN"* ]]; then
        echo "ERROR: Workspace name mismatch: $workspace_name" >&2
        exit 1
    fi

    VALID_IDS+=("$workspace_id")
    VALID_NAMES+=("$workspace_name")
    printf '  OK  %s (%s)\n' "$workspace_name" "$workspace_id"
done

((${#VALID_IDS[@]} > 0)) || {
    echo "ERROR: No valid workspaces." >&2
    exit 1
}

if [[ "$DRY_RUN" == true ]]; then
    echo "DRY RUN complete. No resources changed."
    exit 0
fi

deploy_workspace() {
    local workspace_id="$1"
    local workspace_name="$2"
    local items_json pipeline_id notebook_items notebook_id
    local jobs_json pools_json pool_id pool_body
    local activities_json pipeline_content pipeline_b64 definition_json
    local create_body update_body start_time end_time schedule_body
    local run_response run_id run_status attempt

    printf '\n============================================================\n'
    printf 'WORKSPACE: %s\n' "$workspace_name"
    printf '============================================================\n'

    # Check for an existing pipeline and active run FIRST. If active, leave the
    # workspace completely untouched.
    items_json="$(api_get "$API/workspaces/$workspace_id/items?type=DataPipeline")"
    pipeline_id="$(jq -r --arg name "$PIPELINE_NAME" \
        '[.value[]? | select(.displayName == $name)][0].id // empty' \
        <<<"$items_json")"

    if [[ -n "$pipeline_id" ]] && pipeline_has_active_run "$workspace_id" "$pipeline_id"; then
        echo "SKIP: $PIPELINE_NAME already has an active run in this workspace."
        return 0
    fi

    # Resolve the existing source notebook. Do not create a substitute notebook.
    notebook_items="$(api_get "$API/workspaces/$workspace_id/items?type=Notebook")"
    notebook_id="$(jq -r --arg name "$NOTEBOOK_NAME" \
        '[.value[]? | select(.displayName == $name)][0].id // empty' \
        <<<"$notebook_items")"

    if [[ -z "$notebook_id" ]]; then
        echo "ERROR: Existing notebook '$NOTEBOOK_NAME' not found; workspace skipped." >&2
        return 1
    fi
    printf 'Source notebook: %s (%s)\n' "$NOTEBOOK_NAME" "$notebook_id"

    echo "[1/5] Configuring Spark pool"
    pools_json="$(api_get "$API/workspaces/$workspace_id/spark/pools")"
    pool_id="$(jq -r --arg name "$POOL_NAME" \
        '[.value[]? | select(.name == $name)][0].id // empty' <<<"$pools_json")"

    if [[ -z "$pool_id" ]]; then
        pool_body="$(jq -cn \
            --arg name "$POOL_NAME" \
            --arg family "$NODE_FAMILY" \
            --arg size "$NODE_SIZE" \
            --argjson minNodes "$MIN_NODES" \
            --argjson maxNodes "$MAX_NODES" \
            --argjson minExecutors "$MIN_EXECUTORS" \
            --argjson maxExecutors "$MAX_EXECUTORS" \
            '{
                name:$name,
                nodeFamily:$family,
                nodeSize:$size,
                autoScale:{
                    enabled:true,
                    minNodeCount:$minNodes,
                    maxNodeCount:$maxNodes
                },
                dynamicExecutorAllocation:{
                    enabled:true,
                    minExecutors:$minExecutors,
                    maxExecutors:$maxExecutors
                }
            }')"
        api_post "$API/workspaces/$workspace_id/spark/pools" "$pool_body" >/dev/null
        pools_json="$(api_get "$API/workspaces/$workspace_id/spark/pools")"
        pool_id="$(jq -r --arg name "$POOL_NAME" \
            '[.value[]? | select(.name == $name)][0].id // empty' <<<"$pools_json")"
    fi

    [[ -n "$pool_id" ]] || {
        echo "ERROR: Could not resolve Spark pool '$POOL_NAME'." >&2
        return 1
    }

    api_patch "$API/workspaces/$workspace_id/spark/settings" \
        "$(jq -cn --arg id "$pool_id" '{pool:{defaultPool:{id:$id}}}')" >/dev/null

    echo "[2/5] Building pipeline with ONE notebook activity"
    activities_json="$(jq -cn \
        --arg notebookId "$notebook_id" \
        --arg workspaceId "$workspace_id" \
        --arg timeout "$ACTIVITY_TIMEOUT" \
        --argjson retry "$RETRY_COUNT" \
        --argjson retryInterval "$RETRY_INTERVAL" \
        '[
            {
                name:"Run_Source_Notebook",
                type:"TridentNotebook",
                dependsOn:[],
                policy:{
                    timeout:$timeout,
                    retry:$retry,
                    retryIntervalInSeconds:$retryInterval,
                    secureOutput:false,
                    secureInput:false
                },
                typeProperties:{
                    notebookId:$notebookId,
                    workspaceId:$workspaceId
                }
            }
        ]')"

    # Fail locally if the notebook identity or retry policy is missing.
    jq -e \
        --arg notebookId "$notebook_id" \
        --arg workspaceId "$workspace_id" \
        --arg timeout "$ACTIVITY_TIMEOUT" \
        --argjson retry "$RETRY_COUNT" \
        --argjson interval "$RETRY_INTERVAL" \
        'length == 1 and
         .[0].type == "TridentNotebook" and
         .[0].typeProperties.notebookId == $notebookId and
         .[0].typeProperties.workspaceId == $workspaceId and
         .[0].policy.timeout == $timeout and
         .[0].policy.retry == $retry and
         .[0].policy.retryIntervalInSeconds == $interval' \
        >/dev/null <<<"$activities_json" || {
            echo "ERROR: Generated notebook activity failed validation." >&2
            return 1
        }

    pipeline_content="$(jq -cn --argjson activities "$activities_json" \
        '{properties:{description:"Fabric pipeline running one existing source notebook",activities:$activities}}')"
    pipeline_b64="$(printf '%s' "$pipeline_content" | base64 -w 0)"
    definition_json="$(jq -cn --arg payload "$pipeline_b64" \
        '{parts:[{path:"pipeline-content.json",payload:$payload,payloadType:"InlineBase64"}]}')"

    if [[ -z "$pipeline_id" ]]; then
        create_body="$(jq -cn \
            --arg name "$PIPELINE_NAME" \
            --argjson definition "$definition_json" \
            '{displayName:$name,type:"DataPipeline",definition:$definition}')"
        api_post "$API/workspaces/$workspace_id/items" "$create_body" >/dev/null
        pipeline_id="$(wait_for_item "$workspace_id" "DataPipeline" "$PIPELINE_NAME")"
    else
        update_body="$(jq -cn --argjson definition "$definition_json" \
            '{definition:$definition}')"
        api_post "$API/workspaces/$workspace_id/items/$pipeline_id/updateDefinition" \
            "$update_body" >/dev/null
    fi

    printf 'Pipeline ready: %s (%s)\n' "$PIPELINE_NAME" "$pipeline_id"

    if [[ "$SKIP_SCHEDULE" == true ]]; then
        echo "[3/5] Schedule skipped"
    else
        echo "[3/5] Creating pipeline schedule"
        start_time="$(date -u -d '+2 minutes' '+%Y-%m-%dT%H:%M:%S')"
        end_time="2099-12-31T23:59:00"
        schedule_body="$(jq -cn \
            --arg start "$start_time" \
            --arg end "$end_time" \
            --arg timezone "$TIME_ZONE" \
            --argjson interval "$SCHEDULE_INTERVAL" \
            '{
                enabled:true,
                configuration:{
                    type:"Cron",
                    interval:$interval,
                    startDateTime:$start,
                    endDateTime:$end,
                    localTimeZoneId:$timezone
                }
            }')"
        # Schedule creation can return a conflict if one already exists.
        if ! api_post "$API/workspaces/$workspace_id/items/$pipeline_id/jobs/DefaultJob/schedules" \
            "$schedule_body" >/dev/null; then
            echo "WARNING: Schedule creation failed or a schedule already exists." >&2
        fi
    fi

    if [[ "$SKIP_TRIGGER" == true ]]; then
        echo "[4/5] Trigger skipped"
        return 0
    fi

    # Recheck immediately before trigger to reduce (but cannot eliminate) a
    # race with another client starting the pipeline.
    if pipeline_has_active_run "$workspace_id" "$pipeline_id"; then
        echo "SKIP: Pipeline became active before this script could trigger it."
        return 0
    fi

    echo "[4/5] Triggering pipeline"
    run_response="$(api_post \
        "$API/workspaces/$workspace_id/items/$pipeline_id/jobs/instances?jobType=Pipeline" \
        '{}')"
    run_id="$(jq -r '.id // empty' <<<"$run_response")"

    if [[ -z "$run_id" ]]; then
        echo "WARNING: Trigger request returned no run ID. Response:" >&2
        jq . <<<"$run_response" >&2 || true
        return 1
    fi

    printf 'Run ID: %s\n' "$run_id"
    echo "[5/5] Monitoring pipeline"

    run_status=""
    for ((attempt=1; attempt<=MONITOR_ATTEMPTS; attempt++)); do
        run_response="$(api_get \
            "$API/workspaces/$workspace_id/items/$pipeline_id/jobs/instances/$run_id")"
        run_status="$(jq -r '.status // empty' <<<"$run_response")"

        case "$run_status" in
            Completed|Succeeded)
                echo "SUCCESS: Pipeline completed."
                return 0
                ;;
            Failed|Cancelled|Deduped)
                echo "FAILED: Pipeline status is $run_status" >&2
                jq . <<<"$run_response" >&2 || true
                return 1
                ;;
            *)
                printf '  Attempt %d/%d: %s\n' "$attempt" "$MONITOR_ATTEMPTS" "${run_status:-Unknown}"
                sleep "$MONITOR_INTERVAL"
                ;;
        esac
    done

    echo "WARNING: Monitoring limit reached; pipeline may still be running." >&2
    return 0
}

failures=0
for index in "${!VALID_IDS[@]}"; do
    if ! deploy_workspace "${VALID_IDS[$index]}" "${VALID_NAMES[$index]}"; then
        failures=$((failures + 1))
        echo "ERROR: Deployment failed for ${VALID_NAMES[$index]}." >&2
    fi
done

printf '\nCompleted. Targets: %d | Failed workspaces: %d\n' \
    "${#VALID_IDS[@]}" "$failures"

((failures == 0))
