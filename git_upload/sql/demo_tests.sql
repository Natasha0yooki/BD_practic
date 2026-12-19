-- =====================================================================
-- sql/demo_tests.sql — демонстрация и доказательства для защиты
-- Запускать суперпользователем на ПУСТОЙ БД после:
--   schema.sql -> triggers_functions.sql -> roles.sql -> queries.sql -> roles.sql
--   psql -U postgres -d credit_demo -f sql/demo_tests.sql
-- Ошибки в этом файле ожидаемы: они и есть доказательства запретов,
-- поэтому ON_ERROR_STOP выключен. Все данные вымышленные.
-- =====================================================================
\set ON_ERROR_STOP off
\pset pager off
\pset null '∅'
SET search_path = credit, public;

\echo
\echo '######## 0. ТЕСТОВЫЕ ДАННЫЕ ########'
\echo '--- etl_user: справочник грейдов (загрузка) ---'
SET SESSION AUTHORIZATION etl_user;
INSERT INTO credit.loan_grade (grade, sub_grade)
SELECT LEFT(g || i, 1), g || i
FROM   unnest(ARRAY['A','B','C','D','E','F','G']) g, generate_series(1, 5) i;
RESET SESSION AUTHORIZATION;

\echo '--- operator_user: регистрирует заявки и профили заявителей ---'
SET SESSION AUTHORIZATION operator_user;
INSERT INTO credit.loan_application (application_id, loan_amnt, term, purpose, title, application_type, issue_date, url) VALUES
 (1, 10000, 36, 'car',                'Тест: авто',       'Individual', '2018-01-01', 'http://example.test/1'),
 (2, 15000, 36, 'credit_card',        'Тест: карта',      'Individual', '2018-02-01', 'http://example.test/2'),
 (3, 20000, 60, 'debt_consolidation', 'Тест: долги',      'Individual', '2018-03-01', 'http://example.test/3'),
 (4, 30000, 60, 'home_improvement',   'Тест: ремонт',     'Individual', '2018-04-01', 'http://example.test/4'),
 (5,  5000, 36, 'other',              'Тест: без дохода', 'Individual', '2018-05-01', 'http://example.test/5');
INSERT INTO credit.applicant_profile (application_id, emp_title, emp_length, home_ownership, annual_inc, verification_status, addr_state, zip_code) VALUES
 (1, 'Тестовый инженер',  '5 years',   'RENT',     80000, 'Verified',        'CA', '945xx'),
 (2, 'Тестовый менеджер', '2 years',   'MORTGAGE', 50000, 'Source Verified', 'TX', '750xx'),
 (3, 'Тестовый учитель',  '10+ years', 'OWN',      45000, 'Not Verified',    'NY', '100xx'),
 (4, 'Тестовый курьер',   '< 1 year',  'RENT',     40000, 'Verified',        'FL', '331xx');
RESET SESSION AUTHORIZATION;

\echo '--- etl_user: кредитная история приходит из бюро (оператору запрещена) ---'
SET SESSION AUTHORIZATION etl_user;
INSERT INTO credit.credit_profile (application_id, dti, fico_range_low, fico_range_high, delinq_2yrs) VALUES
 (1, 12.00, 740, 744, 0), (2, 22.00, 690, 694, 1), (3, 28.00, 660, 664, 2), (4, 35.00, 640, 644, 3);
RESET SESSION AUTHORIZATION;

\echo '--- db_admin_user: выдача кредитов (лимит 50% дохода соблюдён) ---'
SET SESSION AUTHORIZATION db_admin_user;
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status) VALUES
 (1001, 1, 10000,  7.50, 311.00, 'A', 'A4', 'Current'),
 (1002, 2, 15000, 12.40, 500.00, 'B', 'B4', 'Current'),
 (1003, 3, 20000, 18.90, 520.00, 'D', 'D2', 'Current');
INSERT INTO credit.loan_performance (loan_id, total_pymnt, total_rec_prncp, out_prncp) VALUES
 (1001, 1200, 800, 9200), (1002, 2500, 1700, 13300), (1003, 3100, 2000, 18000);
RESET SESSION AUTHORIZATION;

