-- =====================================================================
-- sql/roles.sql
-- Роль: Администратор БД
-- Проект: кредитная БД Lending Club (PostgreSQL, схема credit)
--
-- Запускать после schema.sql и triggers_functions.sql, под владельцем схемы
-- (суперпользователь или владелец объектов):
--     psql -U postgres -d credit_db -f sql/roles.sql
--
-- Модель: 4 групповые роли без права входа (NOLOGIN) + пользователи (LOGIN),
-- которым роли назначаются через GRANT. Права выдаются только ролям.
--
--  credit_analyst   — аналитик: только обезличенные VIEW, базовых таблиц не видит
--  credit_operator  — оператор: вводит заявки и кредиты, без удаления и без статусов/урегулирования
--  loan_committee   — кредитный комитет: читает данные для решений, меняет статус кредита,
--                     ведёт hardship и settlement; без emp_title, zip_code, url, description, title
--  db_admin         — администратор: управляет схемой и данными, читает audit_log,
--                     но не может его изменить
--  etl_loader       — загрузка датасета скриптом Python/COPY: INSERT и SELECT на таблицы
--                     (SELECT нужен для сопоставления ID), без DELETE/UPDATE
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. РОЛИ
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['credit_analyst','credit_operator','loan_committee','db_admin','etl_loader']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE', r);
        END IF;
    END LOOP;
END;
$$;

COMMENT ON ROLE credit_analyst  IS 'Аналитик: только обезличенные представления';
COMMENT ON ROLE credit_operator IS 'Оператор: ввод и правка заявок и кредитов';
COMMENT ON ROLE loan_committee  IS 'Кредитный комитет: решения, статусы, hardship, settlement';
COMMENT ON ROLE db_admin        IS 'Администратор БД: схема, данные, чтение audit_log';
COMMENT ON ROLE etl_loader      IS 'Загрузка датасета: INSERT во все таблицы, обход триггера 50% и построчного аудита';

-- ---------------------------------------------------------------------
-- 2. ПОЛЬЗОВАТЕЛИ (пароли-заглушки: сменить до запуска, лучше через \password)
-- ---------------------------------------------------------------------
DO $$
DECLARE
    u RECORD;
BEGIN
    FOR u IN SELECT * FROM (VALUES
        ('analyst_ivanov',    'ChangeMe_analyst_1!'),
        ('operator_petrova',  'ChangeMe_operator_1!'),
        ('committee_sidorov', 'ChangeMe_committee_1!'),
        ('dba_nata',          'ChangeMe_admin_1!'),
        ('etl_runner',        'ChangeMe_etl_1!')
    ) AS v(name, pwd)
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = u.name) THEN
            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L CONNECTION LIMIT 5', u.name, u.pwd);
        END IF;
    END LOOP;
END;
$$;

GRANT credit_analyst  TO analyst_ivanov;
GRANT credit_operator TO operator_petrova;
GRANT loan_committee  TO committee_sidorov;
GRANT db_admin        TO dba_nata;
GRANT etl_loader      TO etl_runner;

-- ---------------------------------------------------------------------
-- 3. БАЗОВАЯ ЗАЧИСТКА: у PUBLIC не остаётся ничего лишнего
-- ---------------------------------------------------------------------
DO $$
BEGIN
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO credit_analyst, credit_operator, loan_committee, db_admin, etl_loader',
                   current_database());
END;
$$;

REVOKE ALL ON SCHEMA credit                      FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA credit     FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA credit     FROM PUBLIC;
-- По умолчанию PostgreSQL даёт EXECUTE на функции всем (PUBLIC) — отзываем.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA credit     FROM PUBLIC;

