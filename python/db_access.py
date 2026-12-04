from __future__ import annotations

import argparse
import json
import logging
import os
import sys
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import date
from decimal import Decimal
from pathlib import Path
from typing import Any, Iterator, Sequence

import pandas as pd
import psycopg
from psycopg import sql
from psycopg.rows import dict_row

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

LOG = logging.getLogger("db_access")

SCHEMA = os.getenv("PG_SCHEMA", "credit")
MART_SCHEMA = os.getenv("PG_MART_SCHEMA", "mart")
DATAmart = os.getenv("PG_DATAMART", "mv_borrower_risk_mart")



@dataclass(frozen=True)
class Config:
    """PRIMARY — узел записи, REPLICA — узел чтения.

    В учебном стенде это один инстанс, но маршрутизация настоящая: если задать
    PG_REPLICA_DSN на другой хост, аналитика уйдёт на реплику без правок кода.
    """
    primary_dsn: str = field(
        default_factory=lambda: os.getenv(
            "PG_PRIMARY_DSN", "postgresql://postgres:postgres@localhost:5432/lending_club"))
    replica_dsn: str = field(
        default_factory=lambda: os.getenv(
            "PG_REPLICA_DSN",
            os.getenv("PG_PRIMARY_DSN",
                      "postgresql://postgres:postgres@localhost:5432/lending_club")))
    statement_timeout_ms: int = field(
        default_factory=lambda: int(os.getenv("PG_STATEMENT_TIMEOUT_MS", "600000")))

    @property
    def split_active(self) -> bool:
        return self.primary_dsn != self.replica_dsn


class Database:
    

    def __init__(self, cfg: Config | None = None) -> None:
        self.cfg = cfg or Config()
        LOG.info("Read/Write Splitting: %s (primary=%s, replica=%s)",
                 "АКТИВЕН" if self.cfg.split_active else "логический (один инстанс)",
                 self.cfg.primary_dsn.rsplit("@", 1)[-1],
                 self.cfg.replica_dsn.rsplit("@", 1)[-1])

    def _connect(self, dsn: str, autocommit: bool, row_factory=None) -> psycopg.Connection:
        conn = psycopg.connect(dsn, autocommit=autocommit, row_factory=row_factory)
        with conn.cursor() as cur:
            cur.execute("SELECT set_config('statement_timeout', %s, false)",
                        (str(self.cfg.statement_timeout_ms),))
        if not autocommit:
            
            conn.commit()
        return conn

    @contextmanager
    def write(self) -> Iterator[psycopg.Connection]:

        conn = self._connect(self.cfg.primary_dsn, autocommit=False)
        try:
            yield conn
        finally:
            conn.close()

    @contextmanager
    def read(self, as_dict: bool = False) -> Iterator[psycopg.Connection]:
       
        conn = self._connect(self.cfg.replica_dsn, autocommit=True,
                             row_factory=dict_row if as_dict else None)
        try:
            yield conn
        finally:
            conn.close()

    @contextmanager
    def admin(self) -> Iterator[psycopg.Connection]:

        conn = self._connect(self.cfg.primary_dsn, autocommit=True)
        try:
            yield conn
        finally:
            conn.close()


def qn(table: str, schema: str = SCHEMA) -> sql.Composed:
    return sql.SQL("{}.{}").format(sql.Identifier(schema), sql.Identifier(table))


def mart_name() -> sql.Composed:
    return qn(DATAmart, MART_SCHEMA)



