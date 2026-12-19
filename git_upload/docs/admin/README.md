# Часть администратора БД

Серверная логика, аудит, роли и права. Полное описание и обоснования — `admin_report.md`.

| Что | Где |
|---|---|
| Функции риска, триггер 50%, аудит, режим загрузки, обновление витрины | `sql/triggers_functions.sql` |
| Роли, права, обезличенные представления | `sql/roles.sql` |
| Демонстрация и доказательства запретов | `sql/demo_tests.sql` → `docs/admin/demo_output.txt` |
| Статистика запросов, таблиц, индексов | `sql/stats_queries.sql` → `docs/admin/stats_output.txt` |
| Проверка порогов риска | `sql/risk_calibration.sql` |
| Логи, TLS, бэкап | `ops/` |
| Замечания к материалам аналитика | `docs/admin/notes_for_analyst.md` |

## Запуск (PostgreSQL 14+)
Порядок: `schema.sql` → `triggers_functions.sql` → `roles.sql` → загрузка данных → `queries.sql` → `roles.sql` (повторно).

    ./run_all.sh [папка_с_clean_csv] [--demo]

Пароли: `psql -d credit_db -c "\password etl_user"` (и для остальных пользователей). Пароли в репозиторий не коммитить.