ALTER DEFAULT PRIVILEGES IN SCHEMA credit REVOKE ALL ON TABLES    FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit REVOKE ALL ON SEQUENCES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit REVOKE ALL ON FUNCTIONS FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 4. ОБЕЗЛИЧЕННЫЕ ПРЕДСТАВЛЕНИЯ ДЛЯ АНАЛИТИКА
-- ---------------------------------------------------------------------
-- Представления работают с правами владельца (не security_invoker), поэтому
-- аналитик читает данные, не имея прав на базовые таблицы.
-- security_barrier не даёт пользовательским функциям в WHERE увидеть
-- скрытые столбцы до применения фильтров представления.
--
-- Что убрано/изменено:
--   loan_id (внешний ID Lending Club)  -> ключ application_id (внутренний суррогат)
--   annual_inc (точный доход)          -> income_band (диапазон)
--   emp_title, zip_code, url,
--   description, title (свободный текст), earliest_cr_line -> удалены
--   детальная информация hardship / settlement -> не выдаётся
CREATE OR REPLACE VIEW credit.v_analyst_loans
WITH (security_barrier = true) AS
SELECT  a.application_id,
        a.issue_date,
        a.term,
        a.purpose,
        a.application_type,
        a.loan_amnt,
        l.funded_amnt,
        l.int_rate,
        l.installment,
        l.grade,
        l.sub_grade,
        l.loan_status,
        CASE
            WHEN ap.annual_inc IS NULL     THEN 'unknown'
            WHEN ap.annual_inc <  30000    THEN '<30k'
            WHEN ap.annual_inc <  60000    THEN '30k-60k'
            WHEN ap.annual_inc < 100000    THEN '60k-100k'
            WHEN ap.annual_inc < 150000    THEN '100k-150k'
            ELSE '150k+'
        END                                AS income_band,
        ap.home_ownership,
        ap.verification_status,
        ap.emp_length,
        ap.addr_state,
        cp.dti,
        cp.delinq_2yrs,
        cp.fico_range_low,
        cp.fico_range_high,
        cp.inq_last_6mths,
        cp.open_acc,
        cp.pub_rec,
        cp.revol_bal,
        cp.revol_util,
        cp.total_acc,
        credit.risk_level(l.funded_amnt, ap.annual_inc, cp.dti) AS risk_level
FROM        credit.loan_application a
JOIN        credit.loan              l  ON l.application_id  = a.application_id
LEFT JOIN   credit.applicant_profile ap ON ap.application_id = a.application_id
LEFT JOIN   credit.credit_profile    cp ON cp.application_id = a.application_id;

CREATE OR REPLACE VIEW credit.v_analyst_performance
WITH (security_barrier = true) AS
SELECT  l.application_id,
        lp.total_pymnt,
        lp.total_rec_prncp,
        lp.total_rec_int,
        lp.total_rec_late_fee,
        lp.recoveries,
        lp.collection_recovery_fee,
        lp.out_prncp,
        lp.last_pymnt_d,
        lp.last_fico_range_low,
        lp.last_fico_range_high
FROM    credit.loan_performance lp
JOIN    credit.loan             l ON l.loan_id = lp.loan_id;

-- zip_code и свободный текст loan_title убраны (косвенные идентификаторы).
CREATE OR REPLACE VIEW credit.v_analyst_rejected
WITH (security_barrier = true) AS
SELECT  rejected_id,
        amount_requested,
        application_date,
        risk_score,
        dti,
        state,
        emp_length,
        policy_code
FROM    credit.rejected_application;

COMMENT ON VIEW credit.v_analyst_loans IS 'Обезличенный набор для аналитика (без ПДн и точного дохода)';

-- ---------------------------------------------------------------------
-- 5. credit_analyst — только обезличенные VIEW
-- ---------------------------------------------------------------------
GRANT USAGE  ON SCHEMA credit TO credit_analyst;
GRANT SELECT ON credit.v_analyst_loans,
                credit.v_analyst_performance,
                credit.v_analyst_rejected
      TO credit_analyst;
-- Функции из представления проверяются по правам ВЫЗЫВАЮЩЕГО (а не владельца view),
-- поэтому нужен EXECUTE на чистую функцию risk_level (она не читает таблиц).
GRANT EXECUTE ON FUNCTION credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO credit_analyst;
-- На базовые таблицы, audit_log и calc_credit_risk (читает таблицы) прав нет.

-- ---------------------------------------------------------------------
-- 6. credit_operator — ввод заявок и кредитов
-- ---------------------------------------------------------------------
GRANT USAGE ON SCHEMA credit TO credit_operator;

GRANT SELECT, INSERT, UPDATE ON credit.loan_application,
                                credit.applicant_profile,
                                credit.credit_profile
      TO credit_operator;

GRANT SELECT, INSERT ON credit.loan TO credit_operator;
-- Правка кредита — только условий. loan_id, application_id, loan_status не меняются.
GRANT UPDATE (funded_amnt, funded_amnt_inv, int_rate, installment,
              grade, sub_grade, pymnt_plan, initial_list_status)
      ON credit.loan TO credit_operator;

GRANT SELECT ON credit.loan_grade TO credit_operator;
GRANT EXECUTE ON FUNCTION credit.calc_credit_risk(BIGINT), credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO credit_operator;
-- DELETE нет ни на одной таблице; loan_performance, hardship, settlement,
-- rejected_application и audit_log недоступны.

-- ---------------------------------------------------------------------
-- 7. loan_committee — решения по кредитам
-- ---------------------------------------------------------------------
GRANT USAGE ON SCHEMA credit TO loan_committee;