-- =====================================================================
\echo
\echo '######## 1. РАСЧЁТ КРЕДИТНОГО РИСКА ########'
SELECT l.loan_id, l.funded_amnt, ap.annual_inc, cp.dti,
       round(l.funded_amnt / ap.annual_inc, 3) AS lti,
       credit.calc_credit_risk(l.loan_id)      AS risk
FROM   credit.loan l
JOIN   credit.applicant_profile ap USING (application_id)
JOIN   credit.credit_profile    cp USING (application_id)
ORDER  BY l.loan_id;

\echo '--- граничные случаи формулы: risk_level(кредит, доход, dti) ---'
SELECT * FROM (VALUES
  ('LTI 0.10, DTI 10',   credit.risk_level(10000, 100000, 10)),
  ('LTI 0.25, DTI 10',   credit.risk_level(25000, 100000, 10)),
  ('LTI 0.10, DTI 25',   credit.risk_level(10000, 100000, 25)),
  ('LTI 0.45, DTI 5',    credit.risk_level(45000, 100000,  5)),
  ('LTI 0.10, DTI 31',   credit.risk_level(10000, 100000, 31)),
  ('доход NULL',         credit.risk_level(10000, NULL,   10)),
  ('доход 0',            credit.risk_level(10000, 0,      10)),
  ('DTI NULL, LTI 0.10', credit.risk_level(10000, 100000, NULL))
) AS t(case_description, risk);

\echo '--- несуществующий кредит ---'
SELECT credit.calc_credit_risk(999999);

-- =====================================================================
\echo
\echo '######## 2. ТРИГГЕР: сумма кредита <= 50% годового дохода (выдаёт db_admin_user) ########'
SET SESSION AUTHORIZATION db_admin_user;

\echo '--- INSERT: 30000 при доходе 40000 (лимит 20000) -> ОШИБКА ---'
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
VALUES (1004, 4, 30000, 22.00, 800.00, 'E', 'E1', 'Current');

\echo '--- INSERT: ровно 50% (20000 при 40000) -> ПРОХОДИТ ---'
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
VALUES (1004, 4, 20000, 22.00, 800.00, 'E', 'E1', 'Current');

\echo '--- UPDATE: поднять сумму кредита 1001 до 50000 (лимит 40000) -> ОШИБКА ---'
UPDATE credit.loan SET funded_amnt = 50000 WHERE loan_id = 1001;

\echo '--- INSERT: заявка 5 без профиля/дохода -> ОШИБКА ---'
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
VALUES (1005, 5, 5000, 10.00, 160.00, 'C', 'C1', 'Current');

\echo '--- UPDATE статуса (сумма не менялась) -> ПРОХОДИТ ---'
UPDATE credit.loan SET loan_status = 'Late (31-120 days)' WHERE loan_id = 1003;
RESET SESSION AUTHORIZATION;

-- =====================================================================
\echo
\echo '######## 3. АУДИТ ########'
SET SESSION AUTHORIZATION operator_user;
UPDATE credit.applicant_profile SET annual_inc = 90000 WHERE application_id = 1;
RESET SESSION AUTHORIZATION;

SET SESSION AUTHORIZATION db_admin_user;
INSERT INTO credit.hardship (loan_id, hardship_flag, hardship_type, hardship_status)
VALUES (1003, 'Y', 'INTEREST ONLY-3 MONTHS DEFERRAL', 'ACTIVE');
DELETE FROM credit.loan_application WHERE application_id = 5;
RESET SESSION AUTHORIZATION;

SET SESSION AUTHORIZATION db_admin_user;
\echo '--- журнал изменений данных: кто, когда, что ---'
SELECT audit_id, to_char(event_time, 'HH24:MI:SS') AS time,
       db_user, table_name, operation, row_pk, changed_columns
FROM   credit.audit_log
WHERE  operation <> 'DDL'
ORDER  BY audit_id;

\echo '--- пример UPDATE: старые и новые данные (JSONB) ---'
\x on
SELECT audit_id, db_user, table_name, operation, row_pk, changed_columns,
       jsonb_pretty(old_data) AS old_data, jsonb_pretty(new_data) AS new_data
