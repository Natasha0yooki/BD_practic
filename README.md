# База данных Lending Club

Курсовой проект по дисциплине «Базы данных».
Группа: Наташа  Федорова (аналитик), Вика Коперсак (администратор), Арина Прохорова (разработчик).

Датасет — Lending Club Loan Data 2007–2018Q4 (Kaggle). В исходном виде это два плоских
CSV: `accepted` на 151 колонку и `rejected`. Мы разложили их на 14 предметных таблиц
в схеме `credit`, добавили журнал аудита, витрину в схеме `mart` и написали скрипты
загрузки и программного доступа.

## Стек

- PostgreSQL 15.20 в Docker (`postgres:15-alpine`), контейнер `lending_club_db`, база `lending_club`
- Python 3.12, psycopg 3.3.9, pandas 3.0.5
- замеры производительности — `EXPLAIN (ANALYZE, BUFFERS)`

## Структура репозитория

```
docs/
  analysis/            карта данных, матрица доступа, схема потоков (Наташа)
  diagrams/            ER-диаграмма (Наташа)
  dq_report.json       отчёт проверки качества данных
  explain_run.txt      полные планы EXPLAIN, 18 блоков
  explain_table.md     сводка замеров
  rollback_demo.txt    вывод демонстрации отката, 4 сценария
  audit_demo.txt       выборка из журнала аудита
sql/
  schema.sql             DDL: 14 таблиц, ограничения, индексы (Наташа)
  queries.sql            8 аналитических запросов и витрина (Наташа)
  triggers_functions.sql функции, триггеры, audit_log (Вика)
  roles.sql              роли, права, обезличенные представления (Вика)
  optimization.sql       индексы и замеры EXPLAIN (Арина)
python/
  seed_loader.py       загрузка CSV и генератор синтетики
  db_access.py         доступ к БД, транзакции, выгрузка витрины, проверка качества
  parse.py             разбор вывода EXPLAIN в таблицу
docker-compose.yml
requirements.txt
README.md
```

Датасеты и выгрузка витрины (`export_datamart.csv`) в репозиторий не входят: они
перечислены в `.gitignore` и восстанавливаются запуском скриптов.


## Запуск

Команды для Windows PowerShell. В версии 5.1 нет `&&`, поэтому каждая команда
на отдельной строке.

```powershell
docker compose up -d
pip install -r requirements.txt

docker cp sql/schema.sql lending_club_db:/tmp/schema.sql
docker exec -i lending_club_db psql -U postgres -d lending_club -v ON_ERROR_STOP=1 -f /tmp/schema.sql
```

После `schema.sql` в схеме `credit` 14 таблиц. Справочники статусов (9), целей (14)
и штатов (51) заполняет сам файл.

Дальше — серверный код и права. Порядок важен: `roles.sql` выдаёт `EXECUTE` на функции
и отзывает права на `audit_log`, эти объекты создаёт первый файл.

```powershell
docker cp sql/triggers_functions.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -v ON_ERROR_STOP=1 -f /tmp/triggers_functions.sql

docker cp sql/roles.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -v ON_ERROR_STOP=1 -f /tmp/roles.sql

docker cp sql/queries.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -f /tmp/queries.sql
```

Проверка итогового состояния:

```powershell
docker exec -i lending_club_db psql -U postgres -d lending_club -c "SELECT (SELECT count(*) FROM pg_tables WHERE schemaname='credit') AS tables, (SELECT count(*) FROM pg_views WHERE schemaname='credit') AS views, (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal) AS triggers, (SELECT count(*) FROM pg_roles WHERE rolname IN ('credit_analyst','credit_operator','loan_committee','db_admin','etl_loader')) AS roles;"
```

Ожидаемо: `tables = 15` (14 предметных + `audit_log`), `views = 3`, `triggers = 15`,
`roles = 5`. Материализованное представление лежит в схеме `mart` и в `pg_views`
не попадает.

Подключение задаётся переменными окружения:

```powershell
$env:PG_PRIMARY_DSN = "postgresql://postgres:postgres@localhost:5432/lending_club"
$env:PG_REPLICA_DSN = $env:PG_PRIMARY_DSN
$env:PG_SCHEMA      = "credit"
```