def get_borrower(db: Database, borrower_id: int) -> dict[str, Any] | None:
   
    query = sql.SQL("""
        SELECT ap.profile_id            AS borrower_id,
               ap.application_id,
               ap.emp_title, ap.emp_length, ap.home_ownership,
               ap.annual_inc, ap.verification_status, ap.addr_state, ap.zip_code,
               la.loan_amnt, la.term, la.purpose, la.issue_date, la.application_type,
               l.loan_id, l.grade, l.sub_grade, l.int_rate, l.installment,
               l.funded_amnt, l.loan_status, l.disbursement_method,
               cp.dti, cp.fico_range_low, cp.fico_range_high, cp.earliest_cr_line,
               cp.delinq_2yrs, cp.inq_last_6mths, cp.open_acc, cp.total_acc,
               cp.revol_bal, cp.revol_util, cp.pub_rec,
               lp.total_pymnt, lp.total_rec_prncp, lp.total_rec_int,
               lp.recoveries, lp.out_prncp, lp.last_pymnt_d,
               lp.last_fico_range_low, lp.last_fico_range_high,
               sr.status_group
        FROM {profile} ap
        JOIN {app}  la ON la.application_id = ap.application_id
        JOIN {loan} l  ON l.application_id  = ap.application_id
        JOIN {cp}   cp ON cp.application_id = ap.application_id
        LEFT JOIN {perf} lp ON lp.loan_id = l.loan_id
        LEFT JOIN {sref} sr ON sr.loan_status = l.loan_status
        WHERE ap.profile_id = %s
    """).format(profile=qn("applicant_profile"), app=qn("loan_application"),
                loan=qn("loan"), cp=qn("credit_profile"),
                perf=qn("loan_performance"), sref=qn("loan_status_ref"))

    with db.read(as_dict=True) as conn:
        row = conn.execute(query, (borrower_id,)).fetchone()
    if row is None:
        LOG.warning("Заёмщик profile_id=%s не найден", borrower_id)
    else:
        LOG.info("Заёмщик %s: заявка %s, кредит %s, статус %s, грейд %s, DTI %s",
                 borrower_id, row["application_id"], row["loan_id"],
                 row["loan_status"], row["grade"], row["dti"])
    return row


def find_any_borrower_id(db: Database) -> int | None:
   
    with db.read() as conn:
        row = conn.execute(
            sql.SQL("SELECT profile_id FROM {} ORDER BY profile_id LIMIT 1").format(
                qn("applicant_profile"))).fetchone()
    return row[0] if row else None


def get_borrower_credit_history(db: Database, borrower_id: int) -> pd.DataFrame:

    query = sql.SQL("""
        SELECT cp.earliest_cr_line, cp.fico_range_low, cp.fico_range_high,
               cp.dti, cp.delinq_2yrs, cp.pub_rec, cp.inq_last_6mths,
               cp.open_acc, cp.total_acc, cp.revol_bal, cp.revol_util,
               d.mths_since_last_delinq, d.mths_since_last_major_derog,
               d.acc_now_delinq, d.tot_cur_bal, d.tot_hi_cred_lim,
               d.num_tl_90g_dpd_24m, d.pub_rec_bankruptcies
        FROM {cp} cp
        JOIN {profile} ap ON ap.application_id = cp.application_id
        LEFT JOIN {detail} d ON d.application_id = cp.application_id
        WHERE ap.profile_id = %s
    """).format(cp=qn("credit_profile"), profile=qn("applicant_profile"),
                detail=qn("credit_profile_detail"))
    with db.read() as conn:
        cur = conn.execute(query, (borrower_id,))
        rows = cur.fetchall()
        cols = [d.name for d in cur.description]
    return pd.DataFrame(rows, columns=cols)



def income_trigger_present(db: Database) -> bool:

    with db.read() as conn:
        row = conn.execute("""
            SELECT COUNT(*) FROM pg_trigger t
            JOIN pg_class c ON c.oid = t.tgrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = %s AND c.relname = 'loan' AND NOT t.tgisinternal
        """, (SCHEMA,)).fetchone()
    present = bool(row and row[0] > 0)
    LOG.info("Бизнес-триггеры на credit.loan: %s", "есть" if present else "нет")
    return present


