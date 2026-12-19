-- =====================================================================
-- sql/stats_queries.sql — статистика использования таблиц, индексов, запросов
-- Роль: Администратор БД (db_admin входит в pg_monitor, суперпользователь не нужен).
--
-- Подготовка (один раз, нужен суперпользователь и перезапуск сервера):
--   postgresql.conf:
--       shared_preload_libraries = 'pg_stat_statements'
--       track_functions          = 'all'        -- для pg_stat_user_functions
--       pg_stat_statements.track = 'all'        -- учитывать запросы внутри функций/триггеров
--   затем (суперпользователь, один раз в БД):  CREATE EXTENSION pg_stat_statements;
--
-- Встроенные представления pg_stat_user_tables / pg_stat_user_indexes /
-- pg_statio_user_tables / pg_stat_user_functions включены по умолчанию и
-- отдельных расширений не требуют.
-- =====================================================================
\pset pager off
-- CREATE EXTENSION pg_stat_statements;   -- выполняет суперпользователь (см. выше), db_admin только читает

-- Опционально (расширения contrib, если нужен более глубокий анализ диска/кэша):
--   pg_buffercache — что лежит в shared_buffers;  pgstattuple — раздутие таблиц и индексов.

-- Запросы 3–6 охватывают обе схемы (credit и mart): материализованная витрина тоже видна в pg_stat_user_tables.

-- 0. Какие расширения и настройки используются -----------------------------
SELECT extname, extversion FROM pg_extension ORDER BY extname;
SHOW shared_preload_libraries;
SHOW track_functions;

-- 1. Самые «дорогие» запросы по суммарному времени (pg_stat_statements) ----
--    Показывает, на что уходит время сервера: calls × mean = total.
--    rows/calls — сколько строк в среднем возвращает запрос.
SELECT left(regexp_replace(query, '\s+', ' ', 'g'), 80)  AS query,
       calls,
       round(total_exec_time::numeric, 2)                AS total_ms,
       round(mean_exec_time::numeric, 3)                 AS mean_ms,
       rows
FROM   pg_stat_statements
WHERE  dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND  query ILIKE '%credit.%'
  AND  query NOT ILIKE '%pg_stat_statements%'
ORDER  BY total_exec_time DESC
LIMIT  10;

-- 1a. Самые ЧАСТЫЕ запросы (по числу вызовов) -----------------------------
--    Горячие запросы: даже дешёвые по одному вызову, они дают основную нагрузку.
SELECT left(regexp_replace(query, '\s+', ' ', 'g'), 80)  AS query,
       calls,
       round(mean_exec_time::numeric, 3)                 AS mean_ms,
       round(total_exec_time::numeric, 2)                AS total_ms
FROM   pg_stat_statements
WHERE  dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND  query ILIKE '%credit.%'
  AND  query NOT ILIKE '%pg_stat_statements%'
ORDER  BY calls DESC
LIMIT  10;

