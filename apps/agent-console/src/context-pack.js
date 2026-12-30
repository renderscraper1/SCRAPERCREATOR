export const COORDINATOR_PROJECT_REF = "dqbutacrhqqdlvcaheuh";
export const CONTEXT_CHUNK_BYTES = 40000;
export const MAX_CONTEXT_CHUNKS = 32;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SHA256_PATTERN = /^[0-9a-f]{64}$/;
const VALID_SOURCE_RELATIONS = new Set([
  "project_memory",
  "agent_continuity_events",
  "agent_continuity_checkpoints",
  "agent_continuity_tasks",
]);

export function utf8ByteLength(value) {
  return new TextEncoder().encode(value).byteLength;
}

export async function sha256Hex(value) {
  if (typeof value !== "string") throw new TypeError("SHA-256 input must be a string.");
  if (!globalThis.crypto?.subtle) throw new Error("Web Crypto SHA-256 is unavailable in this browser.");
  const bytes = new TextEncoder().encode(value);
  const digest = await globalThis.crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export function splitUtf8Text(value, maxBytes = CONTEXT_CHUNK_BYTES) {
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError("Context content must be a non-empty string.");
  }
  if (!Number.isInteger(maxBytes) || maxBytes < 4 || maxBytes > 60000) {
    throw new RangeError("Chunk size must be an integer between 4 and 60,000 UTF-8 bytes.");
  }

  const chunks = [];
  let current = "";
  let currentBytes = 0;

  for (const character of value) {
    const codePoint = character.codePointAt(0);
    const characterBytes = codePoint <= 0x7f ? 1 : codePoint <= 0x7ff ? 2 : codePoint <= 0xffff ? 3 : 4;
    if (current && currentBytes + characterBytes > maxBytes) {
      chunks.push(current);
      current = "";
      currentBytes = 0;
    }
    current += character;
    currentBytes += characterBytes;
  }

  if (current) chunks.push(current);
  if (chunks.some((chunk) => utf8ByteLength(chunk) > maxBytes)) {
    throw new Error("UTF-8 chunking produced a chunk above its byte limit.");
  }
  return chunks;
}

function requireValue(condition, message) {
  if (!condition) throw new Error(message);
}

function validateSources(sources, coordinatorRef) {
  requireValue(Array.isArray(sources) && sources.length >= 3 && sources.length <= 32,
    "The snapshot must contain between 3 and 32 canonical Coordinator sources.");

  for (const source of sources) {
    requireValue(
      source && source.provider === "supabase" &&
      source.project_ref === coordinatorRef &&
      source.schema === "private" &&
      VALID_SOURCE_RELATIONS.has(source.relation) &&
      typeof source.record_key === "string" &&
      source.record_key.trim().length > 0,
      "The snapshot contains a non-canonical Coordinator source reference.",
    );
    if (source.source_event_id !== undefined) {
      requireValue(UUID_PATTERN.test(source.source_event_id),
        "A Coordinator source_event_id is not a valid UUID.");
    }
    if (source.source_content_sha256 !== undefined) {
      requireValue(SHA256_PATTERN.test(source.source_content_sha256),
        "A Coordinator source SHA-256 is not valid.");
    }
  }

  const relations = new Set(sources.map((source) => source.relation));
  requireValue(
    relations.has("project_memory") &&
    relations.has("agent_continuity_events") &&
    relations.has("agent_continuity_checkpoints"),
    "The snapshot must cite project memory, methodology/events and a checkpoint.",
  );
}

async function readEvent(client, eventId) {
  const { data, error } = await client.rpc("agent_read_event", { p_event_id: eventId });
  if (error) throw error;
  requireValue(data?.event_id === eventId, "A required immutable context event could not be read.");
  return data;
}

function validateSnapshotEvent(event, options) {
  const details = event?.details ?? {};
  const checkpoint = String(options.checkpointNo);

  requireValue(
    event.event_type === "decision" &&
    event.task_id == null &&
    details.record_kind === "shared_context_snapshot" &&
    details.snapshot_id === event.event_id &&
    Number(details.snapshot_version) === 1 &&
    details.provenance_kind === "operator_attested" &&
    details.coordinator_project_ref === options.coordinatorRef &&
    String(details.source_checkpoint_no) === checkpoint &&
    event.source_refs?.coordinator_project_ref === options.coordinatorRef &&
    String(event.source_refs?.source_checkpoint_no) === checkpoint &&
    typeof details.content_utf8 === "string" &&
    details.content_utf8.length > 0 &&
    SHA256_PATTERN.test(details.content_sha256 ?? ""),
    "The immutable snapshot envelope or its Coordinator provenance is invalid.",
  );
  validateSources(details.sources, options.coordinatorRef);
  return details;
}