`schema.sql` использует `CREATE TABLE` без `IF NOT EXISTS` для первых девяти таблиц,
поэтому повторно на живой схеме он не пройдёт. Для переразвёртывания сначала
`DROP SCHEMA mart CASCADE` и `DROP SCHEMA credit CASCADE`, и лучше отключить DBeaver —
он держит блокировки.
## Загрузка данных

Датасет весит 1,56 ГБ и лежит вне папки проекта, поэтому путь передаётся явно.

```powershell
docker exec -i lending_club_db psql -U postgres -d lending_club -c "GRANT etl_loader TO postgres;"

python python/seed_loader.py --mode csv --csv "C:\...\progect\accepted_2007_to_2018Q4.csv" --nrows 200000

docker exec -i lending_club_db psql -U postgres -d lending_club -c "REVOKE etl_loader FROM postgres;"
```

Этот скрипт закрывает пункт ТЗ про тестовые данные (вместо `sql/seed.sql`).
Есть второй режим — `--mode synthetic --rows 150000`, он генерирует данные сам,
без внешних файлов, соблюдая все CHECK и FK. Полезно, когда CSV нет под рукой.

**Зачем `GRANT etl_loader`.** Исторические заявки нарушают правило «кредит ≤ 50 %
дохода», а построчный аудит на 1,2 млн строк раздул бы журнал. Функция
`credit.is_bulk_loader()` проверяет членство в роли `etl_loader` по `session_user`
и `pg_auth_members` — и обходит только эти два триггера. PK / FK / CHECK / UNIQUE
продолжают работать. Проверка сделана через `pg_auth_members`, а не `pg_has_role`:
иначе суперпользователь «входил» бы в любую роль и обходил аудит всегда.

Третий шаг обязателен: пока `postgres` входит в `etl_loader`, триггер 50 % и аудит
не срабатывают, и демонстрации будут пустыми.

Флаг `--truncate` очищает 11 таблиц перед загрузкой. Проверка наличия файла стоит
до `TRUNCATE`, чтобы отсутствие CSV не стоило данных.

Загрузка идёт через `COPY FROM STDIN`, а не через `INSERT`: один поток на пакет,
без разбора отдельных операторов. Разница ощутимая — первая версия на `executemany`
грузила те же объёмы часами. Таблицы заполняются в порядке родителей и потомков,
после загрузки синхронизируется счётчик IDENTITY и выполняется `VACUUM ANALYZE`.

Что чистится по пути:

| Исходное значение | В БД |
|---|---|
| ` 36 months` | `36` |
| `13.99%` | `13.99` |
| `Dec-2015` | `2015-12-01` |
| `10.04%` (DTI в `rejected`) | `10.04` |
| пустая строка | `NULL` |
| служебные строки-итоги в конце CSV | отбрасываются |

Значения вне диапазонов `NUMERIC(p,s)` и `CHECK` заменяются на `NULL`; пары FICO
с `low > high` обнуляются; дубликаты исходного `id` убираются. У `rejected` ни одного `NOT NULL` кроме PK, поэтому там дополнительно отсекаются строки,где пусты все значимые поля.

## Проверка качества данных

```powershell
python python/db_access.py --dq
```

Результат на 200 000 реальных кредитов:

| Таблица | Строк |
|---|---|
| loan_application, applicant_profile, credit_profile, credit_profile_detail, loan, loan_performance | по 200 000 |
| joint_application | 511 |
| hardship | 31 |
| settlement | 5 840 |
| rejected_application | 0 |
| loan_grade | 35 |
| Всего | 1 206 417 |

Загрузка заняла 98 секунд. Пропусков в критичных полях, дублей по бизнес-ключам
и «сирот» по внешним ключам нет. Отчёт целиком лежит в `docs/dq_report.json`.

Проверяются `NOT NULL` в 11 таблицах, дубли по 10 ключам и 8 связей FK. Отдельно
считаются наблюдения, которые не являются нарушениями: отрицательный `dti`
(в источнике это -1, «нет данных»), совместные заявки без второго заёмщика.
`audit_log` в проверку не входит — это служебный журнал, а не предметные данные.