FROM   credit.audit_log
WHERE  operation = 'UPDATE' AND table_name = 'applicant_profile'
ORDER  BY audit_id LIMIT 1;
\x off

\echo '--- сводка активности по пользователям/таблицам ---'
SELECT db_user, table_name, operation, count(*)
FROM   credit.audit_log WHERE operation <> 'DDL'
GROUP  BY 1,2,3 ORDER BY 1,2,3;

\echo '--- попытка подделать журнал под db_admin -> ОШИБКА ---'
UPDATE credit.audit_log SET db_user = 'nobody' WHERE audit_id = 1;
DELETE FROM credit.audit_log;
RESET SESSION AUTHORIZATION;

\echo '--- попытка подделать журнал под суперпользователем -> ОШИБКА триггера ---'
DELETE FROM credit.audit_log WHERE audit_id = 1;
TRUNCATE credit.audit_log;

\echo '--- журнал DDL: структура и права (последние события) ---'
SET SESSION AUTHORIZATION db_admin_user;
CREATE INDEX idx_demo_tmp ON credit.loan (int_rate);
DROP INDEX credit.idx_demo_tmp;
GRANT SELECT ON credit.loan_grade TO r_credit_analyst;
SELECT db_user, operation, table_name, new_data->>'command' AS command
FROM   credit.audit_log WHERE operation = 'DDL'
ORDER  BY audit_id DESC LIMIT 5;
RESET SESSION AUTHORIZATION;

-- =====================================================================
\echo
\echo '######## 4. ДОКАЗАТЕЛЬСТВА РАЗГРАНИЧЕНИЯ ПРАВ ########'

\echo
\echo '=== r_credit_analyst (analyst_user) ==='
SET SESSION AUTHORIZATION analyst_user;
\echo '[OK ] обезличенное представление: псевдоним вместо id, диапазон вместо дохода'
SELECT pid, loan_amnt, grade, income_band, addr_state, dti, risk_level
FROM   credit.v_analyst_loans ORDER BY pid LIMIT 4;
\echo '[OK ] представления соединяются по pid'
SELECT count(*) AS joined_rows FROM credit.v_analyst_loans l JOIN credit.v_analyst_performance p USING (pid);
\echo '[OK ] открытые справочники'
SELECT count(*) AS grades FROM credit.loan_grade;
\echo '[ERR] базовая таблица loan'
SELECT * FROM credit.loan;
\echo '[ERR] точный доход'
SELECT annual_inc FROM credit.applicant_profile;
\echo '[ERR] ПДн-поле zip_code'
SELECT zip_code FROM credit.applicant_profile;
\echo '[ERR] audit_log'
SELECT * FROM credit.audit_log;
\echo '[ERR] секрет псевдонимов'
SELECT * FROM credit.app_secret;
\echo '[ERR] запись'
UPDATE credit.loan SET loan_status = 'Fully Paid';
\echo '[ERR] функция по loan_id'
SELECT credit.calc_credit_risk(1001);
\echo '[ERR] в представлении нет столбцов ПДн'
SELECT emp_title FROM credit.v_analyst_loans;
\echo '[ERR] витрина напрямую (loan_id, profile_id, точный доход)'
SELECT * FROM mart.mv_borrower_risk_mart;
RESET SESSION AUTHORIZATION;

\echo
\echo '=== r_operator (operator_user) ==='
SET SESSION AUTHORIZATION operator_user;
\echo '[OK ] чтение заявок и расчёт риска'
SELECT loan_id, credit.calc_credit_risk(loan_id) AS risk FROM credit.loan ORDER BY loan_id LIMIT 2;
\echo '[ERR] DELETE'
DELETE FROM credit.loan_application WHERE application_id = 1;
\echo '[ERR] INSERT кредита'
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
VALUES (2001, 1, 1000, 5, 30, 'A', 'A1', 'Current');
\echo '[ERR] UPDATE кредитной истории'
UPDATE credit.credit_profile SET dti = 0;
\echo '[ERR] UPDATE платежей'
UPDATE credit.loan_performance SET total_pymnt = 0;
\echo '[ERR] журнал и витрина'
SELECT * FROM credit.audit_log;
SELECT * FROM mart.mv_borrower_risk_mart;
\echo '[ERR] обезличенные представления аналитика'
SELECT * FROM credit.v_analyst_loans;
RESET SESSION AUTHORIZATION;