-- 1b. Самые РЕСУРСОЁМКИЕ по диску/памяти ------------------------------------
--    shared_blks_read — блоки, прочитанные с диска (не из кэша);
--    shared_blks_hit  — из кэша; temp_blks_written — сортировки/хэши, не
--    поместившиеся в work_mem (признак нехватки памяти или отсутствия индекса);
--    один блок = 8 КБ.
SELECT left(regexp_replace(query, '\s+', ' ', 'g'), 70)  AS query,
       calls,
       shared_blks_read,
       shared_blks_hit,
       round(100.0 * shared_blks_hit / NULLIF(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct,
       temp_blks_written,
       pg_size_pretty((shared_blks_read * 8192)::bigint) AS read_from_disk
FROM   pg_stat_statements
WHERE  dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND  query ILIKE '%credit.%'
  AND  query NOT ILIKE '%pg_stat_statements%'
ORDER  BY shared_blks_read + temp_blks_written DESC
LIMIT  10;

-- 2. Активность по ролям: кто сколько запросов выполняет ------------------
--    (связывает статистику с проектом ролей из roles.sql)
SELECT r.rolname,
       sum(s.calls)                                   AS calls,
       round(sum(s.total_exec_time)::numeric, 2)      AS total_ms
FROM   pg_stat_statements s
JOIN   pg_roles r ON r.oid = s.userid
WHERE  s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
GROUP  BY r.rolname
ORDER  BY calls DESC;

-- 3. Использование таблиц: последовательные vs индексные чтения, DML ------
--    Много seq_scan при большой таблице — кандидат на индекс.
--    n_dead_tup / last_autovacuum — здоровье таблицы (нужен ли VACUUM).
SELECT relname,
       seq_scan,
       idx_scan,
       round(100.0 * idx_scan / NULLIF(seq_scan + idx_scan, 0), 1) AS idx_scan_pct,
       n_tup_ins, n_tup_upd, n_tup_del,
       n_live_tup, n_dead_tup,
       last_autovacuum, last_autoanalyze
FROM   pg_stat_user_tables
WHERE  schemaname IN ('credit', 'mart')
ORDER  BY seq_scan + COALESCE(idx_scan, 0) DESC;

-- 4. Использование индексов ------------------------------------------------
--    idx_scan = 0 у неуникального индекса — индекс не используется:
--    он замедляет INSERT/UPDATE и занимает место (кандидат на удаление).
SELECT s.relname                       AS table_name,
       s.indexrelname                  AS index_name,
       s.idx_scan,
       s.idx_tup_read,
       s.idx_tup_fetch,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size,
       i.indisunique OR i.indisprimary AS is_unique_or_pk
FROM   pg_stat_user_indexes s
JOIN   pg_index i ON i.indexrelid = s.indexrelid
WHERE  s.schemaname IN ('credit', 'mart')
ORDER  BY s.idx_scan, pg_relation_size(s.indexrelid) DESC;

-- 4a. Только неиспользуемые индексы, которые не обеспечивают ограничения ---
SELECT s.relname, s.indexrelname,
       pg_size_pretty(pg_relation_size(s.indexrelid)) AS index_size
FROM   pg_stat_user_indexes s
JOIN   pg_index i ON i.indexrelid = s.indexrelid
WHERE  s.schemaname IN ('credit', 'mart')
  AND  s.idx_scan = 0
  AND  NOT i.indisunique AND NOT i.indisprimary
ORDER  BY pg_relation_size(s.indexrelid) DESC;

-- 5. Попадание в кэш (shared_buffers) --------------------------------------
--    Для OLTP-таблиц ожидается > 99%. На только что запущенном сервере
--    значения занижены (кэш «холодный»).
SELECT relname,
       heap_blks_read, heap_blks_hit,
       round(100.0 * heap_blks_hit / NULLIF(heap_blks_hit + heap_blks_read, 0), 2) AS heap_hit_pct,
       idx_blks_read,  idx_blks_hit
FROM   pg_statio_user_tables
WHERE  schemaname IN ('credit', 'mart')
ORDER  BY heap_blks_read + heap_blks_hit DESC;

-- 6a. Использование диска базой целиком ------------------------------------
SELECT pg_size_pretty(pg_database_size(current_database())) AS database_size,
       d.blks_read, d.blks_hit,
       round(100.0 * d.blks_hit / NULLIF(d.blks_hit + d.blks_read, 0), 2) AS cache_hit_pct,
       d.temp_files,
       pg_size_pretty(d.temp_bytes) AS temp_bytes
FROM   pg_stat_database d
WHERE  d.datname = current_database();

-- 6. Размеры: таблица / индексы / TOAST ------------------------------------
SELECT relname,
       pg_size_pretty(pg_table_size(relid))          AS table_size,
       pg_size_pretty(pg_indexes_size(relid))        AS indexes_size,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM   pg_stat_user_tables
WHERE  schemaname IN ('credit', 'mart')
ORDER  BY pg_total_relation_size(relid) DESC;

-- 7. Вызовы функций и триггеров (нужен track_functions) ---------------------
--    Показывает, как часто срабатывают бизнес-правило и аудит и сколько
--    времени они добавляют к DML.
SELECT funcname, calls,
       round(total_time::numeric, 3) AS total_ms,
       round((total_time / NULLIF(calls, 0))::numeric, 4) AS avg_ms
FROM   pg_stat_user_functions
WHERE  schemaname IN ('credit', 'mart')
ORDER  BY calls DESC;

-- 8. Статистика самого журнала аудита --------------------------------------
SELECT table_name, operation, count(*) AS events,
       min(event_time) AS first_event, max(event_time) AS last_event
FROM   credit.audit_log
GROUP  BY table_name, operation
ORDER  BY events DESC;

SELECT pg_size_pretty(pg_total_relation_size('credit.audit_log')) AS audit_log_size,
       (SELECT count(*) FROM credit.audit_log)                   AS audit_rows;

-- 9. Сброс накопленной статистики (суперпользователь или явный GRANT) -------
-- SELECT pg_stat_statements_reset();
-- SELECT pg_stat_reset();