Числа 511 и 31 выглядят маленькими, но это реальные пропорции: мы грузили первые
200 000 строк файла, а это когорта декабря 2015. Программа hardship появилась
только в 2017 году, поэтому в этой выборке её почти нет.

## Программный доступ

`python/db_access.py`, все команды ниже отрабатывают без правок:

| Что | Команда |
|---|---|
| параметризованный SELECT по заёмщику | `--borrower-id 1 --history` |
| оформление кредита в транзакции | `--issue-loan` |
| демонстрация отката | `--demo-rollback` |
| проверка качества | `--dq` |
| обновление витрины и выгрузка в CSV | `--refresh-mart --export` |

Заёмщик у нас — это запись `applicant_profile`, идентификатор `profile_id`.
Отдельной таблицы клиентов нет: `member_id` в датасете пустой, поэтому одна заявка
соответствует одному заёмщику и одному кредиту.

Значения в запросы передаются через `%s`, имена таблиц собираются через
`psycopg.sql.Identifier`. `statement_timeout` ставится через `set_config()`,
а не через `SET`: `SET` — служебная команда и параметров не принимает,
на `SET ... %s` PostgreSQL отвечает `syntax error at or near "$1"`.

Откат показан на четырёх сценариях, вывод сохранён в `docs/rollback_demo.txt`:

| Сценарий | SQLSTATE | Что сработало |
|---|---|---|
| `term = 45` | `23514` | `loan_application_term_check` |
| сумма `-500` | `23514` | `loan_application_loan_amnt_check` |
| грейд `Z9` | `23503` | `loan_grade_sub_grade_fkey` |
| сумма 30000 при доходе 20000 | `23514` | триггер `trg_loan_income_limit`, сообщение «доход 20000.00, максимум 10000.00» |

Четвёртый сценарий включается сам: скрипт смотрит в `pg_trigger`, есть ли триггеры
на `credit.loan`. Триггер администратора поднимает исключение с
`ERRCODE = 'check_violation'`, поэтому SQLSTATE `23514`, а не `P0001`. Число строк
до и после совпадает (200 000) — откатывается весь набор из пяти вставок,
а не только последняя.

Выгрузка витрины: 200 000 строк, 18 колонок. Распределение риска — MEDIUM 98 474,
LOW 59 818, HIGH 41 708. DataFrame собирается из `cursor.fetchall()`, иначе pandas
требует SQLAlchemy-движок и ругается на неподдерживаемый DBAPI.

Паттерн работы с СУБД — разделение нагрузки. Класс `Database` маршрутизирует
подключения: `write()` идёт на primary с транзакциями, `read()` на replica
для аналитических SELECT, `admin()` на primary в autocommit для COPY, VACUUM
и REFRESH CONCURRENTLY. В учебном стенде оба DSN указывают на один инстанс,
но маршрутизация настоящая — достаточно поменять `PG_REPLICA_DSN`.

## Серверный код и права доступа

Файлы `triggers_functions.sql` и `roles.sql` — зона администратора.

**Функции.** `credit.risk_level(loan_amnt, annual_inc, dti)` — чистая `IMMUTABLE`,
считает LTI (кредит / доход) и DTI: HIGH при LTI ≥ 0,40 или DTI ≥ 30, MEDIUM при
LTI ≥ 0,20 или DTI ≥ 20, иначе LOW. Нет подтверждённого дохода — HIGH.
`credit.calc_credit_risk(loan_id)` — `STABLE SECURITY DEFINER`, читает три таблицы
и возвращает уровень; наружу выходит только оценка, а не сам доход. Заёмщик
идентифицируется кредитом, потому что отдельной сущности клиента в схеме нет.

**Триггер бизнес-правила.** `trg_loan_income_limit` — `BEFORE INSERT OR UPDATE`
на `credit.loan`, сравнивает `NEW.funded_amnt` с половиной `annual_inc` из
`applicant_profile`. Доход читается `FOR SHARE`, чтобы параллельное изменение
не обошло проверку. При превышении — `RAISE EXCEPTION` с суммой, доходом и максимумом.
Обновление одного `loan_status` не блокируется: проверка пропускается, если сумма
и заявка не менялись.