def issue_loan(db: Database, *, annual_inc: float, loan_amnt: float, term: int,
               grade: str = "C", sub_grade: str = "C4", int_rate: float = 14.0,
               purpose: str = "debt_consolidation",
               addr_state: str = "CA") -> int:

    installment = round(loan_amnt * (int_rate / 1200) /
                        (1 - (1 + int_rate / 1200) ** (-term)), 2) if int_rate else \
        round(loan_amnt / term, 2)

    with db.write() as conn:
        try:
            with conn.transaction():
                with conn.cursor() as cur:
                    cur.execute(sql.SQL("""
                        INSERT INTO {} (loan_amnt, term, purpose, title, application_type,
                                        issue_date, description, url, policy_code)
                        VALUES (%s, %s, %s, %s, 'Individual', %s, %s, %s, 1)
                        RETURNING application_id
                    """).format(qn("loan_application")),
                        (loan_amnt, term, purpose, f"{purpose} loan",
                         date.today().replace(day=1),
                         "Created by db_access.issue_loan", "https://example.invalid/loan"))
                    application_id = cur.fetchone()[0]

                    cur.execute(sql.SQL("""
                        INSERT INTO {} (application_id, emp_title, emp_length, home_ownership,
                                        annual_inc, verification_status, addr_state, zip_code)
                        VALUES (%s, 'Software Engineer', '5 years', 'RENT',
                                %s, 'Source Verified', %s, '941xx')
                    """).format(qn("applicant_profile")),
                        (application_id, annual_inc, addr_state))

                    cur.execute(sql.SQL("""
                        INSERT INTO {} (application_id, dti, delinq_2yrs, earliest_cr_line,
                                        fico_range_low, fico_range_high, inq_last_6mths,
                                        open_acc, pub_rec, revol_bal, revol_util, total_acc)
                        VALUES (%s, 15.50, 0, %s, 690, 694, 1, 9, 0, 12000, 42.50, 21)
                    """).format(qn("credit_profile")),
                        (application_id, date.today().replace(year=date.today().year - 12)))

                    cur.execute(sql.SQL("""
                        INSERT INTO {} (loan_id, application_id, funded_amnt, funded_amnt_inv,
                                        int_rate, installment, grade, sub_grade, loan_status,
                                        pymnt_plan, initial_list_status, disbursement_method)
                        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, 'Current', 'n', 'f', 'Cash')
                        RETURNING loan_id
                    """).format(qn("loan")),
                        (application_id, application_id, loan_amnt, loan_amnt,
                         int_rate, installment, grade, sub_grade))
                    loan_id = cur.fetchone()[0]

                    cur.execute(sql.SQL("""
                        INSERT INTO {} (loan_id, total_pymnt, total_rec_prncp, total_rec_int,
                                        out_prncp, out_prncp_inv, last_fico_range_low,
                                        last_fico_range_high)
                        VALUES (%s, 0, 0, 0, %s, %s, 690, 694)
                    """).format(qn("loan_performance")),
                        (loan_id, loan_amnt, loan_amnt))

                    cur.execute(sql.SQL(
                        "UPDATE {} SET loan_status = %s WHERE loan_id = %s").format(qn("loan")),
                        ("Current", loan_id))
                    if cur.rowcount != 1:
                        raise RuntimeError(f"UPDATE затронул {cur.rowcount} строк, ожидалась 1")

            LOG.info("COMMIT: кредит loan_id=%s (application_id=%s) оформлен, сумма %.2f",
                     loan_id, application_id, loan_amnt)
            return loan_id

        except psycopg.Error as exc:
            LOG.error("ROLLBACK: транзакция откачена. SQLSTATE=%s: %s",
                      exc.sqlstate, str(exc).strip().splitlines()[0])
            raise
        except Exception:
            LOG.error("ROLLBACK: транзакция откачена из-за прикладной ошибки")
            raise


def update_loan_status(db: Database, loan_id: int, new_status: str) -> int:
    with db.write() as conn:
        try:
            with conn.transaction():
                cur = conn.execute(sql.SQL(
                    "UPDATE {} SET loan_status = %s WHERE loan_id = %s").format(qn("loan")),
                    (new_status, loan_id))
                if cur.rowcount == 0:
                    raise RuntimeError(f"Кредит loan_id={loan_id} не найден")
            LOG.info("COMMIT: loan_id=%s -> '%s'", loan_id, new_status)
            return cur.rowcount
        except psycopg.Error as exc:
            LOG.error("ROLLBACK при смене статуса: SQLSTATE=%s: %s",
                      exc.sqlstate, str(exc).strip().splitlines()[0])
            raise


