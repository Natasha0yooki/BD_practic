# Администратор БД: серверная логика, аудит, роли

Проект: кредитная БД Lending Club, PostgreSQL 16, схемы `credit` (14 таблиц) и `mart` (витрина).
Код проверен на итоговом `schema.sql` аналитика и на 300 000 синтетических кредитов (реальных CSV у администратора не было;
синтетические данные использовались только для проверки работоспособности и скорости).

| Файл | Что внутри |
|---|---|
| `sql/triggers_functions.sql` | функции риска, триггер 50%, `audit_log`, аудит данных и DDL, режим загрузки, обновление витрины |
| `sql/roles.sql` | 5 ролей, пользователи, GRANT/REVOKE, обезличенные представления, права на витрину |
| `sql/demo_tests.sql` | демонстрация и доказательства (результат — `docs/demo_output.txt`) |
| `sql/stats_queries.sql` | статистика запросов, таблиц, индексов, диска (результат — `docs/stats_output.txt`) |
| `sql/risk_calibration.sql` | проверка и подбор порогов риска по доле дефолтов |
| `ops/` | `postgresql_logging.conf` (логи, pgaudit, TLS), `pg_hba_example.conf`, `backup.sh` |
| `run_all.sh` | развёртывание с нуля одной командой |
| `docs/notes_for_analyst.md` | замечания к документам и запросам аналитика |

**Порядок развёртывания:** `schema.sql` → `triggers_functions.sql` → `roles.sql` → загрузка данных под `etl_user` → `queries.sql` (витрина) → `roles.sql` ещё раз (права на витрину; скрипт идемпотентен) → `CREATE EXTENSION pg_stat_statements`.

**Допущения по схеме.**
* В схеме нет сущности «заёмщик» (`member_id` пуст): заёмщик идентифицируется выданным кредитом `loan.loan_id`.
* «Годовая выручка» = `applicant_profile.annual_inc` (доход на момент заявки; «за прошлый год» в датасете нет).
* «Сумма кредита» = `loan.funded_amnt`.

---

## 1. Расчёт кредитного риска

`credit.calc_credit_risk(loan_id) → 'HIGH' | 'MEDIUM' | 'LOW'`; внутри — чистая функция `credit.risk_level(кредит, доход, dti)`.

| Уровень | Условие |
|---|---|
| HIGH | LTI ≥ 0.40 **или** DTI ≥ 30 |
| MEDIUM | LTI ≥ 0.20 **или** DTI ≥ 20 |
| LOW | иначе |

LTI = сумма кредита / годовой доход; DTI = `credit_profile.dti`.

**Обоснование.**
* Два показателя дополняют друг друга: LTI измеряет размер нового обязательства, DTI — уже существующую нагрузку. Достаточно одного плохого — поэтому `ИЛИ`.
* DTI в Lending Club считается без ипотеки и без нового кредита, поэтому пороги (20 / 30) ниже банковского ориентира 36%.
* Порог HIGH по LTI (0.40) стоит чуть ниже жёсткого лимита 0.50 из триггера: кредит «на грани лимита» попадает в HIGH.
* Нет дохода (NULL/0) → HIGH: платёжеспособность не подтверждена. DTI неизвестен → оценка только по LTI.
* `SECURITY DEFINER`: вызывающему не нужен доступ к `annual_inc`, наружу уходит только уровень риска.
* Пороги — параметры кредитной политики, экспертные. `sql/risk_calibration.sql` проверяет их по реальным дефолтам: доля `Charged Off`/`Default` должна расти от LOW к HIGH, а корзины LTI/DTI — различаться. Запустить после загрузки реальных данных.

**Связь с витриной.** Витрина аналитика считает риск по грейду и DTI (`mart.mv_borrower_risk_mart.risk_level`). Для сравнения аналитик видит обе оценки в `mart.v_risk_mart_analyst` (`risk_level` и `risk_level_lti_dti`). Например, кредит 1003 (грейд D, LTI 0.44, DTI 28) витрина считает MEDIUM, а LTI/DTI-модель — HIGH.

Результат реального запуска (демо-данные):

| loan_id | funded_amnt | annual_inc | dti | LTI | risk |
|---|---|---|---|---|---|
| 1001 | 10000 | 80000 | 12 | 0.125 | LOW |
| 1002 | 15000 | 50000 | 22 | 0.300 | MEDIUM |
| 1003 | 20000 | 45000 | 28 | 0.444 | HIGH |

