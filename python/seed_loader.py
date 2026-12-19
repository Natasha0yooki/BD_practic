
from __future__ import annotations
import argparse
import io
import logging
import os
import random
import sys
import time
from datetime import date, timedelta
from typing import Any, Iterable, Iterator, Sequence

import psycopg
from psycopg import sql

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

LOG = logging.getLogger("seed_loader")

DEFAULT_DSN = os.getenv("PG_PRIMARY_DSN", "postgresql://postgres:postgres@localhost:5432/lending_club")
SCHEMA = os.getenv("PG_SCHEMA", "credit")

GRADES = list("ABCDEFG")
SUB_GRADES = [g + str(i) for g in GRADES for i in range(1, 6)]

STATUS_GROUPS: dict[str, str] = {
    "Fully Paid": "Paid",
    "Does not meet the credit policy. Status:Fully Paid": "Paid",
    "Current": "Active",
    "In Grace Period": "Delinquent",
    "Late (16-30 days)": "Delinquent",
    "Late (31-120 days)": "Delinquent",
    "Default": "Defaulted",
    "Charged Off": "Defaulted",
    "Does not meet the credit policy. Status:Charged Off": "Defaulted",
}
STATUSES = list(STATUS_GROUPS)

PURPOSES_RU: dict[str, str] = {
    "debt_consolidation": "Консолидация долгов",
    "credit_card": "Погашение кредитных карт",
    "home_improvement": "Ремонт дома",
    "other": "Прочее",
    "major_purchase": "Крупная покупка",
    "small_business": "Малый бизнес",
    "car": "Автомобиль",
    "medical": "Медицинские расходы",
    "moving": "Переезд",
    "vacation": "Отпуск",
    "house": "Жильё",
    "wedding": "Свадьба",
    "renewable_energy": "Возобновляемая энергия",
    "educational": "Образование",
}
PURPOSES = list(PURPOSES_RU)

US_STATES: dict[str, str] = {
    "AL": "Alabama", "AK": "Alaska", "AZ": "Arizona", "AR": "Arkansas", "CA": "California",
    "CO": "Colorado", "CT": "Connecticut", "DE": "Delaware", "DC": "District of Columbia",
    "FL": "Florida", "GA": "Georgia", "HI": "Hawaii", "ID": "Idaho", "IL": "Illinois",
    "IN": "Indiana", "IA": "Iowa", "KS": "Kansas", "KY": "Kentucky", "LA": "Louisiana",
    "ME": "Maine", "MD": "Maryland", "MA": "Massachusetts", "MI": "Michigan", "MN": "Minnesota",
    "MS": "Mississippi", "MO": "Missouri", "MT": "Montana", "NE": "Nebraska", "NV": "Nevada",
    "NH": "New Hampshire", "NJ": "New Jersey", "NM": "New Mexico", "NY": "New York",
    "NC": "North Carolina", "ND": "North Dakota", "OH": "Ohio", "OK": "Oklahoma", "OR": "Oregon",
    "PA": "Pennsylvania", "RI": "Rhode Island", "SC": "South Carolina", "SD": "South Dakota",
    "TN": "Tennessee", "TX": "Texas", "UT": "Utah", "VT": "Vermont", "VA": "Virginia",
    "WA": "Washington", "WV": "West Virginia", "WI": "Wisconsin", "WY": "Wyoming",
}
STATES = list(US_STATES)

EMP_LENGTH = ["< 1 year", "1 year"] + [f"{i} years" for i in range(2, 10)] + ["10+ years"]
HOME_OWNERSHIP = ["RENT", "OWN", "MORTGAGE", "OTHER", "ANY", "NONE"]
VERIFICATION = ["Not Verified", "Source Verified", "Verified"]
APP_TYPES = ["Individual", "Joint App"]
DISBURSEMENT = ["Cash", "DirectPay"]

DETAIL_INT = [
    "mths_since_last_delinq", "mths_since_last_record", "mths_since_last_major_derog",
    "collections_12_mths_ex_med", "acc_now_delinq", "open_acc_6m", "open_act_il",
    "open_il_12m", "open_il_24m", "mths_since_rcnt_il", "open_rv_12m", "open_rv_24m",
    "inq_fi", "total_cu_tl", "inq_last_12m", "acc_open_past_24mths", "chargeoff_within_12_mths",
    "mo_sin_old_il_acct", "mo_sin_old_rev_tl_op", "mo_sin_rcnt_rev_tl_op", "mo_sin_rcnt_tl",
    "mort_acc", "mths_since_recent_bc", "mths_since_recent_bc_dlq", "mths_since_recent_inq",
    "mths_since_recent_revol_delinq", "num_accts_ever_120_pd", "num_actv_bc_tl",
    "num_actv_rev_tl", "num_bc_sats", "num_bc_tl", "num_il_tl", "num_op_rev_tl",
    "num_rev_accts", "num_rev_tl_bal_gt_0", "num_sats", "num_tl_120dpd_2m", "num_tl_30dpd",
    "num_tl_90g_dpd_24m", "num_tl_op_past_12m", "pub_rec_bankruptcies", "tax_liens",
]
DETAIL_AMT = [
    "tot_coll_amt", "tot_cur_bal", "total_bal_il", "max_bal_bc", "total_rev_hi_lim",
    "avg_cur_bal", "bc_open_to_buy", "delinq_amnt", "tot_hi_cred_lim", "total_bal_ex_mort",
    "total_bc_limit", "total_il_high_credit_limit",
]
DETAIL_PCT = ["il_util", "all_util", "bc_util"]
DETAIL_PCT100 = ["pct_tl_nvr_dlq", "percent_bc_gt_75"]
DETAIL_COLS = DETAIL_INT + DETAIL_AMT + DETAIL_PCT + DETAIL_PCT100