**Аудит.** Таблица `credit.audit_log`: `event_time`, `db_user`, таблица, операция,
`row_pk`, `old_data` / `new_data` в JSONB, `changed_columns`, `txid`, `client_addr`.
Триггер `trg_audit_row` подключён к шести таблицам: `loan_application`,
`applicant_profile`, `credit_profile`, `loan`, `hardship`, `settlement`. Пишется
`session_user`, а не `current_user`: функция `SECURITY DEFINER`, иначе в журнале
был бы владелец функции, а не тот, кто выполнил операцию. `TRUNCATE` не вызывает
строчных триггеров, поэтому есть отдельный `trg_audit_truncate` уровня оператора.
Сам журнал защищён от `UPDATE` / `DELETE` / `TRUNCATE`. Выборка — в `docs/audit_demo.txt`.

**Роли.** Пять групповых `NOLOGIN`: `credit_analyst`, `credit_operator`,
`loan_committee`, `db_admin`, `etl_loader`, и пять пользователей с правом входа.
Права выдаются только ролям, у `PUBLIC` отозвано всё. Аналитик получает `SELECT`
исключительно на три обезличенных представления: `v_analyst_loans`,
`v_analyst_performance`, `v_analyst_rejected`. В них точный доход заменён диапазоном
`income_band`, убраны `emp_title`, `zip_code`, `url`, `description`, `title`,
`earliest_cr_line`, а внешний `loan_id` заменён внутренним `application_id`.
Представления созданы с `security_barrier = true`. Оператор вводит заявки и кредиты
без права удаления; комитет меняет статус и ведёт hardship / settlement, но не видит
свободный текст и почтовый индекс — это задано правами на уровне столбцов.

**Про два правила риска.** В витрине `mart.mv_borrower_risk_mart` уровень считается
по грейду и DTI (HIGH — E/F/G или dti ≥ 30, MEDIUM — C/D или dti ≥ 20). В функции
`credit.risk_level()` — по LTI и DTI. Правила разные, и это осознанное расхождение:
витрина аналитика опирается на присвоенный грейд, функция администратора — на
платёжеспособность. В представлении `v_analyst_loans` вызывается именно функция,
поэтому её `risk_level` может не совпасть с витриной для того же кредита.

## Аналитические запросы

`sql/queries.sql` содержит 8 запросов, каждый с комментарием о цели. Обязательные по ТЗ:
запрос 1 — CTE + JOIN (ТОП-5 по прибыли за последний год и непогашенный остаток),
запрос 2 — оконная функция (списанные кредиты с покрытием < 80 % и сравнение со
средним по грейду), запрос 3 — JOIN + GROUP BY (доля списаний по целям),
запрос 8 — материализованное представление и `REFRESH`.

Два допущения, которые надо назвать на защите. В Lending Club нет «чистой прибыли
заёмщика» — мы считаем прибыль по кредиту как `total_pymnt − funded_amnt`.
Залога в данных тоже нет (кредиты необеспеченные), вместо него используется покрытие:
`total_rec_prncp + recoveries`. «Последний год» отсчитывается от максимальной даты
выдачи в данных, а не от сегодняшней: датасет заканчивается 2018 годом.

Среднее по грейду в запросе 2 считается до фильтра `coverage < 0.8`, иначе оно
посчиталось бы только по «плохим» кредитам.

Фактические результаты на нашей выборке: запрос 3 вернул 13 целей (в когорте
декабря 2015 нет заявок `educational`), самая рискованная — `renewable_energy`
(26,79 % списаний при 112 кредитах), самая массовая — `debt_consolidation`
(114 750 кредитов, 18,82 %). Запрос 5 — 7 статусов, `Fully Paid` 140 992 кредита.
Запрос 6 вернул 6 групп: все 31 запись hardship в статусе `ACTIVE`. Запрос 7 —
7 грейдов, средняя сумма урегулирования растёт от A (3384) к G (8789).

Витрина `mart.mv_borrower_risk_mart` — 18 колонок. Уникальный индекс по `loan_id`
нужен для `REFRESH CONCURRENTLY`, который не блокирует чтение.

## Оптимизация запросов

### Как замеряли

Взяли пять самых тяжёлых запросов из `queries.sql`. Все замеры —
в `sql/optimization.sql`, вывод целиком в `docs/explain_run.txt`.

