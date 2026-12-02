#!/usr/bin/env bash

# Upgrade Talos on all nodes to the installer image defined in
# patches/{controlplane,worker}/disk.yaml (kept in sync by 3-get-image.sh).
#
# Usage:
#   ./4-upgrade.sh [--dry-run]
#
# Env vars (source .talos/.envrc):
#   CONTROL_PLANE_IPS        required, comma-separated
#   CONTROL_PLANE_HOSTNAMES  optional, comma-separated (display only, zipped with IPs)
#   WORKER_IPS               optional, comma-separated; empty for CP-only cluster
#   WORKER_HOSTNAMES         optional, comma-separated (display only)
#
# Nodes are upgraded one at a time: control plane nodes first, then workers.
# After every node the script waits for the node to report the target version
# and for the cluster (incl. etcd quorum) to be healthy before moving on, so a
# 3-node etcd never loses more than one member. Nodes already on the target
# version are skipped, so the script can safely be re-run after a failure.
#
# Runs with --drain=false: this cluster doesn't have enough nodes for
# workloads to be evicted elsewhere, so draining just hangs/fails. Expect
# pods on the node being upgraded to restart rather than migrate.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TALOS_DIR="$(dirname "$SCRIPT_DIR")"

HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-10m}"

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=true
    echo -e "${YELLOW}DRY RUN MODE - No changes will be applied${NC}\n"
fi

# ---------------------------------------------------------------------------
# Env vars
# ---------------------------------------------------------------------------
if [[ -z "${CONTROL_PLANE_IPS:-}" ]]; then
    echo -e "${RED}Error: CONTROL_PLANE_IPS is not set (source .talos/.envrc)${NC}" >&2
    exit 1
fi

IFS=',' read -ra CP_IP_ARRAY <<< "$CONTROL_PLANE_IPS"
IFS=',' read -ra CP_HOSTNAME_ARRAY <<< "${CONTROL_PLANE_HOSTNAMES:-}"

WORKER_IP_ARRAY=()
WORKER_HOSTNAME_ARRAY=()
if [[ -n "${WORKER_IPS:-}" ]]; then
    IFS=',' read -ra WORKER_IP_ARRAY <<< "$WORKER_IPS"
    IFS=',' read -ra WORKER_HOSTNAME_ARRAY <<< "${WORKER_HOSTNAMES:-}"
fi

TALOSCONFIG="$TALOS_DIR/talosconfig"
if [[ ! -f "$TALOSCONFIG" ]]; then
    echo -e "${RED}Error: talosconfig not found at $TALOSCONFIG${NC}" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Resolve images from disk patches
# ---------------------------------------------------------------------------
read_image() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        echo -e "${RED}Error: $file not found${NC}" >&2
        exit 1
    fi
    local image
    image="$(grep -oE 'image: \S+' "$file" | sed 's/image: //' | head -n1)"
    if [[ -z "$image" ]]; then
        echo -e "${RED}Error: could not read installer image from $file${NC}" >&2
        exit 1
    fi
    echo "$image"
}