JOINT_INT = [
    "sec_app_inq_last_6mths", "sec_app_mort_acc", "sec_app_open_acc", "sec_app_open_act_il",
    "sec_app_num_rev_accts", "sec_app_chargeoff_within_12_mths",
    "sec_app_collections_12_mths_ex_med", "sec_app_mths_since_last_major_derog",
]
JOINT_COLS = [
    "annual_inc_joint", "dti_joint", "verification_status_joint", "revol_bal_joint",
    "sec_app_fico_range_low", "sec_app_fico_range_high", "sec_app_earliest_cr_line",
    "sec_app_revol_util",
] + JOINT_INT


COLUMNS: dict[str, list[str]] = {
    "loan_grade": ["grade", "sub_grade"],
    "loan_application": ["application_id", "loan_amnt", "term", "purpose", "title",
                         "application_type", "issue_date", "description", "url", "policy_code"],
    "applicant_profile": ["application_id", "emp_title", "emp_length", "home_ownership",
                          "annual_inc", "verification_status", "addr_state", "zip_code"],
    "credit_profile": ["application_id", "dti", "delinq_2yrs", "earliest_cr_line",
                       "fico_range_low", "fico_range_high", "inq_last_6mths", "open_acc",
                       "pub_rec", "revol_bal", "revol_util", "total_acc"],
    "credit_profile_detail": ["application_id"] + DETAIL_COLS,
    "joint_application": ["application_id"] + JOINT_COLS,
    "loan": ["loan_id", "application_id", "funded_amnt", "funded_amnt_inv", "int_rate",
             "installment", "grade", "sub_grade", "loan_status", "pymnt_plan",
             "initial_list_status", "disbursement_method"],
    "loan_performance": ["loan_id", "total_pymnt", "total_pymnt_inv", "total_rec_prncp",
                         "total_rec_int", "total_rec_late_fee", "recoveries",
                         "collection_recovery_fee", "last_pymnt_d", "last_pymnt_amnt",
                         "next_pymnt_d", "out_prncp", "out_prncp_inv", "last_credit_pull_d",
                         "last_fico_range_low", "last_fico_range_high"],
    "hardship": ["loan_id", "hardship_flag", "hardship_type", "hardship_reason",
                 "hardship_status", "hardship_amount", "hardship_start_date",
                 "hardship_end_date", "hardship_dpd", "hardship_loan_status",
                 "hardship_payoff_balance_amount", "hardship_last_payment_amount",
                 "hardship_length", "deferral_term", "payment_plan_start_date",
                 "orig_projected_additional_accrued_interest"],
    "settlement": ["loan_id", "debt_settlement_flag", "settlement_status", "settlement_date",
                   "settlement_amount", "settlement_percentage", "debt_settlement_flag_date",
                   "settlement_term"],
    "rejected_application": ["amount_requested", "application_date", "loan_title", "risk_score",
                             "dti", "zip_code", "state", "emp_length", "policy_code"],
}
LOAD_ORDER = list(COLUMNS)

ANALYTICS_INDEXES = [
    "idx_loan_status", "idx_loan_grade", "idx_application_issue_d", "idx_application_purpose",
    "idx_applicant_state", "idx_rejected_date_brin", "idx_rejected_risk_score",
    "idx_rejected_state", "idx_application_desc_gin", "idx_application_type",
]

ACCEPTED_USECOLS = [
    "id", "loan_amnt", "term", "purpose", "title", "application_type", "issue_d", "desc", "url",
    "emp_title", "emp_length", "home_ownership", "annual_inc", "verification_status",
    "addr_state", "zip_code", "dti", "delinq_2yrs", "earliest_cr_line", "fico_range_low",
    "fico_range_high", "inq_last_6mths", "open_acc", "pub_rec", "revol_bal", "revol_util",
    "total_acc", "funded_amnt", "funded_amnt_inv", "int_rate", "installment", "grade",
    "sub_grade", "loan_status", "pymnt_plan", "initial_list_status", "total_pymnt",
    "total_pymnt_inv", "total_rec_prncp", "total_rec_int", "total_rec_late_fee", "recoveries",
    "collection_recovery_fee", "last_pymnt_d", "last_pymnt_amnt", "next_pymnt_d", "out_prncp",
    "out_prncp_inv", "last_credit_pull_d", "last_fico_range_low", "last_fico_range_high",
    "hardship_flag", "hardship_type", "hardship_reason", "hardship_status", "hardship_amount",
    "hardship_start_date", "hardship_end_date", "hardship_dpd", "hardship_loan_status",
    "hardship_payoff_balance_amount", "hardship_last_payment_amount", "hardship_length",
    "deferral_term", "payment_plan_start_date", "orig_projected_additional_accrued_interest",
    "debt_settlement_flag", "settlement_status", "settlement_date", "settlement_amount",
    "settlement_percentage", "debt_settlement_flag_date", "settlement_term", "policy_code",
    "disbursement_method",
] + DETAIL_COLS + JOINT_COLS

REJECTED_RENAME = {
    "Amount Requested": "amount_requested", "Application Date": "application_date",
    "Loan Title": "loan_title", "Risk_Score": "risk_score",
    "Debt-To-Income Ratio": "dti", "Zip Code": "zip_code", "State": "state",
    "Employment Length": "emp_length", "Policy Code": "policy_code",
}


def setup_logging(verbose: bool) -> None:
    logging.basicConfig(
        level=logging.DEBUG if verbose else logging.INFO,
        format="%(asctime)s | %(levelname)-7s | %(message)s",
        datefmt="%H:%M:%S",
    )


def connect(dsn: str) -> psycopg.Connection:

    conn = psycopg.connect(dsn, autocommit=True)
    LOG.info("Подключение: %s", dsn.rsplit("@", 1)[-1])
    return conn