Про кэш. `DISCARD ALL` перед каждым замером сбрасывает сессию: план-кэш, prepared
statements, временные таблицы и все `SET`, включая `search_path`. Поэтому в скрипте
везде написаны полные имена `credit.таблица` — иначе после сброса получаем
`relation does not exist`. Но `DISCARD ALL` не очищает ни `shared_buffers`, ни кэш
файловой системы. Чтобы получить холодный старт, контейнер перезапускается:
`docker restart lending_club_db`. Кэш ОС в Docker Desktop живёт в WSL2,
сбрасывается через `wsl --shutdown`.

Индексы аналитика лежат в `schema.sql`, поэтому блок 1 `optimization.sql` снимает их
через `DROP INDEX IF EXISTS` и делает `VACUUM ANALYZE` — замер «до» получается честным.
Текст пяти запросов в блоках «до» и «после» идентичен, меняются только индексы.

Мы перезапускали контейнер один раз перед блоком «до». Это важно для чтения цифр:
к блоку «после» часть страниц уже в буферах, и падение `read` частично объясняется
прогревом, а не индексами.

Настройки сервера на момент замеров: `shared_buffers` 128 МБ, `work_mem` 4 МБ,
`random_page_cost` 4.0, `effective_cache_size` 4 ГБ, `max_parallel_workers_per_gather` 2.

### Сравнительная таблица

| Запрос | Индекс | Время до (ms) | Время после (ms) | Ускорение | Buffers read до/после | Тип сканирования до → после |
|---|---|---|---|---|---|---|
| 1. ТОП-5 по прибыли (CTE + JOIN) | `ix_opt_app_issue_brin`, `ix_opt_profile_app_cover` | 282.21 | 257.41 | x1.10 | 14026 / 7785 | Parallel Seq Scan on loan_application → Parallel Bitmap Heap Scan + Bitmap Index Scan (BRIN); профиль Index Scan → Index Only Scan |
| 2. Оконная функция, покрытие < 80% | `ix_opt_loan_status_cover` | 95.98 | 64.81 | **x1.48** | 0 / 214 | Seq Scan on loan (Rows Removed by Filter 164910) → Index Only Scan |
| 3. Доля списаний по целям | `ix_opt_app_purpose_cover` | 122.08 | 91.71 | x1.33 | 4161 / 0 | Parallel Seq Scan ×2 + Parallel Hash Join → без изменений |
| 4. Доход и DTI по грейду | `ix_opt_profile_app_cover`, `ix_opt_credit_app_cover` | 187.69 | 135.05 | x1.39 | 4729 / 0 | Parallel Seq Scan ×3 + Parallel Hash Left Join ×2 → без изменений |
| 5. Платежи по статусу | `ix_opt_loan_status_cover`, `ix_opt_perf_loan_cover` | 101.95 | 99.85 | x1.02 | 0 / 0 | Parallel Seq Scan ×2 + Parallel Hash Join → без изменений |

У Q3 и Q4 план не изменился, поэтому выигрыш по времени дал прогрев кэша, а не индексы:
`read` упал с 4161 до 0 и с 4729 до 0 при тех же узлах плана. В другом прогоне на тех же
планах Q3 вообще вышел медленнее (x0.95) — разброс показывает, что одиночный замер
времени на такой машине не доказателен. Устойчивы буферы и тип сканирования.

### Какие индексы сделали и почему

Основная идея — не искать строки, а уменьшить объём чтения. Поэтому большая часть
индексов покрывающие, с `INCLUDE`.

- `ix_opt_app_issue_brin` — BRIN по `issue_date`, `pages_per_range=32`. Таблица
  append-only, дата упорядочена по страницам: `pg_stats.correlation` = −0.9119.
  Знак минус, потому что CSV отсортирован по убыванию даты, для BRIN важен модуль.
  Занимает 24 кБ; для сравнения, B-tree по `application_id` той же таблицы
  (`loan_application_pkey`) — 5960 кБ, то есть BRIN меньше на два порядка.
- `ix_opt_loan_app_cover` — `loan(application_id)` INCLUDE `(loan_id, loan_status,
  grade, funded_amnt, int_rate)`. Ведущая колонка — ключ соединения в запросах 1, 3, 4.