def demo_rollback(db: Database) -> None:

    scenarios: list[tuple[str, dict[str, Any]]] = [
        ("CHECK loan.term IN (36,60): term=45",
         dict(annual_inc=90000, loan_amnt=10000, term=45)),
        ("CHECK loan_amnt > 0: сумма -500",
         dict(annual_inc=90000, loan_amnt=-500, term=36)),
        ("FK loan_grade: несуществующий грейд Z9",
         dict(annual_inc=90000, loan_amnt=10000, term=36, grade="Z", sub_grade="Z9")),
    ]
    if income_trigger_present(db):
        scenarios.append(
            ("Бизнес-триггер: сумма > 50% годового дохода",
             dict(annual_inc=20000, loan_amnt=30000, term=36)))
    else:
        LOG.warning("Триггера 50%% нет — сценарий пропущен. Он появится после "
                    "применения sql/triggers_functions.sql администратором.")

    with db.read() as conn:
        before = conn.execute(sql.SQL("SELECT COUNT(*) FROM {}").format(qn("loan"))).fetchone()[0]

    for title, kwargs in scenarios:
        LOG.info("--- Сценарий: %s", title)
        try:
            issue_loan(db, **kwargs)
            LOG.error("Сценарий НЕ был отклонён — проверьте ограничения схемы")
        except (psycopg.Error, RuntimeError):
            LOG.info("Ожидаемое поведение: исключение перехвачено, ROLLBACK выполнен")

    with db.read() as conn:
        after = conn.execute(sql.SQL("SELECT COUNT(*) FROM {}").format(qn("loan"))).fetchone()[0]
    LOG.info("Строк в credit.loan до=%s после=%s -> %s",
             f"{before:,}", f"{after:,}",
             "целостность сохранена" if before == after else "АНОМАЛИЯ")



def datamart_exists(db: Database) -> bool:
    with db.read() as conn:
        row = conn.execute("SELECT to_regclass(%s)", (f"{MART_SCHEMA}.{DATAmart}",)).fetchone()
    return row[0] is not None


def bootstrap_datamart(db: Database) -> None:

    LOG.warning("Витрина отсутствует — создаю копию определения из queries.sql (ЗАПРОС 8)")
    ddl = sql.SQL("""
        CREATE SCHEMA IF NOT EXISTS {mart};
    """).format(mart=sql.Identifier(MART_SCHEMA))
    definition = sql.SQL("""
        CREATE MATERIALIZED VIEW {mv} AS
        SELECT l.loan_id,
               ap.profile_id,
               ap.addr_state, ap.home_ownership, ap.annual_inc,
               cp.dti, cp.revol_util,
               (cp.fico_range_low + cp.fico_range_high) / 2.0 AS fico_mid,
               la.purpose, la.loan_amnt, la.term,
               l.grade, l.int_rate, l.installment,
               ROUND(100.0 * l.installment * 12 / NULLIF(ap.annual_inc, 0), 2)
                   AS payment_to_income_pct,
               COALESCE(lp.out_prncp, 0) AS outstanding_principal,
               l.loan_status,
               CASE
                   WHEN l.grade IN ('E','F','G') OR cp.dti >= 30 THEN 'HIGH'
                   WHEN l.grade IN ('C','D')     OR cp.dti >= 20 THEN 'MEDIUM'
                   ELSE 'LOW'
               END AS risk_level
        FROM {loan} l
        JOIN {app}  la ON la.application_id = l.application_id
        JOIN {prof} ap ON ap.application_id = l.application_id
        JOIN {cp}   cp ON cp.application_id = l.application_id
        LEFT JOIN {perf} lp ON lp.loan_id = l.loan_id
        WITH DATA
    """).format(mv=mart_name(), loan=qn("loan"), app=qn("loan_application"),
                prof=qn("applicant_profile"), cp=qn("credit_profile"),
                perf=qn("loan_performance"))

    with db.admin() as conn:
        conn.execute(ddl)
        conn.execute(definition)
        conn.execute(sql.SQL("CREATE UNIQUE INDEX IF NOT EXISTS ux_mv_borrower_risk_loan "
                             "ON {} (loan_id)").format(mart_name()))
    LOG.info("Витрина создана, уникальный индекс по loan_id обеспечивает REFRESH CONCURRENTLY")


