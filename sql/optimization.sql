-- =====================================================================
-- optimization.sql — этап 7: EXPLAIN (ANALYZE, BUFFERS) до/после индексов
-- Схема credit, PostgreSQL 15. Запуск: psql -f (autocommit).
-- DISCARD ALL сбрасывает сессию, включая search_path, поэтому все
-- объекты указаны с префиксом credit.
-- DISCARD ALL НЕ очищает shared_buffers и кэш ОС: холодный старт
-- обеспечивается перезапуском контейнера перед прогоном.
-- =====================================================================
\set ON_ERROR_STOP on
\timing on

-- БЛОК 0. Исходное состояние
SELECT current_database() AS db, version() AS pg_version;
SELECT name, setting, unit FROM pg_settings
WHERE name IN ('shared_buffers','work_mem','effective_cache_size',
               'random_page_cost','seq_page_cost',
               'max_parallel_workers_per_gather','min_parallel_table_scan_size')
ORDER BY name;

-- БЛОК 1. Снимаем аналитические индексы для честного «до»
DROP INDEX IF EXISTS credit.idx_loan_status;
DROP INDEX IF EXISTS credit.idx_loan_grade;
DROP INDEX IF EXISTS credit.idx_application_issue_d;
DROP INDEX IF EXISTS credit.idx_application_purpose;
DROP INDEX IF EXISTS credit.idx_applicant_state;
DROP INDEX IF EXISTS credit.idx_application_type;
DROP INDEX IF EXISTS credit.idx_application_desc_gin;
DROP INDEX IF EXISTS credit.ix_opt_app_issue_brin;
DROP INDEX IF EXISTS credit.ix_opt_loan_app_cover;
DROP INDEX IF EXISTS credit.ix_opt_loan_status_cover;
DROP INDEX IF EXISTS credit.ix_opt_perf_loan_cover;
DROP INDEX IF EXISTS credit.ix_opt_profile_app_cover;
DROP INDEX IF EXISTS credit.ix_opt_credit_app_cover;
DROP INDEX IF EXISTS credit.ix_opt_app_purpose_cover;
DROP INDEX IF EXISTS credit.ix_opt_app_desc_gin;

VACUUM ANALYZE credit.loan_application;
VACUUM ANALYZE credit.loan;
VACUUM ANALYZE credit.applicant_profile;
VACUUM ANALYZE credit.credit_profile;
VACUUM ANALYZE credit.loan_performance;

-- =====================================================================
-- БЛОК 2. ЗАМЕРЫ «ДО»
-- =====================================================================

\echo '=== Q1 BEFORE ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
WITH last_date AS (
    SELECT MAX(issue_date) AS max_date FROM credit.loan_application
),
loan_profit AS (
    SELECT ap.profile_id, l.loan_id, l.funded_amnt,
           COALESCE(lp.total_pymnt, 0) - l.funded_amnt AS net_profit,
           COALESCE(lp.out_prncp, 0)                   AS outstanding
    FROM credit.loan_application la
    JOIN credit.loan l                   ON l.application_id  = la.application_id
    JOIN credit.applicant_profile ap     ON ap.application_id = la.application_id
    LEFT JOIN credit.loan_performance lp ON lp.loan_id        = l.loan_id
    WHERE la.issue_date > (SELECT max_date FROM last_date) - 365
)
SELECT profile_id, loan_id, funded_amnt,
       ROUND(net_profit, 2) AS net_profit,
       outstanding          AS outstanding_principal
FROM loan_profit
ORDER BY net_profit DESC
LIMIT 5;

\echo '=== Q2 BEFORE ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
WITH secured AS (
    SELECT l.loan_id, l.grade, l.funded_amnt,
           COALESCE(lp.total_rec_prncp, 0) + COALESCE(lp.recoveries, 0) AS secured_amount
    FROM credit.loan l
    JOIN credit.loan_performance lp ON lp.loan_id = l.loan_id
    WHERE l.loan_status = 'Charged Off' AND l.funded_amnt > 0
),
with_ratio AS (
    SELECT loan_id, grade, funded_amnt, secured_amount,
           secured_amount / funded_amnt                                AS coverage,
           AVG(secured_amount / funded_amnt) OVER (PARTITION BY grade) AS grade_avg_coverage
    FROM secured
)
SELECT loan_id, grade, funded_amnt, secured_amount,
       ROUND(coverage * 100, 1)           AS coverage_pct,
       ROUND(grade_avg_coverage * 100, 1) AS grade_avg_coverage_pct