def qname(table: str) -> sql.Composed:
    return sql.SQL("{}.{}").format(sql.Identifier(SCHEMA), sql.Identifier(table))


def ensure_reference_data(conn: psycopg.Connection) -> None:

    with conn.cursor() as cur:
        cur.executemany(
            sql.SQL("INSERT INTO {} (loan_status, status_group) VALUES (%s, %s) "
                    "ON CONFLICT (loan_status) DO NOTHING").format(qname("loan_status_ref")),
            list(STATUS_GROUPS.items()),
        )
        cur.executemany(
            sql.SQL("INSERT INTO {} (purpose, purpose_name_ru) VALUES (%s, %s) "
                    "ON CONFLICT (purpose) DO NOTHING").format(qname("loan_purpose_ref")),
            list(PURPOSES_RU.items()),
        )
        cur.executemany(
            sql.SQL("INSERT INTO {} (state_code, state_name) VALUES (%s, %s) "
                    "ON CONFLICT (state_code) DO NOTHING").format(qname("us_state")),
            list(US_STATES.items()),
        )
        cur.executemany(
            sql.SQL("INSERT INTO {} (grade, sub_grade) VALUES (%s, %s) "
                    "ON CONFLICT (grade, sub_grade) DO NOTHING").format(qname("loan_grade")),
            [(s[0], s) for s in SUB_GRADES],
        )
    LOG.info("Справочники: статусы=%d, цели=%d, штаты=%d, грейды=%d",
             len(STATUSES), len(PURPOSES), len(STATES), len(SUB_GRADES))


def truncate_all(conn: psycopg.Connection) -> None:
    targets = sql.SQL(", ").join(qname(t) for t in LOAD_ORDER)
    conn.execute(sql.SQL("TRUNCATE {} RESTART IDENTITY CASCADE").format(targets))
    LOG.warning("TRUNCATE выполнен для %d таблиц", len(LOAD_ORDER))


def drop_analytics_indexes(conn: psycopg.Connection) -> list[str]:

    saved: list[str] = []
    with conn.cursor() as cur:
        for name in ANALYTICS_INDEXES:
            cur.execute(
                "SELECT indexdef FROM pg_indexes WHERE schemaname=%s AND indexname=%s",
                (SCHEMA, name),
            )
            row = cur.fetchone()
            if row:
                saved.append(row[0] + ";")
                cur.execute(sql.SQL("DROP INDEX {}.{}").format(
                    sql.Identifier(SCHEMA), sql.Identifier(name)))
    if saved:
        path = os.path.join("sql", "_deferred_indexes.sql")
        os.makedirs("sql", exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("-- Автосохранение снятых индексов (seed_loader.py)\n")
            fh.write("\n".join(saved) + "\n")
        LOG.warning("Снято индексов: %d, DDL сохранён в %s", len(saved), path)
    return saved


def copy_tuples(conn: psycopg.Connection, table: str,
                rows: Iterable[Sequence[Any]], columns: Sequence[str] | None = None) -> int:

    cols = columns or COLUMNS[table]
    stmt = sql.SQL("COPY {} ({}) FROM STDIN").format(
        qname(table), sql.SQL(", ").join(map(sql.Identifier, cols))
    )
    count = 0
    with conn.cursor() as cur:
        with cur.copy(stmt) as cp:
            for row in rows:
                cp.write_row(row)
                count += 1
    return count


def copy_dataframe(conn: psycopg.Connection, table: str, df, columns: Sequence[str]) -> int:

    import pandas as pd

    out = df.loc[:, list(columns)].copy()
    for col in out.columns:
        if pd.api.types.is_datetime64_any_dtype(out[col]):
            out[col] = out[col].dt.strftime("%Y-%m-%d")
    buf = io.StringIO()
    out.to_csv(buf, index=False, header=False)
    payload = buf.getvalue().encode("utf-8")
    stmt = sql.SQL("COPY {} ({}) FROM STDIN WITH (FORMAT csv, NULL '')").format(
        qname(table), sql.SQL(", ").join(map(sql.Identifier, columns))
    )
    with conn.cursor() as cur:
        with cur.copy(stmt) as cp:
            cp.write(payload)
    return len(out)


def vacuum_analyze(conn: psycopg.Connection) -> None:
    for table in LOAD_ORDER:
        started = time.time()
        conn.execute(sql.SQL("VACUUM ANALYZE {}").format(qname(table)))
        LOG.info("VACUUM ANALYZE %-24s %.1f c", table, time.time() - started)


def sync_identity(conn: psycopg.Connection) -> None:
    conn.execute(
        sql.SQL("SELECT setval(pg_get_serial_sequence(%s, 'application_id'), "
                "(SELECT COALESCE(MAX(application_id), 1) FROM {}))").format(qname("loan_application")),
        (f"{SCHEMA}.loan_application",),
    )
    LOG.info("Счётчик IDENTITY loan_application.application_id синхронизирован")


def report_counts(conn: psycopg.Connection) -> dict[str, int]:
    counts: dict[str, int] = {}
    with conn.cursor() as cur:
        for table in LOAD_ORDER:
            cur.execute(sql.SQL("SELECT COUNT(*) FROM {}").format(qname(table)))
            counts[table] = cur.fetchone()[0]
    LOG.info("%-26s %12s", "ТАБЛИЦА", "СТРОК")
    for table, n in counts.items():
        LOG.info("%-26s %12s", table, f"{n:,}")
    LOG.info("%-26s %12s", "ИТОГО", f"{sum(counts.values()):,}")
    return counts



GRADE_W = [0.19, 0.29, 0.28, 0.14, 0.06, 0.025, 0.015]
GRADE_RATE = {"A": (7.5, 1.5), "B": (11.0, 1.5), "C": (14.0, 2.0),
              "D": (17.5, 2.0), "E": (21.0, 2.5), "F": (25.0, 2.0), "G": (28.0, 2.0)}
STATUS_W = [0.470, 0.0006, 0.370, 0.015, 0.010, 0.020, 0.004, 0.110, 0.0004]
PURPOSE_W = [0.580, 0.220, 0.060, 0.050, 0.020, 0.015, 0.010, 0.012,
             0.006, 0.005, 0.005, 0.004, 0.001, 0.002]
HOME_W = [0.400, 0.090, 0.500, 0.008, 0.001, 0.001]
VERIF_W = [0.35, 0.37, 0.28]
EMP_W = [0.08, 0.06, 0.06, 0.06, 0.05, 0.06, 0.05, 0.05, 0.05, 0.05, 0.33]
STATE_W = [0.14 if s == "CA" else 0.09 if s == "NY" else 0.08 if s == "TX"
           else 0.07 if s == "FL" else 0.04 if s == "IL" else 0.58 / (len(STATES) - 5)
           for s in STATES]
YEAR_W = {y: w for y, w in zip(range(2007, 2019),
                               [0.002, 0.008, 0.02, 0.04, 0.06, 0.08, 0.11,
                                0.14, 0.17, 0.16, 0.13, 0.088])}
FICO_LOW = [660, 665, 670, 675, 680, 685, 690, 695, 700, 705, 710, 715,
            720, 725, 730, 735, 740, 745, 750, 760, 770, 780, 790, 800, 810, 845]


def _clamp(x: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, x))


