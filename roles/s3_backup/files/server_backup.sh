#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="/etc/s3-backup/backup.env"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "Missing environment file: ${ENV_FILE}" >&2
  exit 1
fi

# shellcheck disable=SC1090
set -a
source "${ENV_FILE}"
set +a

: "${LOCK_FILE:?}"
: "${TMP_DIR:?}"
: "${LOG_FILE:?}"
: "${HISTORY_FILE:?}"
: "${AWS_IMAGE:?}"
: "${AWS_ACCESS_KEY_ID:?}"
: "${AWS_SECRET_ACCESS_KEY:?}"
: "${S3_BUCKET:?}"
: "${S3_ENDPOINT:?}"
: "${S3_REGION:?}"
: "${S3_PREFIX:?}"
: "${S3_MIRROR_ROOT:?}"
: "${DB_RETENTION_DAYS:?}"
: "${DB_TARGET_COUNT:?}"
: "${DOC_SOURCE_COUNT:?}"

CURRENT_STAGE="initializing"

exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [s3-backup] Backup already running." >> "${LOG_FILE}"
  exit 0
fi

mkdir -p "${TMP_DIR}"

log_error() {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [s3-backup] ERROR stage=${CURRENT_STAGE}: $*" >> "${LOG_FILE}"
}

format_duration() {
  local total_seconds="$1"
  local hours minutes seconds

  hours=$(( total_seconds / 3600 ))
  minutes=$(( (total_seconds % 3600) / 60 ))
  seconds=$(( total_seconds % 60 ))
  printf '%dh%dm%ds' "$hours" "$minutes" "$seconds"
}

bytes_to_mb() {
  local bytes="$1"
  awk "BEGIN {printf \"%.2f\", ${bytes}/1048576}"
}

ensure_history_table() {
  if [[ ! -s "${HISTORY_FILE}" ]]; then
    printf 'started_at_utc\tfinished_at_utc\tduration\tobject_type\tfiles_count\tvolume_mb\n' > "${HISTORY_FILE}"
    chmod 0640 "${HISTORY_FILE}"
  fi
}

write_table_row() {
  local started_at="$1"
  local finished_at="$2"
  local duration_seconds="$3"
  local object_type="$4"
  local files_count="$5"
  local volume_mb="$6"

  ensure_history_table
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "${started_at}" \
    "${finished_at}" \
    "$(format_duration "${duration_seconds}")" \
    "${object_type}" \
    "${files_count}" \
    "${volume_mb}" >> "${HISTORY_FILE}"
}

sum_upload_stats() {
  local source_path="$1"
  local sync_output="$2"
  local total_bytes=0
  local files_count=0
  local line uploaded_path rel_path file_path file_size

  while IFS= read -r line; do
    [[ "${line}" == upload:* ]] || continue
    files_count=$(( files_count + 1 ))

    uploaded_path="${line#upload: }"
    uploaded_path="${uploaded_path%% to s3://*}"
    uploaded_path="${uploaded_path%% to s3:*}"

    rel_path="${uploaded_path}"
    rel_path="${rel_path#/sync-src/}"
    rel_path="${rel_path#sync-src/}"
    if [[ "${uploaded_path}" == *sync-src/* ]]; then
      rel_path="${uploaded_path##*sync-src/}"
    fi

    file_path="${source_path%/}/${rel_path}"
    if [[ -f "${file_path}" ]]; then
      file_size="$(stat -c%s "${file_path}" 2>/dev/null || echo 0)"
      total_bytes=$(( total_bytes + file_size ))
    fi
  done <<< "${sync_output}"

  printf '%s\t%s\n' "${files_count}" "$(bytes_to_mb "${total_bytes}")"
}

on_exit() {
  local rc="$1"
  if [[ "${rc}" -ne 0 ]]; then
    log_error "Backup job failed."
  fi
}

trap 'on_exit "$?"' EXIT

ensure_aws_image() {
  CURRENT_STAGE="aws-image"
  docker pull "${AWS_IMAGE}" >/dev/null
}

aws_no_mount() {
  docker run --rm \
    -e AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID}" \
    -e AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY}" \
    "${AWS_IMAGE}" "$@"
}

upload_file_to_s3() {
  local src_file="$1"
  local dst_object="$2"
  local src_dir src_base

  src_dir="$(dirname "${src_file}")"
  src_base="$(basename "${src_file}")"

  docker run --rm \
    -e AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID}" \
    -e AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY}" \
    -v "${src_dir}:/upload-dir:ro" \
    "${AWS_IMAGE}" \
    s3 cp "/upload-dir/${src_base}" "s3://${S3_BUCKET}/${dst_object}" \
    --endpoint-url "${S3_ENDPOINT}" \
    --region "${S3_REGION}" \
    --only-show-errors >/dev/null
}

delete_old_db_dumps() {
  local db_name="$1"
  local db_database="$2"
  local cutoff_date
  local object_pattern="database-${db_name}-${db_database}-"
  local folder_date
  local file_date_compact
  local file_date

  cutoff_date="$(date -u -d "${DB_RETENTION_DAYS} days ago" +%F)"

  while read -r _object_date _object_time object_key; do
    [ -n "${object_key:-}" ] || continue
    [[ "${object_key}" == *"${object_pattern}"* ]] || continue

    folder_date="$(
      sed -n "s|.*/database/\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)/.*|\\1|p" <<< "${object_key}"
    )"
    file_date_compact="$(
      sed -n "s|.*${object_pattern}\\([0-9]\\{8\\}\\)T[0-9]\\{6\\}.*|\\1|p" <<< "${object_key}"
    )"
    file_date=""
    if [ -n "${file_date_compact}" ]; then
      file_date="${file_date_compact:0:4}-${file_date_compact:4:2}-${file_date_compact:6:2}"
    fi

    if { [ -n "${folder_date}" ] && [[ "${folder_date}" < "${cutoff_date}" ]]; } || \
       { [ -z "${folder_date}" ] && [ -n "${file_date}" ] && [[ "${file_date}" < "${cutoff_date}" ]]; } || \
       { [ -z "${folder_date}" ] && [ -z "${file_date}" ]; }; then
      aws_no_mount \
        s3 rm "s3://${S3_BUCKET}/${object_key}" \
        --endpoint-url "${S3_ENDPOINT}" \
        --region "${S3_REGION}" \
        --only-show-errors >/dev/null
    fi
  done < <(
    aws_no_mount \
      s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/database/" \
      --recursive \
      --endpoint-url "${S3_ENDPOINT}" \
      --region "${S3_REGION}" \
      2>/dev/null \
      | awk '{print $1, $2, $4}'
  )
}