Граничные случаи формулы и ошибка для несуществующего кредита — в `demo_output.txt`.

## 2. Триггер бизнес-правила

`trg_loan_income_limit` — `BEFORE INSERT OR UPDATE ON credit.loan FOR EACH ROW`. Если `funded_amnt > 0.5 × annual_inc` — `RAISE EXCEPTION` (SQLSTATE `23514`):

```
ERROR:  Сумма кредита 30000.00 превышает 50% годового дохода заёмщика (доход 40000.00, максимум 20000.00)
HINT:   Уменьшите сумму кредита до 20000.00 или ниже
```

Граница включительная (ровно 50% проходит). Нет профиля или дохода → отказ (правило нельзя проверить).

**Почему BEFORE.** Нарушающая строка ещё не записана: нет откатов записи и «мусора» в таблице и индексах; триггер видит `NEW` и может отменить операцию. BEFORE выполняется раньше аудита (AFTER), поэтому отклонённые операции в журнал изменений не попадают.

**Почему в СУБД, а не в приложении.**
* Правило действует всегда: из приложения, psql, ETL, любого другого сервиса. Проверка в приложении обходится прямым подключением.
* Одно место вместо копий логики.
* Атомарность: `FOR SHARE` на строке дохода не даёт параллельной транзакции изменить доход между проверкой и записью.
* Для базы с ПДн и финансовыми данными это защита целостности, а не удобство интерфейса.

**Особенности.**
* При `UPDATE` проверка пропускается, если не менялись `funded_amnt` и `application_id`: смена статуса давно выданного кредита не блокируется.
* Кредиты создают только `r_db_admin` и `r_etl_loader` (по матрице оператор `INSERT` в `loan` не имеет), поэтому на практике триггер контролирует администратора; загрузчик его обходит (п. 4, «Режим массовой загрузки»).
* Функция `SECURITY DEFINER`: вызывающему не нужны права на `applicant_profile`.

## 3. Аудит

### 3.1 Данные
`credit.audit_log`: `audit_id`, `event_time` (`now()`), `db_user`, `table_schema`, `table_name`, `operation`, `row_pk`, `old_data JSONB`, `new_data JSONB`, `changed_columns TEXT[]`, `txid`, `client_addr`, `app_name`.

* `trg_audit_row` — `AFTER INSERT OR UPDATE OR DELETE … FOR EACH ROW`; `trg_audit_truncate` — уровня оператора (TRUNCATE не вызывает строковые триггеры).
* **Почему AFTER:** к этому моменту сработали все BEFORE-проверки и ограничения; в журнале только то, что реально записано. При откате транзакции откатывается и запись журнала.
* **Таблицы (10):** `loan_application`, `applicant_profile`, `credit_profile`, `credit_profile_detail`, `joint_application`, `loan`, `loan_performance`, `hardship`, `settlement`, `rejected_application` — перечень из п. 5.2 матрицы доступа. Не аудируются открытые справочники (`loan_grade`, `loan_status_ref`, `loan_purpose_ref`, `us_state`).
* **Формат JSONB:** одинаков для любой таблицы (`to_jsonb(OLD/NEW)`), схема таблиц может меняться без правки журнала, JSONB позволяет искать (`new_data->>'loan_status'`). `changed_columns` сразу показывает, что изменилось. Холостые `UPDATE` не логируются.

### 3.2 Структура и права (требование п. 5.2 матрицы)
Event-триггеры `trg_audit_ddl_end` и `trg_audit_ddl_drop` пишут в тот же журнал (`operation = 'DDL'`): `CREATE`, `ALTER`, `DROP`, `GRANT`, `REVOKE`, `REFRESH MATERIALIZED VIEW`. Текст запроса не сохраняется (в нём могут быть пароли). Глобальные команды (`CREATE ROLE` и т.п.) event-триггеры не видят — их пишет сервер (`log_statement = 'ddl'`, `ops/postgresql_logging.conf`).

### 3.3 Чтение ПДн и ошибки доступа (сервер)
Журнал БД не фиксирует `SELECT`. Для этого — `pgaudit` в объектном режиме (роль `r_pgaudit` с `SELECT` на чувствительные таблицы; проверено: чтение таблиц комитетом попадает в журнал сервера строкой `AUDIT: OBJECT,… READ,SELECT,TABLE,credit.applicant_profile`). Ошибки `permission denied` пишутся при `log_min_error_statement = error`; подключения — `log_connections`.

