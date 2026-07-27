# radarr — local dev recipes
# Usage: just <recipe>
# Run from ~/development/radarr/

cluster       := env("CLUSTER", "kind")
registry_port := env("REGISTRY_PORT", "5001")
namespace     := "radarr"

# Show available recipes
default:
    @just --list

# Build, push to local registry, and apply manifests
deploy:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! docker ps --filter "name=kind-registry" --format "{{{{.Names}}" | grep -q "kind-registry"; then
        echo "✗ Local registry is not running. Run 'just start' from the kubernetes directory." >&2; exit 1
    fi
    echo "=> Building radarr image..."
    docker build -t localhost:{{registry_port}}/radarr:dev .
    echo "=> Pushing to local registry..."
    docker push localhost:{{registry_port}}/radarr:dev
    echo "=> Applying manifests..."
    kubectl apply -f k8s/ --context "kind-{{cluster}}"
    echo "✓ radarr deployed."

# Restart the radarr pod
restart:
    kubectl rollout restart deployment/radarr \
        -n "{{namespace}}" --context "kind-{{cluster}}"
    kubectl rollout status deployment/radarr \
        -n "{{namespace}}" --context "kind-{{cluster}}"
    echo "✓ radarr restarted."

# Stream logs
logs:
    kubectl logs -n "{{namespace}}" --context "kind-{{cluster}}" \
        --all-containers --prefix --follow \
        -l app=radarr

# Port-forward to the Radarr WebUI (runs in background)
forward:
    #!/usr/bin/env bash
    set -euo pipefail
    POD=$(kubectl get pod -n "{{namespace}}" --context "kind-{{cluster}}" \
        -l app=radarr -o jsonpath='{.items[0].metadata.name}')
    if [ -z "$POD" ]; then
        echo "✗ No running radarr pod found." >&2; exit 1
    fi
    kubectl port-forward -n "{{namespace}}" --context "kind-{{cluster}}" \
        "pod/$POD" 7878:7878 >/tmp/radarr-forward.log 2>&1 &
    echo $! > /tmp/radarr-forward.pid
    echo "✓ Port-forward running in background (PID $(cat /tmp/radarr-forward.pid))"
    echo "  Open:  http://localhost:7878"
    echo "  Stop:  just forward-stop"
    echo "  Logs:  tail /tmp/radarr-forward.log"

# Stop the background port-forward
forward-stop:
    #!/usr/bin/env bash
    if [ ! -f /tmp/radarr-forward.pid ]; then
        echo "No port-forward PID file found — nothing to stop." >&2; exit 1
    fi
    kill "$(cat /tmp/radarr-forward.pid)" 2>/dev/null \
        && echo "✓ Port-forward stopped." \
        || echo "Process already stopped."
    rm /tmp/radarr-forward.pid

