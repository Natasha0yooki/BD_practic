# База данных Lending Club

Курсовой проект по дисциплине «Базы данных».
Группа: Наташа (аналитик), Вика (администратор), Арина (разработчик).

Датасет — Lending Club Loan Data 2007–2018Q4 (Kaggle). В исходном виде это два плоских
CSV: `accepted` на 151 колонку и `rejected`. Мы разложили их на 14 таблиц в схеме `credit`,
собрали витрину в схеме `mart` и написали скрипты загрузки и программного доступа.

## Стек

- PostgreSQL 15.20 в Docker (`postgres:15-alpine`), контейнер `lending_club_db`, база `lending_club`
- Python 3.12, psycopg 3.3.9, pandas 3.0.5
- замеры производительности — `EXPLAIN (ANALYZE, BUFFERS)`

## Структура репозитория

```
docs/
  analysis/       карта данных, матрица доступа, схема потоков (Наташа)
  diagrams/       ER-диаграмма (Наташа)
  dq_report.json  отчёт проверки качества данных
  explain_run.txt полные планы EXPLAIN
  explain_table.md сводка замеров
sql/
  schema.sql            DDL: 14 таблиц, ограничения, индексы (Наташа)
  queries.sql           8 аналитических запросов и витрина (Наташа)
  triggers_functions.sql функции и триггеры (Вика)
  roles.sql             роли и права (Вика)
  optimization.sql      индексы и замеры EXPLAIN (Арина)
python/
  seed_loader.py  загрузка CSV и генератор синтетики
  db_access.py    доступ к БД, транзакции, выгрузка витрины, проверка качества
  parse.py        разбор вывода EXPLAIN в таблицу
docker-compose.yml
requirements.txt
README.md
```

## Запуск

Команды для Windows PowerShell. В версии 5.1 нет `&&`, поэтому каждая команда
на отдельной строке.

```powershell
docker compose up -d
pip install -r requirements.txt

docker cp sql/schema.sql lending_club_db:/tmp/schema.sql
docker exec -i lending_club_db psql -U postgres -d lending_club -v ON_ERROR_STOP=1 -f /tmp/schema.sql
```

Проверка: `SELECT count(*) FROM pg_tables WHERE schemaname='credit';` должно вернуть 14.
Справочники статусов (9), целей (14) и штатов (51) заполняет сам `schema.sql`.

Дальше применяются скрипты администратора и запросы аналитика:

```powershell
docker cp sql/triggers_functions.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -f /tmp/triggers_functions.sql
docker cp sql/roles.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -f /tmp/roles.sql
docker cp sql/queries.sql lending_club_db:/tmp/
docker exec -i lending_club_db psql -U postgres -d lending_club -f /tmp/queries.sql
```

Подключение задаётся переменными окружения:

```powershell
$env:PG_PRIMARY_DSN = "postgresql://postgres:postgres@localhost:5432/lending_club"
$env:PG_REPLICA_DSN = $env:PG_PRIMARY_DSN
$env:PG_SCHEMA      = "credit"
```

`schema.sql` использует `CREATE TABLE` без `IF NOT EXISTS`, поэтому повторно на живой
схеме он не пройдёт. Для переразвёртывания сначала `DROP SCHEMA credit CASCADE`
и `DROP SCHEMA mart CASCADE`, и лучше отключить DBeaver — он держит блокировки.

## Загрузка данных

```powershell
python python/seed_loader.py --mode csv --csv accepted_2007_to_2018Q4.csv --nrows 200000 --truncate
```

Этот скрипт закрывает пункт ТЗ про тестовые данные (вместо `sql/seed.sql`).
Есть второй режим — `--mode synthetic --rows 150000`, он генерирует данные сам,
без внешних файлов, соблюдая все CHECK и FK. Полезно, когда CSV нет под рукой.

Загрузка идёт через `COPY FROM STDIN`, а не через `INSERT`: один поток на пакет,
без разбора отдельных операторов. Разница ощутимая — первая версия на `executemany`
грузила те же объёмы часами. Таблицы заполняются в порядке родителей и потомков,
после загрузки синхронизируется счётчик IDENTITY и выполняется `VACUUM ANALYZE`.