CP_IMAGE="$(read_image "$TALOS_DIR/patches/controlplane/disk.yaml")"
WORKER_IMAGE=""
if [[ ${#WORKER_IP_ARRAY[@]} -gt 0 ]]; then
    WORKER_IMAGE="$(read_image "$TALOS_DIR/patches/worker/disk.yaml")"
fi

# Target Talos version = image tag (e.g. v1.14.7)
TARGET_VERSION="${CP_IMAGE##*:}"

# Sanity check against version.txt so we don't upgrade to a stale image
# (e.g. version.txt bumped but 3-get-image.sh not re-run).
VERSION_FILE="$TALOS_DIR/version.txt"
if [[ -f "$VERSION_FILE" ]]; then
    FILE_VERSION="$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' "$VERSION_FILE" | head -n1)"
    if [[ -n "$FILE_VERSION" && "$FILE_VERSION" != "$TARGET_VERSION" ]]; then
        echo -e "${RED}Error: version.txt ($FILE_VERSION) does not match disk.yaml image ($TARGET_VERSION). Run ./scripts/3-get-image.sh first.${NC}" >&2
        exit 1
    fi
fi
if [[ -n "$WORKER_IMAGE" && "${WORKER_IMAGE##*:}" != "$TARGET_VERSION" ]]; then
    echo -e "${RED}Error: worker image version (${WORKER_IMAGE##*:}) does not match controlplane ($TARGET_VERSION)${NC}" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
tctl() {
    talosctl --talosconfig "$TALOSCONFIG" "$@"
}

node_label() {
    local ip="$1" hostname="${2:-}"
    if [[ -n "$hostname" ]]; then echo "$hostname ($ip)"; else echo "$ip"; fi
}

current_version() {
    tctl version --nodes "$1" --short 2>/dev/null \
        | awk '/Server:/{s=1} s && /Tag:/{print $2; exit}'
}

wait_for_version() {
    local node="$1"
    echo -e "${YELLOW}Waiting for $node to report $TARGET_VERSION...${NC}"
    local attempts=0
    until [[ "$(current_version "$node")" == "$TARGET_VERSION" ]]; do
        attempts=$((attempts + 1))
        if [[ $attempts -ge 40 ]]; then
            echo -e "${RED}Timed out waiting for $node to come back on $TARGET_VERSION${NC}" >&2
            exit 1
        fi
        echo "  attempt $attempts/40 — retrying in 15s..."
        sleep 15
    done
    echo -e "${GREEN}✓ $node is running $TARGET_VERSION${NC}"
}

wait_for_cluster_health() {
    local node="$1"
    echo -e "${YELLOW}Waiting for cluster health (etcd, control plane, nodes)...${NC}"
    if ! tctl health --nodes "$node" --wait-timeout "$HEALTH_TIMEOUT" >/dev/null; then
        echo -e "${RED}Cluster not healthy after $HEALTH_TIMEOUT — aborting before touching the next node.${NC}" >&2
        echo -e "${RED}Inspect with: talosctl --talosconfig $TALOSCONFIG health --nodes $node${NC}" >&2
        exit 1
    fi
    echo -e "${GREEN}✓ Cluster healthy${NC}\n"
}

upgrade_node() {
    local ip="$1" hostname="$2" image="$3"
    local label current
    label="$(node_label "$ip" "$hostname")"
    current="$(current_version "$ip")"

    echo -e "${YELLOW}=== $label: ${current:-unknown} → $TARGET_VERSION ===${NC}"

    if [[ "$current" == "$TARGET_VERSION" ]]; then
        echo -e "${GREEN}✓ Already on $TARGET_VERSION — skipping${NC}\n"
        return
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo -e "${YELLOW}[dry-run] talosctl upgrade --nodes $ip --image $image --drain=false --wait${NC}\n"
        return
    fi

    tctl upgrade \
        --nodes "$ip" \
        --image "$image" \
        --drain=false \
        --wait

    wait_for_version "$ip"
    wait_for_cluster_health "$ip"
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo -e "${GREEN}=== Talos Upgrade → $TARGET_VERSION ===${NC}\n"
echo -e "Control plane image: ${BLUE}$CP_IMAGE${NC}"
[[ -n "$WORKER_IMAGE" ]] && echo -e "Worker image:        ${BLUE}$WORKER_IMAGE${NC}"
echo ""
for i in "${!CP_IP_ARRAY[@]}"; do
    echo -e "  control plane: ${BLUE}$(node_label "${CP_IP_ARRAY[$i]}" "${CP_HOSTNAME_ARRAY[$i]:-}")${NC}"
done
for i in "${!WORKER_IP_ARRAY[@]}"; do
    echo -e "  worker:        ${BLUE}$(node_label "${WORKER_IP_ARRAY[$i]}" "${WORKER_HOSTNAME_ARRAY[$i]:-}")${NC}"
done
echo ""

# Don't start a rolling upgrade on an already degraded cluster.
if [[ "$DRY_RUN" == false ]]; then
    echo -e "${YELLOW}Pre-flight:${NC}"
    wait_for_cluster_health "${CP_IP_ARRAY[0]}"
fi

# ---------------------------------------------------------------------------
# Upgrade control plane nodes one by one, then workers
# ---------------------------------------------------------------------------
for i in "${!CP_IP_ARRAY[@]}"; do
    upgrade_node "${CP_IP_ARRAY[$i]}" "${CP_HOSTNAME_ARRAY[$i]:-}" "$CP_IMAGE"
done

for i in "${!WORKER_IP_ARRAY[@]}"; do
    upgrade_node "${WORKER_IP_ARRAY[$i]}" "${WORKER_HOSTNAME_ARRAY[$i]:-}" "$WORKER_IMAGE"
done

if [[ "$DRY_RUN" == true ]]; then
    echo -e "${GREEN}=== Dry run complete ===${NC}"
else
    echo -e "${GREEN}=== All nodes on $TARGET_VERSION ===${NC}"
fi
