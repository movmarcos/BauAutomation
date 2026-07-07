--------------------------------------------------------------------------------
-- 01_schema.sql
-- BAU Automated Triage - core schema and tables
-- All objects are CREATE OR ALTER so the file is DCM/idempotent-friendly.
--------------------------------------------------------------------------------

CREATE OR ALTER SCHEMA TRIAGE
  COMMENT = 'Automated BAU error triage: queue, audit, knowledge base, config';

--------------------------------------------------------------------------------
-- Configuration (single source of truth for switches - no redeploy needed)
--------------------------------------------------------------------------------
CREATE OR ALTER TABLE TRIAGE.TRIAGE_CONFIG (
    CONFIG_KEY    STRING       NOT NULL,
    CONFIG_VALUE  STRING,
    DESCRIPTION   STRING,
    UPDATED_AT    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT PK_TRIAGE_CONFIG PRIMARY KEY (CONFIG_KEY)
);

-- Seed defaults (MERGE so re-running never overwrites manual changes)
MERGE INTO TRIAGE.TRIAGE_CONFIG t
USING (
    SELECT * FROM VALUES
      ('TEAMS_ENABLED',            'FALSE',              'Set TRUE once the Teams webhook integration is approved'),
      ('TEAMS_INTEGRATION_NAME',   'TEAMS_BAU_ALERTS',   'Name of the Snowflake notification integration'),
      ('CORTEX_MODEL',             'claude-sonnet-4-5',  'Cortex COMPLETE model. Fallbacks if unavailable in region: mistral-large2, llama3.1-70b'),
      ('MAX_LLM_ERRORS_PER_RUN',   '20',                 'Above this, send a storm summary instead of per-error LLM triage'),
      ('SUPPRESS_WINDOW_MINUTES',  '60',                 'Repeats of the same fingerprint within this window increment the counter instead of creating a new case'),
      ('HEARTBEAT_STALE_MINUTES',  '30',                 'Dead-man switch: alert if no successful run within this window'),
      ('RECENT_HISTORY_LOADS',     '10',                 'How many previous loads of the dataset to include as enrichment'),
      ('BUSINESS_TZ',              'Europe/London',      'Support team timezone, used for the wait-until-morning recommendation')
    AS v (CONFIG_KEY, CONFIG_VALUE, DESCRIPTION)
) s
ON t.CONFIG_KEY = s.CONFIG_KEY
WHEN NOT MATCHED THEN INSERT (CONFIG_KEY, CONFIG_VALUE, DESCRIPTION)
VALUES (s.CONFIG_KEY, s.CONFIG_VALUE, s.DESCRIPTION);

--------------------------------------------------------------------------------
-- Error queue: stream rows land here first (persistent, so a failed run can
-- never lose an error - the stream offset only advances after this insert).
--------------------------------------------------------------------------------
CREATE OR ALTER TABLE TRIAGE.ERROR_QUEUE (
    QUEUE_ID          NUMBER IDENTITY,
    SOURCE_ID         NUMBER,          -- RAVEN.LOG_STAGE_ME_STATUS.ID
    RAVEN_COBID       STRING,
    DATASET_NAME      STRING,
    PROCESS_STATUS    STRING,
    PROCESS_PARAMETERS VARIANT,
    PROCESS_RESULT    VARIANT,
    START_TIMESTAMP   TIMESTAMP_NTZ,
    END_TIMESTAMP     TIMESTAMP_NTZ,
    QUEUE_STATUS      STRING DEFAULT 'PENDING',   -- PENDING / DONE / ERROR
    QUEUE_ERROR       STRING,
    ENQUEUED_AT       TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    PROCESSED_AT      TIMESTAMP_NTZ
);

