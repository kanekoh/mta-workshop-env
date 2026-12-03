#!/bin/bash
# Compatibility wrapper — prefer scripts/ocm-role.sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ocm-role.sh
source "${SCRIPT_DIR}/ocm-role.sh"
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    ensure_ocm_role
fi
