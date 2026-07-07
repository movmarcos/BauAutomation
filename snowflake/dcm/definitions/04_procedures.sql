--------------------------------------------------------------------------------
-- 04_procedures.sql
-- Fingerprint UDF + enrichment, triage (Cortex), notify, and orchestrator procs.
-- All SQL / Snowflake Scripting (no Python) to stay inside DCM support.
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Fingerprint: same dataset + same error shape => same case.
-- Numbers are masked so 'row 4123 rejected' == 'row 9887 rejected'.
--------------------------------------------------------------------------------
CREATE OR ALTER FUNCTION TRIAGE.F_FINGERPRINT(P_DATASET STRING, P_ERROR STRING)
RETURNS STRING
AS
$$
    MD5(
        UPPER(COALESCE(P_DATASET, '?')) || '|' ||
        REGEXP_REPLACE(
            REGEXP_REPLACE(UPPER(COALESCE(P_ERROR, 'NO ERROR TEXT')), '[0-9]+', '#'),
            '\\s+', ' '
        )
    )
$$;

--------------------------------------------------------------------------------
-- Config getter (keeps procs readable)
--------------------------------------------------------------------------------
CREATE OR ALTER FUNCTION TRIAGE.F_CONFIG(P_KEY STRING)
RETURNS STRING
AS
$$
    SELECT MAX(CONFIG_VALUE) FROM TRIAGE.TRIAGE_CONFIG WHERE CONFIG_KEY = P_KEY
$$;

--------------------------------------------------------------------------------
-- SP_ENRICH_ERROR: gather everything a competent human would look at,
-- returned as a single VARIANT that goes into the audit row and the LLM prompt.
--------------------------------------------------------------------------------
CREATE OR ALTER PROCEDURE TRIAGE.SP_ENRICH_ERROR(P_QUEUE_ID NUMBER)
RETURNS VARIANT
LANGUAGE SQL
AS
$$
DECLARE
    V_ENRICH VARIANT;
    V_HIST_N NUMBER DEFAULT COALESCE(TRY_TO_NUMBER(TRIAGE.F_CONFIG('RECENT_HISTORY_LOADS')), 10);
