-- =====================================================================
-- sql/triggers_functions.sql
-- Роль: Администратор БД
-- Проект: кредитная БД Lending Club (PostgreSQL, схемы credit и mart, 14 таблиц)
--
-- Содержимое:
--   0. Режим массовой загрузки      : credit.is_bulk_loader(), credit.log_bulk_load()
--   1. Расчёт кредитного риска      : credit.risk_level(), credit.calc_credit_risk()
--   2. Триггер бизнес-правила       : trg_loan_income_limit  (BEFORE INSERT OR UPDATE ON loan)
--   3. Аудит данных                 : credit.audit_log + триггеры trg_audit_row / trg_audit_truncate
--   4. Аудит DDL и GRANT/REVOKE     : event-триггеры trg_audit_ddl_end / trg_audit_ddl_drop
--   5. Обновление витрины           : mart.refresh_risk_mart()
--
-- Порядок выполнения (подробно см. run_all.sh):
--   schema.sql -> triggers_functions.sql -> roles.sql -> загрузка данных (r_etl_loader)
--   -> queries.sql (витрина mart) -> roles.sql ещё раз (права на витрину)
-- Скрипт идемпотентен (CREATE OR REPLACE / IF NOT EXISTS / DROP TRIGGER IF EXISTS).
-- Запускать суперпользователем (event-триггеры создаёт только суперпользователь).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. РЕЖИМ МАССОВОЙ ЗАГРУЗКИ (ETL)
-- ---------------------------------------------------------------------
-- Историческая загрузка датасета (миллионы строк, rejected — десятки миллионов) не должна упираться в
-- бизнес-правило «кредит <= 50% дохода» (исторические данные его нарушают)
-- и не должна писать по 4 строки журнала на каждую строку данных.
-- Поэтому пользователи, входящие в роль r_etl_loader, обходят ТОЛЬКО эти два
-- триггера. PK/FK/CHECK/UNIQUE продолжают работать.
-- Определяется по session_user (его нельзя подменить командой SET ROLE).
-- Проверка по pg_auth_members, а не pg_has_role: у pg_has_role суперпользователь
-- «входит» в любую роль и обходил бы аудит.
CREATE OR REPLACE FUNCTION credit.is_bulk_loader()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM   pg_auth_members m
        JOIN   pg_roles r ON r.oid = m.roleid  AND r.rolname = 'r_etl_loader'
        JOIN   pg_roles u ON u.oid = m.member  AND u.rolname = session_user
    );
$$;

-- ---------------------------------------------------------------------
-- 1. КРЕДИТНЫЙ РИСК
-- ---------------------------------------------------------------------
-- Показатели (оба есть в схеме):
--   LTI = loan_amnt / annual_inc   — доля кредита в годовом доходе
--   DTI = credit_profile.dti, %    — долговая нагрузка заёмщика (в Lending Club
--                                    считается БЕЗ ипотеки и БЕЗ нового кредита)
--
-- Правило (пороги — параметры политики, их нужно калибровать по loan_status):
--   HIGH   : LTI >= 0.40  ИЛИ  DTI >= 30
--   MEDIUM : LTI >= 0.20  ИЛИ  DTI >= 20
--   LOW    : иначе
--   Нет подтверждённого дохода (NULL или <= 0) -> HIGH (консервативно).
--   DTI неизвестен (NULL)                      -> оценка только по LTI.
-- ---------------------------------------------------------------------

-- Чистая функция расчёта: без обращения к таблицам, поэтому её можно
-- использовать и в представлениях (см. roles.sql), и в расчёте по loan_id.
CREATE OR REPLACE FUNCTION credit.risk_level(
    p_loan_amnt  NUMERIC,
    p_annual_inc NUMERIC,
    p_dti        NUMERIC
) RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_lti NUMERIC;
BEGIN
    IF p_annual_inc IS NULL OR p_annual_inc <= 0 OR p_loan_amnt IS NULL THEN
        RETURN 'HIGH';                        -- доход не подтверждён
    END IF;

    v_lti := p_loan_amnt / p_annual_inc;

    IF v_lti >= 0.40 OR COALESCE(p_dti, 0) >= 30 THEN
        RETURN 'HIGH';
    ELSIF v_lti >= 0.20 OR COALESCE(p_dti, 0) >= 20 THEN
        RETURN 'MEDIUM';
    END IF;
    RETURN 'LOW';