export async function readSharedContextSnapshot(client, options) {
  const eventId = options?.eventId;
  const expectedSha = options?.expectedSha;
  const coordinatorRef = options?.coordinatorRef ?? COORDINATOR_PROJECT_REF;
  const checkpointNo = Number(options?.checkpointNo);

  requireValue(UUID_PATTERN.test(eventId ?? ""), "The published snapshot event ID is invalid.");
  requireValue(SHA256_PATTERN.test(expectedSha ?? ""), "The published snapshot SHA-256 is invalid.");
  requireValue(coordinatorRef === COORDINATOR_PROJECT_REF, "The snapshot points to an unexpected Coordinator project.");
  requireValue(Number.isInteger(checkpointNo) && checkpointNo > 0, "The snapshot checkpoint number is invalid.");

  const event = await readEvent(client, eventId);
  const details = validateSnapshotEvent(event, { coordinatorRef, checkpointNo });
  const rootSha = await sha256Hex(details.content_utf8);

  requireValue(
    rootSha === expectedSha && details.content_sha256 === expectedSha,
    "The published snapshot failed its exact UTF-8 SHA-256 verification.",
  );

  let parsedContent;
  try {
    parsedContent = JSON.parse(details.content_utf8);
  } catch {
    throw new Error("The snapshot content is not valid JSON.");
  }
  requireValue(
    parsedContent && typeof parsedContent === "object" && !Array.isArray(parsedContent),
    "The snapshot content must be a JSON object.",
  );

  if (parsedContent.record_kind !== "shared_context_manifest") {
    return {
      event_id: eventId,
      content_sha256: rootSha,
      source_checkpoint_no: checkpointNo,
      coordinator_project_ref: coordinatorRef,
      provenance_kind: details.provenance_kind,
      sources: details.sources,
      snapshot_content_utf8: details.content_utf8,
      parsed_content: parsedContent,
      content_utf8: details.content_utf8,
      manifest: null,
      artifact: null,
    };
  }

  const manifest = parsedContent;
  const artifact = manifest.artifact ?? {};
  requireValue(
    Number(manifest.manifest_version) === 1 &&
    typeof artifact.id === "string" && artifact.id.trim() &&
    typeof artifact.version === "string" && artifact.version.trim() &&
    SHA256_PATTERN.test(artifact.content_sha256 ?? "") &&
    Number.isInteger(artifact.content_bytes) && artifact.content_bytes > 0 &&
    Number.isInteger(artifact.chunk_count) &&
    artifact.chunk_count > 0 && artifact.chunk_count <= MAX_CONTEXT_CHUNKS &&
    Array.isArray(manifest.chunks) &&
    manifest.chunks.length === artifact.chunk_count,
    "The context manifest is incomplete or has an unsupported version.",
  );

  const seenEventIds = new Set();
  const payloads = [];

  for (let index = 0; index < manifest.chunks.length; index += 1) {
    const reference = manifest.chunks[index] ?? {};
    requireValue(
      reference.chunk_index === index + 1 &&
      reference.chunk_count === artifact.chunk_count &&
      UUID_PATTERN.test(reference.event_id ?? "") &&
      SHA256_PATTERN.test(reference.snapshot_sha256 ?? "") &&
      SHA256_PATTERN.test(reference.payload_sha256 ?? "") &&
      Number.isInteger(reference.payload_bytes) && reference.payload_bytes > 0,
      "The context manifest contains an invalid or out-of-order chunk reference.",
    );
    requireValue(!seenEventIds.has(reference.event_id), "The context manifest repeats a chunk event.");
    seenEventIds.add(reference.event_id);

    const chunkEvent = await readEvent(client, reference.event_id);
    const chunkDetails = validateSnapshotEvent(chunkEvent, { coordinatorRef, checkpointNo });
    requireValue(
      chunkDetails.publisher_agent_key === details.publisher_agent_key &&
      chunkDetails.publisher_principal_id === details.publisher_principal_id &&
      chunkDetails.publisher_connection_id === details.publisher_connection_id &&
      JSON.stringify(chunkDetails.sources) === JSON.stringify(details.sources),
      "A context chunk was not published by the same authenticated coordinator with the same source set.",
    );
    requireValue(
      chunkDetails.content_sha256 === reference.snapshot_sha256 &&
      await sha256Hex(chunkDetails.content_utf8) === reference.snapshot_sha256,
      "A context chunk failed its immutable snapshot SHA-256 verification.",
    );

    let chunk;
    try {
      chunk = JSON.parse(chunkDetails.content_utf8);
    } catch {
      throw new Error("A context chunk does not contain valid JSON.");
    }

    requireValue(
      chunk?.record_kind === "shared_context_chunk" &&
      Number(chunk.chunk_schema_version) === 1 &&
      chunk.artifact_id === artifact.id &&
      chunk.artifact_version === artifact.version &&
      chunk.artifact_sha256 === artifact.content_sha256 &&
      chunk.artifact_bytes === artifact.content_bytes &&
      chunk.chunk_index === index + 1 &&
      chunk.chunk_count === artifact.chunk_count &&
      typeof chunk.payload_utf8 === "string" &&
      chunk.payload_utf8.length > 0 &&
      chunk.payload_sha256 === reference.payload_sha256 &&
      chunk.payload_bytes === reference.payload_bytes &&
      utf8ByteLength(chunk.payload_utf8) === reference.payload_bytes &&
      await sha256Hex(chunk.payload_utf8) === reference.payload_sha256,
      "A context chunk has invalid metadata, content length or payload digest.",
    );

    if (reference.snapshot_bytes !== undefined) {
      requireValue(
        reference.snapshot_bytes === utf8ByteLength(chunkDetails.content_utf8),
        "A context chunk's stored byte count does not match its manifest.",
      );
    }
    payloads.push(chunk.payload_utf8);
  }

  const reconstructed = payloads.join("");
  requireValue(
    utf8ByteLength(reconstructed) === artifact.content_bytes &&
    await sha256Hex(reconstructed) === artifact.content_sha256,
    "The reconstructed context does not match the artifact's global byte count and SHA-256.",
  );

  return {
    event_id: eventId,
    content_sha256: rootSha,
    source_checkpoint_no: checkpointNo,
    coordinator_project_ref: coordinatorRef,
    provenance_kind: details.provenance_kind,
    sources: details.sources,
    snapshot_content_utf8: details.content_utf8,
    parsed_content: manifest,
    content_utf8: reconstructed,
    manifest,
    artifact,
  };
}
