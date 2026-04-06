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

# Remove all radarr resources from the cluster
teardown:
    kubectl delete -f k8s/ --context "kind-{{cluster}}" --ignore-not-found
    echo "✓ radarr removed from cluster."