def _r2(x: float) -> float:
    return round(float(x), 2)


def _poisson(rng: random.Random, lam: float, cap: int) -> int:
    import math
    limit, k, p = math.exp(-lam), 0, 1.0
    while True:
        p *= rng.random()
        if p <= limit or k >= cap:
            return k
        k += 1


def _annuity(principal: float, annual_rate_pct: float, term: int) -> float:
    r = annual_rate_pct / 1200.0
    if r <= 0:
        return _r2(principal / term)
    return _r2(principal * r / (1 - (1 + r) ** (-term)))


def _issue_date(rng: random.Random) -> date:
    year = rng.choices(list(YEAR_W), weights=list(YEAR_W.values()), k=1)[0]
    month = rng.randint(1, 12)
    if year == 2007:
        month = rng.randint(6, 12)
    if year == 2018:
        month = rng.randint(1, 12)
    return date(year, month, 1)


def synth_batch(rng: random.Random, start_id: int, size: int,
                respect_income_trigger: bool) -> dict[str, list[tuple]]:

    out: dict[str, list[tuple]] = {t: [] for t in LOAD_ORDER if t != "loan_grade"}

    for offset in range(size):
        app_id = start_id + offset
        sub_grade = rng.choice(SUB_GRADES)   # 'A1'..'G5' — ровно как в loan_grade
        grade = sub_grade[0]
        mu, sigma = GRADE_RATE[grade]
        int_rate = _r2(_clamp(rng.gauss(mu, sigma), 5.0, 30.0))
        term = rng.choices([36, 60], weights=[0.72, 0.28], k=1)[0]

        annual_inc = _r2(_clamp(rng.lognormvariate(11.08, 0.55), 12000, 9_000_000))
        desired = rng.randrange(1000, 35001, 25)
        cap = int(annual_inc * 0.45) if respect_income_trigger else 40000
        loan_amnt = float(max(1000, min(desired, cap - cap % 25)))
        if loan_amnt > 9_999_999_999:
            loan_amnt = 35000.0

        issue = _issue_date(rng)
        app_type = rng.choices(APP_TYPES, weights=[0.97, 0.03], k=1)[0]
        purpose = rng.choices(PURPOSES, weights=PURPOSE_W, k=1)[0]
        status = rng.choices(STATUSES, weights=STATUS_W, k=1)[0]
        state = rng.choices(STATES, weights=STATE_W, k=1)[0]

        funded = float(loan_amnt)
        funded_inv = _r2(funded * rng.uniform(0.95, 1.0))
        installment = max(0.01, _annuity(funded, int_rate, term))

        out["loan_application"].append((
            app_id, loan_amnt, term, purpose,
            f"{purpose.replace('_', ' ').title()} loan",
            app_type, issue,
            f"Borrower added on {issue:%b-%Y} > Consolidating debt.",
            f"https://lendingclub.com/loan/funding/showLoan.action?id={app_id}",
            1,
        ))
        out["applicant_profile"].append((
            app_id,
            rng.choice(["Teacher", "Manager", "Registered Nurse", "Owner", "Analyst",
                        "Driver", "Engineer", "Sales Associate", None]),
            rng.choices(EMP_LENGTH, weights=EMP_W, k=1)[0],
            rng.choices(HOME_OWNERSHIP, weights=HOME_W, k=1)[0],
            annual_inc,
            rng.choices(VERIFICATION, weights=VERIF_W, k=1)[0],
            state,
            f"{rng.randint(100, 999)}xx",
        ))

        fico_low = rng.choice(FICO_LOW)
        fico_high = fico_low + 4
        total_acc = int(_clamp(rng.gauss(24, 11), 1, 120))
        dti = -1.0 if rng.random() < 0.001 else _r2(_clamp(rng.gauss(18, 8), 0, 60))
        out["credit_profile"].append((
            app_id, dti,
            _poisson(rng, 0.3, 20),
            issue - timedelta(days=int(rng.uniform(5, 35) * 365)),
            fico_low, fico_high,
            _poisson(rng, 0.6, 15),
            int(_clamp(rng.gauss(11, 5), 1, total_acc)),
            _poisson(rng, 0.15, 10),
            _r2(_clamp(rng.lognormvariate(9.4, 0.8), 0, 999_999_999)),
            _r2(_clamp(rng.gauss(50, 25), 0, 150)),
            total_acc,
        ))

        out["loan"].append((
            app_id, app_id, funded, funded_inv, int_rate, installment,
            grade, sub_grade, status,
            "y" if rng.random() < 0.002 else "n",
            rng.choice(["f", "w"]),
            rng.choices(DISBURSEMENT, weights=[0.85, 0.15], k=1)[0],
        ))

        if status in ("Fully Paid", "Does not meet the credit policy. Status:Fully Paid"):
            rec_prncp = funded
            rec_int = _r2(funded * (int_rate / 100) * (term / 12) * rng.uniform(0.6, 1.0))
            out_prncp, late_fee, recoveries = 0.0, 0.0, 0.0
        elif status in ("Charged Off", "Default",
                        "Does not meet the credit policy. Status:Charged Off"):
            rec_prncp = _r2(funded * rng.uniform(0.10, 0.70))
            rec_int = _r2(rec_prncp * rng.uniform(0.10, 0.35))
            out_prncp = _r2(funded - rec_prncp)
            late_fee = _r2(rng.uniform(0, 250))
            recoveries = _r2(funded * rng.uniform(0, 0.15))
        else:
            paid = rng.uniform(0.10, 0.85)
            rec_prncp = _r2(funded * paid)
            rec_int = _r2(rec_prncp * rng.uniform(0.12, 0.40))
            out_prncp = _r2(funded - rec_prncp)
            late_fee = _r2(rng.uniform(0, 150)) if status.startswith("Late") else 0.0
            recoveries = 0.0

        total_pymnt = _r2(rec_prncp + rec_int + late_fee + recoveries)
        last_pymnt = issue + timedelta(days=int(rng.uniform(30, term * 30)))
        last_fico_low = 0 if status.startswith("Charged") and rng.random() < 0.4 \
            else int(_clamp(fico_low + rng.randint(-60, 40), 300, 845))
        last_fico_high = 0 if last_fico_low == 0 else min(850, last_fico_low + 4)

        out["loan_performance"].append((
            app_id, total_pymnt, _r2(total_pymnt * rng.uniform(0.95, 1.0)),
            rec_prncp, rec_int, late_fee, recoveries,
            _r2(recoveries * rng.uniform(0, 0.18)),
            last_pymnt, _r2(installment),
            last_pymnt + timedelta(days=30) if out_prncp > 0 else None,
            out_prncp, _r2(out_prncp * rng.uniform(0.95, 1.0)),
            last_pymnt + timedelta(days=rng.randint(0, 60)),
            last_fico_low, last_fico_high,
        ))


        if issue.year >= 2012 and rng.random() < 0.9:
            detail: list[Any] = [app_id]
            for col in DETAIL_INT:
                if col.startswith("mths_since") or col.startswith("mo_sin"):
                    detail.append(int(_clamp(rng.gauss(45, 30), 0, 400)))
                elif col.startswith("num_") or col.startswith("open_") or col == "acc_open_past_24mths":
                    detail.append(_poisson(rng, 3.0, 60))
                else:
                    detail.append(_poisson(rng, 0.4, 30))
            for _ in DETAIL_AMT:
                detail.append(_r2(_clamp(rng.lognormvariate(9.8, 1.0), 0, 999_999_999)))
            for _ in DETAIL_PCT:
                detail.append(_r2(_clamp(rng.gauss(55, 25), 0, 200)))
            for _ in DETAIL_PCT100:
                detail.append(_r2(rng.uniform(0, 100)))
            out["credit_profile_detail"].append(tuple(detail))


        if app_type == "Joint App":
            sec_low = rng.choice(FICO_LOW)
            joint: list[Any] = [
                app_id,
                _r2(annual_inc * rng.uniform(1.2, 2.0)),
                _r2(_clamp(dti if dti >= 0 else rng.uniform(5, 30), 0, 60)),
                rng.choice(VERIFICATION),
                _r2(_clamp(rng.lognormvariate(9.6, 0.8), 0, 999_999_999)),
                sec_low, sec_low + 4,
                issue - timedelta(days=int(rng.uniform(5, 35) * 365)),
                _r2(_clamp(rng.gauss(50, 25), 0, 150)),
            ]
            joint += [_poisson(rng, 0.8, 40) for _ in JOINT_INT]
            out["joint_application"].append(tuple(joint))


        if issue.year >= 2017 and rng.random() < 0.02:
            h_start = issue + timedelta(days=int(rng.uniform(180, 900)))
            h_len = rng.choice([3, 6, 9, 12])
            h_amount = _r2(installment * rng.uniform(0.3, 1.0))
            out["hardship"].append((
                app_id, "Y",
                rng.choice(["INTEREST_ONLY", "DEFERRAL", "COMBO_BASIC"]),
                rng.choice(["UNEMPLOYMENT", "MEDICAL", "INCOME_REDUCTION", "OTHER"]),
                rng.choice(["ACTIVE", "COMPLETED", "BROKEN"]),
                h_amount, h_start, h_start + timedelta(days=30 * h_len),
                rng.randint(0, 120),
                rng.choice(["Late (31-120 days)", "Current", "In Grace Period"]),
                _r2(out_prncp), _r2(h_amount), h_len,
                rng.choice([0, 3, 6]), h_start,
                _r2(h_amount * rng.uniform(0.1, 0.5)),
            ))


        if status in ("Charged Off", "Default") and rng.random() < 0.25:
            s_date = last_pymnt + timedelta(days=rng.randint(30, 400))
            s_amount = _r2(max(1.0, out_prncp * rng.uniform(0.2, 0.8)))
            out["settlement"].append((
                app_id, "Y",
                rng.choice(["ACTIVE", "COMPLETE", "BROKEN"]),
                s_date, s_amount,
                _r2(rng.uniform(20, 90)),
                s_date - timedelta(days=rng.randint(10, 90)),
                rng.choice([0, 6, 12, 24]),
            ))

    return out


