#!/usr/bin/env bash
# ==============================================================================
#  LaDock — Universal Web App & Laravel Docker Auto-Deploy
#  v3.0 — Modular Architecture with Full Stack Detection & Clean Project Layout
#
#  Mode MONOLITH & MICROSERVICES
#  Mendukung:
#    - Ekstraksi otomatis arsip .zip, .tar.gz, .tgz dengan proteksi Zip-Slip & corrupt
#    - Deteksi stack luas (PHP, Node.js, Python, Go, dll.) -> stack.json
#    - Restrukturisasi folder: <app>/src/, docker-compose.yml, Dockerfile, stack.json, logs/
#    - Aplikasi di docker/apps/<app>/ dan database di docker/db/
# ==============================================================================

set -euo pipefail
exec 3>&1
trap 'status=$?; trap - ERR; message="❌ [DEPLOY ERROR] Terjadi kegagalan pada baris $LINENO!"; printf "\n%s\n" "$message" >&2; printf "\n%s Periksa log: %s\n" "$message" "${DEPLOY_LOG_FILE:-log deployment}" >&3; exit "$status"' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="$SCRIPT_DIR/templates"
SCRIPTS_DIR="$SCRIPT_DIR/scripts"
CONFIG_FILE="$SCRIPT_DIR/config.json"
CENTRAL_ENV_FILE="$SCRIPT_DIR/.ladock_db.env"

# Konfigurasi folder temporer di disk lokal proyek (mencegah kehabisan memori /tmp tmpfs)
LADOCK_TEMP_DIR="$SCRIPT_DIR/.tmp"
mkdir -p "$LADOCK_TEMP_DIR"
export TMPDIR="$LADOCK_TEMP_DIR"
export LADOCK_TMP_DIR="$LADOCK_TEMP_DIR"
rm -rf "$LADOCK_TEMP_DIR"/ladock_extract_* /tmp/ladock_extract_* 2>/dev/null || true

cleanup_deployment() {
  local exit_code=$?
  if [[ -n "${LADOCK_TEMP_DIR:-}" && -d "$LADOCK_TEMP_DIR" ]]; then
    rm -rf "$LADOCK_TEMP_DIR"/ladock_extract_* 2>/dev/null || true
  fi
  exit "$exit_code"
}
trap cleanup_deployment EXIT

if [[ -f "$CENTRAL_ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CENTRAL_ENV_FILE"
fi

# ── Baca konfigurasi default dari config.json jika ada ────────────────────────
DEFAULT_DEPLOY_ROOT="$SCRIPT_DIR/docker/apps"
DEFAULT_MONOLITH_PORT=8080
DEFAULT_BASE_APP_PORT=8081
DEFAULT_DB_PORT=3310
DEFAULT_MEMORY_LIMIT=512M

if [[ -f "$CONFIG_FILE" ]] && command -v python3 >/dev/null 2>&1; then
  DEFAULT_DEPLOY_ROOT="$(python3 -c "import json, os; d=json.load(open('$CONFIG_FILE')); r=d.get('deploy_root', '$DEFAULT_DEPLOY_ROOT'); print(os.path.abspath(os.path.join('$SCRIPT_DIR', r)) if not os.path.isabs(r) else r)" 2>/dev/null || echo "$DEFAULT_DEPLOY_ROOT")"
  DEFAULT_MONOLITH_PORT="$(python3 -c "import json; d=json.load(open('$CONFIG_FILE')); print(d.get('default_ports', {}).get('monolith_http', $DEFAULT_MONOLITH_PORT))" 2>/dev/null || echo "$DEFAULT_MONOLITH_PORT")"
  DEFAULT_BASE_APP_PORT="$(python3 -c "import json; d=json.load(open('$CONFIG_FILE')); print(d.get('default_ports', {}).get('base_app_port', $DEFAULT_BASE_APP_PORT))" 2>/dev/null || echo "$DEFAULT_BASE_APP_PORT")"
  DEFAULT_DB_PORT="$(python3 -c "import json; d=json.load(open('$CONFIG_FILE')); print(d.get('central_db', {}).get('port', $DEFAULT_DB_PORT))" 2>/dev/null || echo "$DEFAULT_DB_PORT")"
  DEFAULT_MEMORY_LIMIT="$(python3 -c "import json; d=json.load(open('$CONFIG_FILE')); print(d.get('resources', {}).get('memory_limit', '$DEFAULT_MEMORY_LIMIT'))" 2>/dev/null || echo "$DEFAULT_MEMORY_LIMIT")"
fi
DEFAULT_DB_PORT="${LADOCK_DB_PORT:-$DEFAULT_DB_PORT}"

# ── Parse flags & positional args ────────────────────────────────────────────
ARGS=()
DUMP_FILE=""
FORCE_IMPORT=0
SKIP_IMPORT=0
REPLACE_EXISTING=0
RESUME_EXISTING=0
ARCHIVE_FILE=""
ARCHIVE_DEST=""
DEPLOY_MODE=""        # "" | "monolith" | "microservice"
MAX_DEPTH=5
BASE_APP_PORT=""
BASE_APP_PORT_CUSTOM=0
MEMORY_LIMIT="$DEFAULT_MEMORY_LIMIT"
LOCKED_PROJECT_SLUG=""
PROJECT_LOCK_FD=""
DEPLOY_ALL_SERVICES=0
INCLUDE_SERVICES=""
EXCLUDE_SERVICES=""
CHECK_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --dump=*)          DUMP_FILE="${arg#--dump=}" ;;
    --force-import)    FORCE_IMPORT=1 ;;
    --skip-import)     SKIP_IMPORT=1 ;;
    --replace-existing) REPLACE_EXISTING=1 ;;
    --resume-existing) RESUME_EXISTING=1 ;;
    --archive=*)       ARCHIVE_FILE="${arg#--archive=}" ;;
    --zip=*)           ARCHIVE_FILE="${arg#--zip=}" ;;
    --cpmove=*)        ARCHIVE_FILE="${arg#--cpmove=}" ;;
    --cpmove-dest=*)   ARCHIVE_DEST="${arg#--cpmove-dest=}" ;;
    --dest=*)          ARCHIVE_DEST="${arg#--dest=}" ;;
    --mode=*)          DEPLOY_MODE="${arg#--mode=}" ;;
    --max-depth=*)     MAX_DEPTH="${arg#--max-depth=}" ;;
    --base-app-port=*) BASE_APP_PORT="${arg#--base-app-port=}"; BASE_APP_PORT_CUSTOM=1 ;;
    --memory-limit=*)  MEMORY_LIMIT="${arg#--memory-limit=}" ;;
    --all-services)    DEPLOY_ALL_SERVICES=1 ;;
    --include-services=*|--include-service=*) INCLUDE_SERVICES="${arg#*=}" ;;
    --exclude-services=*|--exclude-service=*) EXCLUDE_SERVICES="${arg#*=}" ;;
    --check-only)      CHECK_ONLY=1 ;;
    --with-gateway|--gateway)
      echo "⚠️  Opsi gateway diabaikan: gateway dinonaktifkan." >&2
      ;;
    --no-gateway)      ;;
    *) ARGS+=("$arg") ;;
  esac
done

if [[ ! "$MEMORY_LIMIT" =~ ^[1-9][0-9]*([.][0-9]+)?([bBkKmMgG]|[kKmMgG][bB])?$ ]]; then
  echo "❌ Batas memori tidak valid: '$MEMORY_LIMIT'. Gunakan ukuran seperti 512M atau 1G." >&2
  exit 1
fi

DEPLOY_LOG_DIR="$SCRIPT_DIR/logs"
mkdir -p "$DEPLOY_LOG_DIR"
DEPLOY_LOG_FILE="$DEPLOY_LOG_DIR/deploy_$(date +%Y%m%d_%H%M%S)_$$.log"
DEPLOY_INTERACTIVE=0
[[ -t 1 ]] && DEPLOY_INTERACTIVE=1
if [[ "$CHECK_ONLY" -ne 1 ]]; then
  exec > >(tee -a "$DEPLOY_LOG_FILE" >/dev/null) 2>&1
  printf '[%s] Deployment dimulai.\n' "$(date --iso-8601=seconds)" >> "$DEPLOY_LOG_FILE"
fi

# Deteksi otomatis jika argumen pertama adalah file arsip (.zip, .tar.gz, dll.)
FIRST_ARG="${ARGS[0]:-}"
if [[ -z "$ARCHIVE_FILE" && -n "$FIRST_ARG" && -f "$FIRST_ARG" ]]; then
  LOWER_FIRST="$(echo "$FIRST_ARG" | tr '[:upper:]' '[:lower:]')"
  if [[ "$LOWER_FIRST" =~ \.(zip|tar\.gz|tgz|tar\.bz2|tar)$ ]]; then
    ARCHIVE_FILE="$FIRST_ARG"
    # Geser argumen
    ARGS=("${ARGS[@]:1}")
  fi
fi

if [[ -n "$ARCHIVE_FILE" ]]; then
  PROJECT_PATH=""
  HTTP_PORT="${ARGS[0]:-}"
  DB_PORT="${ARGS[1]:-$DEFAULT_DB_PORT}"
  PHP_VERSION_PARAM="${ARGS[2]:-}"
else
  PROJECT_PATH="${ARGS[0]:-}"
  HTTP_PORT="${ARGS[1]:-}"
  DB_PORT="${ARGS[2]:-$DEFAULT_DB_PORT}"
  PHP_VERSION_PARAM="${ARGS[3]:-}"
fi
[[ "$HTTP_PORT" == "auto" ]] && HTTP_PORT=""
GATEWAY_PORT=""

# ── Utilitas ──────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
LaDock Universal Auto-Deploy v3.0

Penggunaan (Monolith / Standalone App):
  $0 /path/to/project [http_port] [central_db_host_port] [php_version] [flags]
  $0 /path/to/archive.zip [http_port] [central_db_host_port] [php_version] [flags]
  $0 --archive=/path/archive.zip [http_port] [central_db_host_port] [php_version] [flags]
  $0 --cpmove=/path/cpmove-xxx.tar.gz [http_port] [central_db_host_port] [php_version] [flags]

Penggunaan (Microservices):
  $0 /path/to/root-folder [base_app_port] [central_db_host_port] [flags]
  $0 /path/to/root-folder --mode=microservice

Flags:
  --archive=FILE     Extract project dari .zip, .tar.gz, atau .tgz
  --cpmove=FILE      Alias untuk arsip backup cPanel
  --dest=DIR         Folder tujuan extract arsip
  --dump=FILE        File dump .sql eksplisit
  --force-import     Paksa import dump database
  --skip-import      Lewati proses import dump
  --mode=MODE        Paksa mode: 'monolith' atau 'microservice'
  --max-depth=N      Kedalaman scan microservice (default: 5)
  --base-app-port=N  Port awal direct-access service microservice
  --memory-limit=SIZE Batas memori untuk setiap service (default: $DEFAULT_MEMORY_LIMIT; contoh: 1G)
  --replace-existing Ganti deployment yang ada; untuk arsip, backup dibuat terlebih dahulu
  --all-services     Deploy seluruh service yang terdeteksi tanpa memfilter service tidak aktif
  --include-service=NAME  Paksa service tertentu untuk tetap dideploy (bisa dipisah koma)
  --exclude-service=NAME  Paksa service tertentu untuk tidak dideploy (bisa dipisah koma)
  --check-only       Hanya periksa status keaktifan service tanpa menjalankan deployment