def refresh_datamart(db: Database, concurrently: bool = True) -> None:

    if not datamart_exists(db):
        raise RuntimeError(f"{MART_SCHEMA}.{DATAmart} не существует. "
                           f"Примените sql/queries.sql или запустите с --bootstrap-mart")
    stmt = sql.SQL("REFRESH MATERIALIZED VIEW {}{}").format(
        sql.SQL("CONCURRENTLY ") if concurrently else sql.SQL(""), mart_name())
    with db.admin() as conn:
        try:
            conn.execute(stmt)
            LOG.info("REFRESH MATERIALIZED VIEW%s выполнен",
                     " CONCURRENTLY" if concurrently else "")
        except psycopg.Error as exc:
            if concurrently:
                LOG.warning("CONCURRENTLY не сработал (%s), повторяю обычный REFRESH",
                            str(exc).strip().splitlines()[0])
                conn.execute(sql.SQL("REFRESH MATERIALIZED VIEW {}").format(mart_name()))
                LOG.info("REFRESH MATERIALIZED VIEW выполнен")
            else:
                raise


def export_datamart(db: Database, output: str = "export_datamart.csv",
                    limit: int | None = None, refresh: bool = False) -> pd.DataFrame:

    if refresh:
        refresh_datamart(db)
    if not datamart_exists(db):
        raise RuntimeError(f"{MART_SCHEMA}.{DATAmart} не существует")

    stmt = sql.SQL("SELECT * FROM {}").format(mart_name())
    if limit:
        stmt = sql.SQL("{} LIMIT %s").format(stmt)

    with db.read() as conn:
        cur = conn.execute(stmt, (limit,) if limit else None)
        rows = cur.fetchall()
        cols = [d.name for d in cur.description]

    df = pd.DataFrame(rows, columns=cols)
    path = Path(output)
    path.parent.mkdir(parents=True, exist_ok=True)
    df.to_csv(path, index=False, encoding="utf-8")
    LOG.info("Выгружено %s строк, %d колонок -> %s", f"{len(df):,}", len(df.columns), path)
    if not df.empty and "risk_level" in df.columns:
        LOG.info("Распределение риска:\n%s",
                 df["risk_level"].value_counts().to_string())
    return df



def batch_insert(db: Database, table: str, columns: Sequence[str],
                 rows: Sequence[Sequence[Any]], schema: str = SCHEMA,
                 page_size: int = 10_000) -> int:

    if not rows:
        return 0
    stmt = sql.SQL("COPY {} ({}) FROM STDIN").format(
        qn(table, schema), sql.SQL(", ").join(map(sql.Identifier, columns)))
    total = 0
    with db.admin() as conn:
        with conn.cursor() as cur:
            for start in range(0, len(rows), page_size):
                page = rows[start:start + page_size]
                with cur.copy(stmt) as cp:
                    for row in page:
                        cp.write_row(row)
                total += len(page)
    LOG.info("batch_insert: %s строк -> %s.%s", f"{total:,}", schema, table)
    return total



CRITICAL_NOT_NULL: dict[str, list[str]] = {
    "loan_application": ["application_id", "loan_amnt", "term", "issue_date"],
    "loan": ["loan_id", "application_id", "funded_amnt", "grade", "sub_grade", "loan_status"],
    "applicant_profile": ["profile_id", "application_id"],
    "credit_profile": ["credit_profile_id", "application_id"],
    "loan_performance": ["performance_id", "loan_id"],
    "credit_profile_detail": ["application_id"],
    "joint_application": ["application_id"],
    "hardship": ["loan_id"],
    "settlement": ["loan_id"],
    "rejected_application": ["rejected_id"],
    "loan_grade": ["grade", "sub_grade"],
}