- `ix_opt_loan_status_cover` — `loan(loan_status, grade)` INCLUDE `(loan_id, funded_amnt)`.
  Первая колонка под предикат `loan_status = 'Charged Off'`, вторая под `PARTITION BY grade`.
- `ix_opt_perf_loan_cover` — `loan_performance(loan_id)` INCLUDE `(total_pymnt,
  total_rec_prncp, recoveries, out_prncp)`. Существующий UNIQUE эти поля не покрывает.
- `ix_opt_profile_app_cover` — `applicant_profile(application_id)` INCLUDE `(profile_id,
  annual_inc, addr_state)`.
- `ix_opt_credit_app_cover` — `credit_profile(application_id)` INCLUDE `(dti,
  fico_range_low, fico_range_high)`.
- `ix_opt_app_purpose_cover` — `loan_application(purpose)` INCLUDE `(application_id,
  loan_amnt)`. Индекс 10 МБ против 34 МБ у таблицы: в heap лежат `description` и `url`,
  они широкие, а индексу не нужны.
- `ix_opt_app_desc_gin` — GIN по `to_tsvector('english', COALESCE(description,''))`.
  Предикат `@@` проверяет вхождение лексемы, B-tree для этого не подходит.

По `pg_stat_user_indexes` в планах участвовали восемь индексов:
`ix_opt_loan_app_cover` (23 скана), `ix_opt_profile_app_cover` (22),
`ix_opt_perf_loan_cover` (8), `ix_opt_credit_app_cover` (4),
`ix_opt_app_purpose_cover` (2), `ix_opt_loan_status_cover` (1),
`ix_opt_app_desc_gin` (1), `ix_opt_app_issue_brin` (1).

`all-visible` после `VACUUM` — 4352 из 4353 страниц у `loan_application`,
3064 из 3065 у `loan_performance`, 2632 из 2633 у `applicant_profile`. Это почти 100 %,
поэтому `Index Only Scan` работает, но `Heap Fetches` не всегда нулевой: в Q2 после
индекса 6 обращений к heap, в Q4 с настройками — 35/48/50. Одна непомеченная страница
на таблицу как раз и даёт эти единицы.

### Дополнительная оптимизация

| Сценарий | Время (ms) | Сравнение | Итог |
|---|---|---|---|
| Q1 переписан на `WITH bounds AS MATERIALIZED` | 162.52 | Q1 до: 282.21 | **x1.74** |
| | | Q1 после: 257.41 | **x1.58** |
| Q4 при `work_mem=64MB`, `random_page_cost=1.1` | 145.70 | Q4 до: 187.69 | x1.29 |
| | | Q4 после: 135.05 | x0.93 — медленнее |
| Q6 полнотекстовый поиск через GIN | 0.19 | — | Bitmap Index Scan, найдена 1 строка |
| Q3 при `enable_seqscan=off` (диагностика) | 185.83 | Q3 до: 122.08 | x0.66 — медленнее |

Переписывание Q1 — приём с наибольшим выигрышем, но вывод осторожный: в плане
переписанного варианта индекс по дате не применился, условие стало `Join Filter`
и проверяется уже после соединения, а `read` упал с 14026 до 7 в основном потому,
что к этому моменту кэш прогрет предыдущими замерами. Сортировка как лилась на диск
(`external merge Disk: 5112kB`), так и льётся. Честное сравнение требует перезапуска
контейнера перед каждым из вариантов.

Диагностика Q3 с `enable_seqscan=off` оказалась медленнее обычного плана: 185.83
против 122.08 ms. Это не провал, а подтверждение: планировщик обоснованно выбирает
Seq Scan для агрегации всех 200 000 строк, а принудительный Index Only Scan читает
холодные индексные страницы (`read=2070`). Запрос в этом блоке к тому же упрощён —
без агрегатов по `Charged Off`, поэтому сравнение не прямое.

Настройка `work_mem=64MB` не помогла относительно уже индексированного варианта
(145.70 против 135.05): при 200 000 строк `Batches: 1` и в базовом плане, пролива
на диск нет, устранять нечего. Зато `random_page_cost=1.1` изменил план по-настоящему —
все три таблицы перешли на `Parallel Index Only Scan`, воркеров стало 2 вместо 1.
Постоянную настройку сервера делает администратор через `ALTER DATABASE`,
у нас это сессионный эксперимент.

