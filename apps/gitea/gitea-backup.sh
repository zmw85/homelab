#!/usr/bin/env bash
# =============================================================================
# Gitea Docker Backup Script — S3 Edition
# Compatible with: compose.yml using gitea + postgres containers
#
# What this backs up:
#   1. PostgreSQL database  (via pg_dump inside the db container)
#   2. Gitea data volume    (./data → repositories, attachments, avatars, LFS, config, etc.)
#   3. compose.yml          (so you can recreate the stack)
#   4. RESTORE.md           (restore instructions)
#
# All files are bundled into a single gzip-compressed archive and uploaded to:
#   s3://zmw85-homelab-backup/apps/gitea/<yyyy-MM-dd>.tar.gz
#
# gzip at level 9 (maximum) is used — available on every Linux system with no
# extra packages required.
# Retention is managed by the S3 bucket lifecycle policy (90 days).
#
# Requirements:
#   - docker
#   - aws CLI v2 (https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html)
#   - AWS credentials via environment variables or ~/.aws/credentials
#
# Usage:
#   chmod +x gitea-backup.sh
#   ./gitea-backup.sh
#
# Environment variables (all optional overrides):
#   AWS_PROFILE            — Named AWS profile to use
#   AWS_ACCESS_KEY_ID      — AWS credentials (if not using a profile)
#   AWS_SECRET_ACCESS_KEY
#   AWS_DEFAULT_REGION     — Defaults to us-east-1 if not set
#   COMPOSE_FILE           — Path to compose.yml (default: same dir as this script)
#   POSTGRES_USER          — Defaults to "gitea"
#   POSTGRES_DB            — Defaults to "gitea"
#   LOCAL_BACKUP_DIR       — Where to keep the last archive (default: ./backups/)
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
COMPOSE_FILE="${COMPOSE_FILE:-$(dirname "$0")/compose.yml}"
POSTGRES_USER="${POSTGRES_USER:-gitea}"
POSTGRES_DB="${POSTGRES_DB:-gitea}"

S3_BUCKET="homelab-backups-zmw85-click"
S3_PREFIX="apps/gitea"

AWS_PROFILE="${AWS_PROFILE:-s3-backup}"
AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-ap-southeast-2}"
export AWS_PROFILE
export AWS_DEFAULT_REGION

# Local directory where the most recent archive is kept.
# Only the latest .tar.gz is retained; the previous one is removed after a
# successful upload.
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR:-$(dirname "$0")/backups}"

# ---------------------------------------------------------------------------
# Temp workspace
# ---------------------------------------------------------------------------
TEMP_DIR="$(mktemp -d)"
STAGE_DIR="${TEMP_DIR}/stage"   # individual files assembled here
LOG_FILE="${TEMP_DIR}/backup.log"
mkdir -p "$STAGE_DIR" "$LOCAL_BACKUP_DIR"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()         { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }
die()         { log "ERROR: $*"; exit 1; }
require_cmd() { command -v "$1" &>/dev/null || die "'$1' is required but not found. Please install it."; }

cleanup() {
    log "Cleaning up temp directory..."
    rm -rf "$TEMP_DIR"
}

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
require_cmd docker
require_cmd /usr/local/bin/aws

DATE="$(date +%Y-%m-%d)"
ARCHIVE_NAME="${DATE}.tar.gz"
S3_DEST="s3://${S3_BUCKET}/${S3_PREFIX}/${ARCHIVE_NAME}"

log "============================================================"
log "Starting Gitea backup"
log "S3 destination: ${S3_DEST}"

# Resolve compose project directory (where ./data lives)
COMPOSE_DIR="$(dirname "$(realpath "$COMPOSE_FILE")")"
DATA_DIR="${COMPOSE_DIR}/data"

[[ -f "$COMPOSE_FILE" ]] || die "compose.yml not found at: $COMPOSE_FILE"
[[ -d "$DATA_DIR"     ]] || die "Gitea data directory not found at: $DATA_DIR"

# Verify S3 access before stopping Gitea
log "Verifying S3 access to s3://${S3_BUCKET}..."
/usr/local/bin/aws s3 ls "s3://${S3_BUCKET}" > /dev/null \
    || die "Cannot access s3://${S3_BUCKET}. Check your AWS credentials and bucket name."

# Detect actual db container id
ACTUAL_DB_CONTAINER="$(docker compose -f "$COMPOSE_FILE" ps -q db 2>/dev/null || true)"
[[ -n "$ACTUAL_DB_CONTAINER" ]] || die "Could not find the running 'db' container. Is the stack up?"

# ---------------------------------------------------------------------------
# 1. Stop Gitea (keep postgres running for pg_dump)
# ---------------------------------------------------------------------------
log "Stopping Gitea container for a consistent backup..."
docker compose -f "$COMPOSE_FILE" stop server
log "Gitea stopped."

# Trap: always restart Gitea and clean up on exit, even on error
trap 'log "Restarting Gitea..."; docker compose -f "$COMPOSE_FILE" start server; log "Gitea restarted."; cleanup' EXIT