--------------------------------------------------------------------------------
-- Triage audit: one row per case. This is what Streamlit and Teams read from.
--------------------------------------------------------------------------------
CREATE OR ALTER TABLE TRIAGE.TRIAGE_AUDIT (
    TRIAGE_ID          NUMBER IDENTITY,
    SOURCE_ID          NUMBER,
    RAVEN_COBID        STRING,
    DATASET_NAME       STRING,
    BATCH_ACTION_NAME  STRING,
    ERROR_MESSAGE      STRING,
    FINGERPRINT        STRING,
    OCCURRENCE_COUNT   NUMBER DEFAULT 1,
    FIRST_SEEN_AT      TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    LAST_SEEN_AT       TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    ENRICHMENT         VARIANT,        -- full context gathered before the LLM
    VERDICT            VARIANT,        -- structured JSON from Cortex
    SEVERITY           STRING,         -- CRITICAL / HIGH / MEDIUM / LOW (from verdict)
    CONFIDENCE         NUMBER(3,2),    -- 0.00 - 1.00 (from verdict)
    KNOWN_ERROR_ID     NUMBER,         -- matched known error, if any
    CAN_WAIT           BOOLEAN,        -- TRUE = safe to leave until London morning
    STATUS             STRING DEFAULT 'NEW',  -- NEW / ACKNOWLEDGED / RESOLVED / SUPPRESSED
    NOTIFIED_TEAMS     BOOLEAN DEFAULT FALSE,
    NOTIFY_ERROR       STRING,
    ACKNOWLEDGED_BY    STRING,
    ACKNOWLEDGED_AT    TIMESTAMP_NTZ,
    RESOLVED_BY        STRING,
    RESOLVED_AT        TIMESTAMP_NTZ,
    RESOLUTION_NOTES   STRING
);

--------------------------------------------------------------------------------
-- Knowledge base: known errors + runbooks. The seniors curate these; the bot
-- gets smarter every time a novel incident is written back here.
--------------------------------------------------------------------------------
CREATE OR ALTER TABLE TRIAGE.KNOWN_ERRORS (
    KNOWN_ERROR_ID   NUMBER IDENTITY,
    ERROR_PATTERN    STRING,      -- ILIKE pattern matched against the error message, e.g. '%timeout%'
    DATASET_PATTERN  STRING DEFAULT '%',  -- ILIKE pattern against dataset name
    CAUSE            STRING,
    RESOLUTION       STRING,
    RUNBOOK_ID       NUMBER,
    DEFAULT_SEVERITY STRING DEFAULT 'MEDIUM',
    CAN_WAIT_DEFAULT BOOLEAN DEFAULT TRUE,
    ACTIVE           BOOLEAN DEFAULT TRUE,
    CREATED_BY       STRING DEFAULT CURRENT_USER(),
    CREATED_AT       TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR ALTER TABLE TRIAGE.RUNBOOKS (
    RUNBOOK_ID   NUMBER IDENTITY,
    TITLE        STRING,
    CONTENT      STRING,        -- markdown; kept as text so Cortex can consume it directly
    TAGS         STRING,        -- comma-separated, e.g. 'raven,reload,edm'
    UPDATED_BY   STRING DEFAULT CURRENT_USER(),
    UPDATED_AT   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR ALTER TABLE TRIAGE.PIPELINE_OWNERS (
    OWNER_ID         NUMBER IDENTITY,
    DATASET_PATTERN  STRING,     -- ILIKE pattern, e.g. 'EDM%'
    SOURCE_SYSTEM    STRING,
    OWNER_NAME       STRING,
    OWNER_CONTACT    STRING,     -- email / Teams handle
    REGION           STRING,
    CRITICALITY      STRING DEFAULT 'MEDIUM',  -- feeds severity weighting
    SLA_NOTE         STRING
);

--------------------------------------------------------------------------------
-- Run log: every execution of the triage task writes here.
-- Also serves as the heartbeat for the dead-man switch.
--------------------------------------------------------------------------------
CREATE OR ALTER TABLE TRIAGE.RUN_LOG (
    RUN_ID            NUMBER IDENTITY,
    RUN_START         TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    RUN_END           TIMESTAMP_NTZ,
    RUN_STATUS        STRING,       -- RUNNING / SUCCESS / FAILED
    ERRORS_ENQUEUED   NUMBER DEFAULT 0,
    ERRORS_PROCESSED  NUMBER DEFAULT 0,
    ERRORS_SUPPRESSED NUMBER DEFAULT 0,
    DETAILS           STRING
);