Q6 закрывает разрыв с GIN: в `queries.sql` полнотекстового поиска нет, поэтому индекс
аналитика `idx_application_desc_gin` никем не используется. Наш запрос ищет
`consolidate & debt` по описанию заявки, выражение совпадает с индексным дословно —
иначе планировщик его не применит. План — `Bitmap Index Scan on ix_opt_app_desc_gin`,
`Heap Blocks: exact=1`, найдена 1 строка за 0.19 ms. Описания в когорте 2015 года
почти пустые, Lending Club перестал их публиковать.

### Разбор плана запроса 1

До индексов, `Execution Time: 282.206 ms`, `Planning Time: 2.183 ms`:

```
Limit (cost=26104.88..26108.00 rows=5) (actual time=274.914..281.055 rows=5 loops=1)
  Buffers: shared hit=316 read=14026, temp read=990 written=1496
  InitPlan 1 (returns $1)
    -> Finalize Aggregate (actual time=18.390..18.469 rows=1 loops=1)
       Buffers: shared hit=32 read=4321
       -> Gather (Workers Planned: 2, Workers Launched: 2)
          -> Partial Aggregate (actual time=13.820..13.822 rows=1 loops=3)
             -> Parallel Seq Scan on loan_application (rows=66667 loops=3)
  -> Nested Loop (actual time=274.912..280.972 rows=5 loops=1)
     -> Gather Merge (Workers Planned: 1, Workers Launched: 1)
        -> Sort (actual time=253.092..253.223 rows=410 loops=2)
           Sort Method: external merge  Disk: 5936kB
           -> Parallel Hash Left Join (rows=100000 loops=2)
              -> Parallel Hash Join (rows=100000 loops=2)
                 -> Parallel Seq Scan on loan l (rows=100000 loops=2)
                 -> Parallel Hash (Batches: 1, Memory Usage: 10912kB)
                    -> Parallel Seq Scan on loan_application la
                       Filter: (issue_date > ($1 - 365))
              -> Parallel Hash (Batches: 1, Memory Usage: 13088kB)
                 -> Parallel Seq Scan on loan_performance lp
     -> Index Scan using applicant_profile_application_id_key (rows=1 loops=5)
```

Что здесь видно.

`InitPlan` — вычисление `MAX(issue_date)`. Идёт до основного плана, в два воркера,
читает всю таблицу: 4353 страницы, из них 4321 с диска. На него уходит 18 ms из 282.

`rows=66667 loops=3` означает 200 001 строку — узел отработал трижды (лидер плюс
два воркера). Так же `rows=100000 loops=2` — это все 200 000. Полное число строк
всегда `rows × loops`, иначе цифры кажутся заниженными.

Сортировка `external merge Disk: 5936kB` — память кончилась, льём на диск.
`temp read=990 written=1496` в корне плана — те самые временные файлы, около 12 МБ
записи. Лечится `work_mem`, но параметр серверный.

`Batches: 1` у обоих хешей — они влезли в память (10912 и 13088 кБ). На полном
датасете в 2.21 млн строк было `Batches: 32`, то есть 32 прохода с проливом,
и вот там `work_mem` действительно узкое место.

`Buffers: shared hit=316 read=14026` — почти всё читали с диска, потому что
контейнер только что перезапущен и буферы пустые.

После индексов, `Execution Time: 257.410 ms`:

```
  Buffers: shared hit=6553 read=7785, temp read=990 written=1496
  -> Parallel Bitmap Heap Scan on loan_application la (rows=100000 loops=2)
     Recheck Cond: (issue_date > ($1 - 365))
     Heap Blocks: lossy=2146
     Buffers: shared hit=541 read=3841
     -> Bitmap Index Scan on ix_opt_app_issue_brin (rows=43530)
  -> Index Only Scan using ix_opt_profile_app_cover on applicant_profile ap
     Heap Fetches: 0
  Sort Method: external merge  Disk: 5968kB
```

