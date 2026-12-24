import test from "node:test";
import assert from "node:assert/strict";
import {
  boundedInteger,
  buildRunConfig,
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
