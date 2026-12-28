-- Cover report batch owner foreign keys and remove a redundant event index.
-- Sandbox / PR branch only.

DROP INDEX IF EXISTS private.agent_report_batch_parts_event_idx;

CREATE INDEX IF NOT EXISTS agent_report_batches_connection_id_idx
  ON private.agent_report_batches(connection_id);

CREATE INDEX IF NOT EXISTS agent_report_batches_principal_id_idx
  ON private.agent_report_batches(principal_id);