-- Столбцы, не нужные для решения, исключены (emp_title, zip_code, url, description, title).
GRANT SELECT (application_id, loan_amnt, term, purpose, application_type, issue_date)
      ON credit.loan_application TO loan_committee;
GRANT SELECT (profile_id, application_id, emp_length, home_ownership,
              annual_inc, verification_status, addr_state)
      ON credit.applicant_profile TO loan_committee;

GRANT SELECT ON credit.credit_profile,
                credit.loan,
                credit.loan_performance,
                credit.loan_grade
      TO loan_committee;

GRANT UPDATE (loan_status) ON credit.loan TO loan_committee;

GRANT SELECT, INSERT, UPDATE ON credit.hardship, credit.settlement TO loan_committee;
GRANT EXECUTE ON FUNCTION credit.calc_credit_risk(BIGINT), credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO loan_committee;

-- ---------------------------------------------------------------------
-- 8. db_admin — администрирование
-- ---------------------------------------------------------------------
GRANT USAGE, CREATE ON SCHEMA credit TO db_admin;
GRANT ALL ON ALL TABLES    IN SCHEMA credit TO db_admin;
GRANT ALL ON ALL SEQUENCES IN SCHEMA credit TO db_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA credit TO db_admin;

-- Журнал читает, но не меняет (ни он сам, ни кто-либо ещё).
REVOKE UPDATE, DELETE, TRUNCATE ON credit.audit_log FROM db_admin;

-- Встроенная роль для мониторинга: pg_stat_statements, pg_stat_* и т.п.
GRANT pg_monitor TO db_admin;

ALTER DEFAULT PRIVILEGES IN SCHEMA credit GRANT ALL ON TABLES    TO db_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit GRANT ALL ON SEQUENCES TO db_admin;

-- ---------------------------------------------------------------------
-- 8a. etl_loader — массовая загрузка
-- ---------------------------------------------------------------------
-- Обходит только триггер 50% и построчный аудит (см. credit.is_bulk_loader()).
-- Ограничения PK/FK/CHECK действуют. Читать audit_log и менять/удалять данные
-- загрузчик не может; вместо построчного аудита вызывает credit.log_bulk_load().
GRANT USAGE ON SCHEMA credit TO etl_loader;
GRANT SELECT, INSERT ON credit.loan_grade, credit.loan_application, credit.applicant_profile,
                        credit.credit_profile, credit.loan, credit.loan_performance,
                        credit.hardship, credit.settlement, credit.rejected_application
      TO etl_loader;
GRANT EXECUTE ON FUNCTION credit.log_bulk_load(TEXT, BIGINT, TEXT) TO etl_loader;

-- ---------------------------------------------------------------------
-- 9. ПОСЛЕДОВАТЕЛЬНОСТИ (BIGSERIAL) для ролей, которые делают INSERT
-- ---------------------------------------------------------------------
DO $$
DECLARE
    x RECORD;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('credit_operator', 'loan_application',  'application_id'),
        ('credit_operator', 'applicant_profile', 'profile_id'),
        ('credit_operator', 'credit_profile',    'credit_profile_id'),
        ('loan_committee',  'hardship',          'hardship_id'),
        ('loan_committee',  'settlement',        'settlement_id'),
        ('etl_loader',      'loan_application',  'application_id'),
        ('etl_loader',      'applicant_profile', 'profile_id'),
        ('etl_loader',      'credit_profile',    'credit_profile_id'),
        ('etl_loader',      'loan_performance',  'performance_id'),
        ('etl_loader',      'hardship',          'hardship_id'),
        ('etl_loader',      'settlement',        'settlement_id'),
        ('etl_loader',      'rejected_application','rejected_id')
    ) AS v(grantee, tbl, col)
    LOOP
        EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I',
                       pg_get_serial_sequence('credit.' || x.tbl, x.col), x.grantee);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------
-- 10. ПРОВЕРКА ИТОГОВЫХ ПРАВ
-- ---------------------------------------------------------------------
-- Таблицы и представления:
--   SELECT grantee, table_name, privilege_type
--     FROM information_schema.role_table_grants
--    WHERE table_schema = 'credit' AND grantee IN
--          ('credit_analyst','credit_operator','loan_committee','db_admin')
--    ORDER BY grantee, table_name, privilege_type;
-- Столбцы:
--   SELECT grantee, table_name, column_name, privilege_type
--     FROM information_schema.column_privileges
--    WHERE table_schema = 'credit' AND grantee IN ('loan_committee','credit_operator')
--    ORDER BY grantee, table_name, column_name;
