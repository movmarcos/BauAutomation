"""Shared data access for the BAU Triage dashboard (Streamlit in Snowflake)."""
import json
import streamlit as st
from snowflake.snowpark.context import get_active_session

SEVERITY_ORDER = {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3}
SEVERITY_ICON = {"CRITICAL": "🔴", "HIGH": "🟠", "MEDIUM": "🟡", "LOW": "🟢"}


def session():
    return get_active_session()


@st.cache_data(ttl=60)
def load_open_issues():
    return session().sql("""
        SELECT TRIAGE_ID, DATASET_NAME, RAVEN_COBID, BATCH_ACTION_NAME,
               SEVERITY, CONFIDENCE, CAN_WAIT, STATUS, OCCURRENCE_COUNT,
               FIRST_SEEN_AT, LAST_SEEN_AT,
               VERDICT:headline::STRING            AS HEADLINE,
               VERDICT:probable_cause::STRING      AS PROBABLE_CAUSE,
               VERDICT:recommended_action::STRING  AS RECOMMENDED_ACTION,
               ERROR_MESSAGE
        FROM TRIAGE.TRIAGE_AUDIT
        WHERE STATUS IN ('NEW', 'ACKNOWLEDGED')
        ORDER BY DECODE(SEVERITY,'CRITICAL',0,'HIGH',1,'MEDIUM',2,3),
                 LAST_SEEN_AT DESC
    """).to_pandas()


@st.cache_data(ttl=60)
def load_issue(triage_id: int):
    df = session().sql(f"""
        SELECT * FROM TRIAGE.TRIAGE_AUDIT WHERE TRIAGE_ID = {int(triage_id)}
    """).to_pandas()
    return df.iloc[0] if len(df) else None


@st.cache_data(ttl=60)
def load_dataset_history(dataset: str, n: int = 30):
    return session().sql("""
        SELECT START_TIMESTAMP, PROCESS_STATUS, DURATION_SEC,
               LEFT(ERROR_MESSAGE, 200) AS ERROR_MESSAGE
        FROM TRIAGE.V_LOG_STAGE_ENRICHED
        WHERE DATASET_NAME = ?
        ORDER BY START_TIMESTAMP DESC
        LIMIT ?
    """, params=[dataset, n]).to_pandas()


@st.cache_data(ttl=120)
def load_trends(days: int = 30):
    return session().sql(f"""
        SELECT DATE_TRUNC('day', FIRST_SEEN_AT)::DATE AS DAY,
               DATASET_NAME, SEVERITY, COUNT(*) AS CASES,
               SUM(OCCURRENCE_COUNT) AS OCCURRENCES,
               AVG(DATEDIFF('minute', FIRST_SEEN_AT, RESOLVED_AT)) AS MTTR_MIN
        FROM TRIAGE.TRIAGE_AUDIT
        WHERE FIRST_SEEN_AT >= DATEADD('day', -{int(days)}, CURRENT_TIMESTAMP())
        GROUP BY 1, 2, 3
    """).to_pandas()


@st.cache_data(ttl=120)
def load_run_log(n: int = 50):
    return session().sql(f"""
        SELECT * FROM TRIAGE.RUN_LOG ORDER BY RUN_ID DESC LIMIT {int(n)}
    """).to_pandas()


def update_status(triage_id: int, status: str, user: str, notes: str = None):
    s = session()
    if status == "ACKNOWLEDGED":
        s.sql("""
            UPDATE TRIAGE.TRIAGE_AUDIT
            SET STATUS='ACKNOWLEDGED', ACKNOWLEDGED_BY=?, ACKNOWLEDGED_AT=CURRENT_TIMESTAMP()
            WHERE TRIAGE_ID=?
        """, params=[user, int(triage_id)]).collect()
    elif status == "RESOLVED":
        s.sql("""
            UPDATE TRIAGE.TRIAGE_AUDIT
            SET STATUS='RESOLVED', RESOLVED_BY=?, RESOLVED_AT=CURRENT_TIMESTAMP(),
                RESOLUTION_NOTES=?
            WHERE TRIAGE_ID=?
        """, params=[user, notes, int(triage_id)]).collect()
    elif status == "SUPPRESSED":
        s.sql("""
            UPDATE TRIAGE.TRIAGE_AUDIT SET STATUS='SUPPRESSED' WHERE TRIAGE_ID=?
        """, params=[int(triage_id)]).collect()
    st.cache_data.clear()


def add_known_error(pattern, ds_pattern, cause, resolution, severity, can_wait):
    session().sql("""
        INSERT INTO TRIAGE.KNOWN_ERRORS
            (ERROR_PATTERN, DATASET_PATTERN, CAUSE, RESOLUTION,
             DEFAULT_SEVERITY, CAN_WAIT_DEFAULT)
        VALUES (?, ?, ?, ?, ?, ?)
    """, params=[pattern, ds_pattern, cause, resolution, severity, can_wait]).collect()
    st.cache_data.clear()


def add_runbook(title, content, tags):
    session().sql("""
        INSERT INTO TRIAGE.RUNBOOKS (TITLE, CONTENT, TAGS) VALUES (?, ?, ?)
    """, params=[title, content, tags]).collect()
    st.cache_data.clear()


def pretty_json(v):
    if v is None:
        return "{}"
    try:
        return json.dumps(json.loads(v) if isinstance(v, str) else v, indent=2)
    except Exception:
        return str(v)