def run_synthetic(conn: psycopg.Connection, rows: int, batch: int,
                  rng: random.Random, rejected_rows: int,
                  respect_income_trigger: bool) -> None:
    LOG.info("Синтетика: кредитов=%d, batch=%d, отклонённых=%d", rows, batch, rejected_rows)
    base_id = 900_000_000 
    done = 0
    while done < rows:
        size = min(batch, rows - done)
        parts = synth_batch(rng, base_id + done, size, respect_income_trigger)
        for table in LOAD_ORDER:
            if table == "loan_grade" or not parts.get(table):
                continue
            copy_tuples(conn, table, parts[table])
        done += size
        LOG.info("  сгенерировано и загружено %s / %s кредитов", f"{done:,}", f"{rows:,}")

    if rejected_rows:
        def rejected_gen() -> Iterator[tuple]:
            for _ in range(rejected_rows):
                yield (
                    float(rng.randrange(500, 40001, 100)),
                    date(rng.randint(2007, 2018), rng.randint(1, 12), rng.randint(1, 28)),
                    rng.choice(["Debt consolidation", "Home improvement", "Business", "Other"]),
                    _r2(_clamp(rng.gauss(620, 60), 300, 850)),
                    _r2(_clamp(rng.gauss(22, 12), 0, 200)),
                    f"{rng.randint(100, 999)}xx",
                    rng.choices(STATES, weights=STATE_W, k=1)[0],
                    rng.choices(EMP_LENGTH, weights=EMP_W, k=1)[0],
                    0,
                )
        n = copy_tuples(conn, "rejected_application", rejected_gen())
        LOG.info("  rejected_application: %s строк", f"{n:,}")