BEGIN
    SELECT OBJECT_CONSTRUCT(
        'error_row', OBJECT_CONSTRUCT(
            'source_id',        q.SOURCE_ID,
            'cobid',            q.RAVEN_COBID,
            'dataset',          q.DATASET_NAME,
            'error_message',    l.ERROR_MESSAGE,
            'batch_action',     l.BATCH_ACTION_NAME,
            'is_mapped_file',   l.IS_MAPPED_FILE,
            'start_ts',         q.START_TIMESTAMP,
            'end_ts',           q.END_TIMESTAMP,
            'duration_sec',     l.DURATION_SEC,
            'process_parameters', q.PROCESS_PARAMETERS
        ),
        -- Last N loads of the same dataset: is this new, flaky, or chronic?
        'recent_history', (
            SELECT ARRAY_AGG(OBJECT_CONSTRUCT(
                       'cobid', h.RAVEN_COBID,
                       'status', h.PROCESS_STATUS,
                       'start_ts', h.START_TIMESTAMP,
                       'duration_sec', h.DURATION_SEC,
                       'error', LEFT(h.ERROR_MESSAGE, 200)
                   )) WITHIN GROUP (ORDER BY h.START_TIMESTAMP DESC)
            FROM (
                SELECT * FROM TRIAGE.V_LOG_STAGE_ENRICHED h0
                WHERE h0.DATASET_NAME = q.DATASET_NAME
                  AND h0.ID <> q.SOURCE_ID
                ORDER BY h0.START_TIMESTAMP DESC
                LIMIT :V_HIST_N
            ) h
        ),
        -- Reload behaviour: has this file already been retried for this COBID?
        'attempts_this_cobid', (
            SELECT COUNT(*) FROM RAVEN.LOG_STAGE_ME_STATUS r
            WHERE r.DATASET_NAME = q.DATASET_NAME
              AND r.RAVEN_COBID  = q.RAVEN_COBID
        ),
        -- Self-healed? A later SUCCESS for the same dataset+COBID means a
        -- reload already fixed it and nobody needs waking up.
        'later_success', (
            SELECT COUNT(*) > 0 FROM RAVEN.LOG_STAGE_ME_STATUS r
            WHERE r.DATASET_NAME    = q.DATASET_NAME
              AND r.RAVEN_COBID     = q.RAVEN_COBID
              AND r.PROCESS_STATUS  = 'SUCCESS'
              AND r.START_TIMESTAMP > q.START_TIMESTAMP
        ),
        -- Duration anomaly: failed instantly (config/connectivity) vs after
        -- normal runtime (data issue)?
        'avg_success_duration_sec', (
            SELECT AVG(h.DURATION_SEC) FROM TRIAGE.V_LOG_STAGE_ENRICHED h
            WHERE h.DATASET_NAME  = q.DATASET_NAME
              AND h.PROCESS_STATUS = 'SUCCESS'
        ),
        -- Blast radius: other datasets failing around the same time suggests
        -- platform-wide issue, not a file issue.
        'other_failures_same_hour', (
            SELECT ARRAY_AGG(DISTINCT o.DATASET_NAME)
            FROM RAVEN.LOG_STAGE_ME_STATUS o
            WHERE o.PROCESS_STATUS = 'FAILED'
              AND o.DATASET_NAME  <> q.DATASET_NAME
              AND o.START_TIMESTAMP BETWEEN DATEADD('hour', -1, q.START_TIMESTAMP)
                                        AND DATEADD('hour',  1, q.START_TIMESTAMP)
        ),
        -- Ownership / criticality
        'owner', (
            SELECT OBJECT_CONSTRUCT('owner', MAX(p.OWNER_NAME),
                                    'contact', MAX(p.OWNER_CONTACT),
                                    'region', MAX(p.REGION),
                                    'criticality', MAX(p.CRITICALITY),
                                    'sla', MAX(p.SLA_NOTE))
            FROM TRIAGE.PIPELINE_OWNERS p
            WHERE q.DATASET_NAME ILIKE p.DATASET_PATTERN
        ),
        -- Known-error match (SQL pattern matching; Cortex Search is the v2 upgrade)
        'known_error', (
            SELECT OBJECT_CONSTRUCT('known_error_id', MAX(k.KNOWN_ERROR_ID),
                                    'cause', MAX(k.CAUSE),
                                    'resolution', MAX(k.RESOLUTION),
                                    'default_severity', MAX(k.DEFAULT_SEVERITY),
                                    'can_wait_default', MAX(k.CAN_WAIT_DEFAULT),
                                    'runbook', MAX(rb.CONTENT))
            FROM TRIAGE.KNOWN_ERRORS k
            LEFT JOIN TRIAGE.RUNBOOKS rb ON rb.RUNBOOK_ID = k.RUNBOOK_ID
            WHERE k.ACTIVE
              AND l.ERROR_MESSAGE ILIKE k.ERROR_PATTERN
              AND q.DATASET_NAME  ILIKE k.DATASET_PATTERN
        ),
        -- How similar past cases were actually resolved
        'similar_resolved_cases', (
            SELECT ARRAY_AGG(OBJECT_CONSTRUCT(
                       'dataset', a.DATASET_NAME,
                       'error', LEFT(a.ERROR_MESSAGE, 150),
                       'resolution', a.RESOLUTION_NOTES,
                       'resolved_at', a.RESOLVED_AT))
            FROM (
                SELECT * FROM TRIAGE.TRIAGE_AUDIT a0
                WHERE a0.STATUS = 'RESOLVED'
                  AND a0.RESOLUTION_NOTES IS NOT NULL
                  AND a0.FINGERPRINT = TRIAGE.F_FINGERPRINT(q.DATASET_NAME, l.ERROR_MESSAGE)
                ORDER BY a0.RESOLVED_AT DESC
                LIMIT 3
            ) a
        )
    )
    INTO :V_ENRICH
    FROM TRIAGE.ERROR_QUEUE q
    LEFT JOIN TRIAGE.V_LOG_WITH_BATCH_ACTION l ON l.ID = q.SOURCE_ID
    WHERE q.QUEUE_ID = :P_QUEUE_ID;

    RETURN V_ENRICH;