Что чистится по пути: ` 36 months` → 36, `13.99%` → 13.99, `Dec-2015` → 2015-12-01,
пустые строки → NULL, служебные строки-итоги в конце файла отбрасываются. Значения,
не проходящие по типу или диапазону, заменяются на NULL, дубликаты исходного `id`
убираются. У `rejected` нет ни одного NOT NULL кроме PK, поэтому там дополнительно
отсекаются строки, где пусты все значимые поля.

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

Проверяются NOT NULL в 11 таблицах, дубли по 10 ключам и 8 связей FK. Отдельно
считаются наблюдения, которые не являются нарушениями: отрицательный `dti`
(в источнике это -1, «нет данных»), совместные заявки без второго заёмщика.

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

Откат показан на четырёх сценариях: `term=45` (CHECK), отрицательная сумма (CHECK),
грейд `Z9` (FK), сумма больше половины годового дохода (триггер администратора).
Последний включается сам: скрипт смотрит в `pg_trigger`, есть ли триггеры на `credit.loan`,
и если их нет — пишет предупреждение и пропускает сценарий. После применения
`triggers_functions.sql` он заработает без изменений в коде.

Выгрузка витрины: 200 000 строк, 18 колонок. Распределение риска — MEDIUM 98 474,
LOW 59 818, HIGH 41 708. DataFrame собирается из `cursor.fetchall()`, иначе pandas
требует SQLAlchemy-движок и ругается на неподдерживаемый DBAPI.

Паттерн работы с СУБД — разделение нагрузки. Класс `Database` маршрутизирует
подключения: `write()` идёт на primary с транзакциями, `read()` на replica
для аналитических SELECT, `admin()` на primary в autocommit для COPY, VACUUM
и REFRESH CONCURRENTLY. В учебном стенде оба DSN указывают на один инстанс,
но маршрутизация настоящая — достаточно поменять `PG_REPLICA_DSN`.

## Оптимизация запросов

### Как замеряли

Взяли пять самых тяжёлых запросов из `queries.sql`: ТОП-5 по прибыли (CTE, 4 таблицы),
оконная функция по списанным кредитам, доля списаний по целям, доход и DTI по грейдам,
платежи по статусам. Все замеры — в `sql/optimization.sql`, вывод целиком
в `docs/explain_run.txt`.

Про кэш. `DISCARD ALL` перед каждым замером сбрасывает сессию: план-кэш, prepared
statements, временные таблицы и все `SET`, включая `search_path`. Поэтому в скрипте
везде написаны полные имена `credit.таблица` — иначе после сброса получаем
`relation does not exist`. Но `DISCARD ALL` не очищает ни `shared_buffers`, ни кэш
файловой системы. Чтобы получить холодный старт, контейнер перезапускается:
`docker restart lending_club_db`. Кэш ОС в Docker Desktop живёт в WSL2,
сбрасывается через `wsl --shutdown`.

Мы перезапускали контейнер один раз перед блоком «до». Это важно для чтения цифр:
к блоку «после» часть страниц уже в буферах, и падение `read` частично объясняется
прогревом, а не индексами. Ниже это отмечено.

После создания индексов выполняется `VACUUM ANALYZE` — он проставляет hint bits
и `all-visible` (без этого не будет Index Only Scan) и обновляет статистики.

Настройки сервера на момент замеров: `shared_buffers` 128 МБ, `work_mem` 4 МБ,
`random_page_cost` 4.0, `effective_cache_size` 4 ГБ, `max_parallel_workers_per_gather` 2.

### Сравнительная таблица