BRIN подключился, профиль перешёл на Index Only Scan. Но выигрыш всего 25 ms,
и причина понятная: у нас одна когорта декабря 2015, поэтому условие
`issue_date > MAX(issue_date) - 365` истинно для всех 200 000 строк. BRIN не может
отсечь ни один диапазон — подходят все: `hit 541 + read 3841 ≈ 4382` при 4353
страницах heap, то есть прочитана вся таблица. `Heap Blocks: lossy=2146` означает,
что карта строилась по диапазонам страниц, а не по точным TID. На полном датасете
тот же фильтр отсекает около 90 % строк (`Rows Removed by Filter: 571810`
в первом прогоне), и там BRIN даёт кратный выигрыш.

### Что не сработало

Запрос 5 не ускорился: 101.95 → 99.85, план идентичен. Это не ошибка индексирования —
запрос агрегирует все 200 000 строк, и последовательное чтение здесь дешевле
случайного доступа по индексу. B-tree выигрывает, когда нужна малая доля строк,
примерно до 5–10 %. Разница в 2 ms — шум измерения.

Отдельно про рост `read` после создания индексов: у запроса 2 было 0, стало 214.
Это не деградация. До индексов прогрет heap таблицы, после — план идёт по индексным
страницам, которых в буферах ещё нет, и они читаются впервые. Через один прогон
они были бы уже в `hit`.

### Как повторить замеры

```powershell
docker exec -i lending_club_db psql -U postgres -d lending_club -c "SELECT count(*) FROM credit.loan;"
if ($LASTEXITCODE -ne 0) { throw "БД недоступна — замеры не запускаем" }

docker restart lending_club_db
Start-Sleep -Seconds 10
docker cp sql/optimization.sql lending_club_db:/tmp/optimization.sql
docker exec -i lending_club_db psql -U postgres -d lending_club -f /tmp/optimization.sql *> docs/explain_raw.txt

Get-Content docs/explain_raw.txt -Encoding Unicode | Set-Content docs/explain_utf8.txt -Encoding UTF8
$n = (Select-String -Path docs/explain_utf8.txt -Pattern '===' | Measure-Object -Line).Lines
if ($n -ge 14) {
    Move-Item docs/explain_utf8.txt docs/explain_run.txt -Force
    python python/parse.py docs/explain_run.txt
} else {
    "Маркеров $n из 14 — explain_run.txt НЕ перезаписан, смотрим docs/explain_raw.txt"
}
```

Три детали, без которых конвейер ломается. `*>` перехватывает все потоки PowerShell.
Конвертация идёт через промежуточный файл: `Get-Content | Set-Content` в один и тот же
файл даёт `IOException: файл используется другим процессом`. Проверка числа маркеров
перед перезаписью нужна, чтобы упавший `psql` не затёр хороший замер текстом ошибки.

`NOTICE: index ... does not exist, skipping` — не ошибка: это `DROP INDEX IF EXISTS`
для отсутствующего индекса. PowerShell подсвечивает такие сообщения красным,
потому что `psql` пишет их в stderr.

Чтобы логи Python читались по-русски, перед запуском задайте кодировку:
`$env:PYTHONIOENCODING = "utf-8"`. Иначе PowerShell декодирует вывод процесса
кодировкой консоли (CP866) и в файле окажутся кракозябры.

## Ограничения текущей сборки

- `rejected_application` пустая: файл `rejected` в этом прогоне не грузили.
  Три индекса по этой таблице пока не задействованы.
- Выборка — 200 000 строк из когорты декабря 2015, а не весь датасет.
  Полный прогон запускается без `--nrows`.
- Запросы 6 и 7 вернут мало строк: hardship появился в 2017 году, в когорте 2015-го
  его почти нет.
- Полнотекстовый поиск находит одну заявку: описания в этой когорте почти пустые.
- Постоянная настройка сервера (`work_mem`, `random_page_cost`, `shared_buffers`)
  не применена — в замерах это сессионные `SET`.
- Расширение `pg_stat_statements` не установлено, статистика самых частых и
  ресурсоёмких запросов пока не собрана — это пункт этапа 4 администратора.
- Не приложены `docs/analysis/`, `docs/diagrams/er_diagram.png` и `report.pdf`.
- СУБД 15.20, а не 16. Код совместим с обеими версиями.