BUSINESS_KEYS: dict[str, list[str]] = {
    "loan": ["loan_id"],
    "loan_application": ["application_id"],
    "applicant_profile": ["application_id"],
    "credit_profile": ["application_id"],
    "credit_profile_detail": ["application_id"],
    "joint_application": ["application_id"],
    "loan_performance": ["loan_id"],
    "hardship": ["loan_id"],
    "settlement": ["loan_id"],
    "loan_grade": ["grade", "sub_grade"],
}

FK_LINKS: list[tuple[str, str, str, str, str]] = [
    ("loan", "application_id", "loan_application", "application_id", "loan -> application"),
    ("applicant_profile", "application_id", "loan_application", "application_id", "profile -> application"),
    ("credit_profile", "application_id", "loan_application", "application_id", "credit_profile -> application"),
    ("credit_profile_detail", "application_id", "loan_application", "application_id", "detail -> application"),
    ("joint_application", "application_id", "loan_application", "application_id", "joint -> application"),
    ("loan_performance", "loan_id", "loan", "loan_id", "performance -> loan"),
    ("hardship", "loan_id", "loan", "loan_id", "hardship -> loan"),
    ("settlement", "loan_id", "loan", "loan_id", "settlement -> loan"),
]


def data_quality_report(db: Database, json_out: str | None = "docs/dq_report.json") -> dict[str, Any]:
    report: dict[str, Any] = {"row_counts": {}, "null_violations": {},
                              "duplicate_keys": {}, "orphan_rows": {}, "anomalies": {}}

    with db.read() as conn:
        for table in CRITICAL_NOT_NULL:
            report["row_counts"][table] = conn.execute(
                sql.SQL("SELECT COUNT(*) FROM {}").format(qn(table))).fetchone()[0]

        for table, cols in CRITICAL_NOT_NULL.items():
            for col in cols:
                n = conn.execute(
                    sql.SQL("SELECT COUNT(*) FROM {} WHERE {} IS NULL").format(
                        qn(table), sql.Identifier(col))).fetchone()[0]
                if n:
                    report["null_violations"][f"{table}.{col}"] = n

        for table, key in BUSINESS_KEYS.items():
            key_sql = sql.SQL(", ").join(map(sql.Identifier, key))
            n = conn.execute(sql.SQL("""
                SELECT COUNT(*) FROM (
                    SELECT {key} FROM {tbl} GROUP BY {key} HAVING COUNT(*) > 1
                ) d
            """).format(key=key_sql, tbl=qn(table))).fetchone()[0]
            if n:
                report["duplicate_keys"][f"{table}({','.join(key)})"] = n

        for child, ccol, parent, pcol, label in FK_LINKS:
            n = conn.execute(sql.SQL("""
                SELECT COUNT(*) FROM {child} c
                LEFT JOIN {parent} p ON p.{pcol} = c.{ccol}
                WHERE p.{pcol} IS NULL
            """).format(child=qn(child), parent=qn(parent),
                        pcol=sql.Identifier(pcol), ccol=sql.Identifier(ccol))).fetchone()[0]
            if n:
                report["orphan_rows"][label] = n

  
        n = conn.execute(sql.SQL("""
            SELECT COUNT(*) FROM {joint} j
            JOIN {app} la ON la.application_id = j.application_id
            WHERE la.application_type <> 'Joint App'
        """).format(joint=qn("joint_application"), app=qn("loan_application"))).fetchone()[0]
        if n:
            report["anomalies"]["joint_application_with_Individual_type"] = n


        n = conn.execute(sql.SQL("""
            SELECT COUNT(*) FROM {}
            WHERE amount_requested IS NULL AND application_date IS NULL AND loan_title IS NULL
        """).format(qn("rejected_application"))).fetchone()[0]
        if n:
            report["anomalies"]["rejected_all_null_rows"] = n

        n = conn.execute(sql.SQL(
            "SELECT COUNT(*) FROM {} WHERE dti < 0").format(qn("credit_profile"))).fetchone()[0]
        report["anomalies"]["credit_profile_negative_dti_allowed"] = n

    total = sum(report["row_counts"].values())
    problems = (len(report["null_violations"]) + len(report["duplicate_keys"])
                + len(report["orphan_rows"]))


    print("data quality report — схема credit")
    print()
    print(f"{'Таблица':<28}{'Строк':>16}")
    print("-" * 78)
    for table, n in report["row_counts"].items():
        print(f"{table:<28}{n:>16,}")

    print(f"{'Итого':<28}{total:>16,}\n")

    for section, title in (("null_violations", "NULL в критичных полях"),
                           ("duplicate_keys", "Дубли по бизнес-ключам"),
                           ("orphan_rows", "Сироты по внешним ключам")):
        block = report[section]
        print(f"{title}: {'НЕТ' if not block else ''}")
        for key, value in block.items():
            print(f"  {key}: {value:,}")

    print("\nПрочие наблюдения:")
    for key, value in report["anomalies"].items():
        print(f"  {key}: {value:,}")

    verdict = "PASS" if problems == 0 else "FAIL"
    print(f"\nвердикт : {verdict} (нарушений целостности: {problems})")
    print("=" * 78 + "\n")

    report["verdict"] = verdict
    report["total_rows"] = total
    if json_out:
        path = Path(json_out)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        LOG.info("Отчёт сохранён: %s", path)
    return report