END;
$$;

-- Основная функция задания. В схеме нет отдельной сущности «заёмщик»
-- (нет member_id), поэтому заёмщик идентифицируется выданным кредитом loan_id.
-- SECURITY DEFINER: вызывающему не нужен прямой доступ к annual_inc —
-- наружу выходит только уровень риска (принцип наименьших привилегий).
CREATE OR REPLACE FUNCTION credit.calc_credit_risk(p_loan_id BIGINT)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
DECLARE
    v_amnt NUMERIC;
    v_inc  NUMERIC;
    v_dti  NUMERIC;
BEGIN
    SELECT l.funded_amnt, ap.annual_inc, cp.dti
      INTO v_amnt, v_inc, v_dti
      FROM credit.loan l
      LEFT JOIN credit.applicant_profile ap ON ap.application_id = l.application_id
      LEFT JOIN credit.credit_profile    cp ON cp.application_id = l.application_id
     WHERE l.loan_id = p_loan_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Кредит с loan_id = % не найден', p_loan_id
            USING ERRCODE = 'no_data_found';
    END IF;

    RETURN credit.risk_level(v_amnt, v_inc, v_dti);
END;
$$;

COMMENT ON FUNCTION credit.calc_credit_risk(BIGINT) IS
  'Уровень кредитного риска HIGH/MEDIUM/LOW по LTI (кредит/доход) и DTI';

-- ---------------------------------------------------------------------
-- 2. ТРИГГЕР БИЗНЕС-ПРАВИЛА: сумма кредита <= 50% годового дохода
-- ---------------------------------------------------------------------
-- В схеме есть только annual_inc (годовой доход на момент заявки),
-- поэтому он используется как «годовая выручка». Сумма кредита = loan.funded_amnt.
--
-- Проверка выполняется только если изменилась сумма или заявка: обновление
-- loan_status у старого кредита не должно блокироваться из-за давно
-- выданной суммы.
-- SECURITY DEFINER: оператор вводит кредит, но не обязан иметь права на
-- applicant_profile; FOR SHARE блокирует строку дохода до конца транзакции,
-- чтобы параллельное изменение дохода не обошло проверку.
CREATE OR REPLACE FUNCTION credit.trg_check_loan_income_limit()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
DECLARE
    v_inc   NUMERIC;
    v_limit NUMERIC;
BEGIN
    IF credit.is_bulk_loader() THEN
        RETURN NEW;                            -- массовая загрузка, см. раздел 0
    END IF;

    IF TG_OP = 'UPDATE'
       AND NEW.funded_amnt   IS NOT DISTINCT FROM OLD.funded_amnt
       AND NEW.application_id IS NOT DISTINCT FROM OLD.application_id THEN
        RETURN NEW;
    END IF;

    SELECT ap.annual_inc
      INTO v_inc
      FROM credit.applicant_profile ap
     WHERE ap.application_id = NEW.application_id
       FOR SHARE;

    IF NOT FOUND OR v_inc IS NULL OR v_inc <= 0 THEN
        RAISE EXCEPTION 'Нельзя выдать кредит % (заявка %): годовой доход заёмщика не указан или равен 0, проверить лимит 50%% невозможно',
            NEW.loan_id, NEW.application_id
            USING ERRCODE = 'check_violation',
                  HINT    = 'Сначала внесите доход заёмщика в applicant_profile.annual_inc';
    END IF;

    v_limit := round(v_inc * 0.5, 2);

    IF NEW.funded_amnt > v_limit THEN
        RAISE EXCEPTION 'Сумма кредита % превышает 50%% годового дохода заёмщика (доход %, максимум %)',
            NEW.funded_amnt, v_inc, v_limit
            USING ERRCODE = 'check_violation',
                  HINT    = 'Уменьшите сумму кредита до ' || v_limit || ' или ниже';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_loan_income_limit ON credit.loan;