FROM with_ratio
WHERE coverage < 0.8
ORDER BY grade, coverage
LIMIT 100;

\echo '=== Q3 BEFORE ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT la.purpose,
       COUNT(*)                                                     AS loan_count,
       ROUND(AVG(la.loan_amnt), 2)                                   AS avg_loan_amount,
       SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END) AS charged_off_count,
       ROUND(100.0 * SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END)
             / COUNT(*), 2)                                          AS charged_off_pct
FROM credit.loan_application la
JOIN credit.loan l ON l.application_id = la.application_id
GROUP BY la.purpose
ORDER BY charged_off_pct DESC;

\echo '=== Q4 BEFORE ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.grade,
       COUNT(*)                     AS loan_count,
       ROUND(AVG(ap.annual_inc), 2) AS avg_annual_income,
       ROUND(AVG(cp.dti), 2)        AS avg_dti,
       ROUND(AVG(l.int_rate), 2)    AS avg_interest_rate
FROM credit.loan l
LEFT JOIN credit.applicant_profile ap ON ap.application_id = l.application_id
LEFT JOIN credit.credit_profile cp    ON cp.application_id = l.application_id
GROUP BY l.grade
ORDER BY l.grade;

\echo '=== Q5 BEFORE ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.loan_status,
       COUNT(*)                          AS loan_count,
       ROUND(AVG(lp.total_pymnt), 2)     AS avg_total_payment,
       ROUND(AVG(lp.total_rec_prncp), 2) AS avg_principal_returned,
       ROUND(AVG(lp.recoveries), 2)      AS avg_recoveries,
       ROUND(SUM(lp.total_pymnt), 2)     AS total_payments
FROM credit.loan l
JOIN credit.loan_performance lp ON lp.loan_id = l.loan_id
GROUP BY l.loan_status
ORDER BY total_payments DESC NULLS LAST;

-- =====================================================================
-- БЛОК 3. ИНДЕКСЫ: B-tree (составной и покрывающий), BRIN, GIN
-- =====================================================================

-- BRIN: таблица append-only, issue_date коррелирует с порядком страниц
CREATE INDEX ix_opt_app_issue_brin
    ON credit.loan_application USING BRIN (issue_date) WITH (pages_per_range = 32);

-- Покрывающий по ключу JOIN: INCLUDE позволяет Index Only Scan
CREATE INDEX ix_opt_loan_app_cover
    ON credit.loan (application_id)
    INCLUDE (loan_id, loan_status, grade, funded_amnt, int_rate);

-- Составной: loan_status под равенство, grade под PARTITION BY
CREATE INDEX ix_opt_loan_status_cover
    ON credit.loan (loan_status, grade)
    INCLUDE (loan_id, funded_amnt);

CREATE INDEX ix_opt_perf_loan_cover
    ON credit.loan_performance (loan_id)
    INCLUDE (total_pymnt, total_rec_prncp, recoveries, out_prncp);

CREATE INDEX ix_opt_profile_app_cover
    ON credit.applicant_profile (application_id)
    INCLUDE (profile_id, annual_inc, addr_state);

CREATE INDEX ix_opt_credit_app_cover
    ON credit.credit_profile (application_id)
    INCLUDE (dti, fico_range_low, fico_range_high);

-- Индекс уже heap: в таблице лежат description TEXT и url TEXT
CREATE INDEX ix_opt_app_purpose_cover
    ON credit.loan_application (purpose)
    INCLUDE (application_id, loan_amnt);

-- GIN: предикат @@ проверяет вхождение лексемы, B-tree не подходит
CREATE INDEX ix_opt_app_desc_gin
    ON credit.loan_application
    USING GIN (to_tsvector('english', COALESCE(description, '')));

-- all-visible и статистики: без них Index Only Scan ходит в heap
VACUUM ANALYZE credit.loan_application;
VACUUM ANALYZE credit.loan;
VACUUM ANALYZE credit.applicant_profile;
VACUUM ANALYZE credit.credit_profile;
VACUUM ANALYZE credit.loan_performance;

-- =====================================================================
-- БЛОК 4. ЗАМЕРЫ «ПОСЛЕ» — текст запросов не изменён
-- =====================================================================

