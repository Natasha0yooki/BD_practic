-- =====================================================================
-- queries.sql: аналитические запросы и витрина данных (упрощённая версия)
-- БД: PostgreSQL, схема credit (shema.sql), датасет Lending Club
-- =====================================================================
--
-- ДОПУЩЕНИЯ (их стоит назвать на защите):
-- 1) Заёмщик = запись applicant_profile. В датасете нет номера клиента
--    (member_id пуст), поэтому один заёмщик = один кредит.
-- 2) Чистая прибыль по кредиту = всё, что вернули (total_pymnt),
--    минус выданная сумма (funded_amnt). Если число отрицательное,
--    банк по этому кредиту в убытке.
-- 3) Залога в схеме и в датасете нет (кредиты необеспеченные).
--    Вместо залога берём «покрытие»: возвращённый основной долг
--    плюс взыскания (recoveries).
-- 4) «Последний год» считаем от самой поздней даты выдачи в данных,
--    а не от сегодняшней даты: датасет заканчивается 2018 годом.
-- =====================================================================

SET search_path TO credit, public;


-- =====================================================================
-- ЗАПРОС 1. CTE + JOIN
-- Цель: ТОП-5 заёмщиков по чистой прибыли за последний год и
-- их непогашенный остаток долга.
-- Как читать: CTE last_date находит последнюю дату выдачи; CTE loan_profit
-- собирает прибыль по каждому кредиту из 4 таблиц; в конце берём 5 лучших.
-- (Если бы у заёмщика было несколько кредитов, добавили бы
--  GROUP BY profile_id и SUM; здесь кредит один.)
-- =====================================================================
WITH last_date AS (
    SELECT MAX(issue_date) AS max_date
    FROM loan_application
),
loan_profit AS (
    SELECT
        ap.profile_id,
        l.loan_id,
        l.funded_amnt,
        COALESCE(lp.total_pymnt, 0) - l.funded_amnt AS net_profit,
        COALESCE(lp.out_prncp, 0)                   AS outstanding
    FROM loan_application la
    JOIN loan l                   ON l.application_id  = la.application_id
    JOIN applicant_profile ap     ON ap.application_id = la.application_id
    LEFT JOIN loan_performance lp ON lp.loan_id        = l.loan_id
    WHERE la.issue_date > (SELECT max_date FROM last_date) - 365
)
SELECT
    profile_id,
    loan_id,
    funded_amnt,
    ROUND(net_profit, 2) AS net_profit,
    outstanding          AS outstanding_principal
FROM loan_profit
ORDER BY net_profit DESC
LIMIT 5;


-- =====================================================================
-- ЗАПРОС 2. Оконная функция
-- Цель: найти списанные кредиты, у которых «обеспечение» (покрытие)
-- меньше 80% от суммы кредита, и сравнить их со средним по грейду.
-- Как читать:
--   secured: считаем сумму обеспечения по каждому кредиту.
--   with_ratio: считаем долю покрытия и среднюю долю по грейду
--     (AVG ... OVER (PARTITION BY grade): среднее по группе, но строки
--     не схлопываются, как при GROUP BY).
--   Среднее считаем ДО фильтра, иначе оно посчитается только по
--   «плохим» кредитам.
-- =====================================================================
WITH secured AS (
    SELECT
        l.loan_id,
        l.grade,
        l.funded_amnt,
        COALESCE(lp.total_rec_prncp, 0) + COALESCE(lp.recoveries, 0) AS secured_amount
    FROM loan l
    JOIN loan_performance lp ON lp.loan_id = l.loan_id
    WHERE l.loan_status = 'Charged Off'
      AND l.funded_amnt > 0
),
with_ratio AS (
    SELECT
        loan_id,
        grade,
        funded_amnt,
        secured_amount,
        secured_amount / funded_amnt                                  AS coverage,
        AVG(secured_amount / funded_amnt) OVER (PARTITION BY grade)   AS grade_avg_coverage
    FROM secured
)
SELECT
    loan_id,
    grade,
    funded_amnt,
    secured_amount,
    ROUND(coverage * 100, 1)           AS coverage_pct,
    ROUND(grade_avg_coverage * 100, 1) AS grade_avg_coverage_pct