def _num(series, precision: int, scale: int, lo=None, hi=None):
    import pandas as pd
    x = pd.to_numeric(series, errors="coerce").round(scale) + 0.0
    bad = x.abs() >= 10 ** (precision - scale)
    if lo is not None:
        bad |= x < lo
    if hi is not None:
        bad |= x > hi
    return x.mask(bad)


def _int(series, lo=None, hi=32767):
    import pandas as pd
    x = pd.to_numeric(series, errors="coerce").round()
    bad = x > hi
    if lo is not None:
        bad |= x < lo
    return x.mask(bad).astype("Int64")


def _text(series, max_len=None):
    s = series.astype("object").str.replace("\x00", "", regex=False).str.strip()
    s = s.where(s != "")
    if max_len is not None:
        s = s.str.slice(0, max_len)
    return s


def _one_of(series, allowed):
    return series.where(series.isin(allowed))


def _date(series, fmt):
    import pandas as pd
    return pd.to_datetime(series, format=fmt, errors="coerce")


def clean_accepted(raw):

    import pandas as pd

    c = pd.DataFrame(index=raw.index)
    c["loan_id"] = pd.to_numeric(raw["id"], errors="coerce")
    c["application_id"] = c["loan_id"]
    c["loan_amnt"] = _num(raw["loan_amnt"], 12, 2)
    c["term"] = _int(raw["term"].astype(str).str.extract(r"(\d+)")[0])
    c["purpose"] = _one_of(_text(raw["purpose"], 50), PURPOSES)
    c["title"] = _text(raw["title"], 200)
    c["application_type"] = _one_of(_text(raw["application_type"]), APP_TYPES)
    c["issue_date"] = _date(raw["issue_d"], "%b-%Y")
    c["description"] = _text(raw["desc"])
    c["url"] = _text(raw["url"])
    c["policy_code"] = _int(raw["policy_code"], 0)

    c["emp_title"] = _text(raw["emp_title"], 255)
    c["emp_length"] = _one_of(_text(raw["emp_length"]), EMP_LENGTH)
    c["home_ownership"] = _one_of(_text(raw["home_ownership"]), HOME_OWNERSHIP)
    c["annual_inc"] = _num(raw["annual_inc"], 12, 2, 0)
    c["verification_status"] = _one_of(_text(raw["verification_status"]), VERIFICATION)
    c["addr_state"] = _one_of(_text(raw["addr_state"]).str.upper(), STATES)
    c["zip_code"] = _text(raw["zip_code"], 10)

    c["dti"] = _num(raw["dti"], 6, 2)
    c["delinq_2yrs"] = _int(raw["delinq_2yrs"], 0)
    c["earliest_cr_line"] = _date(raw["earliest_cr_line"], "%b-%Y")
    c["fico_range_low"] = _int(raw["fico_range_low"], 300, 850)
    c["fico_range_high"] = _int(raw["fico_range_high"], 300, 850)
    bad = c["fico_range_low"] > c["fico_range_high"]
    c.loc[bad, ["fico_range_low", "fico_range_high"]] = pd.NA
    c["inq_last_6mths"] = _int(raw["inq_last_6mths"], 0)
    c["open_acc"] = _int(raw["open_acc"], 0)
    c["pub_rec"] = _int(raw["pub_rec"], 0)
    c["revol_bal"] = _num(raw["revol_bal"], 12, 2, 0)
    c["revol_util"] = _num(raw["revol_util"], 7, 2, 0)
    c["total_acc"] = _int(raw["total_acc"], 0)

    c["funded_amnt"] = _num(raw["funded_amnt"], 12, 2, 0)
    c["funded_amnt_inv"] = _num(raw["funded_amnt_inv"], 12, 2, 0)
    c["int_rate"] = _num(raw["int_rate"], 5, 2, 0, 100)
    c["installment"] = _num(raw["installment"], 10, 2)
    c["installment"] = c["installment"].mask(c["installment"] <= 0)
    c["grade"] = _text(raw["grade"]).str.upper()
    c["sub_grade"] = _text(raw["sub_grade"]).str.upper()
    c["loan_status"] = _one_of(_text(raw["loan_status"], 150), STATUSES)
    c["pymnt_plan"] = _one_of(_text(raw["pymnt_plan"]).str.lower(), ["y", "n"])
    c["initial_list_status"] = _one_of(_text(raw["initial_list_status"]).str.lower(), ["f", "w"])
    c["disbursement_method"] = _one_of(_text(raw["disbursement_method"]), DISBURSEMENT)

    for col, (p, s) in {"total_pymnt": (12, 2), "total_pymnt_inv": (12, 2),
                        "total_rec_prncp": (12, 2), "total_rec_int": (12, 2),
                        "total_rec_late_fee": (10, 2), "recoveries": (12, 2),
                        "collection_recovery_fee": (10, 2), "last_pymnt_amnt": (10, 2),
                        "out_prncp": (12, 2), "out_prncp_inv": (12, 2)}.items():
        c[col] = _num(raw[col], p, s)
    for col in ("last_pymnt_d", "next_pymnt_d", "last_credit_pull_d"):
        c[col] = _date(raw[col], "%b-%Y")
    c["last_fico_range_low"] = _int(raw["last_fico_range_low"], 0, 850)
    c["last_fico_range_high"] = _int(raw["last_fico_range_high"], 0, 850)
    bad = c["last_fico_range_low"] > c["last_fico_range_high"]
    c.loc[bad, ["last_fico_range_low", "last_fico_range_high"]] = pd.NA

    c["hardship_flag"] = _one_of(_text(raw["hardship_flag"]).str.upper(), ["Y", "N"])
    for col in ("hardship_type", "hardship_reason", "hardship_status", "hardship_loan_status"):
        c[col] = _text(raw[col], 50)
    c["hardship_amount"] = _num(raw["hardship_amount"], 12, 2)
    c["hardship_start_date"] = _date(raw["hardship_start_date"], "%b-%Y")
    c["hardship_end_date"] = _date(raw["hardship_end_date"], "%b-%Y")
    bad = c["hardship_end_date"] < c["hardship_start_date"]
    c.loc[bad, "hardship_end_date"] = pd.NaT
    c["hardship_dpd"] = _int(raw["hardship_dpd"], 0)
    c["hardship_payoff_balance_amount"] = _num(raw["hardship_payoff_balance_amount"], 12, 2, 0)
    c["hardship_last_payment_amount"] = _num(raw["hardship_last_payment_amount"], 12, 2, 0)
    c["hardship_length"] = _int(raw["hardship_length"], 0)
    c["deferral_term"] = _int(raw["deferral_term"], 0)
    c["payment_plan_start_date"] = _date(raw["payment_plan_start_date"], "%b-%Y")
    c["orig_projected_additional_accrued_interest"] = _num(
        raw["orig_projected_additional_accrued_interest"], 12, 2, 0)

    c["debt_settlement_flag"] = _one_of(_text(raw["debt_settlement_flag"]).str.upper(), ["Y", "N"])
    c["settlement_status"] = _text(raw["settlement_status"], 50)
    c["settlement_date"] = _date(raw["settlement_date"], "%b-%Y")
    c["settlement_amount"] = _num(raw["settlement_amount"], 12, 2, 0)
    c["settlement_percentage"] = _num(raw["settlement_percentage"], 6, 2, 0)
    c["debt_settlement_flag_date"] = _date(raw["debt_settlement_flag_date"], "%b-%Y")
    c["settlement_term"] = _int(raw["settlement_term"], 0)

    for col in DETAIL_INT:
        c[col] = _int(raw[col], 0)
    for col in DETAIL_AMT:
        c[col] = _num(raw[col], 12, 2, 0)
    for col in DETAIL_PCT:
        c[col] = _num(raw[col], 7, 2, 0)
    for col in DETAIL_PCT100:
        c[col] = _num(raw[col], 5, 2, 0, 100)

    c["annual_inc_joint"] = _num(raw["annual_inc_joint"], 12, 2, 0)
    c["dti_joint"] = _num(raw["dti_joint"], 6, 2, 0)
    c["verification_status_joint"] = _one_of(_text(raw["verification_status_joint"]), VERIFICATION)
    c["revol_bal_joint"] = _num(raw["revol_bal_joint"], 12, 2, 0)
    c["sec_app_fico_range_low"] = _int(raw["sec_app_fico_range_low"], 300, 850)
    c["sec_app_fico_range_high"] = _int(raw["sec_app_fico_range_high"], 300, 850)
    bad = c["sec_app_fico_range_low"] > c["sec_app_fico_range_high"]
    c.loc[bad, ["sec_app_fico_range_low", "sec_app_fico_range_high"]] = pd.NA
    c["sec_app_earliest_cr_line"] = _date(raw["sec_app_earliest_cr_line"], "%b-%Y")
    c["sec_app_revol_util"] = _num(raw["sec_app_revol_util"], 7, 2, 0)
    for col in JOINT_INT:
        c[col] = _int(raw[col], 0)


    ok = (c["loan_id"].notna() & (c["loan_amnt"] > 0) & c["term"].isin([36, 60])
          & c["issue_date"].notna() & c["funded_amnt"].notna()
          & c["sub_grade"].isin(SUB_GRADES) & (c["sub_grade"].str[0] == c["grade"])
          & c["loan_status"].isin(STATUSES))
    dropped = int((~ok).sum())
    c = c[ok].copy()
    before = len(c)
    c = c.drop_duplicates("loan_id")
    dupes = before - len(c)
    c["loan_id"] = c["loan_id"].astype("int64")
    c["application_id"] = c["loan_id"]
    LOG.info("  отброшено служебных/невалидных: %s, дубликатов id: %s, осталось: %s",
             f"{dropped:,}", f"{dupes:,}", f"{len(c):,}")
    return c