END;
$$;

--------------------------------------------------------------------------------
-- SP_TRIAGE_ERROR: Cortex reasons over the enrichment and returns a strict
-- JSON verdict. Falls back to a rule-based verdict if the LLM call fails -
-- the alert must never be traded for the summary.
--------------------------------------------------------------------------------
CREATE OR ALTER PROCEDURE TRIAGE.SP_TRIAGE_ERROR(P_ENRICHMENT VARIANT)
RETURNS VARIANT
LANGUAGE SQL
AS
$$
DECLARE
    V_MODEL   STRING  DEFAULT COALESCE(TRIAGE.F_CONFIG('CORTEX_MODEL'), 'mistral-large2');
    V_TZ      STRING  DEFAULT COALESCE(TRIAGE.F_CONFIG('BUSINESS_TZ'), 'Europe/London');
    V_PROMPT  STRING;
    V_RAW     STRING;
    V_VERDICT VARIANT;
BEGIN
    V_PROMPT :=
        'You are an experienced L2 data platform support engineer doing on-call triage for a ' ||
        'file-loading pipeline (Snowflake, files landed per business date COBID). ' ||
        'The support team works ' || :V_TZ || ' hours. Current UTC time: ' ||
        TO_CHAR(CURRENT_TIMESTAMP(), 'YYYY-MM-DD HH24:MI') || '. ' ||
        'Analyse the failure context below and respond with ONLY a valid JSON object, ' ||
        'no markdown fences, no preamble, with exactly these fields: ' ||
        '{"severity": "CRITICAL|HIGH|MEDIUM|LOW", ' ||
        '"probable_cause": "one or two sentences", ' ||
        '"evidence": ["short bullet strings citing the context"], ' ||
        '"recommended_action": "the first concrete step a human should take", ' ||
        '"can_wait_until_business_hours": true/false, ' ||
        '"confidence": 0.0-1.0, ' ||
        '"is_known_error": true/false, ' ||
        '"headline": "max 12 words, what a senior reads on their phone"} ' ||
        'Rules: if later_success is true the issue self-healed - severity LOW, can wait. ' ||
        'If a known_error matched, trust its resolution and can_wait_default. ' ||
        'If other_failures_same_hour lists several datasets, suspect a platform-wide ' ||
        'issue and raise severity. If recent_history shows the same failure repeatedly, ' ||
        'say chronic, not new. Never invent facts not present in the context. ' ||
        'CONTEXT: ' || LEFT(TO_JSON(:P_ENRICHMENT), 60000);

    V_RAW := SNOWFLAKE.CORTEX.COMPLETE(:V_MODEL, :V_PROMPT);

    -- Strip accidental markdown fences, then parse
    V_VERDICT := TRY_PARSE_JSON(REGEXP_REPLACE(:V_RAW, '^\\s*```(json)?|```\\s*$', ''));

    IF (V_VERDICT IS NULL) THEN
        V_VERDICT := OBJECT_CONSTRUCT(
            'severity', 'HIGH',
            'probable_cause', 'LLM verdict unavailable - raw error attached',
            'evidence', ARRAY_CONSTRUCT('Cortex response could not be parsed'),
            'recommended_action', 'Investigate manually using the enrichment context',
            'can_wait_until_business_hours', FALSE,
            'confidence', 0.0,
            'is_known_error', FALSE,
            'headline', 'Triage bot could not classify - manual review needed',
            'llm_raw', LEFT(:V_RAW, 2000)
        );
    END IF;

    RETURN V_VERDICT;
EXCEPTION
    WHEN OTHER THEN
        RETURN OBJECT_CONSTRUCT(
            'severity', 'HIGH',
            'probable_cause', 'Cortex call failed: ' || SQLERRM,
            'evidence', ARRAY_CONSTRUCT('LLM stage error - alert forwarded raw'),
            'recommended_action', 'Investigate manually using the enrichment context',
            'can_wait_until_business_hours', FALSE,
            'confidence', 0.0,
            'is_known_error', FALSE,
            'headline', 'Pipeline failure (triage unavailable)'
        );