### 3.4 Защита журнала
* Пользователи не имеют `INSERT`: запись делают `SECURITY DEFINER`-функции — подделать запись напрямую нельзя.
* `UPDATE/DELETE/TRUNCATE` отозваны даже у `r_db_admin`; триггер `trg_audit_log_no_change` блокирует их и у суперпользователя.
* Журнал содержит копии ПДн, поэтому читает его только `r_db_admin`.

**О `current_user`.** Внутри `SECURITY DEFINER` функции `current_user` — владелец функции, поэтому записывается `session_user` (логин соединения). Без `SET ROLE` они совпадают.

Пример (оператор изменил доход; реальный вывод):

```
db_user         | operator_user
table_name      | applicant_profile
operation       | UPDATE
row_pk          | 1
changed_columns | {annual_inc}
old_data        | {"annual_inc": 80000.00, "zip_code": "945xx", ...}
new_data        | {"annual_inc": 90000.00, "zip_code": "945xx", ...}
```

## 4. Роли и права

Реализована матрица доступа из ПР №2 (имена ролей и пользователей оттуда). Принципы: наименьшие привилегии; у `PUBLIC` нет ничего (включая `EXECUTE` на функции, который PostgreSQL выдаёт по умолчанию); права получают только группы, пользователи — через членство; пароли в скриптах не хранятся.

| Роль (пользователь) | Функция | Права |
|---|---|---|
| `r_credit_analyst` (`analyst_user`) | Аналитика портфеля и рисков | `SELECT` только на обезличенные представления `v_analyst_*` (7 шт.), `mart.v_risk_mart_analyst` и открытые справочники. Базовых таблиц, витрины, журнала нет. |
| `r_operator` (`operator_user`) | Регистрация и правка заявок | `SELECT/INSERT/UPDATE` на `loan_application`, `applicant_profile`, `rejected_application`; `SELECT` на остальные таблицы; последовательности только этих трёх таблиц; `calc_credit_risk`. Нет `DELETE`, нет витрины. |
| `r_credit_committee` (`committee_user`) | Решения по кредитам | Только `SELECT`: все таблицы и витрина; из `loan_application` скрыт `url`, из `applicant_profile` — `zip_code`. |
| `r_db_admin` (`db_admin_user`) | Схема, данные, мониторинг | `USAGE, CREATE` на схемы; `ALL` на таблицы; `SELECT` на `audit_log` (изменение отозвано); `refresh_risk_mart()`; роль `pg_monitor`. Нет доступа к таблице секрета псевдонимов. |
| `r_etl_loader` (`etl_user`) | Загрузка датасета | `SELECT, INSERT` на таблицы данных; `UPDATE` на последовательности (для `setval`); обход триггера 50% и построчного аудита. Нет `UPDATE/DELETE` данных, нет журнала. |

### Обезличивание для аналитика
* **Псевдоним `pid`** = первые 16 hex-символов `sha256(application_id || секрет)`. Секрет лежит в таблице `credit.app_secret`, недоступной ни аналитику, ни администратору. Причина: по `prepare_data.py` `application_id = loan_id` — это публичный идентификатор Lending Club, а не «внутренний ключ»; простая подмена id не защищает. Все представления используют один `pid`, поэтому соединяются между собой.
* **Убрано/изменено:** исходные id; `emp_title`, `zip_code`, `title`, `description`, `url`, `loan_title`; точный доход → диапазон (`income_band`); даты hardship/settlement → год; причины и суммы hardship; сумма урегулирования округлена до тысяч; `risk_score` отклонённых → диапазон; даты в `credit_profile_detail`/`joint_application` → год.
* Представления работают с правами владельца (аналитик читает данные без прав на таблицы), `security_barrier` защищает от утечки скрытых столбцов через функции.
* **Остаточный риск:** сочетание штата, диапазона дохода, дат и FICO теоретически допускает реидентификацию при внешних данных. Для публичного датасета приемлемо; для реальных данных нужна оценка k-анонимности.