CREATE TRIGGER trg_loan_income_limit
    BEFORE INSERT OR UPDATE ON credit.loan
    FOR EACH ROW
    EXECUTE FUNCTION credit.trg_check_loan_income_limit();

-- ---------------------------------------------------------------------
-- 3. АУДИТ
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS credit.audit_log (
    audit_id        BIGSERIAL    PRIMARY KEY,
    event_time      TIMESTAMPTZ  NOT NULL DEFAULT now(),
    db_user         TEXT         NOT NULL,            -- кто выполнил (см. примечание ниже)
    table_schema    TEXT         NOT NULL,
    table_name      TEXT         NOT NULL,
    operation       TEXT         NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE','TRUNCATE','BULK_LOAD','DDL')),
    row_pk          TEXT,                             -- значение PK изменённой строки
    old_data        JSONB,                            -- NULL для INSERT
    new_data        JSONB,                            -- NULL для DELETE
    changed_columns TEXT[],                           -- только для UPDATE
    txid            BIGINT,
    client_addr     INET,
    app_name        TEXT
);

CREATE INDEX IF NOT EXISTS idx_audit_log_time  ON credit.audit_log (event_time);
CREATE INDEX IF NOT EXISTS idx_audit_log_table ON credit.audit_log (table_name, operation);
CREATE INDEX IF NOT EXISTS idx_audit_log_user  ON credit.audit_log (db_user);

COMMENT ON TABLE credit.audit_log IS
  'Журнал изменений таблиц с ПДн / финансовой информацией и DDL. Только добавление. Сам содержит ПДн — доступ только r_db_admin.';

-- Примечание о db_user.
-- Триггерная функция выполняется как SECURITY DEFINER: пользователям не нужно
-- (и нельзя) давать INSERT в audit_log, иначе они смогли бы подделывать журнал.
-- Внутри такой функции current_user = владелец функции, поэтому пишется
-- session_user — логин, под которым открыто соединение. Без SET ROLE
-- session_user и current_user совпадают.
CREATE OR REPLACE FUNCTION credit.trg_audit_row()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
DECLARE
    v_old     JSONB;
    v_new     JSONB;
    v_changed TEXT[];
BEGIN
    IF credit.is_bulk_loader() THEN
        RETURN NULL;                           -- массовая загрузка: см. log_bulk_load()
    END IF;

    IF TG_OP IN ('UPDATE', 'DELETE') THEN v_old := to_jsonb(OLD); END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN v_new := to_jsonb(NEW); END IF;

    IF TG_OP = 'UPDATE' THEN
        IF v_old = v_new THEN
            RETURN NULL;                       -- холостое обновление не логируем
        END IF;
        SELECT array_agg(n.key ORDER BY n.key)
          INTO v_changed
          FROM jsonb_each(v_new) AS n(key, value)
         WHERE v_old -> n.key IS DISTINCT FROM n.value;
    END IF;

    INSERT INTO credit.audit_log
           (event_time, db_user, table_schema, table_name, operation,
            row_pk, old_data, new_data, changed_columns,
            txid, client_addr, app_name)
    VALUES (now(), session_user, TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP,
            COALESCE(v_new, v_old) ->> TG_ARGV[0], v_old, v_new, v_changed,
            txid_current(), inet_client_addr(), current_setting('application_name'));

    RETURN NULL;                               -- AFTER-триггер: значение игнорируется
END;
$$;

-- Загрузчик вместо построчного аудита оставляет одну запись на пакет.
CREATE OR REPLACE FUNCTION credit.log_bulk_load(p_table TEXT, p_rows BIGINT, p_source TEXT)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
    INSERT INTO credit.audit_log
           (event_time, db_user, table_schema, table_name, operation,
            new_data, txid, client_addr, app_name)
    VALUES (now(), session_user, 'credit', p_table, 'BULK_LOAD',
            jsonb_build_object('bulk_load', true, 'rows', p_rows, 'source', p_source),
            txid_current(), inet_client_addr(), current_setting('application_name'));