def run_csv(conn: psycopg.Connection, csv_path: str, rejected_path: str | None,
            nrows: int | None, chunksize: int) -> None:
    import pandas as pd

    if not os.path.exists(csv_path):
        raise FileNotFoundError(f"Не найден {csv_path}. Используйте --mode synthetic.")

    LOG.info("Чтение %s чанками по %s строк", csv_path, f"{chunksize:,}")
    reader = pd.read_csv(csv_path, usecols=ACCEPTED_USECOLS, low_memory=False,
                         nrows=nrows, chunksize=chunksize)
    totals: dict[str, int] = {t: 0 for t in LOAD_ORDER}
    seen_ids: set[int] = set()

    for chunk_no, raw in enumerate(reader, start=1):
        c = clean_accepted(raw)
        fresh = ~c["loan_id"].isin(seen_ids)
        c = c[fresh]
        seen_ids.update(c["loan_id"].tolist())
        if c.empty:
            continue

        for table in ("loan_application", "applicant_profile", "credit_profile",
                      "loan", "loan_performance"):
            totals[table] += copy_dataframe(conn, table, c, COLUMNS[table])

        detail = c[c[DETAIL_COLS].notna().any(axis=1)]
        if not detail.empty:
            totals["credit_profile_detail"] += copy_dataframe(
                conn, "credit_profile_detail", detail, COLUMNS["credit_profile_detail"])

        joint = c[(c["application_type"] == "Joint App") & c[JOINT_COLS].notna().any(axis=1)]
        if not joint.empty:
            totals["joint_application"] += copy_dataframe(
                conn, "joint_application", joint, COLUMNS["joint_application"])

        hard = c[c["hardship_flag"] == "Y"]
        if not hard.empty:
            totals["hardship"] += copy_dataframe(conn, "hardship", hard, COLUMNS["hardship"])

        sett = c[c["debt_settlement_flag"] == "Y"]
        if not sett.empty:
            totals["settlement"] += copy_dataframe(conn, "settlement", sett, COLUMNS["settlement"])

        LOG.info("чанк %d: загружено %s кредитов", chunk_no, f"{len(c):,}")

    if rejected_path:
        if not os.path.exists(rejected_path):
            LOG.warning("Файл %s не найден — rejected_application пропущена", rejected_path)
        else:
            total = 0
            rej_reader = pd.read_csv(rejected_path, usecols=list(REJECTED_RENAME), dtype=str,
                                     chunksize=1_000_000, nrows=nrows)
            for chunk in rej_reader:
                r = chunk.rename(columns=REJECTED_RENAME)
                out = pd.DataFrame(index=r.index)
                out["amount_requested"] = _num(r["amount_requested"], 12, 2, 0)
                out["application_date"] = _date(r["application_date"], "%Y-%m-%d")
                out["loan_title"] = _text(r["loan_title"], 200)
                out["risk_score"] = _num(r["risk_score"], 8, 2)
                out["dti"] = _num(r["dti"].str.replace("%", "", regex=False), 10, 2)
                out["zip_code"] = _text(r["zip_code"], 10)
                out["state"] = _one_of(_text(r["state"]).str.upper(), STATES)
                out["emp_length"] = _one_of(_text(r["emp_length"]), EMP_LENGTH)
                out["policy_code"] = _int(r["policy_code"], 0)
                valid = out[["amount_requested", "application_date", "loan_title"]].notna().any(axis=1)
                removed = int((~valid).sum())
                if removed:
                    LOG.info("  rejected: отброшено служебных строк %d", removed)
                out = out[valid]
                if not out.empty:
                    total += copy_dataframe(conn, "rejected_application", out,
                                            COLUMNS["rejected_application"])
            totals["rejected_application"] = total
            LOG.info("rejected_application: %s строк", f"{total:,}")