FROM with_ratio
WHERE coverage < 0.8
ORDER BY grade, coverage
LIMIT 100;

-- Вариант для настоящего залога (если добавить таблицу collateral):
-- SELECT l.loan_id, l.funded_amnt, COALESCE(SUM(c.collateral_value), 0) AS collateral_total
-- FROM loan l
-- LEFT JOIN collateral c ON c.loan_id = l.loan_id
-- GROUP BY l.loan_id, l.funded_amnt
-- HAVING COALESCE(SUM(c.collateral_value), 0) < 0.8 * l.funded_amnt;


-- =====================================================================
-- ЗАПРОС 3. JOIN + GROUP BY
-- Цель: найти цели кредитования с наибольшей долей списанных кредитов.
-- Как читать: соединяем заявку и кредит, группируем по цели (purpose),
-- считаем количество и долю статуса 'Charged Off' через CASE.
-- =====================================================================
SELECT
    la.purpose,
    COUNT(*)                                                   AS loan_count,
    ROUND(AVG(la.loan_amnt), 2)                                AS avg_loan_amount,
    SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END) AS charged_off_count,
    ROUND(100.0 * SUM(CASE WHEN l.loan_status = 'Charged Off' THEN 1 ELSE 0 END)
          / COUNT(*), 2)                                       AS charged_off_pct
FROM loan_application la
JOIN loan l ON l.application_id = la.application_id
GROUP BY la.purpose
ORDER BY charged_off_pct DESC;


-- =====================================================================
-- ЗАПРОС 4. Доход и долговая нагрузка по грейду
-- Цель: сравнить средний доход, DTI и ставку в разных грейдах.
-- Как читать: от кредита подтягиваем профиль заёмщика и кредитную
-- историю (LEFT JOIN, чтобы не потерять кредиты без профиля).
-- =====================================================================
SELECT
    l.grade,
    COUNT(*)                     AS loan_count,
    ROUND(AVG(ap.annual_inc), 2) AS avg_annual_income,
    ROUND(AVG(cp.dti), 2)        AS avg_dti,
    ROUND(AVG(l.int_rate), 2)    AS avg_interest_rate
FROM loan l
LEFT JOIN applicant_profile ap ON ap.application_id = l.application_id
LEFT JOIN credit_profile cp    ON cp.application_id = l.application_id
GROUP BY l.grade
ORDER BY l.grade;


-- =====================================================================
-- ЗАПРОС 5. Платежи по статусу кредита
-- Цель: сравнить фактические платежи, возврат долга и взыскания
-- для разных статусов.
-- =====================================================================
SELECT
    l.loan_status,
    COUNT(*)                          AS loan_count,
    ROUND(AVG(lp.total_pymnt), 2)     AS avg_total_payment,
    ROUND(AVG(lp.total_rec_prncp), 2) AS avg_principal_returned,
    ROUND(AVG(lp.recoveries), 2)      AS avg_recoveries,
    ROUND(SUM(lp.total_pymnt), 2)     AS total_payments
FROM loan l
JOIN loan_performance lp ON lp.loan_id = l.loan_id
GROUP BY l.loan_status
ORDER BY total_payments DESC NULLS LAST;


-- =====================================================================
-- ЗАПРОС 6. Программы финансовых трудностей (hardship) по грейду
-- Цель: оценить, как часто встречается hardship и какова средняя сумма.
-- =====================================================================
SELECT
    l.grade,
    h.hardship_status,
    COUNT(*)                         AS hardship_loan_count,
    ROUND(AVG(h.hardship_amount), 2) AS avg_hardship_amount
FROM loan l
JOIN hardship h ON h.loan_id = l.loan_id
GROUP BY l.grade, h.hardship_status
ORDER BY l.grade, hardship_loan_count DESC;