\echo
\echo '=== r_credit_committee (committee_user) ==='
SET SESSION AUTHORIZATION committee_user;
\echo '[OK ] чтение данных для решения'
SELECT application_id, emp_title, emp_length, annual_inc, addr_state FROM credit.applicant_profile ORDER BY 1 LIMIT 2;
\echo '[ERR] zip_code (скрыт)'
SELECT zip_code FROM credit.applicant_profile;
\echo '[ERR] SELECT * (в таблице есть скрытый столбец)'
SELECT * FROM credit.applicant_profile;
\echo '[ERR] url заявки (скрыт)'
SELECT url FROM credit.loan_application;
\echo '[ERR] любая запись'
UPDATE credit.loan SET loan_status = 'Charged Off' WHERE loan_id = 1003;
INSERT INTO credit.settlement (loan_id, debt_settlement_flag) VALUES (1003, 'Y');
DELETE FROM credit.hardship;
\echo '[ERR] журнал, секрет'
SELECT * FROM credit.audit_log;
SELECT * FROM credit.app_secret;
RESET SESSION AUTHORIZATION;

\echo
\echo '=== r_db_admin (db_admin_user) ==='
SET SESSION AUTHORIZATION db_admin_user;
\echo '[OK ] чтение журнала и данных'
SELECT count(*) AS audit_rows FROM credit.audit_log;
SELECT count(*) AS loans FROM credit.loan;
\echo '[ERR] изменение журнала'
UPDATE credit.audit_log SET operation = 'INSERT';
\echo '[ERR] секрет псевдонимов (админ не может раскрыть псевдонимы)'
SELECT * FROM credit.app_secret;
\echo '[ERR] REFRESH напрямую: GRANT ALL не делает владельцем'
REFRESH MATERIALIZED VIEW mart.mv_borrower_risk_mart;
RESET SESSION AUTHORIZATION;

\echo
\echo '=== роль без членства ==='
CREATE ROLE intruder LOGIN;
SET SESSION AUTHORIZATION intruder;
SELECT count(*) FROM credit.loan;
SELECT * FROM credit.v_analyst_loans;
RESET SESSION AUTHORIZATION;
DROP ROLE intruder;

-- =====================================================================
\echo
\echo '######## 5. ВИТРИНА: REFRESH через функцию владельца ########'
SET SESSION AUTHORIZATION db_admin_user;
SELECT mart.refresh_risk_mart();
\echo '--- второй вызов (CONCURRENTLY) ---'
SELECT mart.refresh_risk_mart(true);
SELECT db_user, new_data->>'command' AS command, table_name
FROM   credit.audit_log WHERE new_data->>'command' = 'REFRESH MATERIALIZED VIEW' ORDER BY audit_id;
RESET SESSION AUTHORIZATION;

SET SESSION AUTHORIZATION committee_user;
\echo '[OK ] комитет читает витрину'
SELECT loan_id, grade, risk_level FROM mart.mv_borrower_risk_mart ORDER BY loan_id;
RESET SESSION AUTHORIZATION;

SET SESSION AUTHORIZATION analyst_user;
\echo '[OK ] аналитик читает витрину через обезличенное представление; видны обе модели риска'
SELECT pid, income_band, grade, risk_level AS risk_by_grade_dti, risk_level_lti_dti AS risk_by_lti_dti
FROM   mart.v_risk_mart_analyst ORDER BY pid;
RESET SESSION AUTHORIZATION;

\echo '--- псевдоним скрывает идентификатор: настоящие application_id = 1..4, аналитик видит только pid ---'
SELECT application_id AS real_application_id FROM credit.loan ORDER BY 1 LIMIT 4;
SET SESSION AUTHORIZATION analyst_user;
SELECT pid, length(pid) AS pid_len FROM mart.v_risk_mart_analyst ORDER BY pid LIMIT 4;
RESET SESSION AUTHORIZATION;