$$;

-- TRUNCATE не вызывает строковые триггеры, поэтому отдельный триггер уровня оператора.
CREATE OR REPLACE FUNCTION credit.trg_audit_truncate()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
BEGIN
    INSERT INTO credit.audit_log
           (event_time, db_user, table_schema, table_name, operation,
            txid, client_addr, app_name)
    VALUES (now(), session_user, TG_TABLE_SCHEMA, TG_TABLE_NAME, 'TRUNCATE',
            txid_current(), inet_client_addr(), current_setting('application_name'));
    RETURN NULL;
END;
$$;

-- Защита самого журнала от изменений (append-only).
CREATE OR REPLACE FUNCTION credit.trg_audit_log_immutable()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'audit_log доступен только для добавления: операция % запрещена', TG_OP
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_no_change ON credit.audit_log;
CREATE TRIGGER trg_audit_log_no_change
    BEFORE UPDATE OR DELETE ON credit.audit_log
    FOR EACH ROW EXECUTE FUNCTION credit.trg_audit_log_immutable();

DROP TRIGGER IF EXISTS trg_audit_log_no_truncate ON credit.audit_log;
CREATE TRIGGER trg_audit_log_no_truncate
    BEFORE TRUNCATE ON credit.audit_log
    FOR EACH STATEMENT EXECUTE FUNCTION credit.trg_audit_log_immutable();

-- Подключение аудита к таблицам: (таблица, столбец PK).
-- Аудируются все 10 таблиц с ПДн / финансовой информацией (перечень из матрицы доступа, п. 5.2).
-- Не аудируются открытые справочники: loan_grade, loan_status_ref, loan_purpose_ref, us_state.
-- Подключить таблицу — одна строка в массиве ниже.
DO $$
DECLARE
    t RECORD;
BEGIN
    FOR t IN
        SELECT * FROM (VALUES
            ('loan_application',      'application_id'),
            ('applicant_profile',     'profile_id'),
            ('credit_profile',        'credit_profile_id'),
            ('credit_profile_detail', 'credit_profile_detail_id'),
            ('joint_application',     'joint_id'),
            ('loan',                  'loan_id'),
            ('loan_performance',      'performance_id'),
            ('hardship',              'hardship_id'),
            ('settlement',            'settlement_id'),
            ('rejected_application',  'rejected_id')
        ) AS v(tbl, pk)
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_row ON credit.%I', t.tbl);
        EXECUTE format(
            'CREATE TRIGGER trg_audit_row
                 AFTER INSERT OR UPDATE OR DELETE ON credit.%I
                 FOR EACH ROW EXECUTE FUNCTION credit.trg_audit_row(%L)',
            t.tbl, t.pk);

        EXECUTE format('DROP TRIGGER IF EXISTS trg_audit_truncate ON credit.%I', t.tbl);
        EXECUTE format(
            'CREATE TRIGGER trg_audit_truncate
                 AFTER TRUNCATE ON credit.%I
                 FOR EACH STATEMENT EXECUTE FUNCTION credit.trg_audit_truncate()',
            t.tbl);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------