Nama project yang sudah pernah di-deploy ditolak untuk mencegah deployment duplikat.
Deploy bersamaan dengan nama project yang sama juga ditolak.
EOF
}

log()  { echo -e "--> $*"; }
info() { echo -e "    $*"; }
hr()   { echo "============================================================"; }

ladock_progress() {
  local percent="${1:-0}"
  local label="${2:-Memproses}"
  [[ "$percent" =~ ^[0-9]+$ ]] || percent=0
  if (( percent > 100)); then percent=100; fi
  if (( percent < 0)); then percent=0; fi

  local width=30
  local filled=$(( percent * width / 100 ))
  local empty=$(( width - filled ))
  local bar=""
  printf -v bar '%*s' "$filled" ''
  bar="${bar// /#}"
  printf -v bar_empty '%*s' "$empty" ''
  bar_empty="${bar_empty// /-}"

  if [[ "$DEPLOY_INTERACTIVE" -eq 1 ]]; then
    printf '\r\033[K[%s%s] %3d%% - %s' "$bar" "$bar_empty" "$percent" "$label" >&3
    if [[ "$percent" -ge 100 ]]; then
      printf '\n' >&3
    fi
  else
    printf '[LADOCK_PROGRESS:%s|%s]\n' "$percent" "$label" >&3
  fi
  printf '[%s] Progress %s%%: %s\n' "$(date --iso-8601=seconds)" "$percent" "$label" >> "$DEPLOY_LOG_FILE"
  return 0
}

find_available_ports() {
  local excluded_ports="$DEFAULT_DB_PORT"
  [[ -n "${3:-}" ]] && excluded_ports+=",$3"
  python3 "$SCRIPTS_DIR/find_free_ports.py" \
    --start "$1" \
    --count "$2" \
    --exclude "$excluded_ports"
}

read_selected_ports() {
  python3 -c 'import json, sys; print("\n".join(map(str, json.load(sys.stdin)["ports"])))'
}

read_env_value() {
  python3 "$SCRIPTS_DIR/env_config.py" get --file "$1" "$2"
}

set_clean_env() {
  python3 "$SCRIPTS_DIR/env_config.py" set --file "$1" --key "$2" --value "$3"
}

verify_php_db_connection() {
  local compose_file="$1"
  local stack_name="$2"
  local container_name="$3"
  local service_name="$4"
  log "Memverifikasi koneksi database PHP untuk service '$service_name'..."
  if ! $DC -f "$compose_file" -p "$stack_name" \
    exec -T "$container_name" php -r '
      $host = getenv("DB_HOST") ?: "ladock_mysql";
      $port = getenv("DB_PORT") ?: "3306";
      $database = getenv("DB_DATABASE");
      $username = getenv("DB_USERNAME");
      $password = getenv("DB_PASSWORD");
      if (!$database || !$username) {
        fwrite(STDERR, "DB_DATABASE atau DB_USERNAME tidak tersedia di environment container.\n");
        exit(2);
      }
      try {
        new PDO("mysql:host={$host};port={$port};dbname={$database};charset=utf8mb4", $username, $password);
      } catch (Exception $error) {
        fwrite(STDERR, "Koneksi PDO gagal: " . $error->getMessage() . "\n");
        exit(1);
      }
    '; then
    echo "❌ Koneksi database service '$service_name' gagal; deployment dihentikan." >&2
    return 1
  fi
}

report_skipped_ports() {
  local skipped
  skipped="$(python3 -c 'import json, sys; print(", ".join(map(str, json.load(sys.stdin)["skipped"])))')"
  [[ -z "$skipped" ]] || info "Port terpakai/dikecualikan dan dilewati: $skipped"
}

ARCHIVE_BACKUP_ROOT=""

