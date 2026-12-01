#!/usr/bin/env bash
set -euo pipefail
trap 'echo "❌ [DESTROY ERROR] Terjadi kegagalan di baris $LINENO!" >&2' ERR

# LaDock — remove an application's containers without deleting its deployment or data.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.json"
DEFAULT_DEPLOY_ROOT="$SCRIPT_DIR/docker/apps"
if [[ -f "$CONFIG_FILE" ]] && command -v python3 >/dev/null 2>&1; then
  DEFAULT_DEPLOY_ROOT="$(python3 -c "import json, os; d=json.load(open('$CONFIG_FILE')); r=d.get('deploy_root', '$DEFAULT_DEPLOY_ROOT'); print(os.path.abspath(os.path.join('$SCRIPT_DIR', r)) if not os.path.isabs(r) else r)" 2>/dev/null || echo "$DEFAULT_DEPLOY_ROOT")"
fi

usage() {
  cat <<EOF
Usage: $0 <app_name_or_path>

Menghapus container aplikasi dan network Compose milik stack aplikasi.
Source, konfigurasi deployment, image, dump database, named volume, dan
network eksternal database tidak dihapus.

Contoh:
  $0 jatimfair2022
  $0 docker/apps/jatimfair2022
  $0 /path/ke/folder-project
EOF
}

if [[ $# -lt 1 || -z "$1" || "$1" == -* ]]; then
  usage >&2
  exit 2
fi

INPUT_PATH="$1"
shift
for arg in "$@"; do
  if [[ "$arg" == "--with-images" ]]; then
    echo "❌ Opsi --with-images tidak didukung. Destroy hanya menghapus container aplikasi; image dan data tetap dipertahankan." >&2
  else
    echo "❌ Opsi tidak dikenal: $arg" >&2
  fi
  usage >&2
  exit 2
done

PROJECT_PATH=""
RAW_NAME="$(basename -- "$INPUT_PATH")"

if [[ -d "$INPUT_PATH" ]]; then
  PROJECT_PATH="$(cd "$INPUT_PATH" && pwd)"
  RAW_NAME="$(basename -- "$PROJECT_PATH")"
else
  CLEAN_GUESS="$(printf '%s' "$RAW_NAME" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g' | sed -E 's/^_+|_+$//g')"
  STRIPPED_GUESS="${CLEAN_GUESS%_laravel}"

  if [[ -d "$DEFAULT_DEPLOY_ROOT/$CLEAN_GUESS" ]]; then
    PROJECT_PATH="$DEFAULT_DEPLOY_ROOT/$CLEAN_GUESS"
  elif [[ -d "$DEFAULT_DEPLOY_ROOT/$STRIPPED_GUESS" ]]; then
    PROJECT_PATH="$DEFAULT_DEPLOY_ROOT/$STRIPPED_GUESS"
  elif [[ -d "$SCRIPT_DIR/docker/$CLEAN_GUESS" ]]; then
    PROJECT_PATH="$SCRIPT_DIR/docker/$CLEAN_GUESS"
  elif [[ -d "$SCRIPT_DIR/docker/$STRIPPED_GUESS" ]]; then
    PROJECT_PATH="$SCRIPT_DIR/docker/$STRIPPED_GUESS"
  fi

  if [[ -n "$PROJECT_PATH" ]]; then
    RAW_NAME="$(basename -- "$PROJECT_PATH")"
  else
    RAW_NAME="$CLEAN_GUESS"
  fi
fi

PROJECT_NAME="$(printf '%s' "$RAW_NAME" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g' | sed -E 's/^_+|_+$//g')"
if [[ -z "$PROJECT_NAME" ]]; then
  echo "❌ Nama project tidak valid setelah normalisasi: '$RAW_NAME'." >&2
  exit 2
fi

if ! command -v flock >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  echo "❌ flock dan python3 diperlukan untuk memastikan destroy tidak berjalan bersamaan dengan deploy." >&2
  exit 1
fi

LOCK_KEY="$(python3 -c 'import hashlib, sys; print(hashlib.sha256("\0".join(sys.argv[1:]).encode()).hexdigest())' \
  "$SCRIPT_DIR" "$DEFAULT_DEPLOY_ROOT" "$PROJECT_NAME")"
mkdir -p /tmp/ladock-deploy-locks
exec {PROJECT_LOCK_FD}>"/tmp/ladock-deploy-locks/${LOCK_KEY}.lock"
if ! flock -n "$PROJECT_LOCK_FD"; then
  echo "❌ Deploy atau destroy project '$PROJECT_NAME' sedang berjalan; destroy dibatalkan." >&2
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "❌ Perintah docker tidak ditemukan; container tidak diubah." >&2
  exit 1
fi

if docker compose version >/dev/null 2>&1; then
  DC=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  DC=(docker-compose)
else
  echo "❌ Docker Compose tidak tersedia; container tidak diubah." >&2
  exit 1
fi

echo "--> Menghapus container aplikasi untuk project '$PROJECT_NAME'..."

COMPOSE_FILE_COUNT=0
if [[ -n "$PROJECT_PATH" && -d "$PROJECT_PATH" ]]; then
  for compose_file in \
    "$PROJECT_PATH/docker-compose.yml" \
    "$PROJECT_PATH/.docker-compose-app.yml" \
    "$PROJECT_PATH/.docker-compose.yml"; do
    [[ -f "$compose_file" ]] || continue
    COMPOSE_FILE_COUNT=$((COMPOSE_FILE_COUNT + 1))
    echo "    Membersihkan stack aplikasi dari $(basename -- "$compose_file")..."
    "${DC[@]}" -f "$compose_file" -p "${PROJECT_NAME}_app_stack" down --remove-orphans
  done
fi

# Remove orphaned/legacy application containers by exact LaDock naming patterns.
# Database containers and the central database network are intentionally excluded.
if ! CONTAINER_NAMES="$(docker ps -a --format '{{.Names}}')"; then
  echo "❌ Gagal membaca daftar container Docker." >&2
  exit 1
fi

REMOVED_CONTAINER_COUNT=0
while IFS= read -r container_name; do
  [[ -n "$container_name" ]] || continue
  is_app_container=0

  if [[ "$container_name" == "${PROJECT_NAME}_app" ||
        "$container_name" == "${PROJECT_NAME}_gateway" ||
        "$container_name" == "app_${PROJECT_NAME}" ||
        "$container_name" == "gateway_${PROJECT_NAME}" ]]; then
    is_app_container=1
  elif [[ "$container_name" == "${PROJECT_NAME}_"*"_app" ]]; then
    service_name="${container_name#"${PROJECT_NAME}_"}"
    service_name="${service_name%_app}"
    if [[ "$service_name" =~ ^[a-z0-9_-]+$ ]]; then
      is_app_container=1
    fi
  fi

  if [[ "$is_app_container" -eq 1 ]]; then
    echo "    Menghapus container aplikasi '$container_name'..."
    docker rm -f "$container_name" >/dev/null
    REMOVED_CONTAINER_COUNT=$((REMOVED_CONTAINER_COUNT + 1))
  fi
done <<< "$CONTAINER_NAMES"

if [[ "$COMPOSE_FILE_COUNT" -eq 0 && "$REMOVED_CONTAINER_COUNT" -eq 0 ]]; then
  echo "ℹ️  Tidak ditemukan stack atau container aplikasi untuk '$PROJECT_NAME'."
fi

echo "✓ Selesai: container aplikasi '$PROJECT_NAME' sudah dibersihkan."
echo "  Source, file deployment, image, dump database, volume, dan network database eksternal tetap dipertahankan."
