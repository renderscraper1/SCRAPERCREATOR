import { test, expect } from "@playwright/test";
import {
  COORDINATOR_PROJECT_REF,
  CONTEXT_CHUNK_BYTES,
  readSharedContextSnapshot,
  sha256Hex,
  splitUtf8Text,
  utf8ByteLength,
} from "../apps/agent-console/src/context-pack.js";
import { readFile } from "node:fs/promises";

const sources = [
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "project_memory",
    record_key: "scrapercreator",
  },
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "agent_continuity_events",
    record_key: "methodology-event",
    source_event_id: "11111111-1111-4111-8111-111111111111",
  },
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "agent_continuity_checkpoints",
    record_key: "208",
  },
];

const checkpointNo = 208;
const publisher = {
  publisher_agent_key: "rey",
  publisher_principal_id: "22222222-2222-4222-8222-222222222222",
  publisher_connection_id: "33333333-3333-4333-8333-333333333333",
};

function createFakeClient(events) {
  return {
    async rpc(name, args) {
      expect(name).toBe("agent_read_event");
      const event = events[args.p_event_id];
      return event
        ? { data: structuredClone(event), error: null }
        : { data: null, error: new Error("event not found") };
    },
  };
}

async function makeSnapshotEvent(eventId, contentUtf8, overrides = {}) {
  const contentSha = await sha256Hex(contentUtf8);
  return {
    event_id: eventId,
    task_id: null,
    event_type: "decision",
    source_refs: {
      coordinator_project_ref: COORDINATOR_PROJECT_REF,
      source_checkpoint_no: String(checkpointNo),
    },
    details: {
      record_kind: "shared_context_snapshot",
      snapshot_version: 1,
      snapshot_id: eventId,
      source_checkpoint_no: checkpointNo,
      coordinator_project_ref: COORDINATOR_PROJECT_REF,
      provenance_kind: "operator_attested",
      sources,
      content_utf8: contentUtf8,
      content_sha256: contentSha,
      ...publisher,
      ...overrides,
    },
  };
}

async function buildManifestFixture(document) {
  const chunks = splitUtf8Text(document, CONTEXT_CHUNK_BYTES);
  const events = {};
  const chunkReferences = [];

  for (let index = 0; index < chunks.length; index += 1) {
    const payload = {
      record_kind: "shared_context_chunk",
      chunk_schema_version: 1,
      artifact_id: "TEST-CONTEXT-DOC",
      artifact_version: "1.0.0",
      artifact_sha256: await sha256Hex(document),
      artifact_bytes: utf8ByteLength(document),
      chunk_index: index + 1,
      chunk_count: chunks.length,
      payload_sha256: await sha256Hex(chunks[index]),
      payload_bytes: utf8ByteLength(chunks[index]),
      payload_utf8: chunks[index],
    };
    const payloadUtf8 = JSON.stringify(payload);
    const eventId = "44444444-4444-4444-8444-" + String(index + 1).padStart(12, "0");
    const event = await makeSnapshotEvent(eventId, payloadUtf8);
    events[eventId] = event;
    chunkReferences.push({
      chunk_index: index + 1,
      chunk_count: chunks.length,
      event_id: eventId,
      snapshot_sha256: event.details.content_sha256,
      snapshot_bytes: utf8ByteLength(payloadUtf8),
      payload_sha256: payload.payload_sha256,
      payload_bytes: payload.payload_bytes,
    });
  }

  const manifest = {
    record_kind: "shared_context_manifest",
    manifest_version: 1,
    artifact: {
      id: "TEST-CONTEXT-DOC",
      version: "1.0.0",
      title: "Test document",
      mime_type: "text/markdown",
      content_sha256: await sha256Hex(document),
      content_bytes: utf8ByteLength(document),
      chunk_count: chunks.length,
    },
    chunks: chunkReferences,
  };
  const rootId = "55555555-5555-4555-8555-555555555555";
  const rootContent = JSON.stringify(manifest);
  events[rootId] = await makeSnapshotEvent(rootId, rootContent);

  return {
    client: createFakeClient(events),
    events,
    rootId,
    rootSha: events[rootId].details.content_sha256,
    manifest,
    chunks,
  };
}

test("UTF-8 chunking preserves exact text, code points and the byte ceiling", () => {
  const document = ("Tucumán – SCRAPERCREATOR 🧉\náéíóú 漢字\n").repeat(6500);
  const chunks = splitUtf8Text(document, 12000);

  expect(chunks.length).toBeGreaterThan(1);
  expect(chunks.join("")).toBe(document);
  expect(chunks.every((chunk) => utf8ByteLength(chunk) <= 12000)).toBe(true);
  expect(chunks.every((chunk) => !chunk.startsWith("\uDC00") && !chunk.endsWith("\uD800"))).toBe(true);
  expect(CONTEXT_CHUNK_BYTES).toBe(40000);
});