END;
$$;

--------------------------------------------------------------------------------
-- SP_NOTIFY_TEAMS: sends the Adaptive Card if TEAMS_ENABLED=TRUE.
-- Failure here NEVER fails the run - it is recorded on the audit row and the
-- dashboard remains the source of truth.
--------------------------------------------------------------------------------
CREATE OR ALTER PROCEDURE TRIAGE.SP_NOTIFY_TEAMS(P_TRIAGE_ID NUMBER)
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
    V_ENABLED     STRING DEFAULT COALESCE(TRIAGE.F_CONFIG('TEAMS_ENABLED'), 'FALSE');
    V_INTEGRATION STRING DEFAULT COALESCE(TRIAGE.F_CONFIG('TEAMS_INTEGRATION_NAME'), 'TEAMS_BAU_ALERTS');
    V_CARD        STRING;
BEGIN
    IF (UPPER(:V_ENABLED) <> 'TRUE') THEN
        RETURN 'SKIPPED (TEAMS_ENABLED=FALSE)';
    END IF;

    SELECT TO_JSON(OBJECT_CONSTRUCT(
        '$schema', 'http://adaptivecards.io/schemas/adaptive-card.json',
        'type', 'AdaptiveCard',
        'version', '1.4',
        'body', ARRAY_CONSTRUCT(
            OBJECT_CONSTRUCT('type','TextBlock','size','Large','weight','Bolder',
                'color', CASE a.SEVERITY WHEN 'CRITICAL' THEN 'Attention'
                                         WHEN 'HIGH' THEN 'Attention'
                                         WHEN 'MEDIUM' THEN 'Warning'
                                         ELSE 'Good' END,
                'text', '[' || a.SEVERITY || '] ' || a.VERDICT:headline::STRING),
            OBJECT_CONSTRUCT('type','FactSet','facts', ARRAY_CONSTRUCT(
                OBJECT_CONSTRUCT('title','Dataset','value', a.DATASET_NAME),
                OBJECT_CONSTRUCT('title','COBID','value', a.RAVEN_COBID),
                OBJECT_CONSTRUCT('title','Occurrences','value', a.OCCURRENCE_COUNT::STRING),
                OBJECT_CONSTRUCT('title','Can wait until morning','value',
                                 IFF(a.CAN_WAIT, 'Yes', 'NO - act now')),
                OBJECT_CONSTRUCT('title','Confidence','value', a.CONFIDENCE::STRING))),
            OBJECT_CONSTRUCT('type','TextBlock','wrap', TRUE,
                'text', '**Probable cause:** ' || a.VERDICT:probable_cause::STRING),
            OBJECT_CONSTRUCT('type','TextBlock','wrap', TRUE,
                'text', '**Recommended action:** ' || a.VERDICT:recommended_action::STRING)
        )
    ))
    INTO :V_CARD
    FROM TRIAGE.TRIAGE_AUDIT a
    WHERE a.TRIAGE_ID = :P_TRIAGE_ID;

    CALL SYSTEM$SEND_SNOWFLAKE_NOTIFICATION(
        SNOWFLAKE.NOTIFICATION.APPLICATION_JSON(:V_CARD),
        SNOWFLAKE.NOTIFICATION.INTEGRATION(:V_INTEGRATION)
    );

    UPDATE TRIAGE.TRIAGE_AUDIT SET NOTIFIED_TEAMS = TRUE WHERE TRIAGE_ID = :P_TRIAGE_ID;
    RETURN 'SENT';
EXCEPTION
    WHEN OTHER THEN
        UPDATE TRIAGE.TRIAGE_AUDIT
        SET NOTIFY_ERROR = LEFT(SQLERRM, 500)
        WHERE TRIAGE_ID = :P_TRIAGE_ID;
        RETURN 'FAILED: ' || SQLERRM;
END;
$$;