def main() -> int:
    p = argparse.ArgumentParser(description="Программный доступ к схеме credit")
    p.add_argument("--borrower-id", type=int, help="profile_id заёмщика для SELECT")
    p.add_argument("--history", action="store_true", help="вывести кредитную историю заёмщика")
    p.add_argument("--dq", action="store_true", help="отчёт о качестве данных")
    p.add_argument("--demo-rollback", action="store_true", help="демонстрация ROLLBACK")
    p.add_argument("--issue-loan", action="store_true", help="оформить корректный кредит")
    p.add_argument("--annual-inc", type=float, default=90000)
    p.add_argument("--loan-amnt", type=float, default=15000)
    p.add_argument("--term", type=int, default=36)
    p.add_argument("--update-status", nargs=2, metavar=("LOAN_ID", "STATUS"))
    p.add_argument("--refresh-mart", action="store_true")
    p.add_argument("--bootstrap-mart", action="store_true",
                   help="создать витрину, если её нет (копия определения из queries.sql)")
    p.add_argument("--export", action="store_true")
    p.add_argument("--export-path", default="export_datamart.csv")
    p.add_argument("--export-limit", type=int, default=None)
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s | %(levelname)-7s | %(message)s", datefmt="%H:%M:%S")

    db = Database()
    did_something = False

    if args.bootstrap_mart and not datamart_exists(db):
        bootstrap_datamart(db)
        did_something = True

    if args.dq:
        data_quality_report(db)
        did_something = True

    if args.borrower_id is not None or args.history:
        bid = args.borrower_id if args.borrower_id is not None else find_any_borrower_id(db)
        if bid is None:
            LOG.error("В applicant_profile нет строк — сначала загрузите данные")
            return 2
        row = get_borrower(db, bid)
        if row:
            print(json.dumps({k: (str(v) if isinstance(v, (Decimal, date)) else v)
                              for k, v in row.items()}, ensure_ascii=False, indent=2))
        if args.history:
            print(get_borrower_credit_history(db, bid).to_string(index=False))
        did_something = True

    if args.issue_loan:
        issue_loan(db, annual_inc=args.annual_inc, loan_amnt=args.loan_amnt, term=args.term)
        did_something = True

    if args.update_status:
        update_loan_status(db, int(args.update_status[0]), args.update_status[1])
        did_something = True

    if args.demo_rollback:
        demo_rollback(db)
        did_something = True

    if args.refresh_mart:
        refresh_datamart(db)
        did_something = True

    if args.export:
        export_datamart(db, args.export_path, args.export_limit)
        did_something = True

    if not did_something:
        p.print_help()
    return 0

if __name__ == "__main__":
    raise SystemExit(main())