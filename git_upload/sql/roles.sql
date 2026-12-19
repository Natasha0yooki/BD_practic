-- =====================================================================
-- sql/roles.sql
-- Роль: Администратор БД
-- Проект: кредитная БД Lending Club (PostgreSQL, схемы credit и mart, 14 таблиц)
--
-- Реализует матрицу доступа из «ПР №2» (названия ролей и пользователей — оттуда).
-- Запускать суперпользователем ДВАЖДЫ (скрипт идемпотентен):
--   1) после triggers_functions.sql — создаются роли, права на credit, представления;
--   2) после queries.sql (когда появилась витрина mart.mv_borrower_risk_mart) —
--      добавляются права и представление для витрины.
--   psql -U postgres -d credit_db -f sql/roles.sql
--
-- Группы (NOLOGIN)        Пользователи (LOGIN, пароли задаются отдельно: \password имя)
--   r_credit_analyst        analyst_user
--   r_operator              operator_user
--   r_credit_committee      committee_user
--   r_db_admin              db_admin_user
--   r_etl_loader            etl_user         (техническая роль загрузки датасета; в матрицу не входит)
--
-- Отличия от примера из ПР №2 (все — в сторону более строгих прав, обоснование в docs/admin_report.md):
--   * аналитик читает не базовые таблицы и не столбцы витрины, а обезличенные представления
--     с псевдонимом вместо loan_id/application_id (application_id = loan_id по prepare_data.py,
--     то есть совпадает с публичным id Lending Club), доход — диапазоном;
--   * последовательности выдаются только тем таблицам, куда роль вставляет строки;
--   * у комитета скрыты url (заявка) и zip_code (адрес): для решения не нужны, а решение по
--     территории — риск дискриминации;
--   * у администратора отозваны права на изменение журнала аудита и на таблицу секрета псевдонимов.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. РОЛИ И ПОЛЬЗОВАТЕЛИ
-- ---------------------------------------------------------------------
DO $$
DECLARE
    r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['r_credit_analyst','r_operator','r_credit_committee','r_db_admin','r_etl_loader']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE', r);
        END IF;
    END LOOP;

    -- Пользователи БЕЗ пароля: пароль задаётся отдельно (\password имя) и не хранится в скриптах.
    FOREACH r IN ARRAY ARRAY['analyst_user','operator_user','committee_user','db_admin_user','etl_user']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 5', r);
        END IF;
    END LOOP;
END;
$$;

COMMENT ON ROLE r_credit_analyst   IS 'Аналитик: только обезличенные представления и открытые справочники';
COMMENT ON ROLE r_operator         IS 'Оператор: ввод и корректировка заявок, профилей, отклонённых заявок';
COMMENT ON ROLE r_credit_committee IS 'Кредитный комитет: чтение для принятия решений';
COMMENT ON ROLE r_db_admin         IS 'Администратор БД: схема, данные, мониторинг, чтение audit_log';
COMMENT ON ROLE r_etl_loader       IS 'Загрузка датасета: INSERT, обход триггера 50% и построчного аудита';

GRANT r_credit_analyst   TO analyst_user;
GRANT r_operator         TO operator_user;
GRANT r_credit_committee TO committee_user;
GRANT r_db_admin         TO db_admin_user;
GRANT r_etl_loader       TO etl_user;

-- ---------------------------------------------------------------------
-- 2. ЗАЧИСТКА PUBLIC
-- ---------------------------------------------------------------------
DO $$
BEGIN
    EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO r_credit_analyst, r_operator, r_credit_committee, r_db_admin, r_etl_loader',
                   current_database());
END;
$$;

REVOKE ALL ON SCHEMA credit, mart                  FROM PUBLIC;
REVOKE ALL ON ALL TABLES    IN SCHEMA credit, mart FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA credit, mart FROM PUBLIC;
-- По умолчанию PostgreSQL выдаёт EXECUTE на любые функции роли PUBLIC — отзываем.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA credit, mart FROM PUBLIC;