-- 4. АУДИТ ИЗМЕНЕНИЯ СТРУКТУРЫ И ПРАВ (CREATE / ALTER / DROP / GRANT / REVOKE / REFRESH)
-- ---------------------------------------------------------------------
-- Требование п. 5.2 матрицы доступа. Текст запроса НЕ сохраняется:
-- в нём могут быть пароли (ALTER ROLE ... PASSWORD). Фиксируются команда и объект.
-- Не покрыто event-триггерами PostgreSQL: CREATE/ALTER/DROP ROLE и DATABASE
-- (глобальные объекты) — для них служит log_statement = 'ddl' (ops/postgresql_logging.conf).
CREATE OR REPLACE FUNCTION credit.trg_audit_ddl()
RETURNS EVENT_TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP
        CONTINUE WHEN COALESCE(r.schema_name, '') LIKE 'pg_temp%';
        INSERT INTO credit.audit_log
               (event_time, db_user, table_schema, table_name, operation,
                new_data, txid, client_addr, app_name)
        VALUES (now(), session_user, COALESCE(r.schema_name, ''),
                COALESCE(r.object_identity, r.command_tag), 'DDL',
                jsonb_build_object('command', r.command_tag, 'object_type', r.object_type),
                txid_current(), inet_client_addr(), current_setting('application_name'));
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION credit.trg_audit_drop()
RETURNS EVENT_TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, credit
AS $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP
        CONTINUE WHEN r.is_temporary OR COALESCE(r.schema_name, '') LIKE 'pg_temp%';
        CONTINUE WHEN r.original IS NOT TRUE;      -- только явно удалённое, без каскадных мелочей
        INSERT INTO credit.audit_log
               (event_time, db_user, table_schema, table_name, operation,
                new_data, txid, client_addr, app_name)
        VALUES (now(), session_user, COALESCE(r.schema_name, ''),
                COALESCE(r.object_identity, r.object_type), 'DDL',
                jsonb_build_object('command', 'DROP', 'object_type', r.object_type),
                txid_current(), inet_client_addr(), current_setting('application_name'));
    END LOOP;
END;
$$;

DROP EVENT TRIGGER IF EXISTS trg_audit_ddl_end;
CREATE EVENT TRIGGER trg_audit_ddl_end ON ddl_command_end
    EXECUTE FUNCTION credit.trg_audit_ddl();

DROP EVENT TRIGGER IF EXISTS trg_audit_ddl_drop;
CREATE EVENT TRIGGER trg_audit_ddl_drop ON sql_drop
    EXECUTE FUNCTION credit.trg_audit_drop();

-- Если событийный триггер помешает DDL, его можно временно выключить:
--   ALTER EVENT TRIGGER trg_audit_ddl_end DISABLE;

-- ---------------------------------------------------------------------
-- 5. ОБНОВЛЕНИЕ ВИТРИНЫ mart.mv_borrower_risk_mart
-- ---------------------------------------------------------------------
-- REFRESH MATERIALIZED VIEW может выполнить только ВЛАДЕЛЕЦ витрины, а GRANT ALL
-- этого права не даёт (см. примечание к матрице доступа). Поэтому r_db_admin вызывает
-- эту функцию: она SECURITY DEFINER и принадлежит владельцу витрины (владельца
-- выравнивает roles.sql). Факт обновления попадает в audit_log через event-триггер.
-- CONCURRENTLY не блокирует чтение; нужен уникальный индекс (в queries.sql он есть)
-- и уже заполненная витрина — иначе делается обычный REFRESH.
CREATE SCHEMA IF NOT EXISTS mart;

CREATE OR REPLACE FUNCTION mart.refresh_risk_mart(p_concurrently BOOLEAN DEFAULT TRUE)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, mart
AS $$
DECLARE
    v_started TIMESTAMPTZ := clock_timestamp();
    v_pop     BOOLEAN;
    v_mode    TEXT;
BEGIN
    SELECT ispopulated INTO v_pop
      FROM pg_matviews
     WHERE schemaname = 'mart' AND matviewname = 'mv_borrower_risk_mart';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Витрина mart.mv_borrower_risk_mart не найдена: сначала выполните queries.sql';
    END IF;

    IF p_concurrently AND v_pop THEN
        EXECUTE 'REFRESH MATERIALIZED VIEW CONCURRENTLY mart.mv_borrower_risk_mart';
        v_mode := 'CONCURRENTLY';
    ELSE
        EXECUTE 'REFRESH MATERIALIZED VIEW mart.mv_borrower_risk_mart';
        v_mode := 'обычный (чтение блокируется)';
    END IF;

    RETURN format('Витрина обновлена: режим %s, %s мс, пользователь %s',
                  v_mode,
                  round(EXTRACT(EPOCH FROM clock_timestamp() - v_started) * 1000),
                  session_user);
END;
$$;