### Режим массовой загрузки
`credit.is_bulk_loader()` определяет по `session_user` (его нельзя подменить `SET ROLE`), входит ли пользователь в `r_etl_loader` (через `pg_auth_members`, а не `pg_has_role`: у `pg_has_role` суперпользователь «входит» в любую роль и обходил бы аудит). Такой пользователь обходит **только** триггер 50% и построчный аудит; PK/FK/CHECK/UNIQUE действуют. Вместо построчного аудита вызывается `log_bulk_load()` — одна запись пакета. Необходимость: исторический датасет нарушает правило 50%, а отдельная таблица `rejected_application` — десятки миллионов строк.

Замер (5000 кредитов в 4 таблицах): `db_admin_user` ≈ 2.1 с и 20 000 записей журнала; `etl_user` ≈ 1.0 с и 1 запись (`BULK_LOAD`).

### Обновление витрины
`REFRESH MATERIALIZED VIEW` может выполнить только владелец витрины, `GRANT ALL` этого не даёт (проверено: `must be owner of materialized view`). Поэтому `r_db_admin` вызывает `mart.refresh_risk_mart()` (`SECURITY DEFINER`, владелец функции выравнивается с владельцем витрины). Режим `CONCURRENTLY` не блокирует чтение; если витрина не заполнена — обычный `REFRESH`. Время и пользователь попадают в журнал через event-триггер.

### Отличия от примера ПР №2 (все — строже)
Аналитик — через представления с псевдонимом, а не по столбцам витрины (в ней `loan_id`, `profile_id`, точный доход); последовательности только нужных таблиц, а не `ALL SEQUENCES`; у комитета скрыты `url` и `zip_code`; у администратора нет прав менять журнал и читать секрет псевдонимов. Противоречия в самой ПР №2 перечислены в `docs/notes_for_analyst.md`.

## 5. Доказательства (реальный вывод `demo_output.txt`)

| Роль | Запрос | Результат |
|---|---|---|
| analyst | `SELECT * FROM credit.loan` | `permission denied for table loan` |
| analyst | `SELECT annual_inc FROM credit.applicant_profile` | `permission denied for table applicant_profile` |
| analyst | `SELECT * FROM credit.audit_log` / `app_secret` | `permission denied` |
| analyst | `SELECT * FROM mart.mv_borrower_risk_mart` | `permission denied for materialized view` |
| analyst | `SELECT credit.calc_credit_risk(1001)` | `permission denied for function calc_credit_risk` |
| analyst | `SELECT emp_title FROM v_analyst_loans` | `column "emp_title" does not exist` |
| analyst | `v_analyst_loans`, `v_risk_mart_analyst` | работает: `pid`, `income_band`, `risk_level` |
| operator | `DELETE FROM loan_application` | `permission denied` |
| operator | `INSERT INTO loan`, `UPDATE credit_profile / loan_performance` | `permission denied` |
| operator | `audit_log`, `mart.*`, `v_analyst_*` | `permission denied` |
| committee | `SELECT zip_code`, `SELECT *` по `applicant_profile`; `url` заявки | `permission denied` |
| committee | `UPDATE loan`, `INSERT INTO settlement`, `DELETE FROM hardship` | `permission denied` |
| committee | чтение данных, витрина | выполняется |
| db_admin | `UPDATE credit.audit_log`; `SELECT FROM app_secret` | `permission denied` |
| db_admin | `REFRESH MATERIALIZED VIEW` напрямую | `must be owner of materialized view` |
| db_admin | `SELECT mart.refresh_risk_mart()` | выполняется (≈ 8 мс) |
| db_admin | `INSERT INTO loan` с 30000 при доходе 40000 | `Сумма кредита … превышает 50% годового дохода …` |
| суперпользователь | `DELETE FROM / TRUNCATE audit_log` | `audit_log доступен только для добавления …` |
| etl_user | дубль PK; `loan_amnt = -5`; несуществующая цель (FK) | ошибки уникальности, CHECK и внешнего ключа |
| etl_user | `SELECT FROM audit_log`; `UPDATE`/`DELETE` данных | `permission denied` |
| роль без членства | любой `SELECT` | `permission denied for schema credit` |

## 6. Статистика (`sql/stats_queries.sql`)