--------------------------------------------------------------------------------
-- SP_PROCESS_NEW_ERRORS: the orchestrator the task calls.
--   1. Drain stream -> ERROR_QUEUE (atomic; offset advances only on commit)
--   2. Process PENDING queue rows: dedup -> enrich -> triage -> audit -> notify
--   3. Log run outcome to RUN_LOG (heartbeat)
--------------------------------------------------------------------------------
CREATE OR ALTER PROCEDURE TRIAGE.SP_PROCESS_NEW_ERRORS()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
    V_RUN_ID       NUMBER;
    V_ENQUEUED     NUMBER DEFAULT 0;
    V_PROCESSED    NUMBER DEFAULT 0;
    V_SUPPRESSED   NUMBER DEFAULT 0;
    V_MAX_LLM      NUMBER DEFAULT COALESCE(TRY_TO_NUMBER(TRIAGE.F_CONFIG('MAX_LLM_ERRORS_PER_RUN')), 20);
    V_SUPPRESS_MIN NUMBER DEFAULT COALESCE(TRY_TO_NUMBER(TRIAGE.F_CONFIG('SUPPRESS_WINDOW_MINUTES')), 60);
    V_ENRICH       VARIANT;
    V_VERDICT      VARIANT;
    V_FPRINT       STRING;
    V_EXISTING_ID  NUMBER;
    V_TRIAGE_ID    NUMBER;
    C_QUEUE CURSOR FOR
        SELECT q.QUEUE_ID, q.SOURCE_ID, q.RAVEN_COBID, q.DATASET_NAME,
               l.ERROR_MESSAGE, l.BATCH_ACTION_NAME
        FROM TRIAGE.ERROR_QUEUE q
        LEFT JOIN TRIAGE.V_LOG_WITH_BATCH_ACTION l ON l.ID = q.SOURCE_ID
        WHERE q.QUEUE_STATUS = 'PENDING'
        ORDER BY q.QUEUE_ID;