ALTER DEFAULT PRIVILEGES IN SCHEMA credit, mart REVOKE ALL ON TABLES    FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit, mart REVOKE ALL ON SEQUENCES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit, mart REVOKE ALL ON FUNCTIONS FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 3. СЕКРЕТ ПСЕВДОНИМОВ И ДИАПАЗОН ДОХОДА
-- ---------------------------------------------------------------------
-- Псевдоним pid = первые 16 hex-символов sha256(application_id || секрет).
-- Без секрета (он лежит в таблице, доступной только владельцу) исходный id по
-- псевдониму не восстановить даже перебором. Смена секрета меняет все псевдонимы.
CREATE TABLE IF NOT EXISTS credit.app_secret (
    name  TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
INSERT INTO credit.app_secret (name, value)
VALUES ('pid_salt', gen_random_uuid()::text || gen_random_uuid()::text)
ON CONFLICT (name) DO NOTHING;
REVOKE ALL ON credit.app_secret FROM PUBLIC;

-- Диапазон дохода вместо точного значения.
CREATE OR REPLACE FUNCTION credit.income_band(p_inc NUMERIC)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_inc IS NULL     THEN 'unknown'
        WHEN p_inc <  30000    THEN '<30k'
        WHEN p_inc <  60000    THEN '30k-60k'
        WHEN p_inc < 100000    THEN '60k-100k'
        WHEN p_inc < 150000    THEN '100k-150k'
        ELSE '150k+'
    END;
$$;

-- ---------------------------------------------------------------------
-- 4. ОБЕЗЛИЧЕННЫЕ ПРЕДСТАВЛЕНИЯ ДЛЯ АНАЛИТИКА (по п. 5.1 матрицы доступа)
-- ---------------------------------------------------------------------
-- Представления работают с правами владельца: аналитик читает данные, не имея прав
-- на таблицы. security_barrier не даёт функциям в WHERE увидеть скрытые столбцы.
-- Во всех представлениях одинаковый ключ pid, поэтому их можно соединять между собой.
-- Убрано: исходные id; emp_title, zip_code, title, description, url, loan_title;
--         точный доход (диапазон); даты hardship/settlement (год); причины и суммы hardship.
DO $views$
DECLARE
    pid  TEXT := $p$substr(encode(sha256(convert_to(%s::text || (SELECT s.value FROM credit.app_secret s WHERE s.name = 'pid_salt'), 'UTF8')), 'hex'), 1, 16)$p$;
    tbl  TEXT;
    cols TEXT;
BEGIN
    EXECUTE format($v$
        CREATE OR REPLACE VIEW credit.v_analyst_loans WITH (security_barrier = true) AS
        SELECT %1$s AS pid,
               a.issue_date, a.term, a.purpose, a.application_type, a.loan_amnt, a.policy_code,
               l.funded_amnt, l.funded_amnt_inv, l.int_rate, l.installment, l.grade, l.sub_grade,
               l.loan_status, l.pymnt_plan, l.initial_list_status, l.disbursement_method,
               credit.income_band(ap.annual_inc) AS income_band,
               ap.home_ownership, ap.verification_status, ap.emp_length, ap.addr_state,
               cp.dti, cp.delinq_2yrs, cp.fico_range_low, cp.fico_range_high, cp.inq_last_6mths,
               cp.open_acc, cp.pub_rec, cp.revol_bal, cp.revol_util, cp.total_acc,
               credit.risk_level(l.funded_amnt, ap.annual_inc, cp.dti) AS risk_level
        FROM       credit.loan_application a
        JOIN       credit.loan              l  ON l.application_id  = a.application_id
        LEFT JOIN  credit.applicant_profile ap ON ap.application_id = a.application_id
        LEFT JOIN  credit.credit_profile    cp ON cp.application_id = a.application_id
        $v$, format(pid, 'a.application_id'));

    EXECUTE format($v$
        CREATE OR REPLACE VIEW credit.v_analyst_performance WITH (security_barrier = true) AS
        SELECT %1$s AS pid,
               lp.total_pymnt, lp.total_pymnt_inv, lp.total_rec_prncp, lp.total_rec_int,
               lp.total_rec_late_fee, lp.recoveries, lp.collection_recovery_fee,
               lp.last_pymnt_d, lp.last_pymnt_amnt, lp.next_pymnt_d, lp.out_prncp, lp.out_prncp_inv,
               lp.last_credit_pull_d, lp.last_fico_range_low, lp.last_fico_range_high
        FROM credit.loan_performance lp
        JOIN credit.loan l ON l.loan_id = lp.loan_id
        $v$, format(pid, 'l.application_id'));

    EXECUTE format($v$
        CREATE OR REPLACE VIEW credit.v_analyst_hardship WITH (security_barrier = true) AS
        SELECT %1$s AS pid,
               h.hardship_flag, h.hardship_type, h.hardship_status, h.hardship_loan_status,
               h.hardship_length, h.deferral_term, h.hardship_dpd
        FROM credit.hardship h
        JOIN credit.loan l ON l.loan_id = h.loan_id
        $v$, format(pid, 'l.application_id'));

    EXECUTE format($v$
        CREATE OR REPLACE VIEW credit.v_analyst_settlement WITH (security_barrier = true) AS
        SELECT %1$s AS pid,
               s.debt_settlement_flag, s.settlement_status, s.settlement_percentage, s.settlement_term,
               round(s.settlement_amount, -3)                    AS settlement_amount_rounded,
               EXTRACT(YEAR FROM s.settlement_date)::INT         AS settlement_year
        FROM credit.settlement s
        JOIN credit.loan l ON l.loan_id = s.loan_id
        $v$, format(pid, 'l.application_id'));

    -- Отклонённые заявки: связи с другими таблицами нет, поэтому ключ — rejected_id (суррогатный).
    EXECUTE $v$
        CREATE OR REPLACE VIEW credit.v_analyst_rejected WITH (security_barrier = true) AS
        SELECT r.rejected_id, r.amount_requested,
               EXTRACT(YEAR FROM r.application_date)::INT AS application_year,
               CASE WHEN r.risk_score IS NULL THEN NULL
                    ELSE (floor(r.risk_score / 50) * 50)::INT || '-' || (floor(r.risk_score / 50) * 50 + 49)::INT
               END AS risk_score_band,
               r.dti, r.state, r.emp_length, r.policy_code
        FROM credit.rejected_application r
        $v$;

    -- credit_profile_detail и joint_application: все показатели, но вместо ключей pid,
    -- а даты заменены годом. Список столбцов строится по каталогу (схема может расширяться).
    FOREACH tbl IN ARRAY ARRAY['credit_profile_detail', 'joint_application'] LOOP
        SELECT string_agg(
                   CASE WHEN c.data_type = 'date'
                        THEN format('EXTRACT(YEAR FROM d.%1$I)::INT AS %2$I', c.column_name, c.column_name || '_year')
                        ELSE format('d.%I', c.column_name) END,
                   ', ' ORDER BY c.ordinal_position)
          INTO cols
          FROM information_schema.columns c
         WHERE c.table_schema = 'credit' AND c.table_name = tbl
           AND c.column_name NOT IN ('application_id', 'credit_profile_detail_id', 'joint_id');

        EXECUTE format(
            'CREATE OR REPLACE VIEW credit.%I WITH (security_barrier = true) AS SELECT %s AS pid, %s FROM credit.%I d',
            CASE tbl WHEN 'credit_profile_detail' THEN 'v_analyst_credit_detail' ELSE 'v_analyst_joint' END,
            format(pid, 'd.application_id'), cols, tbl);
    END LOOP;
END;
$views$;

-- ---------------------------------------------------------------------
-- 5. ПРАВА РОЛЕЙ НА СХЕМУ credit
-- ---------------------------------------------------------------------

-- 5.1 r_credit_analyst — только обезличенные представления и открытые справочники
GRANT USAGE ON SCHEMA credit, mart TO r_credit_analyst;
GRANT SELECT ON credit.loan_grade, credit.loan_status_ref, credit.loan_purpose_ref, credit.us_state
      TO r_credit_analyst;
GRANT SELECT ON credit.v_analyst_loans, credit.v_analyst_performance, credit.v_analyst_hardship,
                credit.v_analyst_settlement, credit.v_analyst_rejected,
                credit.v_analyst_credit_detail, credit.v_analyst_joint
      TO r_credit_analyst;
-- Функции из представлений проверяются по правам ВЫЗЫВАЮЩЕГО, а не владельца view.
-- Обе функции чистые: не читают таблиц.
GRANT EXECUTE ON FUNCTION credit.income_band(NUMERIC),
                          credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO r_credit_analyst;

-- 5.2 r_operator — регистрация и корректировка заявок (матрица, п. 4)
GRANT USAGE ON SCHEMA credit TO r_operator;
GRANT SELECT, INSERT, UPDATE ON credit.loan_application,
                                credit.applicant_profile,
                                credit.rejected_application
      TO r_operator;
-- Остальное — только чтение: кредитная история, кредиты и платежи оператор не меняет.
GRANT SELECT ON credit.credit_profile, credit.credit_profile_detail, credit.joint_application,
                credit.loan, credit.loan_performance, credit.hardship, credit.settlement,
                credit.loan_grade, credit.loan_status_ref, credit.loan_purpose_ref, credit.us_state
      TO r_operator;
GRANT EXECUTE ON FUNCTION credit.calc_credit_risk(BIGINT),
                          credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO r_operator;
-- DELETE нет нигде. Доступа к витрине mart нет.

-- 5.3 r_credit_committee — только чтение (матрица, п. 4)
GRANT USAGE ON SCHEMA credit, mart TO r_credit_committee;
GRANT SELECT ON credit.credit_profile, credit.credit_profile_detail, credit.joint_application,
                credit.loan, credit.loan_performance, credit.hardship, credit.settlement,
                credit.rejected_application,
                credit.loan_grade, credit.loan_status_ref, credit.loan_purpose_ref, credit.us_state
      TO r_credit_committee;
-- Заявка и профиль: все столбцы, кроме url и zip_code (список строится по каталогу).
DO $$
DECLARE
    x RECORD;
BEGIN
    FOR x IN SELECT * FROM (VALUES ('loan_application', 'url'), ('applicant_profile', 'zip_code')) AS v(tbl, hidden)
    LOOP
        EXECUTE format('REVOKE SELECT ON credit.%I FROM r_credit_committee', x.tbl);
        EXECUTE format(
            'GRANT SELECT (%s) ON credit.%I TO r_credit_committee',
            (SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
               FROM information_schema.columns
              WHERE table_schema = 'credit' AND table_name = x.tbl AND column_name <> x.hidden),
            x.tbl);
    END LOOP;
END;
$$;
GRANT EXECUTE ON FUNCTION credit.calc_credit_risk(BIGINT),
                          credit.risk_level(NUMERIC, NUMERIC, NUMERIC) TO r_credit_committee;

-- 5.4 r_db_admin — администрирование (матрица, п. 4)
GRANT USAGE, CREATE ON SCHEMA credit, mart TO r_db_admin;
GRANT ALL ON ALL TABLES    IN SCHEMA credit, mart TO r_db_admin;
GRANT ALL ON ALL SEQUENCES IN SCHEMA credit, mart TO r_db_admin;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA credit, mart TO r_db_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit, mart GRANT ALL ON TABLES    TO r_db_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA credit, mart GRANT ALL ON SEQUENCES TO r_db_admin;

-- Журнал читает, но не меняет; секрет псевдонимов не видит (иначе мог бы «раскрыть» их).
REVOKE UPDATE, DELETE, TRUNCATE ON credit.audit_log FROM r_db_admin;
REVOKE ALL ON credit.app_secret FROM r_db_admin;
-- Встроенная роль мониторинга (pg_stat_statements, pg_stat_* и т.п.).
GRANT pg_monitor TO r_db_admin;

-- 5.5 r_etl_loader — загрузка датасета (prepare_data.py + load_data.sql)
GRANT USAGE ON SCHEMA credit TO r_etl_loader;
GRANT SELECT, INSERT ON credit.loan_grade, credit.loan_application, credit.applicant_profile,
                        credit.credit_profile, credit.credit_profile_detail, credit.joint_application,
                        credit.loan, credit.loan_performance, credit.hardship, credit.settlement,
                        credit.rejected_application
      TO r_etl_loader;
GRANT SELECT ON credit.loan_status_ref, credit.loan_purpose_ref, credit.us_state TO r_etl_loader;
GRANT EXECUTE ON FUNCTION credit.log_bulk_load(TEXT, BIGINT, TEXT) TO r_etl_loader;
-- Обходит ТОЛЬКО триггер 50% и построчный аудит (credit.is_bulk_loader()). Ограничения целостности
-- действуют. Не может читать audit_log, менять и удалять данные.

-- 5.6 Последовательности: только те, куда роль вставляет строки.
--     (У etl_loader ещё UPDATE: load_data.sql делает setval для application_id.)
DO $$
DECLARE
    x   RECORD;
    seq TEXT;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('r_operator',   'loan_application',      'application_id',           'USAGE, SELECT'),
        ('r_operator',   'applicant_profile',     'profile_id',               'USAGE, SELECT'),
        ('r_operator',   'rejected_application',  'rejected_id',              'USAGE, SELECT'),
        ('r_etl_loader', 'loan_application',      'application_id',           'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'applicant_profile',     'profile_id',               'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'credit_profile',        'credit_profile_id',        'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'credit_profile_detail', 'credit_profile_detail_id', 'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'joint_application',     'joint_id',                 'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'loan_performance',      'performance_id',           'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'hardship',              'hardship_id',              'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'settlement',            'settlement_id',            'USAGE, SELECT, UPDATE'),
        ('r_etl_loader', 'rejected_application',  'rejected_id',              'USAGE, SELECT, UPDATE')
    ) AS v(grantee, tbl, col, privs)
    LOOP
        seq := pg_get_serial_sequence('credit.' || x.tbl, x.col);   -- работает и для serial, и для IDENTITY
        EXECUTE format('GRANT %s ON SEQUENCE %s TO %I', x.privs, seq, x.grantee);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------
-- 6. ВИТРИНА mart.mv_borrower_risk_mart (если уже создана queries.sql)
-- ---------------------------------------------------------------------
DO $mart$
DECLARE
    v_owner TEXT;
BEGIN
    SELECT matviewowner INTO v_owner FROM pg_matviews
     WHERE schemaname = 'mart' AND matviewname = 'mv_borrower_risk_mart';

    IF v_owner IS NULL THEN
        RAISE NOTICE 'Витрины mart.mv_borrower_risk_mart ещё нет: выполните queries.sql и запустите roles.sql повторно';
        RETURN;
    END IF;

    -- Функция обновления должна принадлежать владельцу витрины (иначе REFRESH не сработает).
    EXECUTE format('ALTER FUNCTION mart.refresh_risk_mart(BOOLEAN) OWNER TO %I', v_owner);
    EXECUTE 'REVOKE ALL ON FUNCTION mart.refresh_risk_mart(BOOLEAN) FROM PUBLIC';
    EXECUTE 'GRANT EXECUTE ON FUNCTION mart.refresh_risk_mart(BOOLEAN) TO r_db_admin';

    -- Аналитик витрину напрямую не читает: в ней есть loan_id, profile_id и точный доход.
    -- Вместо этого — представление с псевдонимом и диапазоном дохода. Дополнительно
    -- показаны обе оценки риска: из витрины (по грейду и DTI) и по LTI и DTI
    -- (credit.risk_level); их сопоставление — в sql/risk_calibration.sql.
    EXECUTE $v$
        CREATE OR REPLACE VIEW mart.v_risk_mart_analyst WITH (security_barrier = true) AS
        SELECT substr(encode(sha256(convert_to(l.application_id::text ||
                   (SELECT s.value FROM credit.app_secret s WHERE s.name = 'pid_salt'), 'UTF8')), 'hex'), 1, 16) AS pid,
               m.addr_state, m.home_ownership,
               credit.income_band(m.annual_inc) AS income_band,
               m.dti, m.revol_util, m.fico_mid, m.purpose, m.loan_amnt, m.term, m.grade,
               m.int_rate, m.installment, m.payment_to_income_pct, m.outstanding_principal,
               m.loan_status, m.risk_level,
               credit.risk_level(m.loan_amnt, m.annual_inc, m.dti) AS risk_level_lti_dti
        FROM mart.mv_borrower_risk_mart m
        JOIN credit.loan l ON l.loan_id = m.loan_id
        $v$;

    EXECUTE 'GRANT SELECT ON mart.v_risk_mart_analyst TO r_credit_analyst';
    EXECUTE 'GRANT SELECT ON mart.mv_borrower_risk_mart TO r_credit_committee';
    -- Администратору — всё, что положено матрицей (REFRESH — через функцию выше).
    EXECUTE 'GRANT ALL ON ALL TABLES IN SCHEMA mart TO r_db_admin';
    RAISE NOTICE 'Права на витрину mart выданы (владелец витрины: %)', v_owner;
END;
$mart$;

-- ---------------------------------------------------------------------
-- 7. ПРОВЕРКА ИТОГОВЫХ ПРАВ
-- ---------------------------------------------------------------------
--   SELECT grantee, table_schema, table_name, string_agg(privilege_type, ', ' ORDER BY privilege_type) AS privs
--     FROM information_schema.role_table_grants
--    WHERE table_schema IN ('credit','mart')
--      AND grantee IN ('r_credit_analyst','r_operator','r_credit_committee','r_db_admin','r_etl_loader')
--    GROUP BY 1,2,3 ORDER BY 1,2,3;
--   SELECT grantee, table_name, column_name, privilege_type FROM information_schema.column_privileges
--    WHERE table_schema = 'credit' AND grantee = 'r_credit_committee'
--      AND table_name IN ('applicant_profile','loan_application');
