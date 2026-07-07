--------------------------------------------------------------------------------
-- 02_source_views.sql
-- Views over the source tables:
--   RAVEN.LOG_STAGE_ME_STATUS   (full load history, SUCCESS / FAILED / Skipped)
--   BATCH.BATCH_ACTION_DAILY    (latest status per mapped file)
--
-- !! ADJUST BEFORE FIRST DEPLOY !!
--   1. The VARIANT paths for SOURCE_SYSTEM_CODE / FILE_NAME / FILE_PATH below
--      are assumptions - point them at the real keys in PROCESS_PARAMETERS.
--   2. The 'Status.txt' branch of the BATCH_ACTION_NAME mapping arrived
--      garbled - reconstruct the exact REPLACE chain from your existing code.
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Parsed view of the log table with the derived BATCH_ACTION_NAME
--------------------------------------------------------------------------------
CREATE OR ALTER VIEW TRIAGE.V_LOG_STAGE_ENRICHED AS
SELECT
    s.ID,
    s.RAVEN_COBID,
    s.DATASET_NAME,
    s.PROCESS_PARAMETERS,
    s.PROCESS_RESULT,
    s.PROCESS_STATUS,
    s.START_TIMESTAMP,
    s.END_TIMESTAMP,
    s.BLOB_FILE,
    -- TODO: point these at the real VARIANT keys in your environment
    s.PROCESS_PARAMETERS:source_system_code::STRING AS SOURCE_SYSTEM_CODE,
    s.PROCESS_PARAMETERS:file_name::STRING          AS FILE_NAME,
    s.PROCESS_PARAMETERS:file_path::STRING          AS FILE_PATH,
    -- Best-effort extraction of the error text from PROCESS_RESULT
    COALESCE(
        s.PROCESS_RESULT:error::STRING,
        s.PROCESS_RESULT:Error::STRING,
        s.PROCESS_RESULT:message::STRING,
        s.PROCESS_RESULT:Message::STRING,
        s.PROCESS_RESULT::STRING
    ) AS ERROR_MESSAGE,
    DATEDIFF('second', s.START_TIMESTAMP, s.END_TIMESTAMP) AS DURATION_SEC,
    CASE
        -- TODO: this branch was garbled in the spec - restore the exact
        -- REPLACE(...) chain over FILE_PATH from your current implementation
        WHEN s.PROCESS_PARAMETERS:file_name::STRING = 'Status.txt'
            THEN UPPER(s.PROCESS_PARAMETERS:source_system_code::STRING) || '-' ||
                 REPLACE(REPLACE(s.PROCESS_PARAMETERS:file_path::STRING, '/', '-'), '.', '-')
        WHEN s.PROCESS_PARAMETERS:source_system_code::STRING IN ('EDM', 'OrgManager', 'IDM')
            THEN s.PROCESS_PARAMETERS:source_system_code::STRING || '_' ||
                 s.PROCESS_PARAMETERS:file_name::STRING
        ELSE s.DATASET_NAME || '.csv'
    END COLLATE 'en-ci' AS BATCH_ACTION_NAME
FROM RAVEN.LOG_STAGE_ME_STATUS s;

--------------------------------------------------------------------------------
-- Join to the daily batch action table (latest status per mapped file).
-- Timestamps match exactly per the source design (start=start, end=end).
--------------------------------------------------------------------------------
CREATE OR ALTER VIEW TRIAGE.V_LOG_WITH_BATCH_ACTION AS
SELECT
    l.*,
    b.BATCH_ACTION_DAILY_KEY,
    (b.BATCH_ACTION_DAILY_KEY IS NOT NULL) AS IS_MAPPED_FILE
FROM TRIAGE.V_LOG_STAGE_ENRICHED l
LEFT JOIN BATCH.BATCH_ACTION_DAILY b
       ON  b.COBID             = l.RAVEN_COBID
       AND b.BATCH_ACTION_NAME = l.BATCH_ACTION_NAME
       AND b.START_TIME        = l.START_TIMESTAMP
       AND b.END_TIME          = l.END_TIMESTAMP;

--------------------------------------------------------------------------------
-- Convenience view: current health per dataset (drives the red/green board)
--------------------------------------------------------------------------------
CREATE OR ALTER VIEW TRIAGE.V_DATASET_CURRENT_STATUS AS
SELECT
    DATASET_NAME,
    RAVEN_COBID,
    BATCH_ACTION_NAME,
    PROCESS_STATUS,
    ERROR_MESSAGE,
    START_TIMESTAMP,
    END_TIMESTAMP,
    DURATION_SEC
FROM TRIAGE.V_LOG_STAGE_ENRICHED
QUALIFY ROW_NUMBER() OVER (
    PARTITION BY DATASET_NAME
    ORDER BY START_TIMESTAMP DESC
) = 1;
