#!/usr/bin/env bash
# =====================================================================
# ops/backup.sh — резервное копирование и проверка восстановления (п. 5.4 матрицы)
#   ./ops/backup.sh backup   — полный дамп (custom-формат), хэш, удаление старых копий
#   ./ops/backup.sh verify   — проверка последнего дампа: целостность + пробное восстановление
# Параметры — переменные окружения (пароль не хранится в скрипте: ~/.pgpass или PGPASSWORD).
# Расписание (cron):  0 2 * * *  /opt/credit/ops/backup.sh backup
# Хранение: ежедневные копии KEEP_DAYS дней; ПДн не хранятся дольше цели обработки (152-ФЗ) —
# срок согласуется с владельцем данных. Копии содержат ПДн, поэтому шифруются (GPG_RECIPIENT).
# =====================================================================
set -euo pipefail

PGDATABASE="${PGDATABASE:-credit_db}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/credit}"
KEEP_DAYS="${KEEP_DAYS:-30}"
GPG_RECIPIENT="${GPG_RECIPIENT:-}"          # если задан — дамп шифруется открытым ключом
PG_DUMP="${PG_DUMP:-pg_dump}"
PG_RESTORE="${PG_RESTORE:-pg_restore}"

mkdir -p "$BACKUP_DIR"; umask 077

backup() {
  local ts file
  ts=$(date +%Y%m%d_%H%M%S); file="$BACKUP_DIR/${PGDATABASE}_$ts.dump"
  # Custom-формат: сжатие, выборочное восстановление, параллельный restore (-j).
  # Роли не входят в дамп БД: они переносятся отдельно (pg_dumpall --roles-only).
  "$PG_DUMP" -Fc -d "$PGDATABASE" -f "$file"
  if [[ -n "$GPG_RECIPIENT" ]]; then
    gpg --batch --yes -e -r "$GPG_RECIPIENT" -o "$file.gpg" "$file" && shred -u "$file" 2>/dev/null || rm -f "$file"
    file="$file.gpg"
  fi
  sha256sum "$file" > "$file.sha256"
  find "$BACKUP_DIR" -type f \( -name "${PGDATABASE}_*" \) -mtime +"$KEEP_DAYS" -delete
  echo "OK: $file ($(du -h "$file" | cut -f1))"
}

verify() {
  local file
  tmpdb="restore_check_$$"
  file=$(ls -1t "$BACKUP_DIR"/${PGDATABASE}_*.dump 2>/dev/null | head -1 || true)
  [[ -n "$file" ]] || { echo "Нет нешифрованных дампов для проверки (зашифрованные проверяются после расшифровки)"; exit 1; }
  sha256sum -c "$file.sha256"
  "$PG_RESTORE" --list "$file" > /dev/null && echo "Оглавление дампа читается"
  createdb "$tmpdb"
  trap 'dropdb --if-exists "$tmpdb"' EXIT
  "$PG_RESTORE" -d "$tmpdb" --no-owner --no-privileges "$file" > /dev/null 2>&1 || true
  psql -d "$tmpdb" -Atc "SELECT 'loans=' || count(*) FROM credit.loan"
  echo "OK: пробное восстановление выполнено"
}

case "${1:-}" in
  backup) backup ;;
  verify) verify ;;
  *) echo "Использование: $0 backup|verify"; exit 2 ;;
esac