def main() -> int:
    p = argparse.ArgumentParser(description="ETL / генератор данных для схемы credit")
    p.add_argument("--mode", choices=["csv", "synthetic"], required=True)
    p.add_argument("--csv", default="accepted_2007_to_2018Q4.csv")
    p.add_argument("--rejected", default=None)
    p.add_argument("--rows", type=int, default=150_000, help="кредитов в режиме synthetic")
    p.add_argument("--rejected-rows", type=int, default=50_000)
    p.add_argument("--nrows", type=int, default=None, help="ограничить чтение CSV")
    p.add_argument("--batch-size", type=int, default=10_000)
    p.add_argument("--chunksize", type=int, default=200_000)
    p.add_argument("--dsn", default=DEFAULT_DSN)
    p.add_argument("--truncate", action="store_true")
    p.add_argument("--drop-analytics-indexes", action="store_true",
                   help="снять индексы аналитика на время загрузки (DDL сохранится в sql/)")
    p.add_argument("--no-vacuum", action="store_true")
    p.add_argument("--allow-high-loan-to-income", action="store_true",
                   help="не ограничивать synthetic суммой 45%% годового дохода")
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args()

    setup_logging(args.verbose)
    if args.mode == "csv" and not os.path.exists(args.csv):
        LOG.error("Файл не найден: %s — загрузка отменена, данные не тронуты.", args.csv)
        return 2
    started = time.time()
    rng = random.Random(args.seed)

    with connect(args.dsn) as conn:
        
        if args.truncate:
            truncate_all(conn)
        ensure_reference_data(conn)
        if args.drop_analytics_indexes:
            drop_analytics_indexes(conn)

        if args.mode == "synthetic":
            run_synthetic(conn, args.rows, args.batch_size, rng, args.rejected_rows,
                          respect_income_trigger=not args.allow_high_loan_to_income)
        else:
            run_csv(conn, args.csv, args.rejected, args.nrows, args.chunksize)

        sync_identity(conn)
        if not args.no_vacuum:
            vacuum_analyze(conn)
        report_counts(conn)

    LOG.info("Готово за %.1f c", time.time() - started)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())