test("manifest readback reconstructs the original multi-part document and verifies global SHA-256", async () => {
  const document = ("# Draft.8\n\nIdentidad y recibos: áéí 🧉 漢字\n\n").repeat(3400);
  const fixture = await buildManifestFixture(document);

  const result = await readSharedContextSnapshot(fixture.client, {
    eventId: fixture.rootId,
    expectedSha: fixture.rootSha,
    coordinatorRef: COORDINATOR_PROJECT_REF,
    checkpointNo,
  });

  expect(result.manifest.record_kind).toBe("shared_context_manifest");
  expect(result.artifact.id).toBe("TEST-CONTEXT-DOC");
  expect(result.artifact.content_bytes).toBe(utf8ByteLength(document));
  expect(result.artifact.content_sha256).toBe(await sha256Hex(document));
  expect(result.content_utf8).toBe(document);
  expect(result.manifest.chunks.length).toBe(fixture.chunks.length);
});

test("manifest readback rejects a changed payload even when its event ID is still present", async () => {
  const document = ("Integrity check — no silent repair.\n").repeat(5000);
  const fixture = await buildManifestFixture(document);
  const firstRef = fixture.manifest.chunks[0];
  const firstEvent = fixture.events[firstRef.event_id];
  const payload = JSON.parse(firstEvent.details.content_utf8);
  payload.payload_utf8 += "tampered";
  firstEvent.details.content_utf8 = JSON.stringify(payload);
  firstEvent.details.content_sha256 = await sha256Hex(firstEvent.details.content_utf8);

  await expect(readSharedContextSnapshot(fixture.client, {
    eventId: fixture.rootId,
    expectedSha: fixture.rootSha,
    coordinatorRef: COORDINATOR_PROJECT_REF,
    checkpointNo,
  })).rejects.toThrow(/chunk|payload|reconstruct|SHA-256/i);
});

test("legacy one-event snapshots remain readable", async () => {
  const contentUtf8 = JSON.stringify({
    project_id: "SC-AI-ECOSYSTEM-001",
    purpose: "legacy-small-snapshot",
    methodology: { active: true },
  });
  const eventId = "66666666-6666-4666-8666-666666666666";
  const event = await makeSnapshotEvent(eventId, contentUtf8);
  const result = await readSharedContextSnapshot(createFakeClient({ [eventId]: event }), {
    eventId,
    expectedSha: event.details.content_sha256,
    coordinatorRef: COORDINATOR_PROJECT_REF,
    checkpointNo,
  });

  expect(result.manifest).toBeNull();
  expect(result.artifact).toBeNull();
  expect(result.content_utf8).toBe(contentUtf8);
});

test("the independent context publisher is coordinator-only and has no dispatch or review side effects", async () => {
  const page = await readFile(
    new URL("../apps/agent-console/src/CoordinatorContextPublisher.jsx", import.meta.url),
    "utf8",
  );
  const app = await readFile(
    new URL("../apps/agent-console/src/App.jsx", import.meta.url),
    "utf8",
  );

  expect(app).toContain('if (path === "/context") return <CoordinatorContextPublisherPage />;');
  expect(page).toContain('supabase.rpc("agent_whoami")');
  expect(page).toContain('identity?.principal?.role_key !== "coordinator"');
  expect(page).toContain('hasCapability(identity, "memory.snapshot.publish")');
  expect(page).toContain('supabase.rpc("agent_publish_shared_context_snapshot"');
  expect(page).not.toContain('supabase.rpc("agent_dispatch_tasks"');
  expect(page).not.toContain('supabase.rpc("agent_review_submitted_task"');
  expect(page).toContain("No se creó ni despachó ninguna tarea");
});

test("dispatcher and Free Bridge consume a root manifest reference without losing legacy snapshots", async () => {
  const dispatch = await readFile(
    new URL("../apps/agent-console/src/CoordinatorDispatch.jsx", import.meta.url),
    "utf8",
  );
  const bridge = await readFile(
    new URL("../apps/agent-console/src/FreeBridge.jsx", import.meta.url),
    "utf8",
  );

  expect(dispatch).toContain("published_snapshot_event_id");
  expect(dispatch).toContain("readSharedContextSnapshot(supabase, snapshotReference)");
  expect(dispatch).toContain("agent_publish_shared_context_snapshot");
  expect(dispatch).toContain("content_sha256");
  expect(bridge).toContain('import { readSharedContextSnapshot } from "./context-pack.js";');
  expect(bridge).toContain("readSharedContextSnapshot(supabase");
  expect(bridge).toContain("snapshot.artifact.content_sha256");
  expect(bridge).toContain("snapshot.content_utf8");
  expect(bridge).toContain("!prompt.includes(documentText)");
  expect(bridge).toContain("async function downloadVerifiedContext()");
  expect(bridge).toContain("new Blob([documentText]");
  expect(bridge).toContain("Descargar contrato verificado");
});