| Запрос | Индекс | Время до (ms) | Время после (ms) | Buffers read до/после | Тип сканирования до/после |
|---|---|---|---|---|---|
| 1. ТОП-5 по прибыли (CTE + JOIN) | `ix_opt_app_issue_brin`, `ix_opt_profile_app_cover` | 282.21 | 257.41 | 14026 / 7785 | Parallel Seq Scan on loan_application → Parallel Bitmap Heap Scan + Bitmap Index Scan (BRIN); профиль Index Scan → Index Only Scan |
| 2. Оконная функция, покрытие < 80% | `ix_opt_loan_status_cover` | 95.98 | 64.81 | 0 / 214 | Seq Scan on loan (Rows Removed by Filter 164910) → Index Only Scan |
| 3. Доля списаний по целям | `ix_opt_app_purpose_cover` | 122.08 | 91.71 | 4161 / 0 | Parallel Seq Scan + Parallel Hash Join → без изменений |
| 4. Доход и DTI по грейду | `ix_opt_profile_app_cover`, `ix_opt_credit_app_cover` | 187.69 | 135.05 | 4729 / 0 | Parallel Seq Scan ×3 + Parallel Hash Left Join ×2 → без изменений |
| 5. Платежи по статусу | `ix_opt_loan_status_cover`, `ix_opt_perf_loan_cover` | 101.95 | 99.85 | 0 / 0 | Parallel Seq Scan ×2 + Parallel Hash Join → без изменений |

Ускорение: Q1 x1.10, Q2 x1.48, Q3 x1.33, Q4 x1.39, Q5 x1.02. Но у Q3 и Q4 план
не изменился, поэтому это выигрыш от прогрева кэша, а не от индексов — см. ниже.

### Какие индексы сделали и почему

Основная идея — не искать строки, а уменьшить объём чтения. Поэтому большая часть
индексов покрывающие, с `INCLUDE`.

- `ix_opt_app_issue_brin` — BRIN по `issue_date`, `pages_per_range=32`. Таблица
  append-only, дата упорядочена по страницам: `pg_stats.correlation` = −0.9119.
  Знак минус, потому что CSV отсортирован по убыванию даты, для BRIN важен модуль.
  Занимает 24 кБ; для сравнения, B-tree по `application_id` той же таблицы
  (`loan_application_pkey`) — 5960 кБ, то есть BRIN меньше на два порядка.
- `ix_opt_loan_app_cover` — `loan(application_id)` INCLUDE `(loan_id, loan_status,
  grade, funded_amnt, int_rate)`. Ведущая колонка — ключ соединения в запросах 1, 3, 4,
  остальное вынесено в INCLUDE, чтобы читать только индекс.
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
3064 из 3065 у `loan_performance`, 2632 из 2633 у `applicant_profile` и т. д.
Это почти 100 %, поэтому `Index Only Scan` работает, но `Heap Fetches` не всегда
нулевой: в Q2 после индекса 6 обращений к heap, в Q4 с настройками — 35/48/50.
Одна непомеченная страница на таблицу как раз и даёт эти единицы.

### Дополнительная оптимизация

Сделали три вещи сверх обычных индексов.

**Переписали запрос 1.** Исходный вариант считает границу даты через подзапрос
`(SELECT max_date FROM last_date) - 365`, планировщик выполняет его как InitPlan
и не знает константы на этапе планирования. Заменили на `WITH bounds AS MATERIALIZED`.
Время 162.52 ms против 282.21 ms у исходного (x1.74) и против 257.41 ms
у индексированного (x1.58). Вывод осторожный: в плане переписанного варианта индекс
по дате не применился, условие стало `Join Filter` и проверяется уже после соединения,
а `read` упал с 14026 до 7 в основном потому, что к этому моменту кэш прогрет
предыдущими замерами. Сортировка как лилась на диск (`external merge Disk: 5112kB`),
так и льётся. Честное сравнение требует перезапуска контейнера перед каждым из вариантов.

**Поменяли параметры сессии для запроса 4.** Поставили `work_mem = 64MB`
и `random_page_cost = 1.1` (данные на SSD, случайное чтение почти не дороже
последовательного). План изменился по-настоящему: все три таблицы перешли
на `Parallel Index Only Scan`, воркеров стало 2 вместо 1. Но по времени вышло
145.70 ms против 135.05 ms у обычного `Q4 AFTER` — то есть **медленнее**, хотя
относительно исходных 187.69 ms выигрыш x1.29. Причина: `Batches: 1` и в базовом
варианте, пролива на диск при 200 000 строк нет, устранять нечего; а индексные
страницы в этот момент ещё не в кэше (`read=3736`). Постоянную настройку сервера
делает администратор через `ALTER DATABASE`, у нас это сессионный эксперимент.