-- =====================================================================
\echo
\echo '######## 6. РЕЖИМ МАССОВОЙ ЗАГРУЗКИ (r_etl_loader) ########'
\echo 'Сравнение: 5000 кредитов (4 таблицы) через db_admin_user (триггер 50% + аудит) и через etl_user.'
SELECT max(audit_id) AS a0 FROM credit.audit_log \gset
\timing on

\echo '--- db_admin_user ---'
SET SESSION AUTHORIZATION db_admin_user;
INSERT INTO credit.loan_application (application_id, loan_amnt, term, issue_date)
SELECT 100000 + g, 10000, 36, '2017-01-01' FROM generate_series(1, 5000) g;
INSERT INTO credit.applicant_profile (application_id, annual_inc)
SELECT 100000 + g, 80000 FROM generate_series(1, 5000) g;
INSERT INTO credit.credit_profile (application_id, dti)
SELECT 100000 + g, 15 FROM generate_series(1, 5000) g;
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
SELECT 100000 + g, 100000 + g, 10000, 9.5, 300, 'B', 'B2', 'Fully Paid' FROM generate_series(1, 5000) g;
RESET SESSION AUTHORIZATION;

\echo '--- etl_user: те же 5000 (+ кредиты, нарушающие 50%: допустимо для истории) ---'
SET SESSION AUTHORIZATION etl_user;
INSERT INTO credit.loan_application (application_id, loan_amnt, term, issue_date)
SELECT 200000 + g, 10000, 36, '2017-01-01' FROM generate_series(1, 5000) g;
INSERT INTO credit.applicant_profile (application_id, annual_inc)
SELECT 200000 + g, 15000 FROM generate_series(1, 5000) g;          -- доход 15000, кредит 10000 > 50%
INSERT INTO credit.credit_profile (application_id, dti)
SELECT 200000 + g, 15 FROM generate_series(1, 5000) g;
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
SELECT 200000 + g, 200000 + g, 10000, 9.5, 300, 'B', 'B2', 'Fully Paid' FROM generate_series(1, 5000) g;
SELECT credit.log_bulk_load('loan', 5000, 'demo generate_series');
RESET SESSION AUTHORIZATION;
\timing off

\echo '--- в журнале: построчные записи администратора и ОДНА запись пакета загрузчика ---'
SELECT db_user, operation, count(*) AS audit_rows FROM credit.audit_log
WHERE  audit_id > :a0 AND operation <> 'DDL'
GROUP  BY db_user, operation ORDER BY db_user, operation;
\echo '--- запись пакета ---'
SELECT db_user, table_name, operation, new_data FROM credit.audit_log WHERE operation = 'BULK_LOAD';

\echo '--- ограничения целостности у загрузчика работают (дубль PK, CHECK, FK) -> ОШИБКИ ---'
SET SESSION AUTHORIZATION etl_user;
INSERT INTO credit.loan_application (application_id, loan_amnt, term, issue_date) VALUES (200001, 10000, 36, '2017-01-01');
INSERT INTO credit.loan_application (application_id, loan_amnt, term, issue_date) VALUES (299999, -5, 36, '2017-01-01');
INSERT INTO credit.loan_application (application_id, loan_amnt, term, purpose, issue_date) VALUES (299998, 5, 36, 'no_such_purpose', '2017-01-01');
\echo '--- загрузчик не может читать журнал и менять/удалять данные -> ОШИБКИ ---'
SELECT count(*) FROM credit.audit_log;
UPDATE credit.loan SET loan_status = 'Current' WHERE loan_id = 200001;
DELETE FROM credit.loan_application WHERE application_id = 200001;
RESET SESSION AUTHORIZATION;

\echo '--- обычный пользователь не получает обход: триггер 50% действует (оператору INSERT кредита закрыт правами, админу — триггером) ---'
SET SESSION AUTHORIZATION db_admin_user;
INSERT INTO credit.loan (loan_id, application_id, funded_amnt, int_rate, installment, grade, sub_grade, loan_status)
VALUES (999001, 200001, 10000, 9.5, 300, 'B', 'B2', 'Current');
RESET SESSION AUTHORIZATION;