\echo '=== Q1 AFTER ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
WITH last_date AS (
    SELECT MAX(issue_date) AS max_date FROM credit.loan_application
),
loan_profit AS (
    SELECT ap.profile_id, l.loan_id, l.funded_amnt,
           COALESCE(lp.total_pymnt, 0) - l.funded_amnt AS net_profit,
           COALESCE(lp.out_prncp, 0)                   AS outstanding
    FROM credit.loan_application la
    JOIN credit.loan l                   ON l.application_id  = la.application_id
    JOIN credit.applicant_profile ap     ON ap.application_id = la.application_id
    LEFT JOIN credit.loan_performance lp ON lp.loan_id        = l.loan_id
    WHERE la.issue_date > (SELECT max_date FROM last_date) - 365
)
SELECT profile_id, loan_id, funded_amnt,
       ROUND(net_profit, 2) AS net_profit,
       outstanding          AS outstanding_principal
FROM loan_profit
ORDER BY net_profit DESC
LIMIT 5;

\echo '=== Q2 AFTER ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
WITH secured AS (
    SELECT l.loan_id, l.grade, l.funded_amnt,
           COALESCE(lp.total_rec_prncp, 0) + COALESCE(lp.recoveries, 0) AS secured_amount
    FROM credit.loan l
    JOIN credit.loan_performance lp ON lp.loan_id = l.loan_id
    WHERE l.loan_status = 'Charged Off' AND l.funded_amnt > 0
),
with_ratio AS (
    SELECT loan_id, grade, funded_amnt, secured_amount,
           secured_amount / funded_amnt                                AS coverage,
           AVG(secured_amount / funded_amnt) OVER (PARTITION BY grade) AS grade_avg_coverage
    FROM secured
)
SELECT loan_id, grade, funded_amnt, secured_amount,
       ROUND(coverage * 100, 1)           AS coverage_pct,
       ROUND(grade_avg_coverage * 100, 1) AS grade_avg_coverage_pct
FROM with_ratio
WHERE coverage < 0.8
ORDER BY grade, coverage
LIMIT 100;

\echo '=== Q3 AFTER ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT la.purpose,
       COUNT(*)                                                     AS loan_count,
       ROUND(AVG(la.loan_amnt), 2)                                   AS avg_loan_amount,
       SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END) AS charged_off_count,
       ROUND(100.0 * SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END)
             / COUNT(*), 2)                                          AS charged_off_pct
FROM credit.loan_application la
JOIN credit.loan l ON l.application_id = la.application_id
GROUP BY la.purpose
ORDER BY charged_off_pct DESC;

\echo '=== Q4 AFTER ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.grade,
       COUNT(*)                     AS loan_count,
       ROUND(AVG(ap.annual_inc), 2) AS avg_annual_income,
       ROUND(AVG(cp.dti), 2)        AS avg_dti,
       ROUND(AVG(l.int_rate), 2)    AS avg_interest_rate
FROM credit.loan l
LEFT JOIN credit.applicant_profile ap ON ap.application_id = l.application_id
LEFT JOIN credit.credit_profile cp    ON cp.application_id = l.application_id
GROUP BY l.grade
ORDER BY l.grade;

\echo '=== Q5 AFTER ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.loan_status,
       COUNT(*)                          AS loan_count,
       ROUND(AVG(lp.total_pymnt), 2)     AS avg_total_payment,
       ROUND(AVG(lp.total_rec_prncp), 2) AS avg_principal_returned,
       ROUND(AVG(lp.recoveries), 2)      AS avg_recoveries,
       ROUND(SUM(lp.total_pymnt), 2)     AS total_payments
FROM credit.loan l
JOIN credit.loan_performance lp ON lp.loan_id = l.loan_id
GROUP BY l.loan_status
ORDER BY total_payments DESC NULLS LAST;

-- =====================================================================
-- БЛОК 5. ДОПОЛНИТЕЛЬНЫЕ ОПТИМИЗАЦИИ (пункт 6 ТЗ)
-- =====================================================================

-- 5.1 Полнотекстовый поиск: выражение дословно совпадает с индексным
\echo '=== Q6 GIN FTS ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
SELECT la.application_id, la.issue_date, l.grade, l.loan_status,
       ts_rank(to_tsvector('english', COALESCE(la.description, '')),
               to_tsquery('english', 'consolidate & debt')) AS rank
FROM credit.loan_application la
JOIN credit.loan l ON l.application_id = la.application_id
WHERE to_tsvector('english', COALESCE(la.description, ''))
      @@ to_tsquery('english', 'consolidate & debt')
ORDER BY rank DESC
LIMIT 20;