**Добавили запрос с полнотекстовым поиском.** В `queries.sql` его нет, поэтому GIN-индекс
аналитика никем не используется. Наш запрос ищет `consolidate & debt` по описанию
заявки, выражение совпадает с индексным дословно. План — `Bitmap Index Scan
on ix_opt_app_desc_gin`, `Heap Blocks: exact=1`, время 0.19 ms, найдена одна строка.
Описания в когорте 2015 года почти пустые, Lending Club перестал их публиковать,
поэтому результат такой скромный — но индекс отработал.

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

`InitPlan` — это вычисление `MAX(issue_date)`. Оно идёт до основного плана,
в два воркера, и читает всю таблицу: 4353 страницы, из них 4321 с диска.
На него уходит 18 ms из 282.

`rows=66667 loops=3` означает 200 001 строку — узел отработал трижды
(лидер плюс два воркера). Так же и `rows=100000 loops=2` — это все 200 000.
Полное число строк всегда `rows × loops`, иначе цифры кажутся заниженными.

Сортировка `external merge Disk: 5936kB` — память кончилась, льём на диск.
`temp read=990 written=1496` в корне плана — это те самые временные файлы,
примерно 12 МБ записи. Лечится `work_mem`, но параметр серверный.

`Batches: 1` у обоих хешей — они влезли в память (10912 и 13088 кБ).
На полном датасете в 2.21 млн строк было `Batches: 32`, то есть 32 прохода
с проливом, и вот там `work_mem` действительно узкое место.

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
`issue_date > MAX(issue_date) - 365` истинно для всех 200 000 строк.
BRIN не может отсечь ни один диапазон — подходят все: `hit 541 + read 3841 ≈ 4382`
при 4353 страницах heap, то есть прочитана вся таблица. `Heap Blocks: lossy=2146`
означает, что карта строилась по диапазонам страниц, а не по точным TID.
На полном датасете тот же фильтр отсекает около 90 % строк
(`Rows Removed by Filter: 571810` в первом прогоне), и там BRIN даёт кратный выигрыш.

### Что не сработало

Запрос 5 не ускорился: 101.95 → 99.85, план идентичен. Это не ошибка индексирования —
запрос агрегирует все 200 000 строк, и последовательное чтение здесь дешевле
случайного доступа по индексу. B-tree выигрывает, когда нужна малая доля строк,
примерно до 5–10 %. Разница в 2 ms — шум измерения.

Ускорение Q3 (x1.33) и Q4 (x1.39) при **идентичных планах** — это прогрев кэша между
блоками «до» и «после», а не эффект индексов: `read` упал с 4161 до 0 и с 4729 до 0
при тех же узлах плана. Контейнер перезапускался один раз перед блоком «до».
В предыдущем прогоне на тех же планах Q3 вообще вышел медленнее (x0.95) — разброс
показывает, что одиночный замер времени на такой машине не доказателен.

Отдельно про рост `read` после создания индексов: у запроса 2 было 0, стало 214.
Это не деградация. До индексов прогрет heap таблицы, после — план идёт
по индексным страницам, которых в буферах ещё нет, и они читаются впервые.
Через один прогон они были бы уже в `hit`.

Ещё пробовали `enable_seqscan = off` для запроса 3 — это диагностика, не оптимизация.
Получили 185.83 ms против 122.08 ms у обычного плана, то есть **медленнее в 1.5 раза**.
Это как раз подтверждает, что планировщик прав: для агрегации всех строк `Seq Scan`
дешевле, а принудительный `Index Only Scan` читает холодные индексные страницы
(`read=2070`). Запрос в этом блоке к тому же упрощён — без агрегатов по `Charged Off`,
поэтому сравнение с Q3 не прямое.
## Ограничения текущей сборки

- `rejected_application` пустая: файл `rejected` в этом прогоне не грузили.
  Три индекса по этой таблице пока не задействованы.
- Выборка — 200 000 строк из когорты декабря 2015, а не весь датасет.
  Полный прогон запускается без `--nrows`.
- Запросы 6 и 7 из `queries.sql` (hardship и settlement) вернут мало строк
  по причине, описанной выше.
- СУБД 15.20, а не 16. Код совместим с обеими версиями.