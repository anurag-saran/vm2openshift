#!/usr/bin/env bash
# =============================================================================
# scan-test-vm.sh
# Run the vm2openshift scanner against the test VM (local or remote).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM2OS_DIR="${SCRIPT_DIR}/../vm2openshift"
OUTPUT_DIR="${SCRIPT_DIR}/scan-output"
NAMESPACE="testmig"

GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'; BOLD='\033[1m'

HOST="${1:-localhost}"
SSH_USER="${2:-}"
SSH_KEY="${3:-}"

echo -e "${BOLD}${CYAN}═══ vm2openshift Scan Test ═══${NC}"
echo -e "  Target:    ${HOST}"
echo -e "  Namespace: ${NAMESPACE}"
echo -e "  Output:    ${OUTPUT_DIR}"
echo ""

# Activate virtualenv if present
if [[ -f "${VM2OS_DIR}/.venv/bin/activate" ]]; then
  source "${VM2OS_DIR}/.venv/bin/activate"
fi

cd "$VM2OS_DIR"

SSH_ARGS=""
if [[ -n "$SSH_USER" ]]; then
  SSH_ARGS="--ssh-user ${SSH_USER}"
fi
if [[ -n "$SSH_KEY" ]]; then
  SSH_ARGS="${SSH_ARGS} --ssh-key ${SSH_KEY}"
fi

echo -e "${CYAN}Running full migration pipeline (phases 1–3, skip deploy)...${NC}\n"

python main.py migrate \
  --host "$HOST" \
  $SSH_ARGS \
  --namespace "$NAMESPACE" \
  --image-repo "quay.io/testorg" \
  --output-dir "$OUTPUT_DIR" \
  --skip-deploy \
  --verbose

echo ""
echo -e "${GREEN}${BOLD}═══ Scan complete! ═══${NC}"
echo ""
echo "Generated artifacts:"
find "$OUTPUT_DIR" -type f | sort | sed "s|${OUTPUT_DIR}/|  |"

echo ""
echo -e "${CYAN}Next steps:${NC}"
echo "  1. Review manifests: ls ${OUTPUT_DIR}/*/migration-manifest.yaml"
echo "  2. Check risk levels and issues in each manifest"
echo "  3. Build images:  cd ${OUTPUT_DIR}/<app> && bash build.sh"
echo "  4. Deploy (dry):  python main.py deploy --output-dir ${OUTPUT_DIR} --dry-run"
