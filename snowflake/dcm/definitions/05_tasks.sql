--------------------------------------------------------------------------------
-- 05_tasks.sql
-- Serverless tasks: main triage loop + dead-man switch.
-- Both created SUSPENDED; resume explicitly after validating in the target env:
--   ALTER TASK TRIAGE.TASK_BAU_TRIAGE RESUME;
--   ALTER TASK TRIAGE.TASK_BAU_HEARTBEAT RESUME;
--------------------------------------------------------------------------------

CREATE OR ALTER TASK TRIAGE.TASK_BAU_TRIAGE
  SCHEDULE = '5 MINUTE'
  USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'
  SUSPEND_TASK_AFTER_NUM_FAILURES = 0     -- never auto-suspend: a monitor that stops is worse than one that errors
  COMMENT = 'BAU triage: drain stream, enrich, Cortex verdict, audit, notify'
  WHEN SYSTEM$STREAM_HAS_DATA('TRIAGE.STR_LOG_STAGE_ME_STATUS')
AS
  CALL TRIAGE.SP_PROCESS_NEW_ERRORS();

--------------------------------------------------------------------------------
-- Dead-man switch: independent of the main task. If the main task has not
-- logged a SUCCESS inside the stale window AND there is stream data waiting,
-- something is wrong with the monitor itself.
--------------------------------------------------------------------------------
CREATE OR ALTER TASK TRIAGE.TASK_BAU_HEARTBEAT
  SCHEDULE = '30 MINUTE'
  USER_TASK_MANAGED_INITIAL_WAREHOUSE_SIZE = 'XSMALL'
  COMMENT = 'Dead-man switch for the triage pipeline'
AS
DECLARE
    V_STALE_MIN NUMBER DEFAULT COALESCE(TRY_TO_NUMBER(TRIAGE.F_CONFIG('HEARTBEAT_STALE_MINUTES')), 30);
    V_LAST_OK   TIMESTAMP_NTZ;
    V_PENDING   NUMBER;
BEGIN
    SELECT MAX(RUN_END) INTO :V_LAST_OK
    FROM TRIAGE.RUN_LOG WHERE RUN_STATUS = 'SUCCESS';

    SELECT COUNT(*) INTO :V_PENDING
    FROM TRIAGE.ERROR_QUEUE WHERE QUEUE_STATUS IN ('PENDING', 'ERROR');

    IF (:V_LAST_OK IS NULL
        OR :V_LAST_OK < DATEADD('minute', -:V_STALE_MIN, CURRENT_TIMESTAMP())
        OR :V_PENDING > 0) THEN

        -- Surface on the dashboard regardless of Teams availability
        INSERT INTO TRIAGE.TRIAGE_AUDIT
            (DATASET_NAME, ERROR_MESSAGE, FINGERPRINT, SEVERITY, CAN_WAIT, VERDICT)
        SELECT '_TRIAGE_PIPELINE_', 
               'Triage heartbeat: last success=' || COALESCE(:V_LAST_OK::STRING, 'never') ||
               ', queue pending/error=' || :V_PENDING,
               'HEARTBEAT', 'CRITICAL', FALSE,
               OBJECT_CONSTRUCT('headline', 'Triage pipeline itself is unhealthy',
                                'recommended_action', 'Check TASK_HISTORY for TASK_BAU_TRIAGE and TRIAGE.RUN_LOG')
        WHERE NOT EXISTS (   -- avoid stacking duplicate heartbeat cases
            SELECT 1 FROM TRIAGE.TRIAGE_AUDIT
            WHERE FINGERPRINT = 'HEARTBEAT' AND STATUS IN ('NEW','ACKNOWLEDGED')
        );

        -- And try Teams if enabled (best effort)
        LET V_HB_ID NUMBER := (SELECT MAX(TRIAGE_ID) FROM TRIAGE.TRIAGE_AUDIT
                               WHERE FINGERPRINT = 'HEARTBEAT');
        IF (V_HB_ID IS NOT NULL) THEN
            CALL TRIAGE.SP_NOTIFY_TEAMS(:V_HB_ID);
        END IF;
    END IF;
END;