BEGIN
    INSERT INTO TRIAGE.RUN_LOG (RUN_STATUS) VALUES ('RUNNING');
    SELECT MAX(RUN_ID) INTO :V_RUN_ID FROM TRIAGE.RUN_LOG;

    -- 1. Drain the stream into the persistent queue (FAILED rows only)
    INSERT INTO TRIAGE.ERROR_QUEUE
        (SOURCE_ID, RAVEN_COBID, DATASET_NAME, PROCESS_STATUS,
         PROCESS_PARAMETERS, PROCESS_RESULT, START_TIMESTAMP, END_TIMESTAMP)
    SELECT ID, RAVEN_COBID, DATASET_NAME, PROCESS_STATUS,
           PROCESS_PARAMETERS, PROCESS_RESULT, START_TIMESTAMP, END_TIMESTAMP
    FROM TRIAGE.STR_LOG_STAGE_ME_STATUS
    WHERE UPPER(PROCESS_STATUS) = 'FAILED';

    V_ENQUEUED := SQLROWCOUNT;

    -- 2. Process the queue (includes retries of rows that failed last run)
    FOR rec IN C_QUEUE DO
        BEGIN
            V_FPRINT := TRIAGE.F_FINGERPRINT(rec.DATASET_NAME, rec.ERROR_MESSAGE);

            -- Dedup: open case with same fingerprint inside the suppress window?
            SELECT MAX(TRIAGE_ID) INTO :V_EXISTING_ID
            FROM TRIAGE.TRIAGE_AUDIT
            WHERE FINGERPRINT = :V_FPRINT
              AND STATUS IN ('NEW', 'ACKNOWLEDGED')
              AND LAST_SEEN_AT >= DATEADD('minute', -:V_SUPPRESS_MIN, CURRENT_TIMESTAMP());

            IF (V_EXISTING_ID IS NOT NULL) THEN
                UPDATE TRIAGE.TRIAGE_AUDIT
                SET OCCURRENCE_COUNT = OCCURRENCE_COUNT + 1,
                    LAST_SEEN_AT     = CURRENT_TIMESTAMP()
                WHERE TRIAGE_ID = :V_EXISTING_ID;
                V_SUPPRESSED := V_SUPPRESSED + 1;
            ELSEIF (V_PROCESSED >= V_MAX_LLM) THEN
                -- Storm guard: audit without LLM, dashboard still shows it
                INSERT INTO TRIAGE.TRIAGE_AUDIT
                    (SOURCE_ID, RAVEN_COBID, DATASET_NAME, BATCH_ACTION_NAME,
                     ERROR_MESSAGE, FINGERPRINT, SEVERITY, CAN_WAIT, VERDICT)
                SELECT rec.SOURCE_ID, rec.RAVEN_COBID, rec.DATASET_NAME,
                       rec.BATCH_ACTION_NAME, rec.ERROR_MESSAGE, :V_FPRINT,
                       'HIGH', FALSE,
                       OBJECT_CONSTRUCT('headline', 'Error storm - LLM triage skipped this run',
                                        'probable_cause', 'Volume above MAX_LLM_ERRORS_PER_RUN');
                V_PROCESSED := V_PROCESSED + 1;
            ELSE
                CALL TRIAGE.SP_ENRICH_ERROR(rec.QUEUE_ID) INTO :V_ENRICH;
                CALL TRIAGE.SP_TRIAGE_ERROR(:V_ENRICH)    INTO :V_VERDICT;

                INSERT INTO TRIAGE.TRIAGE_AUDIT
                    (SOURCE_ID, RAVEN_COBID, DATASET_NAME, BATCH_ACTION_NAME,
                     ERROR_MESSAGE, FINGERPRINT, ENRICHMENT, VERDICT,
                     SEVERITY, CONFIDENCE, CAN_WAIT, KNOWN_ERROR_ID)
                SELECT rec.SOURCE_ID, rec.RAVEN_COBID, rec.DATASET_NAME,
                       rec.BATCH_ACTION_NAME, rec.ERROR_MESSAGE, :V_FPRINT,
                       :V_ENRICH, :V_VERDICT,
                       COALESCE(:V_VERDICT:severity::STRING, 'HIGH'),
                       TRY_TO_NUMBER(:V_VERDICT:confidence::STRING, 3, 2),
                       COALESCE(:V_VERDICT:can_wait_until_business_hours::BOOLEAN, FALSE),
                       :V_ENRICH:known_error:known_error_id::NUMBER;

                SELECT MAX(TRIAGE_ID) INTO :V_TRIAGE_ID FROM TRIAGE.TRIAGE_AUDIT;
                CALL TRIAGE.SP_NOTIFY_TEAMS(:V_TRIAGE_ID);
                V_PROCESSED := V_PROCESSED + 1;
            END IF;

            UPDATE TRIAGE.ERROR_QUEUE
            SET QUEUE_STATUS = 'DONE', PROCESSED_AT = CURRENT_TIMESTAMP()
            WHERE QUEUE_ID = rec.QUEUE_ID;
        EXCEPTION
            WHEN OTHER THEN
                -- One bad row must not kill the run
                UPDATE TRIAGE.ERROR_QUEUE
                SET QUEUE_STATUS = 'ERROR',
                    QUEUE_ERROR  = LEFT(SQLERRM, 500),
                    PROCESSED_AT = CURRENT_TIMESTAMP()
                WHERE QUEUE_ID = rec.QUEUE_ID;
        END;
    END FOR;

    UPDATE TRIAGE.RUN_LOG
    SET RUN_END = CURRENT_TIMESTAMP(), RUN_STATUS = 'SUCCESS',
        ERRORS_ENQUEUED = :V_ENQUEUED, ERRORS_PROCESSED = :V_PROCESSED,
        ERRORS_SUPPRESSED = :V_SUPPRESSED
    WHERE RUN_ID = :V_RUN_ID;

    RETURN 'OK enqueued=' || :V_ENQUEUED || ' processed=' || :V_PROCESSED ||
           ' suppressed=' || :V_SUPPRESSED;
EXCEPTION
    WHEN OTHER THEN
        UPDATE TRIAGE.RUN_LOG
        SET RUN_END = CURRENT_TIMESTAMP(), RUN_STATUS = 'FAILED',
            DETAILS = LEFT(SQLERRM, 1000)
        WHERE RUN_ID = :V_RUN_ID;
        RAISE;  -- surface to TASK_HISTORY too
END;
$$;