# Create/update a "Standard (Filtered)" quality profile (SD-1080p, no CAM/TS/screener,
# no Remux/2160p) and raise every torrent indexer's minimum-seeder gate to 3.
# Safe to re-run — updates in place by name rather than creating duplicates.
# Does NOT reassign existing movies.
configure-profile:
    #!/usr/bin/env bash
    set -euo pipefail
    POD=$(kubectl get pod -n "{{namespace}}" --context "kind-{{cluster}}" \
        -l app=radarr -o jsonpath='{.items[0].metadata.name}')
    if [ -z "$POD" ]; then
        echo "✗ No running radarr pod found." >&2; exit 1
    fi
    API_KEY=$(grep -oP '(?<=<ApiKey>)[^<]+' configs/config.xml || true)
    if [ -z "$API_KEY" ]; then
        echo "✗ Could not read API key from configs/config.xml" >&2; exit 1
    fi

    api_get() {
        kubectl exec -n "{{namespace}}" --context "kind-{{cluster}}" "$POD" -- \
            curl -s -H "X-Api-Key: $API_KEY" "http://localhost:7878$1"
    }
    api_send() {
        # $1 = method, $2 = path, stdin = body
        kubectl exec -i -n "{{namespace}}" --context "kind-{{cluster}}" "$POD" -- \
            curl -s -X "$1" -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
            "http://localhost:7878$2" -d @-
    }

    CF_NAME="Reject CAM/TS/Screener"
    echo "=> Building custom format '$CF_NAME'..."
    CF_BODY=$(jq -n --arg name "$CF_NAME" '{
      name: $name,
      includeCustomFormatWhenRenaming: false,
      specifications: [{
        name: "CAM/TS/Screener regex",
        implementation: "ReleaseTitleSpecification",
        implementationName: "Release Title",
        negate: false,
        required: false,
        fields: [{ name: "value", value: "(?i)\\b(cam|hdcam|ts|telesync|telecine|r5|scr|screener|dvdscr)\\b" }]
      }]
    }')
    EXISTING_CF_ID=$(api_get "/api/v3/customformat" | jq --arg name "$CF_NAME" '.[] | select(.name == $name) | .id')
    if [ -n "$EXISTING_CF_ID" ]; then
        CF_BODY=$(echo "$CF_BODY" | jq --argjson id "$EXISTING_CF_ID" '.id = $id')
        echo "$CF_BODY" | api_send PUT "/api/v3/customformat/$EXISTING_CF_ID" >/dev/null
        CF_ID="$EXISTING_CF_ID"
        echo "✓ Custom format '$CF_NAME' updated (id $CF_ID)."
    else
        CF_ID=$(echo "$CF_BODY" | api_send POST "/api/v3/customformat" | jq '.id')
        echo "✓ Custom format '$CF_NAME' created (id $CF_ID)."
    fi

    PROFILE_NAME="Standard (Filtered)"
    # Allowed quality ids: SD through 1080p (WEB/Bluray/HDTV/DVD). Excludes Unknown,
    # WORKPRINT/CAM/TELESYNC/TELECINE/REGIONAL/DVDSCR, Remux, Raw-HD, BR-DISK, and 2160p.
    ALLOWED_IDS='[1,2,3,4,5,6,7,8,9,12,14,15,20,21,23]'
    CUTOFF_ID=7  # Bluray-1080p — stop upgrading once this quality is hit

    echo "=> Building quality profile '$PROFILE_NAME'..."
    SCHEMA=$(api_get "/api/v3/qualityprofile/schema")
    BODY=$(echo "$SCHEMA" | jq --arg name "$PROFILE_NAME" --argjson cutoff "$CUTOFF_ID" \
        --argjson allowed "$ALLOWED_IDS" --argjson cfId "$CF_ID" --arg cfName "$CF_NAME" '
      def setAllowed:
        if has("quality") then
          .allowed = ((.quality.id) as $qid | ($allowed | index($qid)) != null)
        else
          .items = (.items | map(setAllowed))
          | .allowed = (.items | map(.allowed) | any)
        end;
      .name = $name
      | .upgradeAllowed = true
      | .cutoff = $cutoff
      | .items = (.items | map(setAllowed))
      | .formatItems = [{ format: $cfId, name: $cfName, score: -10000 }]
      | .minFormatScore = 0
    ')

    EXISTING_ID=$(api_get "/api/v3/qualityprofile" | jq --arg name "$PROFILE_NAME" '.[] | select(.name == $name) | .id')
    if [ -n "$EXISTING_ID" ]; then
        echo "=> Updating existing profile (id $EXISTING_ID)..."
        BODY=$(echo "$BODY" | jq --argjson id "$EXISTING_ID" '.id = $id')
        echo "$BODY" | api_send PUT "/api/v3/qualityprofile/$EXISTING_ID" >/dev/null
        echo "✓ Profile '$PROFILE_NAME' updated (id $EXISTING_ID)."
    else
        NEW_ID=$(echo "$BODY" | api_send POST "/api/v3/qualityprofile" | jq '.id')
        echo "✓ Profile '$PROFILE_NAME' created (id $NEW_ID)."
    fi

    echo "=> Raising minimum seeders to 3 on all torrent indexers..."
    api_get "/api/v3/indexer" | jq -c '.[] | select(.protocol == "torrent") | .id' | while read -r IDX_ID; do
        INDEXER=$(api_get "/api/v3/indexer/$IDX_ID")
        NAME=$(echo "$INDEXER" | jq -r '.name')
        UPDATED=$(echo "$INDEXER" | jq '
          .fields = (.fields | map(if .name == "minimumSeeders" then .value = 3 else . end))
        ')
        echo "$UPDATED" | api_send PUT "/api/v3/indexer/$IDX_ID" >/dev/null
        echo "  ✓ $NAME -> minimumSeeders=3"
    done
    echo "✓ Done. Existing movies were left on their current quality profiles —"
    echo "  assign '$PROFILE_NAME' manually to new movies going forward."

# Remove all radarr resources from the cluster
teardown:
    kubectl delete -f k8s/ --context "kind-{{cluster}}" --ignore-not-found
    echo "✓ radarr removed from cluster."