backup_archive_deployment() {
  local slug="$1" app_dir="$2" db_dir="$3" env_file db_name
  local -A seen_databases=()
  local -a env_files=(
    "$app_dir/.env"
    "$app_dir/src/.env"
    "$app_dir/.credentials.env"
    "$app_dir/apps"/*/.env
    "$app_dir/apps"/*/src/.env
    "$app_dir/apps"/*/.credentials.env
  )

  mkdir -p "$SCRIPT_DIR/docker/backups/deployments"
  ARCHIVE_BACKUP_ROOT="$(mktemp -d "$SCRIPT_DIR/docker/backups/deployments/${slug}_$(date +%Y%m%d_%H%M%S)_XXXXXX")"
  log "Membuat backup deployment lama di: $ARCHIVE_BACKUP_ROOT"

  for env_file in "${env_files[@]}"; do
    [[ -f "$env_file" ]] || continue
    if [[ "$env_file" == *".credentials.env" ]]; then
      db_name="$(read_env_value "$env_file" DB_NAME)"
    else
      db_name="$(read_env_value "$env_file" DB_DATABASE)"
    fi
    [[ -n "$db_name" ]] || continue
    if [[ ! "$db_name" =~ ^[A-Za-z0-9_]+$ ]]; then
      echo "❌ Nama database lama tidak valid; backup dan penggantian dibatalkan." >&2
      return 1
    fi
    [[ -n "${seen_databases[$db_name]:-}" ]] && continue
    seen_databases["$db_name"]=1
    "$SCRIPTS_DIR/db_dump.sh" "$slug" "$db_name" "$ARCHIVE_BACKUP_ROOT/live-databases/$db_name"
  done

  if [[ ${#seen_databases[@]} -eq 0 ]]; then
    info "Nama database tidak ditemukan; dump SQL lokal tetap akan diamankan."
  fi

  bash "$SCRIPT_DIR/destroy.sh" "$app_dir"

  if [[ -e "$app_dir" ]] && ! mv "$app_dir" "$ARCHIVE_BACKUP_ROOT/app"; then
    echo "❌ Gagal memindahkan deployment lama ke folder backup." >&2
    return 1
  fi
  if [[ -e "$db_dir" ]] && ! mv "$db_dir" "$ARCHIVE_BACKUP_ROOT/local-database-dumps"; then
    if [[ -e "$ARCHIVE_BACKUP_ROOT/app" ]]; then
      mv "$ARCHIVE_BACKUP_ROOT/app" "$app_dir"
    fi
    echo "❌ Gagal memindahkan dump SQL lama; deployment lama dipulihkan." >&2
    return 1
  fi
  if [[ ${#seen_databases[@]} -eq 0 ]]; then
    info "Backup source dan dump SQL lokal selesai."
  else
    info "Backup source, dump SQL lokal, dan database aktif selesai."
  fi
}

restore_archive_backup() {
  local app_dir="$1" db_dir="$2" slug="$3"
  [[ -n "$ARCHIVE_BACKUP_ROOT" ]] || return 0

  if [[ -e "$app_dir" ]]; then
    mv "$app_dir" "$ARCHIVE_BACKUP_ROOT/failed-extraction"
  fi
  if [[ -e "$db_dir" ]]; then
    mv "$db_dir" "$ARCHIVE_BACKUP_ROOT/failed-local-database-dumps"
  fi
  if [[ -e "$ARCHIVE_BACKUP_ROOT/app" ]]; then
    mv "$ARCHIVE_BACKUP_ROOT/app" "$app_dir"
  fi
  if [[ -e "$ARCHIVE_BACKUP_ROOT/local-database-dumps" ]]; then
    mv "$ARCHIVE_BACKUP_ROOT/local-database-dumps" "$db_dir"
  fi
  if [[ -f "$app_dir/docker-compose.yml" ]] &&
      ! (cd "$app_dir" && $DC -f docker-compose.yml -p "${slug}_app_stack" up -d); then
    echo "⚠️  Source lama sudah dipulihkan, tetapi container gagal dijalankan kembali." >&2
  fi
  echo "⚠️  Ekstraksi gagal; source deployment lama dipulihkan dari $ARCHIVE_BACKUP_ROOT." >&2
}

acquire_project_lock() {
  local slug="$1" lock_key lock_file
  if [[ -z "$slug" ]]; then
    echo "❌ Slug project kosong; deploy dibatalkan demi mencegah duplikasi." >&2
    return 1
  fi
  [[ "$LOCKED_PROJECT_SLUG" == "$slug" ]] && return 0
  if ! command -v flock >/dev/null 2>&1; then
    echo "❌ Perintah flock tidak ditemukan; deploy dibatalkan demi mencegah deployment bersamaan." >&2
    return 1
  fi
  lock_key="$(python3 -c 'import hashlib, sys; print(hashlib.sha256("\0".join(sys.argv[1:]).encode()).hexdigest())' \
    "$SCRIPT_DIR" "$DEFAULT_DEPLOY_ROOT" "$slug")"
  mkdir -p /tmp/ladock-deploy-locks
  lock_file="/tmp/ladock-deploy-locks/${lock_key}.lock"
  exec {PROJECT_LOCK_FD}>"$lock_file"
  if ! flock -n "$PROJECT_LOCK_FD"; then
    echo "❌ Deploy project '$slug' sedang berjalan di proses lain; deployment duplikat dibatalkan." >&2
    return 1
  fi
  LOCKED_PROJECT_SLUG="$slug"
}

check_duplicate_deploy() {
  local slug="$1" container_names guard_result deployed
  [[ "$CHECK_ONLY" -eq 1 ]] && return 0
  acquire_project_lock "$slug"
  if [[ "$REPLACE_EXISTING" -eq 1 ]]; then
    log "Mode replace aktif untuk project '$slug'; deployment yang ada akan diperbarui, bukan diduplikasi."
    return 0
  fi
  if [[ "$RESUME_EXISTING" -eq 1 ]]; then
    log "Melanjutkan checkpoint project '$slug'; pemeriksaan duplikat dilewati untuk target yang sama."
    return 0
  fi
  if ! container_names="$(docker ps -a --format '{{.Names}}')"; then
    echo "❌ Gagal memeriksa container Docker; deploy dibatalkan demi mencegah duplikasi." >&2
    return 1
  fi
  if ! guard_result="$(
    printf '%s\n' "$container_names" |
      python3 "$SCRIPTS_DIR/check_duplicate_deploy.py" \
        --slug "$slug" \
        --deploy-root "$DEFAULT_DEPLOY_ROOT" \
        --legacy-root "$SCRIPT_DIR/docker"
  )"; then
    echo "❌ Gagal memeriksa status deployment project '$slug'." >&2
    return 1
  fi
  deployed="$(python3 -c 'import json, sys; print(str(json.load(sys.stdin)["deployed"]).lower())' <<<"$guard_result")"
  if [[ "$deployed" == "true" ]]; then
    echo "❌ Project '$slug' sudah pernah di-deploy. Gunakan --replace-existing jika memang ingin menggantinya; deployment arsip akan di-backup terlebih dahulu." >&2
    return 1
  fi
}

stop_existing_container() {
  local container_name="$1" state
  if docker inspect "$container_name" >/dev/null 2>&1; then
    state="$(docker inspect --format '{{.State.Status}}' "$container_name")"
    if [[ "$state" == "running" || "$state" == "restarting" || "$state" == "paused" ]]; then
      log "Menghentikan container lama '$container_name' sebelum memilih port..."
      docker stop "$container_name" >/dev/null
    fi
  fi
}

# ── Cek Dependensi Sistem ─────────────────────────────────────────────────────
if ! command -v python3 >/dev/null 2>&1; then
  echo "❌ python3 tidak ditemukan. Mohon install python3."
  exit 1
fi

if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  DC="docker-compose"
else
  echo "❌ Docker Compose tidak ditemukan."
  exit 1
fi

# ── Ekstraksi Arsip (.zip / .tar.gz / .tgz) ───────────────────────────────────
if [[ -n "$ARCHIVE_FILE" ]]; then
  ladock_progress 5 "Memeriksa arsip"
  if [[ ! -f "$ARCHIVE_FILE" ]]; then
    echo "❌ File arsip tidak ditemukan: $ARCHIVE_FILE" >&2
    exit 1
  fi
  ARCHIVE_FILE="$(cd "$(dirname "$ARCHIVE_FILE")" && pwd)/$(basename "$ARCHIVE_FILE")"

  if [[ -z "$ARCHIVE_DEST" ]]; then
    ARCHIVE_BASE="$(basename "$ARCHIVE_FILE")"
    for ext in ".tar.gz" ".tgz" ".zip" ".tar.bz2" ".tar"; do
      if [[ "$ARCHIVE_BASE" == *"$ext" ]]; then
        ARCHIVE_BASE="${ARCHIVE_BASE%"$ext"}"
        break
      fi
    done
    if [[ "$ARCHIVE_FILE" == "$SCRIPT_DIR/uploads/"* && "$ARCHIVE_BASE" =~ ^[[:xdigit:]]{16}_(.*)$ ]]; then
      ARCHIVE_BASE="${BASH_REMATCH[1]}"
    fi
    ARCHIVE_BASE="${ARCHIVE_BASE#cpmove-}"
    # Gunakan DEFAULT_DEPLOY_ROOT jika ada
    if [[ -d "$DEFAULT_DEPLOY_ROOT" || "$DEFAULT_DEPLOY_ROOT" == /* ]]; then
      mkdir -p "$DEFAULT_DEPLOY_ROOT"
      ARCHIVE_DEST="$DEFAULT_DEPLOY_ROOT/${ARCHIVE_BASE}"
    else
      ARCHIVE_DEST="$(dirname "$ARCHIVE_FILE")/${ARCHIVE_BASE}"
    fi
  fi

  ARCHIVE_DEST="$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$ARCHIVE_DEST")"
  RAW_EXTRACT_APP="$(basename "$ARCHIVE_DEST")"
  CLEAN_EXTRACT_APP="$(echo "$RAW_EXTRACT_APP" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g' | sed -E 's/^_+|_+$//g')"
  check_duplicate_deploy "$CLEAN_EXTRACT_APP"
  CENTRAL_DB_DIR="$SCRIPT_DIR/mysql/db/$CLEAN_EXTRACT_APP"
  if [[ "$REPLACE_EXISTING" -eq 1 ]]; then
    backup_archive_deployment "$CLEAN_EXTRACT_APP" "$ARCHIVE_DEST" "$CENTRAL_DB_DIR"
  elif [[ "$RESUME_EXISTING" -eq 0 && -e "$ARCHIVE_DEST" ]]; then
    echo "❌ Folder tujuan arsip sudah ada: $ARCHIVE_DEST. Pilih tujuan baru agar data tidak tertimpa." >&2
    exit 1
  fi
  mkdir -p "$CENTRAL_DB_DIR"

  log "Checkpoint: target arsip lolos pemeriksaan dan siap diekstrak."
  log "Mengekstrak dan memvalidasi arsip ($ARCHIVE_FILE)..."
  ladock_progress 15 "Mengekstrak arsip"
  if ! PROJECT_PATH="$(python3 "$SCRIPTS_DIR/extract_archive.py" "$ARCHIVE_FILE" "$ARCHIVE_DEST" "$CENTRAL_DB_DIR")"; then
    restore_archive_backup "$ARCHIVE_DEST" "$CENTRAL_DB_DIR" "$CLEAN_EXTRACT_APP"
    echo "❌ Gagal mengekstrak arsip." >&2
    exit 1
  fi

  if [[ -z "$PROJECT_PATH" || ! -d "$PROJECT_PATH" ]]; then
    restore_archive_backup "$ARCHIVE_DEST" "$CENTRAL_DB_DIR" "$CLEAN_EXTRACT_APP"
    echo "❌ Gagal mengekstrak arsip." >&2
    exit 1
  fi
  log "Folder project hasil ekstraksi: $PROJECT_PATH"
fi

# ── Auto-find project jika path kosong ─────────────────────────────────────────
if [[ -z "$PROJECT_PATH" ]]; then
  log "Project path tidak diisi, memindai direktori saat ini ($(pwd))..."
  mapfile -t FOUND < <(python3 "$SCRIPTS_DIR/find_laravel_projects.py" "$(pwd)")
  if [[ ${#FOUND[@]} -eq 0 ]]; then
    echo "Tidak ditemukan project di bawah $(pwd)."
    usage; exit 1
  elif [[ ${#FOUND[@]} -eq 1 ]]; then
    PROJECT_PATH="${FOUND[0]}"
    log "Ditemukan 1 project: $PROJECT_PATH"
  else
    echo "Ditemukan beberapa project, pilih salah satu:"
    select p in "${FOUND[@]}"; do
      [[ -n "$p" ]] && PROJECT_PATH="$p" && break
    done
  fi
fi

[[ -z "$PROJECT_PATH" ]] && usage && exit 1
[[ ! -d "$PROJECT_PATH" ]] && echo "❌ Direktori tidak ditemukan: $PROJECT_PATH" && exit 1
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd)"

# ── Deteksi Mode Deployment (Monolith vs Microservices) ───────────────────────
MICROSERVICE_LIST_RAW=""
if [[ "$DEPLOY_MODE" != "monolith" ]]; then
  MICROSERVICE_LIST_RAW="$(python3 "$SCRIPTS_DIR/find_microservices.py" "$PROJECT_PATH" "$MAX_DEPTH" 2>/dev/null || true)"
  SVC_COUNT=$(echo "$MICROSERVICE_LIST_RAW" | grep -c $'\t' || true)

  if [[ -z "$DEPLOY_MODE" ]]; then
    if [[ "$SVC_COUNT" -ge 2 ]]; then
      DEPLOY_MODE="microservice"
    else
      DEPLOY_MODE="monolith"
    fi
  fi
fi

RAW_NAME="$(basename "$PROJECT_PATH")"
PROJECT_NAME="$(echo "$RAW_NAME" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/_/g' | sed -E 's/^_+|_+$//g')"
if [[ -z "$PROJECT_NAME" ]]; then
  echo "❌ Nama project tidak valid setelah normalisasi: '$RAW_NAME'." >&2
  exit 1
fi

PROJECT_CPANEL_META_DIR=""
if [[ -d "$PROJECT_PATH/.cpanel_metadata" ]]; then
  PROJECT_CPANEL_META_DIR="$PROJECT_PATH/.cpanel_metadata"
elif [[ -n "$ARCHIVE_DEST" && -d "$ARCHIVE_DEST/.cpanel_metadata" ]]; then
  PROJECT_CPANEL_META_DIR="$ARCHIVE_DEST/.cpanel_metadata"
fi

MONOLITH_CHECK_ARGS=(--project-path "$PROJECT_PATH" --project-name "$PROJECT_NAME")
[[ -d "$SCRIPT_DIR/mysql/db/$PROJECT_NAME" ]] && MONOLITH_CHECK_ARGS+=(--db-dumps-dir "$SCRIPT_DIR/mysql/db/$PROJECT_NAME")
[[ -n "$INCLUDE_SERVICES" ]] && MONOLITH_CHECK_ARGS+=(--include "$INCLUDE_SERVICES")
[[ -n "$EXCLUDE_SERVICES" ]] && MONOLITH_CHECK_ARGS+=(--exclude "$EXCLUDE_SERVICES")
[[ "$DEPLOY_ALL_SERVICES" -eq 1 ]] && MONOLITH_CHECK_ARGS+=(--all)

CPANEL_MAIN_DOMAIN=""
CPANEL_ROOT_ACTIVE=0
if [[ "$DEPLOY_MODE" == "monolith" && -n "$PROJECT_CPANEL_META_DIR" ]]; then
  MONOLITH_CHECK_ARGS+=(--services "root_web:$PROJECT_PATH" --cpanel-meta "$PROJECT_CPANEL_META_DIR")
  MONOLITH_USAGE_JSON="$(python3 "$SCRIPTS_DIR/check_service_usage.py" "${MONOLITH_CHECK_ARGS[@]}" --json)"
  mapfile -t CPANEL_ROOT_STATUS < <(python3 -c '
import json, sys
for service in json.load(sys.stdin):
    if service.get("name") == "root_web":
        print("1" if service.get("is_used") else "0")
        print(service.get("details", {}).get("domain") or "")
        break
' <<<"$MONOLITH_USAGE_JSON")
  CPANEL_ROOT_ACTIVE="${CPANEL_ROOT_STATUS[0]:-0}"
  CPANEL_MAIN_DOMAIN="${CPANEL_ROOT_STATUS[1]:-}"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  if [[ "$DEPLOY_MODE" == "monolith" ]]; then
    python3 "$SCRIPTS_DIR/check_service_usage.py" "${MONOLITH_CHECK_ARGS[@]}" --report
  else
    CHECK_ARGS=(--project-path "$PROJECT_PATH" --project-name "$PROJECT_NAME")
    [[ -d "$PROJECT_PATH/.cpanel_metadata" ]] && CHECK_ARGS+=(--cpanel-meta "$PROJECT_PATH/.cpanel_metadata")
    [[ -d "$SCRIPT_DIR/mysql/db/$PROJECT_NAME" ]] && CHECK_ARGS+=(--db-dumps-dir "$SCRIPT_DIR/mysql/db/$PROJECT_NAME")
    [[ -n "$INCLUDE_SERVICES" ]] && CHECK_ARGS+=(--include "$INCLUDE_SERVICES")
    [[ -n "$EXCLUDE_SERVICES" ]] && CHECK_ARGS+=(--exclude "$EXCLUDE_SERVICES")
    [[ "$DEPLOY_ALL_SERVICES" -eq 1 ]] && CHECK_ARGS+=(--all)
    python3 "$SCRIPTS_DIR/check_service_usage.py" "${CHECK_ARGS[@]}" --report
  fi
  log "Mode --check-only selesai."
  exit 0
fi
# Archive targets are checked before extraction; copied Compose files are source content.
if [[ -z "$ARCHIVE_FILE" ]]; then
  check_duplicate_deploy "$PROJECT_NAME"
  log "Checkpoint: target project lolos pemeriksaan deployment."
fi
if [[ "$DEPLOY_MODE" == "monolith" && -n "$PROJECT_CPANEL_META_DIR" ]]; then
  python3 "$SCRIPTS_DIR/check_service_usage.py" "${MONOLITH_CHECK_ARGS[@]}" --report
  if [[ "$CPANEL_ROOT_ACTIVE" -ne 1 ]]; then
    echo "❌ Service root_web tidak terdeteksi aktif; deployment dibatalkan." >&2
    echo "   Gunakan --all-services hanya jika memang ingin memaksa deployment." >&2
    exit 1
  fi
fi

# ==============================================================================
# ██████████████████████  MODE MONOLITH  █████████████████████████████████████
# ==============================================================================
if [[ "$DEPLOY_MODE" == "monolith" ]]; then
  ladock_progress 25 "Menyiapkan struktur project"

  stop_existing_container "${PROJECT_NAME}_app"
  stop_existing_container "app_${PROJECT_NAME}"
  stop_existing_container "${PROJECT_NAME}_gateway"
  stop_existing_container "gateway_${PROJECT_NAME}"

  PORT_START="${HTTP_PORT:-$DEFAULT_MONOLITH_PORT}"
  PORT_RESULT="$(find_available_ports "$PORT_START" 1)"
  report_skipped_ports <<<"$PORT_RESULT"
  HTTP_PORT="$(printf '%s' "$PORT_RESULT" | read_selected_ports)"
  GATEWAY_PORT=""
  info "Port HTTP dipilih: $HTTP_PORT (port terpakai dilewati otomatis)."

  # ── Pusatkan semua aplikasi ke folder docker/apps/<app_name>/ ──────────────
  TARGET_DEPLOY_DIR="$DEFAULT_DEPLOY_ROOT/$PROJECT_NAME"
  LEGACY_DEPLOY_DIR="$SCRIPT_DIR/docker/$PROJECT_NAME"
  if [[ ! -e "$TARGET_DEPLOY_DIR" && -d "$LEGACY_DEPLOY_DIR" ]]; then
    log "Memindahkan deployment lama ke struktur docker/apps/..."
    mkdir -p "$(dirname "$TARGET_DEPLOY_DIR")"
    mv "$LEGACY_DEPLOY_DIR" "$TARGET_DEPLOY_DIR"
    if [[ "$PROJECT_PATH" == "$LEGACY_DEPLOY_DIR" || "$PROJECT_PATH" == "$LEGACY_DEPLOY_DIR/src" ]]; then
      PROJECT_PATH="$TARGET_DEPLOY_DIR${PROJECT_PATH#"$LEGACY_DEPLOY_DIR"}"
    fi
  fi
  if [[ "$PROJECT_PATH" != "$TARGET_DEPLOY_DIR" && "$PROJECT_PATH" != "$TARGET_DEPLOY_DIR/src" ]]; then
    log "Menata & menyalin project ke direktori terpusat: $TARGET_DEPLOY_DIR ..."
    mkdir -p "$TARGET_DEPLOY_DIR/src"
    if [[ -d "$PROJECT_PATH/src" ]]; then
      cp -a "$PROJECT_PATH/src/." "$TARGET_DEPLOY_DIR/src/"
      if [[ -f "$PROJECT_PATH/Dockerfile" && ! -f "$TARGET_DEPLOY_DIR/src/Dockerfile" ]] && \
        ! grep -Eq '^# (LaDock.*Universal PHP \+ Apache Application Image|Generated by LaDock)' "$PROJECT_PATH/Dockerfile"; then
        cp "$PROJECT_PATH/Dockerfile" "$TARGET_DEPLOY_DIR/src/Dockerfile"
      fi
    else
      # Salin berkas project selain .git, logs, docker-compose ke src/
      for f in "$PROJECT_PATH"/* "$PROJECT_PATH"/.[!.]* "$PROJECT_PATH"/..?*; do
        [[ ! -e "$f" ]] && continue
        b="$(basename "$f")"
        if [[ "$b" != ".git" && "$b" != "logs" && "$b" != "docker-compose.yml" ]] && \
          { [[ "$b" != "Dockerfile" ]] || ! grep -Eq '^# (LaDock.*Universal PHP \+ Apache Application Image|Generated by LaDock)' "$f"; }; then
          cp -a "$f" "$TARGET_DEPLOY_DIR/src/" 2>/dev/null || true
        fi
      done
    fi
    PROJECT_PATH="$TARGET_DEPLOY_DIR"
  fi

  # ── Restrukturisasi Folder Deployment: docker/apps/<app_name>/ ─────────────
  SRC_DIR="$PROJECT_PATH/src"
  if [[ ! -d "$SRC_DIR" ]]; then
    log "Menata struktur folder ke layout standar (memindahkan source code ke 'src/')..."
    mkdir -p "$SRC_DIR"
    for item in "$PROJECT_PATH"/* "$PROJECT_PATH"/.[!.]* "$PROJECT_PATH"/..?*; do
      [[ ! -e "$item" ]] && continue
      base="$(basename "$item")"
      if [[ "$base" != "src" && "$base" != ".git" && "$base" != "mysql" && "$base" != "logs" && \
            "$base" != "docker-compose.yml" && "$base" != "Dockerfile" && "$base" != "apache-vhost.conf" && \
            "$base" != "stack.json" && "$base" != ".ladock-runtime.json" && \
            "$base" != ".dockerignore" && "$base" != ".credentials.env" ]]; then
        mv "$item" "$SRC_DIR/" 2>/dev/null || true
      fi
    done
  fi

  cd "$SRC_DIR"
  if [[ ! -f .env ]]; then
    touch .env
  fi
  APP_ENV_FILE="$SRC_DIR/.env"

  # Hapus file legacy / hidden Docker lama jika ada
  rm -rf "$PROJECT_PATH/.docker" "$PROJECT_PATH/.docker-compose-app.yml" "$PROJECT_PATH/.docker-compose-db.yml" "$PROJECT_PATH/.docker-compose.yml"

  # Buat direktori logs
  mkdir -p "$PROJECT_PATH/logs"

  # ── Deteksi Stack & Dependencies (stack.json) ──────────────────────────────
  log "Mendeteksi stack, runtime, ekstensi, dan dependensi..."
  ladock_progress 35 "Mendeteksi stack dan runtime"
  if [[ -f "$PROJECT_PATH/Dockerfile" && ! -f "$SRC_DIR/Dockerfile" ]] && \
    ! grep -Eq '^# (LaDock.*Universal PHP \+ Apache Application Image|Generated by LaDock)' "$PROJECT_PATH/Dockerfile"; then
    cp "$PROJECT_PATH/Dockerfile" "$SRC_DIR/Dockerfile"
  fi
  python3 "$SCRIPTS_DIR/detect_stack.py" "$SRC_DIR" --output "$PROJECT_PATH/stack.json"
  RUNTIME_METADATA="$PROJECT_PATH/.ladock-runtime.json"
  python3 "$SCRIPTS_DIR/runtime_build.py" \
    --stack "$PROJECT_PATH/stack.json" \
    --source "$SRC_DIR" \
    --metadata "$RUNTIME_METADATA"
  
  STACK_LANGUAGE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("primary_language", "Unknown"))' "$PROJECT_PATH/stack.json")"
  STACK_RUNTIME_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("runtime_version", "Unknown"))' "$PROJECT_PATH/stack.json")"
  STACK_RUNTIME_SOURCE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("runtime_version_source", "unknown"))' "$PROJECT_PATH/stack.json")"
  RUNTIME_CONTAINER_PORT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["container_port"])' "$RUNTIME_METADATA")"
  CUSTOM_DOCKERFILE="$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["custom_dockerfile"]).lower())' "$RUNTIME_METADATA")"

  if [[ -z "$PHP_VERSION_PARAM" ]]; then
    if [[ "$STACK_LANGUAGE" == "PHP" && "$CUSTOM_DOCKERFILE" != "true" ]]; then
      PHP_VERSION="$STACK_RUNTIME_VERSION"
    else
      PHP_VERSION="8.2"
    fi
  else
    PHP_VERSION="$PHP_VERSION_PARAM"
  fi

  COMPOSER_VERSION="$(python3 "$SCRIPTS_DIR/select_composer_version.py" "$PHP_VERSION")"

  hr
  echo " Mode          : MONOLITH (Clean Structure)"
  echo " Project       : $PROJECT_NAME"
  echo " Path          : $PROJECT_PATH"
  echo " Source (src)  : $SRC_DIR"
  echo " Web Server    : Apache"
  echo " HTTP Port     : $HTTP_PORT"
  echo " MySQL Host    : 127.0.0.1 (Data lokal: $SCRIPT_DIR/docker/db/ladock_mysql/data)"
  echo " MySQL Port    : $DB_PORT"
  echo " Detected Runtime: $STACK_LANGUAGE $STACK_RUNTIME_VERSION ($STACK_RUNTIME_SOURCE)"
  echo " Container Port: $RUNTIME_CONTAINER_PORT"
  if [[ "$CUSTOM_DOCKERFILE" == "true" ]]; then
    echo " Build Runtime : Dockerfile proyek (port internal $RUNTIME_CONTAINER_PORT)"
  elif [[ "$STACK_LANGUAGE" != "PHP" ]]; then
    echo " Build Runtime : $STACK_LANGUAGE $STACK_RUNTIME_VERSION (port internal $RUNTIME_CONTAINER_PORT)"
  else
    echo " PHP Version   : $PHP_VERSION"
  fi
  echo " Stack Spec    : $PROJECT_PATH/stack.json"
  hr

  # ── Siapkan Folder Database & Backup Lokal ────────────────────────────────
  CENTRAL_DB_DIR="$SCRIPT_DIR/mysql/db/$PROJECT_NAME"
  mkdir -p "$CENTRAL_DB_DIR"

  # Pindahkan dump .sql yang mungkin ada di src/ atau root ke mysql/db/<app_name>/
  find "$SRC_DIR" "$PROJECT_PATH" -maxdepth 2 -type f -name "*.sql" 2>/dev/null | while read -r sql_found; do
    if [[ ! "$sql_found" =~ /mysql/db/ ]]; then
      dest_sql="$CENTRAL_DB_DIR/$(basename "$sql_found")"
      [[ ! -f "$dest_sql" ]] && cp "$sql_found" "$dest_sql" && rm -f "$sql_found" || true
    fi
  done

  # ── Kredensial Database ────────────────────────────────────────────────────
  CREDS_FILE="$PROJECT_PATH/.credentials.env"
  FRESH_DEPLOY=0
  if [[ -f "$CREDS_FILE" ]]; then
    log "Menggunakan kredensial DB yang terdeteksi di .env; kredensial tersimpan menjadi fallback..."
  else
    FRESH_DEPLOY=1
    log "Membaca kredensial DB yang sudah ada atau membuat hanya nilai yang belum tersedia..."
  fi
  STORED_DB_NAME="$(read_env_value "$CREDS_FILE" DB_NAME)"
  STORED_DB_USER="$(read_env_value "$CREDS_FILE" DB_USER)"
  STORED_DB_PASS="$(read_env_value "$CREDS_FILE" DB_PASS)"
  DB_ROOT_PASS="$(read_env_value "$CREDS_FILE" DB_ROOT_PASS)"
  ENV_DB_NAME="$(read_env_value "$APP_ENV_FILE" DB_DATABASE)"
  ENV_DB_USER="$(read_env_value "$APP_ENV_FILE" DB_USERNAME)"
  [[ -n "$ENV_DB_USER" ]] || ENV_DB_USER="$(read_env_value "$APP_ENV_FILE" DB_USER)"
  ENV_DB_PASS="$(read_env_value "$APP_ENV_FILE" DB_PASSWORD)"

  DB_NAME="${ENV_DB_NAME:-${STORED_DB_NAME:-${PROJECT_NAME}_db}}"
  SHORT_NAME="$(echo "$PROJECT_NAME" | cut -c1-20)"
  DB_USER="${ENV_DB_USER:-${STORED_DB_USER:-${SHORT_NAME}_user}}"
  DB_PASS="${ENV_DB_PASS:-${STORED_DB_PASS:-$(openssl rand -hex 12)}}"
  DB_ROOT_PASS="${DB_ROOT_PASS:-$(openssl rand -hex 12)}"
  : >> "$CREDS_FILE"
  set_clean_env "$CREDS_FILE" DB_NAME "$DB_NAME"
  set_clean_env "$CREDS_FILE" DB_USER "$DB_USER"
  set_clean_env "$CREDS_FILE" DB_PASS "$DB_PASS"
  set_clean_env "$CREDS_FILE" DB_ROOT_PASS "$DB_ROOT_PASS"
  chmod 600 "$CREDS_FILE"
  if [[ ! "$DB_NAME" =~ ^[A-Za-z0-9_]+$ || -z "$DB_USER" || "$DB_USER" == *$'\n'* || "$DB_PASS" == *$'\n'* ]]; then
    echo "❌ DB_DATABASE harus memakai huruf, angka, atau underscore; user/password tidak boleh kosong atau berisi baris baru." >&2
    exit 1
  fi

  # ── Memastikan Database Sentral Aktif ──────────────────────────────────────
  "$SCRIPT_DIR/central_db.sh" start

  if [[ -f "$CENTRAL_ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CENTRAL_ENV_FILE"
  fi
  CENTRAL_DB_CONTAINER="${LADOCK_DB_CONTAINER:-ladock_mysql}"
  CENTRAL_DB_PORT="${LADOCK_DB_PORT:-$DEFAULT_DB_PORT}"
  CENTRAL_DB_ROOT_PASS="${LADOCK_DB_ROOT_PASS:-3baa6e5d124af02611fd0efb79ae292d}"
  CENTRAL_DB_NETWORK="${LADOCK_NET:-ladock_net}"
  DB_PORT="$CENTRAL_DB_PORT"

  # ── Render File Deployment Bersih di Root Project ─────────────────────────
  log "Menyiapkan file deployment berdasarkan runtime proyek..."
  cp "$TEMPLATE_DIR/.dockerignore" "$PROJECT_PATH/.dockerignore"

  if [[ "$STACK_LANGUAGE" == "PHP" && "$CUSTOM_DOCKERFILE" != "true" ]]; then
    cp "$TEMPLATE_DIR/Dockerfile" "$PROJECT_PATH/Dockerfile"
    DOC_ROOT="/var/www/public"
    if [[ ! -d "$SRC_DIR/public" ]] || [[ -f "$SRC_DIR/index.php" && ! -f "$SRC_DIR/public/index.php" ]]; then
      DOC_ROOT="/var/www"
    fi

    sed -e "s/__PROJECT__/$PROJECT_NAME/g" \
        -e "s|__DOCUMENT_ROOT__|$DOC_ROOT|g" \
        "$TEMPLATE_DIR/apache-vhost.conf.tpl" > "$PROJECT_PATH/apache-vhost.conf"

    sed -e "s/__PROJECT__/$PROJECT_NAME/g" \
        -e "s/__HTTP_PORT__/$HTTP_PORT/g" \
        -e "s/__MEMORY_LIMIT__/$MEMORY_LIMIT/g" \
        -e "s/__PHP_VERSION__/$PHP_VERSION/g" \
        -e "s/__COMPOSER_VERSION__/$COMPOSER_VERSION/g" \
        -e "s/__CENTRAL_DB_NETWORK__/$CENTRAL_DB_NETWORK/g" \
        "$TEMPLATE_DIR/docker-compose-app.yml.tpl" > "$PROJECT_PATH/docker-compose.yml"
  else
    python3 "$SCRIPTS_DIR/generate_runtime_compose.py" \
      --project "$PROJECT_NAME" \
      --http-port "$HTTP_PORT" \
      --memory-limit "$MEMORY_LIMIT" \
      --runtime "$RUNTIME_METADATA" \
      --central-db-network "$CENTRAL_DB_NETWORK" \
      --output "$PROJECT_PATH/docker-compose.yml"
  fi

  # ── Konfigurasi .env (tanpa meninggalkan file .env.bak) ────────────────────
  cd "$SRC_DIR"
  set_clean_env "$SRC_DIR/.env" DB_CONNECTION mysql
  set_clean_env "$SRC_DIR/.env" DB_HOST "$CENTRAL_DB_CONTAINER"
  set_clean_env "$SRC_DIR/.env" DB_PORT 3306
  set_clean_env "$SRC_DIR/.env" DB_DATABASE "$DB_NAME"
  set_clean_env "$SRC_DIR/.env" DB_USERNAME "$DB_USER"
  set_clean_env "$SRC_DIR/.env" DB_PASSWORD "$DB_PASS"
  APP_BASE_URL="http://localhost:${HTTP_PORT}"
  set_clean_env "$SRC_DIR/.env" APP_URL "$APP_BASE_URL"
  set_clean_env "$SRC_DIR/.env" ASSET_URL "$APP_BASE_URL"

  for key in ADMIN_HTTPS FORCE_HTTPS LARAVEL_ADMIN_HTTPS SESSION_SECURE_COOKIE; do
    [[ -n "$(read_env_value "$SRC_DIR/.env" "$key")" ]] && set_clean_env "$SRC_DIR/.env" "$key" false
  done

  for legacy_db_config in \
    "$SRC_DIR/public/lib/includes/database.php" \
    "$SRC_DIR/lib/includes/database.php"; do
    if [[ -f "$legacy_db_config" ]]; then
      log "Mengalihkan konfigurasi ADOdb lama ke driver mysqli dan MySQL sentral..."
      ADO_ARGS=(--config "$legacy_db_config" --env "$SRC_DIR/.env")
      for adodb_driver in \
        "$(dirname "$legacy_db_config")/../adodb/drivers/adodb-mysqli.inc.php" \
        "$SRC_DIR/public/lib/adodb/drivers/adodb-mysqli.inc.php" \
        "$SRC_DIR/lib/adodb/drivers/adodb-mysqli.inc.php"; do
        [[ -f "$adodb_driver" ]] && ADO_ARGS+=(--driver "$adodb_driver")
      done
      for legacy_template_dir in \
        "$SRC_DIR/public/lib/patTemplates" \
        "$SRC_DIR/lib/patTemplates"; do
        [[ -d "$legacy_template_dir" ]] && ADO_ARGS+=(--php-root "$legacy_template_dir")
      done
      for legacy_class_registry in \
        "$SRC_DIR/public/lib/class/load.class.php" \
        "$SRC_DIR/lib/class/load.class.php"; do
        [[ -f "$legacy_class_registry" ]] && ADO_ARGS+=(--registry "$legacy_class_registry")
      done
      python3 "$SCRIPTS_DIR/update_adodb_config.py" "${ADO_ARGS[@]}"
    fi
  done

  python3 "$SCRIPTS_DIR/legacy_db_config.py" adapt \
    --service-dir "$SRC_DIR" \
    --env "$SRC_DIR/.env" \
    --allow-http >/dev/null 2>&1 || true

  # ── Normalisasi Asset & URL Template ──────────────────────────────────────
  if [[ "$STACK_LANGUAGE" == "PHP" && -f "$SCRIPTS_DIR/normalize_assets.py" ]]; then
    log "Memeriksa dan menormalisasi path URL aset statis lokal..."
    python3 "$SCRIPTS_DIR/normalize_assets.py" "$SRC_DIR" || true
  fi

  # Buat salinan .env di root project untuk kemudahan akses
  cp "$SRC_DIR/.env" "$PROJECT_PATH/.env"

  # ── Sample Config Files untuk Native PHP ──────────────────────────────────
  while IFS= read -r sample_file; do
    [ -z "$sample_file" ] && continue
    target_file="$(echo "$sample_file" | sed -E 's/\.(sample|example)(\.php)?$/\2/; s/\.php\.(sample|example)$/.php/')"
    if [ ! -f "$target_file" ]; then
      cp "$sample_file" "$target_file" || true
    fi

    sed -i \
      -e "s/private \$host = .*/private \$host = \"$CENTRAL_DB_CONTAINER\";/" \
      -e "s/private \$port = .*/private \$port = \"3306\";/" \
      -e "s/private \$db_name = .*/private \$db_name = \"$DB_NAME\";/" \
      -e "s/private \$username = .*/private \$username = \"$DB_USER\";/" \
      -e "s/private \$password = .*/private \$password = \"$DB_PASS\";/" \
      -e "s/\$host = .*/\$host = \"$CENTRAL_DB_CONTAINER\";/" \
      -e "s/\$db_name = .*/\$db_name = \"$DB_NAME\";/" \
      -e "s/\$db_user = .*/\$db_user = \"$DB_USER\";/" \
      -e "s/\$db_pass = .*/\$db_pass = \"$DB_PASS\";/" \
      "$target_file" || true
  done < <(
    if [[ "$STACK_LANGUAGE" == "PHP" ]]; then
      find "$SRC_DIR" -type f \( -name "*.sample.php" -o -name "*.example.php" -o -name "*.php.sample" -o -name "*.php.example" \) 2>/dev/null
    fi
  )

  # ── Buat Database & User di DB Sentral ────────────────────────────────────
  log "Memastikan Database '$DB_NAME' & User '$DB_USER' di DB Sentral..."
  ladock_progress 55 "Menyiapkan database"
  SQL_DB_USER="${DB_USER//\\/\\\\}"
  SQL_DB_USER="${SQL_DB_USER//\'/\'\'}"
  SQL_DB_PASS="${DB_PASS//\\/\\\\}"
  SQL_DB_PASS="${SQL_DB_PASS//\'/\'\'}"
  docker exec -i "$CENTRAL_DB_CONTAINER" mysql -uroot -p"$CENTRAL_DB_ROOT_PASS" -e "
    CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
    CREATE USER IF NOT EXISTS '${SQL_DB_USER}'@'%' IDENTIFIED BY '${SQL_DB_PASS}';
    ALTER USER '${SQL_DB_USER}'@'%' IDENTIFIED BY '${SQL_DB_PASS}';
    GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${SQL_DB_USER}'@'%';
    CREATE USER IF NOT EXISTS '${PROJECT_NAME}'@'localhost';
    GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${PROJECT_NAME}'@'localhost';
    FLUSH PRIVILEGES;
  " >/dev/null 2>&1

  log "Membangun image sebelum memperbarui container aplikasi..."
  ladock_progress 65 "Membangun dan menjalankan container"
  cd "$PROJECT_PATH"
  $DC -f docker-compose.yml -p "${PROJECT_NAME}_app_stack" up -d --build --remove-orphans
  if [[ "$STACK_LANGUAGE" == "PHP" && "$CUSTOM_DOCKERFILE" != "true" ]]; then
    verify_php_db_connection \
      "$PROJECT_PATH/docker-compose.yml" \
      "${PROJECT_NAME}_app_stack" \
      "app_${PROJECT_NAME}" \
      "$PROJECT_NAME"
  fi

  # ── Import Dump Database ──────────────────────────────────────────────────
  IS_EMPTY_DB=0
  TABLE_COUNT=$(docker exec -i "$CENTRAL_DB_CONTAINER" mysql -uroot -p"$CENTRAL_DB_ROOT_PASS" -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DB_NAME';" -sN 2>/dev/null || echo "0")
  if [[ "${TABLE_COUNT:-0}" -eq 0 ]]; then
    IS_EMPTY_DB=1
  fi

  SHOULD_IMPORT=0
  [[ $SKIP_IMPORT -eq 0 ]] && { [[ $FRESH_DEPLOY -eq 1 || $FORCE_IMPORT -eq 1 || $IS_EMPTY_DB -eq 1 || -n "$DUMP_FILE" ]] && SHOULD_IMPORT=1; }

  if [[ $SHOULD_IMPORT -eq 1 ]]; then
    log "Memeriksa & mengimpor dump database (.sql) ke DB Sentral..."
    ladock_progress 75 "Mengimpor database"
    DUMP_ARGS=(
      --project-path "$PROJECT_PATH"
      --project-name "$PROJECT_NAME"
      --db-name      "$DB_NAME"
      --db-root-pass "$CENTRAL_DB_ROOT_PASS"
      --db-container "$CENTRAL_DB_CONTAINER"
      --central-db
    )
    [[ -n "$DUMP_FILE" ]] && DUMP_ARGS+=(--dump "$DUMP_FILE")
    python3 "$SCRIPTS_DIR/db_import.py" "${DUMP_ARGS[@]}"

    # Buat backup dokumentasi dan README di folder mysql/db/<app_name>/
    "$SCRIPTS_DIR/db_dump.sh" "$PROJECT_NAME" "$DB_NAME" "$CENTRAL_DB_DIR" >/dev/null 2>&1 || true
  else
    log "Lewati import dump (database tidak kosong)."
  fi

  # ── Setup Dependency & Framework di dalam Container ───────────────────────
  if [[ "$STACK_LANGUAGE" == "PHP" && "$CUSTOM_DOCKERFILE" != "true" ]]; then
    APP_KEY_MISSING=0
    [[ -z "$(read_env_value "$SRC_DIR/.env" APP_KEY)" ]] && APP_KEY_MISSING=1
    log "Menyiapkan dependensi dan cache PHP di dalam container..."
    ladock_progress 85 "Menyiapkan dependensi dan cache"
    $DC -f docker-compose.yml -p "${PROJECT_NAME}_app_stack" exec -T "app_${PROJECT_NAME}" bash -c "
    set -euo pipefail
    if [ -f composer.json ]; then
      if ! composer install --no-interaction --prefer-dist --optimize-autoloader 2>&1 | tee /tmp/composer_output; then
        if grep -q 'does not satisfy' /tmp/composer_output; then
          echo '⚠️  Dependencies tidak kompatibel, menjalankan composer update...'
          composer update --no-interaction --prefer-dist --optimize-autoloader || \
            composer update --no-interaction --prefer-dist --optimize-autoloader --ignore-platform-reqs
        elif grep -Fq 'composer.lock was generated before the allow-plugins security feature' /tmp/composer_output; then
          echo '⚠️  Lockfile Composer lama terdeteksi; memeriksa plugin legacy yang dikenal...'
          if ! grep -Fq '\"name\": \"composer/package-versions-deprecated\"' composer.lock; then
            echo 'Plugin legacy composer/package-versions-deprecated tidak ditemukan di composer.lock; tidak ada plugin yang diizinkan otomatis.' >&2
            exit 1
          fi
          composer config --no-plugins allow-plugins.composer/package-versions-deprecated true
          composer update --lock --no-install --no-scripts --no-plugins --no-interaction --ignore-platform-reqs
          if ! composer install --no-interaction --prefer-dist --optimize-autoloader; then
            echo '⚠️  Composer install memerlukan kompatibilitas platform tambahan, mencoba dengan --ignore-platform-reqs...'
            composer install --no-interaction --prefer-dist --optimize-autoloader --ignore-platform-reqs
          fi
        elif grep -Eqi '(requires ext-|missing from your system|does not contain a compatible set of packages)' /tmp/composer_output; then
          echo '⚠️  Platform requirements tidak terpenuhi sepenuhnya, mencoba dengan --ignore-platform-reqs...'
          composer install --no-interaction --prefer-dist --optimize-autoloader --ignore-platform-reqs || \
            composer update --no-interaction --prefer-dist --optimize-autoloader --ignore-platform-reqs
        else
          echo '⚠️  Composer install standar gagal, mencoba fallback dengan --ignore-platform-reqs...'
          composer install --no-interaction --prefer-dist --optimize-autoloader --ignore-platform-reqs || \
            composer install --no-interaction --prefer-dist --optimize-autoloader --no-scripts || exit 1
        fi
      fi
    fi
    "
    if [[ -f "$SRC_DIR/artisan" ]]; then
      $DC -f docker-compose.yml -p "${PROJECT_NAME}_app_stack" \
        exec -T "app_${PROJECT_NAME}" bash -s -- "$APP_KEY_MISSING" \
        < "$SCRIPTS_DIR/laravel_maintenance.sh"
    fi
  fi

  echo ""
  hr
  ladock_progress 100 "Deployment selesai"
  echo " ✓ DEPLOY BERHASIL — Aplikasi '$PROJECT_NAME' sudah aktif!"
  echo " Akses Web    : http://localhost:$HTTP_PORT"
  echo " Runtime      : $STACK_LANGUAGE $STACK_RUNTIME_VERSION"
  echo " Lokasi App   : $PROJECT_PATH"
  echo " Source Code  : $SRC_DIR"
  echo " DB Sentral   : 127.0.0.1:$CENTRAL_DB_PORT (Container: $CENTRAL_DB_CONTAINER)"
  echo "   DB Name    : $DB_NAME"
  echo "   DB User    : $DB_USER"
  echo "   DB Creds   : disimpan di $CREDS_FILE"
  echo " DB Folder    : $CENTRAL_DB_DIR/"
  echo " Stack Spec   : $PROJECT_PATH/stack.json"
  echo " Logs Folder  : $PROJECT_PATH/logs/"
  hr
  exit 0
fi

# ==============================================================================
# ████████████████████  MODE MICROSERVICE  ███████████████████████████████████
# ==============================================================================

log "Mode MICROSERVICE diaktifkan"
ladock_progress 25 "Menyiapkan microservices"

declare -a SVC_NAMES=()
declare -A SVC_PATHS=()
declare -A SVC_DOMAINS=()

while IFS=$'\t' read -r svc_name svc_path; do
  [[ -z "$svc_name" || -z "$svc_path" ]] && continue
  SVC_NAMES+=("$svc_name")
  SVC_PATHS["$svc_name"]="$svc_path"
done <<< "$MICROSERVICE_LIST_RAW"

# ── Periksa Service yang Digunakan vs Tidak Digunakan ─────────────────────────
CHECK_META_DIR=""
if [[ -d "$PROJECT_PATH/.cpanel_metadata" ]]; then
  CHECK_META_DIR="$PROJECT_PATH/.cpanel_metadata"
elif [[ -n "${SOURCE_PROJECT_PATH:-}" && -d "$SOURCE_PROJECT_PATH/.cpanel_metadata" ]]; then
  CHECK_META_DIR="$SOURCE_PROJECT_PATH/.cpanel_metadata"
elif [[ -n "${ARCHIVE_DEST:-}" && -d "$ARCHIVE_DEST/.cpanel_metadata" ]]; then
  CHECK_META_DIR="$ARCHIVE_DEST/.cpanel_metadata"
fi

CHECK_SVC_ARG=""
for svc_name in "${SVC_NAMES[@]}"; do
  [[ -n "$CHECK_SVC_ARG" ]] && CHECK_SVC_ARG+=","
  CHECK_SVC_ARG+="${svc_name}:${SVC_PATHS[$svc_name]}"
done

CHECK_ARGS=(--services "$CHECK_SVC_ARG")
[[ -n "$PROJECT_PATH" ]] && CHECK_ARGS+=(--project-path "$PROJECT_PATH")
[[ -n "$CHECK_META_DIR" ]] && CHECK_ARGS+=(--cpanel-meta "$CHECK_META_DIR")
CENTRAL_DB_DIR="$SCRIPT_DIR/mysql/db/$PROJECT_NAME"
[[ -d "$CENTRAL_DB_DIR" ]] && CHECK_ARGS+=(--db-dumps-dir "$CENTRAL_DB_DIR")
[[ -n "$INCLUDE_SERVICES" ]] && CHECK_ARGS+=(--include "$INCLUDE_SERVICES")
[[ -n "$EXCLUDE_SERVICES" ]] && CHECK_ARGS+=(--exclude "$EXCLUDE_SERVICES")
[[ "$DEPLOY_ALL_SERVICES" -eq 1 ]] && CHECK_ARGS+=(--all)

# Jalankan pengecekan dan cetak laporan status service
python3 "$SCRIPTS_DIR/check_service_usage.py" "${CHECK_ARGS[@]}" --report

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  log "Mode --check-only selesai."
  exit 0
fi

# Filter hanya service yang masih digunakan
if [[ "$DEPLOY_ALL_SERVICES" -ne 1 ]]; then
  USED_SVC_NAMES_STR="$(python3 "$SCRIPTS_DIR/check_service_usage.py" "${CHECK_ARGS[@]}" --used-only)"
  read -r -a FILTERED_SVC_NAMES <<< "$USED_SVC_NAMES_STR"

  if [[ ${#FILTERED_SVC_NAMES[@]} -gt 0 ]]; then
    NEW_SVC_NAMES=()
    for used in "${FILTERED_SVC_NAMES[@]}"; do
      for svc in "${SVC_NAMES[@]}"; do
        if [[ "$svc" == "$used" ]]; then
          NEW_SVC_NAMES+=("$svc")
          break
        fi
      done
    done
    SVC_NAMES=("${NEW_SVC_NAMES[@]}")
  fi
fi

# Susun urutan: prioritaskan root_web pertama jika ada
ORDERED_SVC_NAMES=()
if [[ " ${SVC_NAMES[*]} " =~ [[:space:]]root_web[[:space:]] ]]; then
  ORDERED_SVC_NAMES+=(root_web)
fi
for svc_name in "${SVC_NAMES[@]}"; do
  if [[ "$svc_name" != "root_web" ]]; then
    ORDERED_SVC_NAMES+=("$svc_name")
  fi
done
SVC_NAMES=("${ORDERED_SVC_NAMES[@]}")

log "Service yang dideploy (${#SVC_NAMES[@]}): ${SVC_NAMES[*]}"

if [[ ${#SVC_NAMES[@]} -eq 0 ]]; then
  echo "❌ Tidak ada sub-project Laravel ditemukan di: $PROJECT_PATH"
  exit 1
fi

SERVICE_USAGE_JSON="$(python3 "$SCRIPTS_DIR/check_service_usage.py" "${CHECK_ARGS[@]}" --json)"
while IFS=$'\t' read -r usage_name usage_domain; do
  [[ -n "$usage_name" ]] && SVC_DOMAINS["$usage_name"]="$usage_domain"
done < <(
  python3 -c '
import json, sys
for service in json.load(sys.stdin):
    domain = service.get("details", {}).get("domain") or ""
    name = service.get("name", "")
    print(f"{name}\t{domain}")
' <<<"$SERVICE_USAGE_JSON"
)

SOURCE_PROJECT_PATH="$PROJECT_PATH"
PROJECT_PATH="$DEFAULT_DEPLOY_ROOT/$PROJECT_NAME"
LEGACY_PROJECT_PATH="$SCRIPT_DIR/docker/$PROJECT_NAME"
if [[ ! -e "$PROJECT_PATH" && -d "$LEGACY_PROJECT_PATH" ]]; then
  log "Memindahkan project microservice lama ke struktur docker/apps/..."
  mkdir -p "$(dirname "$PROJECT_PATH")"
  mv "$LEGACY_PROJECT_PATH" "$PROJECT_PATH"
  for svc_name in "${SVC_NAMES[@]}"; do
    SOURCE_SVC_PATH="${SVC_PATHS[$svc_name]}"
    if [[ "$SOURCE_SVC_PATH" == "$LEGACY_PROJECT_PATH/"* ]]; then
      SVC_PATHS["$svc_name"]="$PROJECT_PATH/${SOURCE_SVC_PATH#"$LEGACY_PROJECT_PATH/"}"
    fi
  done
fi
mkdir -p "$PROJECT_PATH/apps"
ladock_progress 35 "Menyalin dan mendeteksi service"

for svc_name in "${SVC_NAMES[@]}"; do
  SOURCE_SVC_PATH="${SVC_PATHS[$svc_name]}"
  TARGET_SVC_PATH="$PROJECT_PATH/apps/$svc_name"
  mkdir -p "$TARGET_SVC_PATH"
  if [[ "$(realpath "$SOURCE_SVC_PATH")" != "$(realpath "$TARGET_SVC_PATH")" ]]; then
    log "Menyalin source service '$svc_name' ke $TARGET_SVC_PATH ..."
    cp -a "$SOURCE_SVC_PATH/." "$TARGET_SVC_PATH/"
  fi
  SVC_PATHS["$svc_name"]="$TARGET_SVC_PATH"
done

declare -A SVC_HTTP_PORTS=()
declare -A SVC_PHP_VERSIONS=()
declare -A SVC_COMPOSER_VERSIONS=()
declare -A SVC_DB_NAMES=()
declare -A SVC_DB_USERS=()
declare -A SVC_DB_PASSES=()
declare -A SVC_LEGACY_DB_NAMES=()
declare -A SVC_ROUTE_NAMES=()
declare -A SVC_RUNTIME_NAMES=()
declare -A SVC_RUNTIME_VERSIONS=()
declare -A SVC_CONTAINER_PORTS=()
declare -A SVC_CUSTOM_DOCKERFILES=()

for svc_name in "${SVC_NAMES[@]}"; do
  SVC_ROUTE_NAMES["$svc_name"]="$svc_name"
done
[[ -n "${SVC_ROUTE_NAMES[root_web]:-}" ]] && SVC_ROUTE_NAMES[root_web]="admin"

stop_existing_container "${PROJECT_NAME}_gateway"
stop_existing_container "gateway_${PROJECT_NAME}"
for svc_name in "${SVC_NAMES[@]}"; do
  stop_existing_container "${PROJECT_NAME}_${svc_name}_app"
done

GATEWAY_PORT=""
if [[ $BASE_APP_PORT_CUSTOM -eq 1 ]]; then
  APP_PORT_START="$BASE_APP_PORT"
elif [[ -n "$HTTP_PORT" ]]; then
  APP_PORT_START="$HTTP_PORT"
else
  APP_PORT_START="$DEFAULT_MONOLITH_PORT"
fi
BASE_PORT_RESULT="$(find_available_ports "$APP_PORT_START" "${#SVC_NAMES[@]}")"
report_skipped_ports <<<"$BASE_PORT_RESULT"
mapfile -t APP_PORTS < <(printf '%s' "$BASE_PORT_RESULT" | read_selected_ports)

CURRENT_APP_PORT=0
for svc_name in "${SVC_NAMES[@]}"; do
  SVC_HTTP_PORTS["$svc_name"]="${APP_PORTS[$CURRENT_APP_PORT]}"
  CURRENT_APP_PORT=$((CURRENT_APP_PORT + 1))

  svc_path="${SVC_PATHS[$svc_name]}"
  # Deteksi stack per service
  python3 "$SCRIPTS_DIR/detect_stack.py" "$svc_path" --output "$svc_path/stack.json"
  python3 "$SCRIPTS_DIR/runtime_build.py" \
    --stack "$svc_path/stack.json" \
    --source "$svc_path" \
    --metadata "$svc_path/.ladock-runtime.json"
  SVC_LEGACY_DB_NAMES["$svc_name"]="$(python3 "$SCRIPTS_DIR/legacy_db_config.py" database-name --service-dir "$svc_path")"
  if [[ -f "$svc_path/wp-config.php" ]]; then
    python3 "$SCRIPTS_DIR/update_wordpress_config.py" "$svc_path/wp-config.php"
  fi
  svc_runtime_info="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("primary_language", "Unknown")); print(d.get("runtime_version", "Unknown"))' "$svc_path/stack.json")"
  mapfile -t svc_runtime_values <<<"$svc_runtime_info"
  svc_language="${svc_runtime_values[0]:-Unknown}"
  svc_runtime_version="${svc_runtime_values[1]:-Unknown}"
  SVC_RUNTIME_NAMES["$svc_name"]="$svc_language"
  SVC_RUNTIME_VERSIONS["$svc_name"]="$svc_runtime_version"
  SVC_CONTAINER_PORTS["$svc_name"]="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["container_port"])' "$svc_path/.ladock-runtime.json")"
  SVC_CUSTOM_DOCKERFILES["$svc_name"]="$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["custom_dockerfile"]).lower())' "$svc_path/.ladock-runtime.json")"
  if [[ "$svc_language" == "PHP" ]]; then
    php_ver="$svc_runtime_version"
  else
    php_ver="8.2"
  fi
  SVC_PHP_VERSIONS["$svc_name"]="$php_ver"

  SVC_COMPOSER_VERSIONS["$svc_name"]="$(python3 "$SCRIPTS_DIR/select_composer_version.py" "$php_ver")"
done

hr
echo " Mode         : MICROSERVICE"
echo " Project Root : $PROJECT_PATH"
echo " Source Root  : $SOURCE_PROJECT_PATH"
echo " Project Name : $PROJECT_NAME"
echo " MySQL Host Port : $DEFAULT_DB_PORT (internal 3306)"
echo " Services     : ${#SVC_NAMES[@]}"
for svc_name in "${SVC_NAMES[@]}"; do
  echo "   [$svc_name] ${SVC_RUNTIME_NAMES[$svc_name]} ${SVC_RUNTIME_VERSIONS[$svc_name]} | internal :${SVC_CONTAINER_PORTS[$svc_name]} | direct :${SVC_HTTP_PORTS[$svc_name]}"
done
hr

mkdir -p "$PROJECT_PATH/logs"
DOCKER_DIR="$PROJECT_PATH/.docker"
CREDS_DIR="$DOCKER_DIR/credentials"
mkdir -p "$DOCKER_DIR" "$CREDS_DIR"
ladock_progress 55 "Menyiapkan database dan kredensial"

for svc_name in "${SVC_NAMES[@]}"; do
  svc_path="${SVC_PATHS[$svc_name]}"
  cd "$svc_path"
  if [[ ! -f .env ]]; then
    touch .env
  fi

  CREDS_FILE="$CREDS_DIR/${svc_name}.env"
  STORED_DB_NAME="$(read_env_value "$CREDS_FILE" DB_NAME)"
  STORED_DB_USER="$(read_env_value "$CREDS_FILE" DB_USER)"
  STORED_DB_PASS="$(read_env_value "$CREDS_FILE" DB_PASS)"
  ENV_DB_NAME="$(read_env_value "$svc_path/.env" DB_DATABASE)"
  ENV_DB_USER="$(read_env_value "$svc_path/.env" DB_USERNAME)"
  [[ -n "$ENV_DB_USER" ]] || ENV_DB_USER="$(read_env_value "$svc_path/.env" DB_USER)"
  ENV_DB_PASS="$(read_env_value "$svc_path/.env" DB_PASSWORD)"

  DB_NAME="${ENV_DB_NAME:-${STORED_DB_NAME:-${PROJECT_NAME}_${svc_name}_db}}"
  DB_USER="${ENV_DB_USER:-${STORED_DB_USER:-}}"
  DB_USER_ARGS=()
  for used_user in "${SVC_DB_USERS[@]}"; do
    DB_USER_ARGS+=(--used "$used_user")
  done
  DB_USER="$(python3 "$SCRIPTS_DIR/db_credentials.py" \
    --project "$PROJECT_NAME" \
    --service "$svc_name" \
    --preferred "$DB_USER" \
    "${DB_USER_ARGS[@]}")"
  DB_PASS="${ENV_DB_PASS:-${STORED_DB_PASS:-$(openssl rand -hex 12)}}"
  SVC_DB_NAMES["$svc_name"]="$DB_NAME"
  SVC_DB_USERS["$svc_name"]="$DB_USER"
  SVC_DB_PASSES["$svc_name"]="$DB_PASS"
  : >> "$CREDS_FILE"
  set_clean_env "$CREDS_FILE" DB_NAME "$DB_NAME"
  set_clean_env "$CREDS_FILE" DB_USER "$DB_USER"
  set_clean_env "$CREDS_FILE" DB_PASS "$DB_PASS"
  chmod 600 "$CREDS_FILE"
done

COMPOSE_DB_FILE="$PROJECT_PATH/.docker-compose-db.yml"
COMPOSE_APP_FILE="$PROJECT_PATH/.docker-compose-app.yml"

if [[ -f "$COMPOSE_DB_FILE" ]]; then
  log "Menghentikan DB microservice lama; data lama akan tetap terpisah dan dipertahankan..."
  $DC -f "$COMPOSE_DB_FILE" -p "${PROJECT_NAME}_db_stack" down --remove-orphans >/dev/null 2>&1 || true
fi

for svc_name in "${SVC_NAMES[@]}"; do
  legacy_db_container="${PROJECT_NAME}_${svc_name}_db"
  if docker inspect "$legacy_db_container" >/dev/null 2>&1; then
    log "Menghentikan container DB lama '$legacy_db_container' tanpa menghapus datadir/volume..."
    docker rm -f "$legacy_db_container" >/dev/null
  fi
done

"$SCRIPT_DIR/central_db.sh" start
CENTRAL_DB_CONTAINER="${LADOCK_DB_CONTAINER:-ladock_mysql}"
CENTRAL_DB_PORT="${LADOCK_DB_PORT:-$DEFAULT_DB_PORT}"
CENTRAL_DB_ROOT_PASS="${LADOCK_DB_ROOT_PASS:-3baa6e5d124af02611fd0efb79ae292d}"
CENTRAL_DB_NETWORK="${LADOCK_NET:-ladock_net}"
DB_PORT="$CENTRAL_DB_PORT"

for svc_name in "${SVC_NAMES[@]}"; do
  db_name="${SVC_DB_NAMES[$svc_name]}"
  db_user="${SVC_DB_USERS[$svc_name]}"
  db_pass="${SVC_DB_PASSES[$svc_name]}"

  if [[ ! "$db_name" =~ ^[A-Za-z0-9_]+$ || -z "$db_user" || "$db_user" == *$'\n'* || "$db_pass" == *$'\n'* ]]; then
    echo "❌ Kredensial DB service '$svc_name' tidak valid; DB_DATABASE harus memakai huruf, angka, atau underscore, user/password tidak boleh kosong atau berisi baris baru." >&2
    exit 1
  fi

  log "Menyiapkan database sentral '$db_name' untuk service '$svc_name'..."
  SQL_DB_USER="${db_user//\\/\\\\}"
  SQL_DB_USER="${SQL_DB_USER//\'/\'\'}"
  SQL_DB_PASS="${db_pass//\\/\\\\}"
  SQL_DB_PASS="${SQL_DB_PASS//\'/\'\'}"
  docker exec -i "$CENTRAL_DB_CONTAINER" mysql -uroot -p"$CENTRAL_DB_ROOT_PASS" -e "
    CREATE DATABASE IF NOT EXISTS \`${db_name}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
    CREATE USER IF NOT EXISTS '${SQL_DB_USER}'@'%' IDENTIFIED BY '${SQL_DB_PASS}';
    ALTER USER '${SQL_DB_USER}'@'%' IDENTIFIED BY '${SQL_DB_PASS}';
    GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${SQL_DB_USER}'@'%';
    CREATE USER IF NOT EXISTS '${PROJECT_NAME}'@'localhost';
    GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${PROJECT_NAME}'@'localhost';
    FLUSH PRIVILEGES;
  " >/dev/null
  legacy_db_name="${SVC_LEGACY_DB_NAMES[$svc_name]:-}"
  if [[ -n "$legacy_db_name" && "$legacy_db_name" =~ ^[A-Za-z0-9_]+$ ]]; then
    legacy_dump="$SCRIPT_DIR/mysql/db/$PROJECT_NAME/${legacy_db_name}.sql"
    if [[ -f "$legacy_dump" ]]; then
      table_count="$(docker exec -i "$CENTRAL_DB_CONTAINER" mysql -uroot -p"$CENTRAL_DB_ROOT_PASS" \
        -Nse "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db_name';" 2>/dev/null || echo 0)"
      if [[ "${table_count:-0}" -eq 0 ]]; then
        log "Mengimpor dump '$legacy_db_name' ke DB sentral service '$svc_name'..."
        python3 "$SCRIPTS_DIR/db_import.py" \
          --project-path "${SVC_PATHS[$svc_name]}" \
          --project-name "$PROJECT_NAME" \
          --db-name "$db_name" \
          --db-root-pass "$CENTRAL_DB_ROOT_PASS" \
          --db-container "$CENTRAL_DB_CONTAINER" \
          --central-db \
          --dump "$legacy_dump"
      else
        info "Lewati import untuk '$svc_name' karena database sudah memiliki tabel."
      fi
    else
      info "Dump '$legacy_db_name.sql' tidak ditemukan untuk service '$svc_name'."
    fi
  fi
done

SERVICES_ARG=""
CONTAINER_PORTS_ARG=""
PHP_VERS_ARG=""
COMP_VERS_ARG=""
SVC_ROUTES_ARG=""
SVC_DOMAINS_ARG=""
SVC_PATHS_ARG=""
for svc_name in "${SVC_NAMES[@]}"; do
  [[ -n "$SERVICES_ARG" ]] && SERVICES_ARG+=","
  SERVICES_ARG+="${svc_name}:${SVC_HTTP_PORTS[$svc_name]}"

  [[ -n "$CONTAINER_PORTS_ARG" ]] && CONTAINER_PORTS_ARG+=","
  CONTAINER_PORTS_ARG+="${svc_name}:${SVC_CONTAINER_PORTS[$svc_name]}"

  [[ -n "$PHP_VERS_ARG" ]] && PHP_VERS_ARG+=","
  PHP_VERS_ARG+="${svc_name}:${SVC_PHP_VERSIONS[$svc_name]}"

  [[ -n "$COMP_VERS_ARG" ]] && COMP_VERS_ARG+=","
  COMP_VERS_ARG+="${svc_name}:${SVC_COMPOSER_VERSIONS[$svc_name]}"

  [[ -n "$SVC_ROUTES_ARG" ]] && SVC_ROUTES_ARG+=","
  SVC_ROUTES_ARG+="${svc_name}:${SVC_ROUTE_NAMES[$svc_name]}"

  if [[ -n "${SVC_DOMAINS[$svc_name]:-}" ]]; then
    [[ -n "$SVC_DOMAINS_ARG" ]] && SVC_DOMAINS_ARG+=","
    SVC_DOMAINS_ARG+="${svc_name}:${SVC_DOMAINS[$svc_name]}"
  fi

  [[ -n "${SVC_PATHS_ARG:-}" ]] && SVC_PATHS_ARG+=","
  SVC_PATHS_ARG+="${svc_name}:${SVC_PATHS[$svc_name]}"
done

cp "$TEMPLATE_DIR/Dockerfile" "$DOCKER_DIR/Dockerfile"
[[ -f "$TEMPLATE_DIR/.dockerignore" ]] && cp "$TEMPLATE_DIR/.dockerignore" "$PROJECT_PATH/.dockerignore"
ladock_progress 65 "Menyiapkan konfigurasi runtime"

# ── Konfigurasi Environment & Adaptasi Legacy per-Service ─────────────────────
for svc_name in "${SVC_NAMES[@]}"; do
  svc_path="${SVC_PATHS[$svc_name]}"

  cd "$svc_path"
  set_clean_env "$svc_path/.env" DB_CONNECTION mysql
  set_clean_env "$svc_path/.env" DB_HOST "$CENTRAL_DB_CONTAINER"
  set_clean_env "$svc_path/.env" DB_PORT 3306
  set_clean_env "$svc_path/.env" DB_DATABASE "${SVC_DB_NAMES[$svc_name]}"
  set_clean_env "$svc_path/.env" DB_USERNAME "${SVC_DB_USERS[$svc_name]}"
  set_clean_env "$svc_path/.env" DB_PASSWORD "${SVC_DB_PASSES[$svc_name]}"
  set_clean_env "$svc_path/.env" APP_URL "http://localhost:${SVC_HTTP_PORTS[$svc_name]}"

  if [[ -f "$svc_path/wp-config.php" ]]; then
    python3 "$SCRIPTS_DIR/update_wordpress_config.py" "$svc_path/wp-config.php"
  fi
  if [[ -f "$svc_path/system/core/CodeIgniter.php" && -d "$svc_path/application" ]]; then
    python3 "$SCRIPTS_DIR/update_adodb_config.py" \
      --modernize-php4-constructor-root "$svc_path/application" \
      --modernize-php4-constructor-root "$svc_path/system"
  fi
  python3 "$SCRIPTS_DIR/legacy_db_config.py" adapt \
    --service-dir "$svc_path" \
    --env "$svc_path/.env" \
    --allow-http

  for legacy_db_config in \
    "$svc_path/public/lib/includes/database.php" \
    "$svc_path/lib/includes/database.php"; do
    if [[ -f "$legacy_db_config" ]]; then
      ADO_ARGS=(--config "$legacy_db_config" --env "$svc_path/.env")
      legacy_path_config="$(dirname "$legacy_db_config")/path.php"
      [[ -f "$legacy_path_config" ]] && ADO_ARGS+=(--path-config "$legacy_path_config")
      for adodb_driver in \
        "$(dirname "$legacy_db_config")/../adodb/drivers/adodb-mysqli.inc.php" \
        "$svc_path/public/lib/adodb/drivers/adodb-mysqli.inc.php" \
        "$svc_path/lib/adodb/drivers/adodb-mysqli.inc.php"; do
        [[ -f "$adodb_driver" ]] && ADO_ARGS+=(--driver "$adodb_driver")
      done
      for legacy_template_dir in \
        "$svc_path/public/lib/patTemplates" \
        "$svc_path/lib/patTemplates"; do
        [[ -d "$legacy_template_dir" ]] && ADO_ARGS+=(--php-root "$legacy_template_dir")
      done
      for legacy_class_registry in \
        "$svc_path/public/lib/class/load.class.php" \
        "$svc_path/lib/class/load.class.php"; do
        [[ -f "$legacy_class_registry" ]] && ADO_ARGS+=(--registry "$legacy_class_registry")
      done
      python3 "$SCRIPTS_DIR/update_adodb_config.py" "${ADO_ARGS[@]}"
      break
    fi
  done

  if [[ -f "$svc_path/config/databases.yml" ]]; then
    python3 "$SCRIPTS_DIR/update_adodb_config.py" --php-root "$svc_path/lib"
  fi
done

# ── Generate vhost per-service dengan document root yang sudah ter-resolve ──
VHOST_DIR="$DOCKER_DIR/vhosts"
mkdir -p "$VHOST_DIR"
SVC_DOC_ROOTS_ARG=""
for svc_name in "${SVC_NAMES[@]}"; do
  svc_path="${SVC_PATHS[$svc_name]}"
  runtime_meta="$svc_path/.ladock-runtime.json"
  doc_root="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("document_root", "/var/www"))' "$runtime_meta" 2>/dev/null || echo '/var/www')"
  vhost_file="$VHOST_DIR/${svc_name}.conf"
  sed -e "s|__PROJECT__|${PROJECT_NAME}_${svc_name}|g" \
      -e "s|__DOCUMENT_ROOT__|${doc_root}|g" \
      "$TEMPLATE_DIR/apache-vhost.conf.tpl" > "$vhost_file"
  [[ -n "$SVC_DOC_ROOTS_ARG" ]] && SVC_DOC_ROOTS_ARG+=","
  SVC_DOC_ROOTS_ARG+="${svc_name}:${doc_root}"
done

# Fallback: vhost generik (untuk kompatibilitas)
sed -e "s/__PROJECT__/$PROJECT_NAME/g" \
    -e 's|__DOCUMENT_ROOT__|/var/www|g' \
    "$TEMPLATE_DIR/apache-vhost.conf.tpl" > "$DOCKER_DIR/apache-vhost.conf"

log "Men-generate docker-compose-app.yml yang terhubung ke MySQL sentral..."
GENERATE_COMPOSE_ARGS=(
  --project           "$PROJECT_NAME"
  --services          "$SERVICES_ARG"
  --service-paths     "${SVC_PATHS_ARG:-}"
  --docker-dir        "$DOCKER_DIR"
  --memory-limit      "$MEMORY_LIMIT"
  --central-db-network "$CENTRAL_DB_NETWORK"
  --php-versions      "$PHP_VERS_ARG"
  --composer-versions "$COMP_VERS_ARG"
  --vhost-dir         "$DOCKER_DIR/vhosts"
  --output-dir        "$PROJECT_PATH"
  --no-gateway
)
python3 "$SCRIPTS_DIR/generate_compose.py" "${GENERATE_COMPOSE_ARGS[@]}"

log "Menjalankan stack microservices..."
ladock_progress 80 "Membangun dan menjalankan container"
cd "$PROJECT_PATH"
$DC -f "$COMPOSE_DB_FILE" -p "${PROJECT_NAME}_db_stack" down --remove-orphans >/dev/null 2>&1 || true

if [[ -f "$COMPOSE_DB_FILE" ]]; then
  rm -- "$COMPOSE_DB_FILE"
fi

$DC -f "$COMPOSE_APP_FILE" -p "${PROJECT_NAME}_app_stack" up -d --build --remove-orphans
for svc_name in "${SVC_NAMES[@]}"; do
  if [[ "${SVC_RUNTIME_NAMES[$svc_name]}" == "PHP" && "${SVC_CUSTOM_DOCKERFILES[$svc_name]}" != "true" ]]; then
    verify_php_db_connection \
      "$COMPOSE_APP_FILE" \
      "${PROJECT_NAME}_app_stack" \
      "app_${svc_name}" \
      "$svc_name"
  fi
done

hr
ladock_progress 100 "Deployment selesai"
echo " ✓ SERVICES LIVE (Direct Access):"
for svc_name in "${SVC_NAMES[@]}"; do
  echo "   • $svc_name : http://localhost:${SVC_HTTP_PORTS[$svc_name]}/"
done
hr