-- 5.2 Переписывание Q1: граница даты материализуется один раз
\echo '=== Q1 REWRITTEN ==='
DISCARD ALL;
EXPLAIN (ANALYZE, BUFFERS)
WITH bounds AS MATERIALIZED (
    SELECT MAX(issue_date) - 365 AS cutoff FROM credit.loan_application
)
SELECT ap.profile_id, l.loan_id, l.funded_amnt,
       ROUND(COALESCE(lp.total_pymnt, 0) - l.funded_amnt, 2) AS net_profit,
       COALESCE(lp.out_prncp, 0)                             AS outstanding_principal
FROM bounds b
JOIN credit.loan_application la ON la.issue_date > b.cutoff
JOIN credit.loan l               ON l.application_id  = la.application_id
JOIN credit.applicant_profile ap ON ap.application_id = la.application_id
LEFT JOIN credit.loan_performance lp ON lp.loan_id = l.loan_id
ORDER BY net_profit DESC
LIMIT 5;

-- 5.3 Сессионные параметры: work_mem против пролива хеша, cost под SSD
\echo '=== Q4 TUNED ==='
DISCARD ALL;
SET work_mem = '64MB';
SET random_page_cost = 1.1;
SET effective_cache_size = '4GB';
EXPLAIN (ANALYZE, BUFFERS)
SELECT l.grade,
       COUNT(*)                     AS loan_count,
       ROUND(AVG(ap.annual_inc), 2) AS avg_annual_income,
       ROUND(AVG(cp.dti), 2)        AS avg_dti,
       ROUND(AVG(l.int_rate), 2)    AS avg_interest_rate
FROM credit.loan l
LEFT JOIN credit.applicant_profile ap ON ap.application_id = l.application_id
LEFT JOIN credit.credit_profile cp    ON cp.application_id = l.application_id
GROUP BY l.grade
ORDER BY l.grade;
RESET ALL;

-- 5.4 Диагностика (не продакшн-настройка): доступен ли Index Only Scan
\echo '=== Q3 SEQSCAN OFF ==='
DISCARD ALL;
SET enable_seqscan = off;
EXPLAIN (ANALYZE, BUFFERS)
SELECT la.purpose, COUNT(*) AS loan_count, ROUND(AVG(la.loan_amnt), 2) AS avg_amnt
FROM credit.loan_application la
JOIN credit.loan l ON l.application_id = la.application_id
GROUP BY la.purpose
ORDER BY loan_count DESC;
RESET ALL;

-- =====================================================================
-- БЛОК 6. СЛУЖЕБНАЯ СТАТИСТИКА
-- =====================================================================

\echo '=== SIZES ==='
SELECT
    pg_size_pretty(pg_relation_size('credit.loan_application'))         AS heap_loan_application,
    pg_size_pretty(pg_relation_size('credit.ix_opt_app_purpose_cover')) AS ix_purpose_cover,
    pg_size_pretty(pg_relation_size('credit.ix_opt_app_issue_brin'))    AS ix_issue_brin,
    pg_size_pretty(pg_relation_size('credit.ix_opt_app_desc_gin'))      AS ix_desc_gin,
    pg_size_pretty(pg_relation_size('credit.loan_performance'))         AS heap_performance,
    pg_size_pretty(pg_relation_size('credit.ix_opt_perf_loan_cover'))   AS ix_perf_cover;

\echo '=== ALL VISIBLE ==='
SELECT c.relname, c.relpages, c.relallvisible,
       ROUND(100.0 * c.relallvisible / NULLIF(c.relpages, 0), 1) AS pct_all_visible
FROM pg_class c
WHERE c.relnamespace = 'credit'::regnamespace AND c.relkind = 'r'
ORDER BY pg_relation_size(c.oid) DESC;

\echo '=== CORRELATION ==='
SELECT tablename, attname, ROUND(correlation::numeric, 4) AS correlation
FROM pg_stats
WHERE schemaname = 'credit'
  AND (tablename, attname) IN (('loan_application','issue_date'),
                               ('loan','loan_status'),
                               ('loan','grade'),
                               ('loan_application','purpose'))
ORDER BY tablename, attname;

\echo '=== INDEX USAGE ==='
SELECT relname AS table_name, indexrelname AS index_name,
       idx_scan, idx_tup_read, idx_tup_fetch,
       pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
FROM pg_stat_user_indexes
WHERE schemaname = 'credit'
ORDER BY idx_scan DESC, pg_relation_size(indexrelid) DESC;