**Расширения:** `pg_stat_statements` (v1.10) — `CREATE EXTENSION`, в `postgresql.conf` нужны `shared_preload_libraries = 'pg_stat_statements'` и перезапуск; дополнительно `track_functions = all` и `pg_stat_statements.track = all`. Опционально: `pg_buffercache` (что лежит в кэше), `pgstattuple` (раздутие). Представления `pg_stat_user_tables`, `pg_stat_user_indexes`, `pg_statio_user_tables` встроены. Все запросы проверены под `db_admin_user` (через `pg_monitor`), суперпользователь не нужен.

| Запрос | Что показывает | Как трактовать |
|---|---|---|
| 1. Топ по `total_exec_time` | Где уходит время сервера | `calls × mean_ms ≈ total_ms`; кандидаты на оптимизацию |
| 1a. Топ по `calls` | Самые частые запросы | Горячий путь: дешёвый запрос с миллионом вызовов важнее редкого тяжёлого |
| 1b. Топ по `shared_blks_read` / `temp_blks_written` | Самые тяжёлые по диску | Чтения с диска и временные файлы — нет индекса или мал `work_mem` |
| 2. Активность по ролям | Запросы по `userid` | Связывает статистику с моделью ролей |
| 3. `pg_stat_user_tables` (credit и mart) | `seq_scan`/`idx_scan`, DML, мёртвые строки | Много `seq_scan` на большой таблице — нужен индекс; `n_dead_tup` — нужен ли VACUUM |
| 4. `pg_stat_user_indexes` | `idx_scan` по индексам и размер | `idx_scan = 0` у неуникального индекса — не используется, тормозит запись |
| 5. `pg_statio_user_tables` | Доля попаданий в кэш | OLTP: > 99% (на «холодном» сервере ниже) |
| 6. / 6a. Размеры, `pg_stat_database` | Таблицы/индексы/БД, чтения диск/кэш, временные файлы | Нагрузка на диск, рост журнала |
| 7. `pg_stat_user_functions` | Вызовы и время триггерных функций | Цена аудита и бизнес-правила на каждую DML |
| 8. Статистика `audit_log` | События по таблицам и операциям, размер | Партицирование и срок хранения журнала |

Проверено на 300 000 синтетических кредитах и 500 000 отклонённых заявок: запросы отрабатывают без ошибок, например топ по `shared_blks_read` показывает, что тяжёлая агрегация по LTI читает ≈ 18 МБ с диска и пишет временные блоки (сортировка не помещается в `work_mem`). Для защиты статистику нужно переснять на реальных данных после выполнения запросов аналитика и EXPLAIN разработчика.

## 7. Эксплуатация (`ops/`)
* `postgresql_logging.conf` — подключения/отключения, ошибки доступа, `log_statement = ddl`, `pgaudit`, TLS 1.2+, `scram-sha-256`.
* `pg_hba_example.conf` — доступ только по TLS, администратор и загрузчик — из отдельной подсети, остальное `reject`.
* `backup.sh` — `pg_dump -Fc`, SHA-256, удаление старых копий, опциональное GPG-шифрование (копии содержат ПДн), команда `verify` делает пробное восстановление во временную БД (проверено: восстановлено 10 004 кредита). Роли в дамп БД не входят: `pg_dumpall --roles-only`.

## 8. Вероятные вопросы на защите
* **Почему `SECURITY DEFINER`?** Чтобы пользователь получил результат (риск, проверка лимита, запись журнала, обновление витрины), не получая прав на таблицы. Защита: фиксированный `search_path` (иначе подмена функций), `EXECUTE` отозван у `PUBLIC`.
* **Почему `session_user`, а не `current_user`?** Внутри `SECURITY DEFINER` `current_user` — владелец функции.
* **Можно ли обойти аудит?** Суперпользователь может отключить триггер; на практике администратор — не суперпользователь, а изменения структуры и прав журналируются.
* **Что с производительностью?** Аудит добавляет запись на строку; массовая загрузка идёт под `r_etl_loader` (≈ вдвое быстрее и без миллионов записей журнала). Журнал можно партиционировать по `event_time`.
* **Почему два уровня риска?** Витрина — по грейду (оценка самого Lending Club), функция — по LTI и DTI из условия ТЗ (долг к доходу); `risk_calibration.sql` показывает, какая лучше разделяет дефолты.
* **Что не покрыто?** Шифрование на уровне диска/полей (`pgcrypto`), RLS по подразделениям, юридическая классификация данных по 152-ФЗ, оценка k-анонимности.
