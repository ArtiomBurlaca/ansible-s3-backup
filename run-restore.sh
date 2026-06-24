#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${BACKUP_ENV_FILE:-${ROOT_DIR}/local.env}"

if [[ "${1:-}" == *.env && -f "${1}" ]]; then
  ENV_FILE="$1"
  shift
fi

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Missing env file: ${ENV_FILE}" >&2
  echo "Copy example.env to local.env and fill in values." >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

cd "${ROOT_DIR}"
exec ansible-playbook restore_latest_databases.yml "$@"