backup_database() {
  local name="$1"
  local container="$2"
  local database="$3"
  local user="$4"
  local password="$5"
  local timestamp="$6"
  local day_folder="$7"
  local local_dump="${TMP_DIR}/database-${name}-${database}-${timestamp}.sql"
  local s3_object="${S3_PREFIX}/database/${day_folder}/database-${name}-${database}-${timestamp}.sql"
  local op_start_epoch op_started_at op_finished_at duration_seconds dump_bytes volume_mb

  CURRENT_STAGE="database-${name}"
  op_start_epoch="$(date +%s)"
  op_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  docker exec -e PGPASSWORD="${password}" "${container}" \
    pg_dump --username="${user}" --dbname="${database}" --format=plain --no-owner --no-privileges \
    > "${local_dump}"

  dump_bytes="$(stat -c%s "${local_dump}")"
  upload_file_to_s3 "${local_dump}" "${s3_object}"
  rm -f "${local_dump}"

  op_finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  duration_seconds="$(( $(date +%s) - op_start_epoch ))"
  volume_mb="$(bytes_to_mb "${dump_bytes}")"

  write_table_row "${op_started_at}" "${op_finished_at}" "${duration_seconds}" "database" "1" "${volume_mb}"

  CURRENT_STAGE="database-retention-${name}"
  delete_old_db_dumps "${name}" "${database}"
}

sync_documents_source() {
  local label="$1"
  local source_path="$2"
  local s3_target="s3://${S3_BUCKET}/${S3_PREFIX}/${S3_MIRROR_ROOT}/${label}/"
  local op_start_epoch op_started_at op_finished_at duration_seconds
  local sync_output upload_stats files_count volume_mb

  CURRENT_STAGE="files-${label}"
  op_start_epoch="$(date +%s)"
  op_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  sync_output="$(
    docker run --rm \
      -e AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID}" \
      -e AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY}" \
      -v "${source_path}:/sync-src:ro" \
      "${AWS_IMAGE}" \
      s3 sync /sync-src "${s3_target}" \
      --endpoint-url "${S3_ENDPOINT}" \
      --region "${S3_REGION}" \
      --only-show-errors 2>&1
  )"

  op_finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  duration_seconds="$(( $(date +%s) - op_start_epoch ))"
  upload_stats="$(sum_upload_stats "${source_path}" "${sync_output}")"
  files_count="${upload_stats%%$'\t'*}"
  volume_mb="${upload_stats#*$'\t'}"

  write_table_row "${op_started_at}" "${op_finished_at}" "${duration_seconds}" "files" "${files_count}" "${volume_mb}"
}

main() {
  local timestamp day_folder
  local idx name container database user password label path

  timestamp="$(date -u +%Y%m%dT%H%M%S)"
  day_folder="$(date -u +%F)"

  CURRENT_STAGE="start"
  ensure_aws_image

  for ((idx = 0; idx < DB_TARGET_COUNT; idx++)); do
    name="$(eval "printf '%s' \"\${DB_${idx}_NAME}\"")"
    container="$(eval "printf '%s' \"\${DB_${idx}_CONTAINER}\"")"
    database="$(eval "printf '%s' \"\${DB_${idx}_DATABASE}\"")"
    user="$(eval "printf '%s' \"\${DB_${idx}_USER}\"")"
    password="$(eval "printf '%s' \"\${DB_${idx}_PASSWORD}\"")"
    backup_database "${name}" "${container}" "${database}" "${user}" "${password}" "${timestamp}" "${day_folder}"
  done

  for ((idx = 0; idx < DOC_SOURCE_COUNT; idx++)); do
    label="$(eval "printf '%s' \"\${DOC_${idx}_LABEL}\"")"
    path="$(eval "printf '%s' \"\${DOC_${idx}_PATH}\"")"
    sync_documents_source "${label}" "${path}"
  done

  CURRENT_STAGE="completed"
}

main "$@"
