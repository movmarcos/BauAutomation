--------------------------------------------------------------------------------
-- 03_stream_integration.sql
-- Stream on the load-history table + (optional, gated) Teams webhook integration
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Stream: append-only, we only care about new rows.
-- IMPORTANT: deliberately IF NOT EXISTS, never OR REPLACE.
-- Recreating a stream resets its offset and would silently drop unprocessed
-- errors. If you ever need to rebuild it, drain ERROR_QUEUE first.
--------------------------------------------------------------------------------
CREATE STREAM IF NOT EXISTS TRIAGE.STR_LOG_STAGE_ME_STATUS
  ON TABLE RAVEN.LOG_STAGE_ME_STATUS
  APPEND_ONLY = TRUE
  COMMENT = 'Feeds the BAU triage queue. DO NOT recreate casually - offset reset loses errors.';

--------------------------------------------------------------------------------
-- Teams notification integration.
-- Kept commented until the webhook URL is approved by the company.
-- The pipeline runs fine without it (TEAMS_ENABLED=FALSE in TRIAGE_CONFIG);
-- the Streamlit dashboard is the interim notification surface.
--------------------------------------------------------------------------------
/*
CREATE OR REPLACE NOTIFICATION INTEGRATION TEAMS_BAU_ALERTS
  TYPE = WEBHOOK
  ENABLED = TRUE
  WEBHOOK_URL = '<POWER-AUTOMATE-WORKFLOW-URL>'   -- from Teams > channel > Workflows
  WEBHOOK_BODY_TEMPLATE = '{
      "type": "message",
      "attachments": [{
          "contentType": "application/vnd.microsoft.card.adaptive",
          "content": SNOWFLAKE_WEBHOOK_MESSAGE
      }]
  }'
  WEBHOOK_HEADERS = ('Content-Type' = 'application/json');

-- Then flip the switch:
-- UPDATE TRIAGE.TRIAGE_CONFIG SET CONFIG_VALUE='TRUE' WHERE CONFIG_KEY='TEAMS_ENABLED';
*/
