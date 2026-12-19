#!/usr/bin/env bash
# =====================================================================
# run_all.sh — полное развёртывание проекта «кредитная БД Lending Club»
#
#   PGSUPER=postgres PGDATABASE=credit_db ./run_all.sh [папка_с_clean_csv] [--demo]
#
#   1. создаёт БД и схему (schema.sql аналитика)
#   2. триггеры, функции, журнал аудита (sql/triggers_functions.sql)
#   3. роли и права (sql/roles.sql)
#   4. загрузка данных под etl_user (load_data.sql из python/prepare_data.py), если указана папка с CSV
#   5. ANALYZE, аналитические запросы и витрина (queries.sql аналитика)
#   6. роли повторно: права на витрину (sql/roles.sql)
#   7. расширение pg_stat_statements
#   8. (--demo) демонстрация и доказательства запретов (sql/demo_tests.sql) — только на пустой БД
#
# Пароли пользователей задайте после шага 3:  psql -c "\password etl_user"  (и т.д.)
# Если etl_user запрашивает пароль — экспортируйте PGPASSWORD на время шага 4.
# =====================================================================
set -euo pipefail

PGSUPER="${PGSUPER:-postgres}"
PGDATABASE="${PGDATABASE:-credit_db}"
CSV_DIR="${1:-}"
DEMO="${2:-}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$ROOT/sql"
# Файлы аналитика ищем в sql/ или в корне репозитория (schema.sql / shema.sql, queries.sql)
find_file() { for f in "$@"; do [[ -f "$f" ]] && { echo "$f"; return; }; done; echo "Не найден файл: $*" >&2; exit 1; }
SCHEMA_SQL="$(find_file "$SQL_DIR/schema.sql" "$ROOT/schema.sql" "$ROOT/shema.sql")"
QUERIES_SQL="$(find_file "$SQL_DIR/queries.sql" "$ROOT/queries.sql")"
su_psql() { psql -U "$PGSUPER" -v ON_ERROR_STOP=1 -q "$@"; }

echo "== 1. БД и схема"
dropdb -U "$PGSUPER" --if-exists "$PGDATABASE"
createdb -U "$PGSUPER" "$PGDATABASE"
su_psql -d "$PGDATABASE" -f "$SCHEMA_SQL"

echo "== 2. Триггеры, функции, аудит"
su_psql -d "$PGDATABASE" -f "$SQL_DIR/triggers_functions.sql"

echo "== 3. Роли и права"
su_psql -d "$PGDATABASE" -f "$SQL_DIR/roles.sql"

if [[ -n "$CSV_DIR" && "$CSV_DIR" != "--demo" ]]; then
  echo "== 4. Загрузка данных под etl_user (триггер 50% и построчный аудит не мешают)"
  ( cd "$CSV_DIR" && psql -U etl_user -d "$PGDATABASE" -v ON_ERROR_STOP=1 -q -f load_data.sql )
  su_psql -d "$PGDATABASE" -c "SELECT credit.log_bulk_load('ALL', (SELECT count(*) FROM credit.loan), 'load_data.sql')" >/dev/null || true
  echo "== 4a. Статистика для планировщика"
  su_psql -d "$PGDATABASE" -c "ANALYZE"
fi

echo "== 5. Аналитические запросы и витрина"
su_psql -d "$PGDATABASE" -f "$QUERIES_SQL" > /dev/null

echo "== 6. Права на витрину"
su_psql -d "$PGDATABASE" -f "$SQL_DIR/roles.sql" > /dev/null

echo "== 7. Расширение статистики (нужен shared_preload_libraries = 'pg_stat_statements')"
su_psql -d "$PGDATABASE" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements"

if [[ "$DEMO" == "--demo" || "$CSV_DIR" == "--demo" ]]; then
  echo "== 8. Демонстрация"
  psql -U "$PGSUPER" -d "$PGDATABASE" -q -f "$SQL_DIR/demo_tests.sql"
fi
echo "Готово. Далее: sql/stats_queries.sql и sql/risk_calibration.sql (под db_admin_user)."