-- =====================================================================
-- ЗАПРОС 7. Урегулирование задолженности (settlement) по грейду
-- Цель: сравнить количество и суммы урегулирований между грейдами.
-- =====================================================================
SELECT
    l.grade,
    COUNT(*)                              AS settled_loan_count,
    ROUND(AVG(s.settlement_amount), 2)    AS avg_settlement_amount,
    ROUND(AVG(s.settlement_percentage), 2) AS avg_settlement_pct,
    ROUND(SUM(s.settlement_amount), 2)    AS total_settlement_amount
FROM loan l
JOIN settlement s ON s.loan_id = l.loan_id
GROUP BY l.grade
ORDER BY settled_loan_count DESC;


-- =====================================================================
-- ЗАПРОС 8. МАТЕРИАЛИЗОВАННОЕ ПРЕДСТАВЛЕНИЕ (витрина данных)
-- Цель: одна готовая таблица по заёмщикам: профиль, финансовые
-- показатели, кредитная нагрузка и уровень риска.
-- Материализованное представление хранит результат запроса на диске,
-- поэтому аналитики читают его быстро, не пересчитывая JOIN-ы.
-- Данные обновляются командой REFRESH.
--
-- Правило риска (простая учебная модель):
--   HIGH   : грейд E, F, G или DTI >= 30
--   MEDIUM : грейд C, D или DTI >= 20
--   LOW    : всё остальное
-- Кредитная нагрузка = годовые платежи / годовой доход, %.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS mart;

DROP MATERIALIZED VIEW IF EXISTS mart.mv_borrower_risk_mart;

CREATE MATERIALIZED VIEW mart.mv_borrower_risk_mart AS
SELECT
    l.loan_id,
    ap.profile_id,
    ap.addr_state,
    ap.home_ownership,
    ap.annual_inc,
    cp.dti,
    cp.revol_util,
    (cp.fico_range_low + cp.fico_range_high) / 2.0                AS fico_mid,
    la.purpose,
    la.loan_amnt,
    la.term,
    l.grade,
    l.int_rate,
    l.installment,
    ROUND(100.0 * l.installment * 12 / NULLIF(ap.annual_inc, 0), 2) AS payment_to_income_pct,
    COALESCE(lp.out_prncp, 0)                                     AS outstanding_principal,
    l.loan_status,
    CASE
        WHEN l.grade IN ('E', 'F', 'G') OR cp.dti >= 30 THEN 'HIGH'
        WHEN l.grade IN ('C', 'D')      OR cp.dti >= 20 THEN 'MEDIUM'
        ELSE 'LOW'
    END                                                           AS risk_level
FROM loan l
JOIN loan_application la      ON la.application_id = l.application_id
JOIN applicant_profile ap     ON ap.application_id = l.application_id
JOIN credit_profile cp        ON cp.application_id = l.application_id
LEFT JOIN loan_performance lp ON lp.loan_id        = l.loan_id
WITH DATA;

-- Уникальный индекс нужен для REFRESH ... CONCURRENTLY
CREATE UNIQUE INDEX ux_mv_borrower_risk_loan ON mart.mv_borrower_risk_mart (loan_id);

-- Обновление витрины (на время обновления чтение блокируется)
REFRESH MATERIALIZED VIEW mart.mv_borrower_risk_mart;

-- Обновление без блокировки чтения
REFRESH MATERIALIZED VIEW CONCURRENTLY mart.mv_borrower_risk_mart;

-- Пример использования витрины: сколько кредитов в каждой группе риска
SELECT
    risk_level,
    COUNT(*)                                 AS loan_count,
    ROUND(AVG(annual_inc), 0)                AS avg_income,
    ROUND(AVG(payment_to_income_pct), 2)     AS avg_payment_to_income_pct,
    ROUND(SUM(outstanding_principal), 2)     AS outstanding_total
FROM mart.mv_borrower_risk_mart
GROUP BY risk_level
ORDER BY loan_count DESC;
