-- =====================================================================
-- sql/risk_calibration.sql — проверка и калибровка порогов кредитного риска
-- Запускать ПОСЛЕ загрузки реальных данных и создания витрины.
-- Часть A доступна аналитику (читает mart.v_risk_mart_analyst), часть B — администратору.
--
-- Идея: уровень риска имеет смысл, только если доля дефолтов растёт от LOW к HIGH.
-- Дефолт здесь = статус содержит 'Charged Off' или равен 'Default'. Кредиты с «открытым»
-- исходом (Current, Fully Paid и т.п.) в доле считаются как «не дефолт»: для чистой оценки
-- можно ограничить выборку завершёнными кредитами (см. условие completed).
-- =====================================================================
\pset pager off

-- ---------- A1. Доля дефолтов по модели витрины (грейд и DTI) ------------------
SELECT risk_level AS risk_by_grade_dti,
       count(*)                                                                          AS loans,
       round(100.0 * avg((loan_status ILIKE '%charged off%' OR loan_status = 'Default')::int), 2) AS default_pct
FROM   mart.v_risk_mart_analyst
GROUP  BY risk_level ORDER BY default_pct;

-- ---------- A2. То же по модели LTI и DTI (credit.risk_level) ------------------
SELECT risk_level_lti_dti AS risk_by_lti_dti,
       count(*)                                                                          AS loans,
       round(100.0 * avg((loan_status ILIKE '%charged off%' OR loan_status = 'Default')::int), 2) AS default_pct
FROM   mart.v_risk_mart_analyst
GROUP  BY risk_level_lti_dti ORDER BY default_pct;

-- ---------- A3. Кросс-таблица: где модели расходятся -----------------------------
SELECT risk_level AS by_grade_dti, risk_level_lti_dti AS by_lti_dti,
       count(*) AS loans,
       round(100.0 * avg((loan_status ILIKE '%charged off%' OR loan_status = 'Default')::int), 2) AS default_pct
FROM   mart.v_risk_mart_analyst
GROUP  BY 1, 2 ORDER BY 1, 2;

-- ---------- B1. Подбор порога LTI (только администратору: нужен точный доход) -----
-- Если доля дефолтов в соседних корзинах почти не различается, порог не работает.
SELECT CASE WHEN lti < 0.10 THEN '0.00-0.10' WHEN lti < 0.20 THEN '0.10-0.20' WHEN lti < 0.30 THEN '0.20-0.30'
            WHEN lti < 0.40 THEN '0.30-0.40' ELSE '0.40+' END AS lti_bucket,
       count(*) AS loans,
       round(100.0 * avg(is_default::int), 2) AS default_pct
FROM  (SELECT m.loan_amnt / NULLIF(m.annual_inc, 0) AS lti,
              (l.loan_status ILIKE '%charged off%' OR l.loan_status = 'Default') AS is_default
       FROM   mart.mv_borrower_risk_mart m JOIN credit.loan l ON l.loan_id = m.loan_id
       WHERE  m.annual_inc > 0) x
GROUP  BY 1 ORDER BY 1;

-- ---------- B2. Подбор порога DTI ---------------------------------------------------
SELECT CASE WHEN m.dti < 10 THEN '0-10' WHEN m.dti < 20 THEN '10-20' WHEN m.dti < 30 THEN '20-30' ELSE '30+' END AS dti_bucket,
       count(*) AS loans,
       round(100.0 * avg((l.loan_status ILIKE '%charged off%' OR l.loan_status = 'Default')::int), 2) AS default_pct
FROM   mart.mv_borrower_risk_mart m JOIN credit.loan l ON l.loan_id = m.loan_id
GROUP  BY 1 ORDER BY 1;
