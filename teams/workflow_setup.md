# Teams webhook setup (do this once approval lands)

1. In the target Teams channel: **⋯ → Workflows → "Post to a channel when a webhook request is received"**.
2. Authorise, pick team + channel, copy the HTTPS URL.
3. Uncomment the integration in `snowflake/dcm/definitions/03_stream_integration.sql`,
   paste the URL, deploy.
4. Flip the switch:
   ```sql
   UPDATE TRIAGE.TRIAGE_CONFIG SET CONFIG_VALUE='TRUE' WHERE CONFIG_KEY='TEAMS_ENABLED';
   ```
   Nothing else changes - notifications start on the next task run.

If Power Automate is blocked by tenant DLP policy, the fallback is an Azure
Logic App (Consumption): HTTP trigger → Teams "Post card in a chat or channel"
action. Same URL contract, but needs a resource group + subscription from the
platform team.

## Card payload
`adaptive_card_template.json` shows the shape SP_NOTIFY_TEAMS produces, for
testing the workflow with a manual POST before wiring Snowflake in.
