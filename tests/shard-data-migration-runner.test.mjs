import test from "node:test";
import assert from "node:assert/strict";
import {
  boundedInteger,
  buildRunConfig,
  buildStatusReport,
  digestToUuid,
  sha256Hex,
} from "../scripts/shard-data-migration-runner.mjs";

const runId = "e8a04dd7-d350-4f12-9371-73436f8e4a08";
const base = {
  MIGRATION_RUN_ID: runId,
  SUPABASE_SERVICE_ROLE_KEY: "test-only-placeholder-not-a-real-key",
};

test("SHA-256 matches the standard known vector", () => {
  assert.equal(
    sha256Hex("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  );
});

test("batch UUID is deterministic and uses UUID version 8", () => {
  const digest = sha256Hex("stable-batch");
  assert.equal(digestToUuid(digest), digestToUuid(digest));
  assert.match(
    digestToUuid(digest),
    /^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
  );
});

test("bounded integer validates configured limits", () => {
  assert.equal(boundedInteger(undefined, "batch", 250, 1, 500), 250);
  assert.throws(
    () => boundedInteger("0", "batch", 250, 1, 500),
    /batch_must_be_between_1_and_500/,
  );
  assert.throws(
    () => boundedInteger("501", "batch", 250, 1, 500),
    /batch_must_be_between_1_and_500/,
  );
});

test("status action is read-only and needs no copy confirmation", () => {
  const config = buildRunConfig({ ...base, MIGRATION_ACTION: "status" });
  assert.equal(config.action, "status");
  assert.equal(config.runId, runId);
});

test("process action requires explicit production copy confirmation", () => {
  assert.throws(
    () => buildRunConfig({
      ...base,
      MIGRATION_ACTION: "process",
      MIGRATION_CONFIRM_COPY: "false",
    }),
    /production_copy_requires_MIGRATION_CONFIRM_COPY_true/,
  );
});

test("catchup action requires explicit production copy confirmation", () => {
  assert.throws(
    () => buildRunConfig({
      ...base,
      MIGRATION_ACTION: "catchup",
      MIGRATION_CONFIRM_COPY: "false",
    }),
    /production_copy_requires_MIGRATION_CONFIRM_COPY_true/,
  );
});

test("confirmed process accepts bounded inputs", () => {
  const config = buildRunConfig({
    ...base,
    MIGRATION_ACTION: "process",
    MIGRATION_CONFIRM_COPY: "true",
    MIGRATION_BATCH_SIZE: "100",
    MIGRATION_MAX_CYCLES: "12",
  });
  assert.equal(config.batchSize, 100);
  assert.equal(config.maxCycles, 12);
});

test("rejects malformed run IDs and non-Supabase URLs", () => {
  assert.throws(
    () => buildRunConfig({ ...base, MIGRATION_RUN_ID: "bad-id" }),
    /MIGRATION_RUN_ID_must_be_a_valid_uuid/,
  );
  assert.throws(
    () => buildRunConfig({ ...base, SUPABASE_URL: "http://example.org" }),
    /SUPABASE_URL_must_be_an_https_supabase_project_url/,
  );
});


test("status snapshot reports validated delta counters when the snapshot marks them available", () => {
  const progress = [
    { table_name: "site_profiles", is_complete: true, rows_exported: 12, batches_completed: 1 },
    { table_name: "site_profiles", is_complete: false, rows_exported: 8, batches_completed: 1 },
    { table_name: "product_extractions", is_complete: false, rows_exported: 0, batches_completed: 0 },
  ];
  const targets = ["worker-8991", "worker-9991", "worker-7991", "worker-6991"].map(
    (shard_id, index) => ({
      shard_id,
      project_ref: shard_id,
      project_url: `https://${shard_id}.supabase.co`,
      bucket_index: index,
    }),
  );
  const report = buildStatusReport({
    run: {
      status: "copying",
      reconciliation_required: true,
      reconciliation_verified_at: null,
    },
    progress,
    targets,
    delta: {
      available: true,
      events_total: 30440,
      events_pending: 30440,
      events_unassigned: 0,
    },
  });

  assert.equal(report.workers_configured, 4);
  assert.equal(report.baseline.tasks_total, 3);
  assert.equal(report.baseline.tasks_completed, 1);
  assert.equal(report.baseline.task_completion_pct, 33.33);
  assert.equal(report.baseline.rows_exported, 20);
  assert.equal(report.baseline.batches_completed, 2);
  assert.deepEqual(report.delta, {
    counts_available: true,
    events_total: 30440,
    events_pending: 30440,
    events_processed: 0,
    events_unassigned: 0,
  });
  assert.equal(report.migration_completion_pct, 0);
  assert.equal(report.source_rows_deleted, 0);
});

test("status snapshot rejects malformed delta counters or target configuration", () => {
  const baseSnapshot = {
    run: { status: "copying" },
    progress: [],
    targets: ["a", "b", "c", "d"].map((shard_id) => ({
      shard_id,
      project_url: `https://${shard_id}.supabase.co`,
    })),
    delta: { available: true, events_total: 10, events_pending: 11, events_unassigned: 0 },
  };
  assert.throws(
    () => buildStatusReport(baseSnapshot),
    /migration_status_delta_counts_invalid/,
  );
  assert.throws(
    () => buildStatusReport({
      ...baseSnapshot,
      delta: { available: true, events_total: 10, events_pending: 10, events_unassigned: 0 },
      targets: baseSnapshot.targets.slice(0, 3),
    }),
    /exactly_four_enabled_worker_targets_required/,
  );
  assert.throws(
    () => buildStatusReport({
      ...baseSnapshot,
      delta: { available: true, events_total: 10, events_pending: 10, events_unassigned: 0 },
      targets: baseSnapshot.targets.map((target, index) =>
        index === 0 ? { ...target, project_url: "https://example.com" } : target
      ),
    }),
    /invalid_worker_project_url_a/,
  );
});


test("status snapshot marks omitted delta counts as unknown, not zero", () => {
  const report = buildStatusReport({
    run: {
      status: "copying",
      reconciliation_required: true,
      reconciliation_verified_at: null,
    },
    progress: [],
    targets: ["a", "b", "c", "d"].map((shard_id) => ({
      shard_id,
      project_url: `https://${shard_id}.supabase.co`,
    })),
    delta: {
      available: false,
      reason: "delta_counts_omitted_to_keep_status_read_bounded_under_database_load",
    },
  });

  assert.deepEqual(report.delta, {
    counts_available: false,
    events_total: null,
    events_pending: null,
    events_processed: null,
    events_unassigned: null,
    note: "delta_counts_omitted_to_keep_status_read_bounded_under_database_load",
  });
  assert.equal(report.migration_reconciliation_complete, false);
  assert.equal(report.migration_completion_pct, 0);
});