# ---------------------------------------------------------------------------
# 2. Dump PostgreSQL database
# ---------------------------------------------------------------------------
log "Dumping PostgreSQL database '${POSTGRES_DB}'..."

docker exec "$ACTUAL_DB_CONTAINER" \
    pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" \
    > "${STAGE_DIR}/gitea-db.sql"

log "Database dump complete ($(du -sh "${STAGE_DIR}/gitea-db.sql" | cut -f1))"

# ---------------------------------------------------------------------------
# 3. Archive Gitea data directory
# ---------------------------------------------------------------------------
log "Archiving Gitea data directory: ${DATA_DIR}..."

tar -cf "${STAGE_DIR}/gitea-data.tar" \
    --exclude="${DATA_DIR}/gitea/log" \
    -C "$(dirname "$DATA_DIR")" "$(basename "$DATA_DIR")"

log "Data archive complete ($(du -sh "${STAGE_DIR}/gitea-data.tar" | cut -f1))"

# ---------------------------------------------------------------------------
# 4. Copy compose.yml
# ---------------------------------------------------------------------------
cp "$COMPOSE_FILE" "${STAGE_DIR}/compose.yml"
log "compose.yml copied."

# ---------------------------------------------------------------------------
# 5. Write restore instructions
# ---------------------------------------------------------------------------
cat > "${STAGE_DIR}/RESTORE.md" <<EOF
# Gitea Restore Instructions

Backup date:  ${DATE}
S3 location:  ${S3_DEST}

## Files in this archive
| File              | Contents                               |
|-------------------|----------------------------------------|
| gitea-db.sql      | PostgreSQL dump (pg_dump)              |
| gitea-data.tar    | Gitea data volume (repos, LFS, config) |
| compose.yml       | Docker Compose stack definition        |

## Download backup from S3
\`\`\`bash
/usr/local/bin/aws s3 cp ${S3_DEST} ./${ARCHIVE_NAME}
tar -xzf ${ARCHIVE_NAME}
cd ${DATE}/
\`\`\`

## Restore Steps

### 1. Stop the running stack (if any)
\`\`\`bash
docker compose down
\`\`\`

### 2. Restore the data directory
\`\`\`bash
tar -xf gitea-data.tar -C /path/to/compose/dir/
\`\`\`

### 3. Start only the database
\`\`\`bash
docker compose up -d db
\`\`\`

### 4. Restore the database
\`\`\`bash
DB_CONTAINER=\$(docker compose ps -q db)

# Drop & recreate (only if db already has data)
docker exec "\$DB_CONTAINER" psql -U gitea -c "DROP DATABASE IF EXISTS gitea;"
docker exec "\$DB_CONTAINER" psql -U gitea -c "CREATE DATABASE gitea OWNER gitea;"

# Restore
docker exec -i "\$DB_CONTAINER" psql -U gitea gitea < gitea-db.sql
\`\`\`

### 5. Start Gitea
\`\`\`bash
docker compose up -d
\`\`\`

### 6. Regenerate Git hooks (if migrating to a new server or path)
\`\`\`bash
docker exec -u git gitea /usr/local/bin/gitea -c '/data/gitea/conf/app.ini' admin regenerate hooks
\`\`\`
EOF

log "RESTORE.md written."

# ---------------------------------------------------------------------------
# 6. Compress everything into a single tar.xz (XZ level 9 = max compression)
# ---------------------------------------------------------------------------
log "Compressing all files into ${ARCHIVE_NAME} (gzip level 9)..."

ARCHIVE_PATH="${TEMP_DIR}/${ARCHIVE_NAME}"

GZIP=-9 tar -czf "$ARCHIVE_PATH" -C "$TEMP_DIR" stage

log "Archive created: ${ARCHIVE_PATH} ($(du -sh "$ARCHIVE_PATH" | cut -f1))"

# ---------------------------------------------------------------------------
# 7. Upload single archive to S3
# ---------------------------------------------------------------------------
log "Uploading ${ARCHIVE_NAME} to ${S3_DEST} ..."

/usr/local/bin/aws s3 cp "$ARCHIVE_PATH" "$S3_DEST"

log "Upload complete."

# ---------------------------------------------------------------------------
# 8. Keep only the latest archive locally — remove previous ones first
# ---------------------------------------------------------------------------
log "Updating local backup in ${LOCAL_BACKUP_DIR} ..."

find "$LOCAL_BACKUP_DIR" -maxdepth 1 -name "*.tar.gz" -delete
mv "$ARCHIVE_PATH" "${LOCAL_BACKUP_DIR}/${ARCHIVE_NAME}"

log "Local backup kept: ${LOCAL_BACKUP_DIR}/${ARCHIVE_NAME}"

# ---------------------------------------------------------------------------
# Done — trap will restart Gitea and clean up temp dir
# ---------------------------------------------------------------------------
log "Backup complete → ${S3_DEST}"
log "============================================================"