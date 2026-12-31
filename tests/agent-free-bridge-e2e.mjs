import assert from "node:assert/strict";
import { randomUUID, randomBytes, createHash } from "node:crypto";
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";

const { API_URL, DB_URL, PUBLISHABLE_KEY, SERVICE_ROLE_KEY, APP_URL } = process.env;
for (const [name, value] of Object.entries({ API_URL, DB_URL, PUBLISHABLE_KEY, SERVICE_ROLE_KEY, APP_URL })) {
  assert.ok(value, `${name} is required`);
}
const root = resolve(new URL("..", import.meta.url).pathname);
const { chromium } = createRequire(resolve(root, "package.json"))("@playwright/test");
const snapshotArtifactId = "SC-BRIDGE-RECEIPT-PROTOCOL-V1";
const snapshotArtifactVersion = "1.0.0-draft.8";
const snapshotDocumentPrefix = [
  "# SC-BRIDGE-RECEIPT-PROTOCOL-V1 — Draft.8 E2E",
  "",
  "SHARED_CONTEXT_E2E_SENTINEL",
  "",
  "Este fixture reproduce el contrato completo de 74.599 bytes en dos partes.",
  "",
].join("\n");
const snapshotDocument = snapshotDocumentPrefix
  + "DRAFT8-CONTENT-".repeat(Math.floor((74599 - Buffer.byteLength(snapshotDocumentPrefix)) / 15))
  + "x".repeat((74599 - Buffer.byteLength(snapshotDocumentPrefix)) % 15);
const snapshotArtifactBytes = Buffer.byteLength(snapshotDocument, "utf8");
assert.equal(snapshotArtifactBytes, 74599, "the E2E contract fixture must have the exact Draft.8 UTF-8 size");
const snapshotArtifactHash = createHash("sha256").update(snapshotDocument, "utf8").digest("hex");
const snapshotPayloads = [];
let currentSnapshotChunk = "";
let currentSnapshotChunkBytes = 0;
for (const character of snapshotDocument) {
  const characterBytes = Buffer.byteLength(character, "utf8");
  if (currentSnapshotChunk && currentSnapshotChunkBytes + characterBytes > 40000) {
    snapshotPayloads.push(currentSnapshotChunk);
    currentSnapshotChunk = "";
    currentSnapshotChunkBytes = 0;
  }
  currentSnapshotChunk += character;
  currentSnapshotChunkBytes += characterBytes;
}
if (currentSnapshotChunk) snapshotPayloads.push(currentSnapshotChunk);
assert.equal(snapshotPayloads.length, 2);
assert.deepEqual(snapshotPayloads.map((part) => Buffer.byteLength(part, "utf8")), [40000, 34599]);
const snapshotChunkEventIds = [
  "b7a30000-0000-4000-8000-000000000042",
  "b7a30000-0000-4000-8000-000000000043",
];
const snapshotChunks = snapshotPayloads.map((payloadUtf8, index) => ({
  record_kind: "shared_context_chunk",
  chunk_schema_version: 1,
  artifact_id: snapshotArtifactId,
  artifact_version: snapshotArtifactVersion,
  artifact_sha256: snapshotArtifactHash,
  artifact_bytes: snapshotArtifactBytes,
  chunk_index: index + 1,
  chunk_count: 2,
  payload_sha256: createHash("sha256").update(payloadUtf8, "utf8").digest("hex"),
  payload_bytes: Buffer.byteLength(payloadUtf8, "utf8"),
  payload_utf8: payloadUtf8,
}));
const snapshotChunkEventContents = snapshotChunks.map((chunk) => JSON.stringify(chunk));
const snapshotChunkEventHashes = snapshotChunkEventContents.map((chunk) =>
  createHash("sha256").update(chunk, "utf8").digest("hex")
);
const snapshotSources = [
  { provider: "supabase", project_ref: "dqbutacrhqqdlvcaheuh", schema: "private", relation: "project_memory", record_key: "scrapercreator" },
  { provider: "supabase", project_ref: "dqbutacrhqqdlvcaheuh", schema: "private", relation: "agent_continuity_events", record_key: "1ddded9b-1fe4-4ea5-82cc-9b3db428491f", source_event_id: "1ddded9b-1fe4-4ea5-82cc-9b3db428491f" },
  { provider: "supabase", project_ref: "dqbutacrhqqdlvcaheuh", schema: "private", relation: "agent_continuity_checkpoints", record_key: "177" },
];
const snapshotSourcesJson = JSON.stringify(snapshotSources);
const snapshotManifest = {
  record_kind: "shared_context_manifest",
  manifest_version: 1,
  artifact: {
    id: snapshotArtifactId,
    version: snapshotArtifactVersion,
    title: "Bridge-to-Coordinator Receipt Protocol",
    mime_type: "text/markdown",
    content_sha256: snapshotArtifactHash,
    content_bytes: snapshotArtifactBytes,
    chunk_count: 2,
  },
  chunks: snapshotChunks.map((chunk, index) => ({
    chunk_index: index + 1,
    chunk_count: 2,
    event_id: snapshotChunkEventIds[index],
    snapshot_sha256: snapshotChunkEventHashes[index],
    snapshot_bytes: Buffer.byteLength(snapshotChunkEventContents[index], "utf8"),
    payload_sha256: chunk.payload_sha256,
    payload_bytes: chunk.payload_bytes,
  })),
};
const snapshotContent = JSON.stringify(snapshotManifest);
const snapshotHash = createHash("sha256").update(snapshotContent, "utf8").digest("hex");
const tamperedHash = "0".repeat(64);

async function readJson(response, label) {
  const text = await response.text();
  let value;
  try { value = text ? JSON.parse(text) : {}; }
  catch { throw new Error(`${label}: invalid JSON HTTP ${response.status}: ${text.slice(0, 1000)}`); }
  if (!response.ok) throw new Error(`${label}: HTTP ${response.status}: ${JSON.stringify(value).slice(0, 1200)}`);
  return value;
}

async function createUser(label) {
  const email = `free-bridge-${label}-${randomUUID()}@scrapercreator.invalid`;
  const password = `${randomBytes(24).toString("base64url")}Aa1!`;
  const user = await readJson(await fetch(`${API_URL}/auth/v1/admin/users`, {
    method: "POST",
    headers: {
      apikey: SERVICE_ROLE_KEY,
      Authorization: `Bearer ${SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      email,
      password,
      email_confirm: true,
      user_metadata: { disposable_free_bridge_fixture: true },
    }),
  }), `create user ${label}`);
  assert.match(user.id, /^[0-9a-f-]{36}$/iu);
  return { id: user.id, email, password };
}

function seed(a, b, reviewer) {
  const sql = `
    INSERT INTO private.agent_continuity_state(project_key)
    VALUES ('scrapercreator') ON CONFLICT DO NOTHING;

    INSERT INTO private.agent_principals(agent_key,display_name,role_key) VALUES
      ('free-bridge-a','Free Bridge A','worker'),
      ('free-bridge-b','Free Bridge B','data_architect'),
      ('free-bridge-reviewer','Free Bridge Reviewer','coordinator');

    INSERT INTO private.agent_continuity_events
      (event_id,project_key,task_id,event_type,importance,summary,details,source_refs,tags)
    VALUES
      ('b7a30000-0000-4000-8000-000000000002','scrapercreator',NULL,'decision','high',
       'Shared context manifest for full Draft.8 Free Bridge E2E',
       jsonb_build_object(
         'record_kind','shared_context_snapshot',
         'snapshot_version',1,
         'snapshot_id','b7a30000-0000-4000-8000-000000000002',
         'captured_at',clock_timestamp(),
         'source_checkpoint_no',177,
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'provenance_kind','operator_attested',
         'publisher_agent_key','rey',
         'publisher_principal_id','b7a30000-0000-4000-8000-000000000052',
         'publisher_connection_id','b7a30000-0000-4000-8000-000000000053',
         'sources','${snapshotSourcesJson.replaceAll("'","''")}'::jsonb,
         'content_utf8','${snapshotContent.replaceAll("'","''")}',
         'content_sha256','${snapshotHash}'
       ),
       jsonb_build_object('coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177,'provenance_kind','operator_attested'),
       ARRAY['shared_context_snapshot','free-bridge-e2e']),
      ('${snapshotChunkEventIds[0]}','scrapercreator',NULL,'decision','high',
       'Draft.8 context payload chunk 1',
       jsonb_build_object(
         'record_kind','shared_context_snapshot','snapshot_version',1,
         'snapshot_id','${snapshotChunkEventIds[0]}','source_checkpoint_no',177,
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh','provenance_kind','operator_attested',
         'publisher_agent_key','rey',
         'publisher_principal_id','b7a30000-0000-4000-8000-000000000052',
         'publisher_connection_id','b7a30000-0000-4000-8000-000000000053',
         'sources','${snapshotSourcesJson.replaceAll("'","''")}'::jsonb,
         'content_utf8','${snapshotChunkEventContents[0].replaceAll("'","''")}',
         'content_sha256','${snapshotChunkEventHashes[0]}'
       ),
       jsonb_build_object('coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177),
       ARRAY['shared_context_snapshot','free-bridge-e2e','context-chunk']),
      ('${snapshotChunkEventIds[1]}','scrapercreator',NULL,'decision','high',
       'Draft.8 context payload chunk 2',
       jsonb_build_object(
         'record_kind','shared_context_snapshot','snapshot_version',1,
         'snapshot_id','${snapshotChunkEventIds[1]}','source_checkpoint_no',177,
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh','provenance_kind','operator_attested',
         'publisher_agent_key','rey',
         'publisher_principal_id','b7a30000-0000-4000-8000-000000000052',
         'publisher_connection_id','b7a30000-0000-4000-8000-000000000053',
         'sources','${snapshotSourcesJson.replaceAll("'","''")}'::jsonb,
         'content_utf8','${snapshotChunkEventContents[1].replaceAll("'","''")}',
         'content_sha256','${snapshotChunkEventHashes[1]}'
       ),
       jsonb_build_object('coordinator_project_ref','dqbutacrhqqdlvcaheuh','source_checkpoint_no',177),
       ARRAY['shared_context_snapshot','free-bridge-e2e','context-chunk']),
      ('b7a30000-0000-4000-8000-000000000001','scrapercreator',NULL,'decision','high',
       'Especificación estructurada para FREE-BRIDGE-E2E-A',
       jsonb_build_object(
         'record_kind','execution_spec',
         'spec_id','FREE-BRIDGE-E2E-A',
         'version',1,
         'title','Validar handoff Free Bridge con especificación estructurada',
         'objective','Comprobar que la consola carga la especificación completa y el snapshot exacto del Bridge.',
         'context',jsonb_build_object('fixture','free-bridge-e2e'),
         'acceptance_gate',jsonb_build_array('El prompt contiene las instrucciones completas del evento y el snapshot compartido.'),
         'operator_agent_key','free-bridge-a',
         'operator_instructions',jsonb_build_array(
           'STRUCTURED_SPEC_SENTINEL: incluir las instrucciones completas de esta especificación en el prompt copiado.',
           'No simular escrituras ni atribuir acciones que no se hayan realizado.'
         ),
         'full_task_prompt','Validá el handoff Free Bridge A e incluí el SHARED_CONTEXT_E2E_SENTINEL exacto.',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       jsonb_build_object(
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       ARRAY['execution_spec','free-bridge-e2e']),
      ('b7a30000-0000-4000-8000-000000000003','scrapercreator',NULL,'decision','high',
       'Especificación estructurada para FREE-BRIDGE-E2E-B',
       jsonb_build_object(
         'record_kind','execution_spec','spec_id','FREE-BRIDGE-E2E-B','version',1,
         'title','Validar lectura compartida del snapshot',
         'objective','Comprobar que el segundo operador ve los mismos bytes y digest.',
         'acceptance_gate',jsonb_build_array('B verifica el mismo marker, digest y checkpoint.'),
         'operator_agent_key','free-bridge-b',
         'operator_instructions',jsonb_build_array('Confirmá el marker y digest compartidos.'),
         'full_task_prompt','Validá FREE-BRIDGE-E2E-B con el snapshot compartido exacto.',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       jsonb_build_object(
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       ARRAY['execution_spec','free-bridge-e2e']),
      ('b7a30000-0000-4000-8000-000000000004','scrapercreator',NULL,'decision','high',
       'Tampered pointer execution spec for Free Bridge E2E',
       jsonb_build_object(
         'record_kind','execution_spec','spec_id','FREE-BRIDGE-E2E-TAMPERED','version',1,
         'title','Tampered snapshot task',
         'objective','This task must fail closed before prompt copy.',
         'acceptance_gate',jsonb_build_array('No prompt may be copied.'),
         'operator_agent_key','free-bridge-b',
         'operator_instructions',jsonb_build_array('Do not execute this invalid task.'),
         'full_task_prompt','This invalid prompt must never be shown to the operator.',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${tamperedHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       jsonb_build_object(
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${tamperedHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),
       ARRAY['execution_spec','free-bridge-e2e']);

    INSERT INTO private.agent_continuity_tasks
      (project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,dependencies,source_refs,assigned_agent_key)
    VALUES
      ('scrapercreator','FREE-BRIDGE-E2E-A','Tarea A dedicada','queued',1,
       'Validar identidad y flujo de handoff de la primera cuenta gratuita.',
       'A copia un prompt con su identidad y guarda un informe atribuido.',
       'Copiar el prompt, probarlo en ChatGPT Free y devolver el resultado.',
       ARRAY[]::text[],jsonb_build_object(
         'fixture','free-bridge-e2e',
         'execution_spec_event_id','b7a30000-0000-4000-8000-000000000001',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),'free-bridge-a'),
      ('scrapercreator','FREE-BRIDGE-E2E-B','Tarea B dedicada','queued',1,
       'Validar que la segunda identidad lee el mismo snapshot y conserva su propio lease.',
       'B lee exactamente el mismo contenido y digest que A.',
       'Realizar el handoff independiente de B.',
       ARRAY[]::text[],jsonb_build_object(
         'fixture','free-bridge-e2e',
         'execution_spec_event_id','b7a30000-0000-4000-8000-000000000003',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${snapshotHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),'free-bridge-b'),
      ('scrapercreator','FREE-BRIDGE-E2E-TAMPERED','Tarea con snapshot alterado','queued',3,
       'Verificar que la consola rechaza un digest del snapshot incorrecto.',
       'No debe aparecer un prompt listo para copiar.',
       'Intentar reclamar para verificar el rechazo fail-closed.',
       ARRAY[]::text[],jsonb_build_object(
         'fixture','free-bridge-e2e',
         'execution_spec_event_id','b7a30000-0000-4000-8000-000000000004',
         'shared_context_snapshot_event_id','b7a30000-0000-4000-8000-000000000002',
         'shared_context_snapshot_sha256','${tamperedHash}',
         'coordinator_project_ref','dqbutacrhqqdlvcaheuh',
         'source_checkpoint_no',177
       ),'free-bridge-b'),
      ('scrapercreator','FREE-BRIDGE-E2E-SHARED','Tarea compartida de lease','queued',2,
       'Probar conflicto de lease entre identidades en una tarea no asignada.',
       'Solo una conexión puede mantener el lease activo.',
       'Ejecutar una reclamación concurrente negativa desde B.',
       ARRAY[]::text[],jsonb_build_object('fixture','free-bridge-e2e'),NULL);

    INSERT INTO private.agent_connections(principal_id,auth_user_id,transport_kind,claimed_account_label)
    SELECT p.principal_id,v.user_id,'human_operator',v.account_label
    FROM (VALUES
      ('free-bridge-a','${a.id}'::uuid,'Free ChatGPT operator A'),
      ('free-bridge-b','${b.id}'::uuid,'Free ChatGPT operator B'),
      ('free-bridge-reviewer','${reviewer.id}'::uuid,'Free ChatGPT review coordinator')
    ) AS v(agent_key,user_id,account_label)
    JOIN private.agent_principals p ON p.agent_key=v.agent_key;
  `;
  execFileSync("psql", [DB_URL,"-X","-v","ON_ERROR_STOP=1","-c",sql], { stdio:"pipe" });
}

async function signIn(browser, user, expectedIdentity) {
  const context = await browser.newContext({ permissions: ["clipboard-read", "clipboard-write"] });
  const page = await context.newPage();
  const diagnostics = {
    pageErrors: [],
    consoleErrors: [],
    failedRequests: [],
    errorResponses: [],
  };
  page.on("pageerror", (error) => diagnostics.pageErrors.push(error.message.slice(0, 500)));
  page.on("console", (message) => {
    if (message.type() === "error") diagnostics.consoleErrors.push(message.text().slice(0, 500));
  });
  page.on("requestfailed", (request) => {
    const url = new URL(request.url());
    diagnostics.failedRequests.push({
      method: request.method(),
      path: url.pathname,
      error: request.failure()?.errorText ?? "unknown",
    });
  });
  page.on("response", (response) => {
    const url = new URL(response.url());
    if (response.status() >= 400 && (
      url.pathname.includes("/auth/v1/") || url.pathname.includes("/rest/v1/")
    )) {
      diagnostics.errorResponses.push({
        status: response.status(),
        method: response.request().method(),
        path: url.pathname,
      });
    }
  });

  await page.goto(`${APP_URL}/login?next=%2Fbridge`, { waitUntil: "domcontentloaded" });
  await page.getByLabel("Correo electrónico").fill(user.email);
  await page.getByLabel("Contraseña").fill(user.password);
  await page.getByRole("button", { name: "Ingresar" }).click();
  try {
    await page.getByRole("heading", { name: "Tareas disponibles" }).waitFor({ timeout: 20000 });
    await page.locator(".identity-card").getByText(expectedIdentity, { exact: true }).waitFor({ timeout: 10000 });
  } catch (error) {
    const current = new URL(page.url());
    const safeUrl = `${current.origin}${current.pathname}?keys=${[...current.searchParams.keys()].join(",")}`;
    const body = (await page.locator("body").innerText().catch(() => "(body unavailable)")).slice(0, 5000);
    throw new Error(
      `Free Bridge sign-in did not reach the task list. url=${safeUrl}; title=${await page.title().catch(() => "")}; body=${JSON.stringify(body)}; diagnostics=${JSON.stringify(diagnostics)}; cause=${error.message}`,
    );
  }

  const accessToken = await page.evaluate(() => {
    const key = Object.keys(localStorage).find((name) => name.includes("auth-token"));
    if (!key) throw new Error("Supabase Auth session was not persisted in localStorage");
    const session = JSON.parse(localStorage.getItem(key) || "{}");
    if (!session.access_token) throw new Error("Supabase Auth access token is missing");
    return session.access_token;
  });
  return { context, page, accessToken };
}


async function signInReview(browser, user, expectedIdentity) {
  const context = await browser.newContext();
  const page = await context.newPage();
  page.on("pageerror", (error) => {
    throw new Error(`Coordinator review page error: ${error.message}`);
  });
  await page.goto(`${APP_URL}/login?next=%2Freview`, { waitUntil: "domcontentloaded" });
  await page.getByLabel("Correo electrónico").fill(user.email);
  await page.getByLabel("Contraseña").fill(user.password);
  await page.getByRole("button", { name: "Ingresar" }).click();
  await page.getByRole("heading", { name: "Cola de revisión" }).waitFor({ timeout: 20000 });
  await page.locator(".review-identity").getByText(expectedIdentity, { exact: false }).waitFor({ timeout: 10000 });
  return { context, page };
}

async function browserRpc(page, { apiUrl, publishableKey, accessToken, functionName, args }) {
  return page.evaluate(async ({ apiUrl, publishableKey, accessToken, functionName, args }) => {
    const response = await fetch(`${apiUrl}/rest/v1/rpc/${functionName}`, {
      method: "POST",
      headers: {
        apikey: publishableKey,
        Authorization: `Bearer ${accessToken}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(args),
    });
    const text = await response.text();
    let body;
    try { body = text ? JSON.parse(text) : {}; }
    catch { body = { raw: text.slice(0, 1000) }; }
    return { ok: response.ok, status: response.status, body };
  }, { apiUrl, publishableKey, accessToken, functionName, args });
}

function splitUtf8Chunks(value, maxBytes = 8000) {
  const encoder = new TextEncoder();
  const chunks = [];
  let current = "";
  let currentBytes = 0;
  for (const character of value) {
    const characterBytes = encoder.encode(character).length;
    if (current && currentBytes + characterBytes > maxBytes) {
      chunks.push(current);
      current = "";
      currentBytes = 0;
    }
    current += character;
    currentBytes += characterBytes;
  }
  if (current) chunks.push(current);
  return chunks;
}

function utf8ChunkCount(value, maxBytes = 8000) {
  return splitUtf8Chunks(value, maxBytes).length;
}

function scalar(sql) {
  return execFileSync("psql", [DB_URL,"-X","-A","-t","-v","ON_ERROR_STOP=1","-c",sql], {
    encoding: "utf8",
    stdio: ["ignore","pipe","pipe"],
  }).trim();
}

async function main() {
  const browser = await chromium.launch({ headless: true });
  let aSession, bSession, reviewerSession;
  try {
    const [a,b,reviewer] = await Promise.all([createUser("a"), createUser("b"), createUser("reviewer")]);
    seed(a,b,reviewer);
    aSession = await signIn(browser,a,"Free Bridge A");
    const aPage = aSession.page;
    assert.equal(await aPage.locator(".task-row").filter({ hasText: "FREE-BRIDGE-E2E-A" }).count(),1);
    await aPage.locator(".task-row").filter({ hasText: "FREE-BRIDGE-E2E-A" })
      .getByRole("button",{name:"Tomar tarea"}).click();
    await aPage.getByRole("heading",{name:"Tarea A dedicada"}).waitFor({timeout:15000});
    await aPage.getByRole("button",{name:"Copiar prompt"}).click();
    const prompt = await aPage.evaluate(() => navigator.clipboard.readText());
    assert.ok(prompt.includes("free-bridge-a"),"A's prompt must contain A's authenticated identity");
    assert.ok(prompt.includes("FREE-BRIDGE-E2E-A"),"A's prompt must contain A's task-specific packet");
    assert.ok(prompt.includes("STRUCTURED_SPEC_SENTINEL"),"A's prompt must include the complete structured Bridge execution specification");
    assert.ok(prompt.includes("No intentes simular escrituras"),"The prompt must prohibit pretending to write into shared memory");
    assert.ok(prompt.includes("ChatGPT Free"),"The prompt must explicitly direct the operator to the Free chat");
    assert.ok(prompt.includes("peg"),"The prompt must explain the manual report handoff");
    assert.ok(prompt.includes(snapshotDocument),"A's prompt must contain the exact, complete reconstructed Draft.8 Markdown document");
    assert.ok(prompt.includes(snapshotArtifactHash),"A's prompt must include the verified global artifact SHA-256");
    assert.ok(prompt.includes(String(snapshotArtifactBytes)),"A's prompt must state the reconstructed UTF-8 document byte count");
    assert.ok(prompt.includes(snapshotHash),"A's prompt must include the verified root manifest SHA-256");
    assert.ok(prompt.includes("operator_attested"),"The prompt must state the accepted provenance level");

    const downloadPromise = aPage.waitForEvent("download");
    await aPage.getByRole("button",{name:"Descargar contrato verificado"}).click();
    const markdownDownload = await downloadPromise;
    assert.equal(markdownDownload.suggestedFilename(), `${snapshotArtifactId}-${snapshotArtifactVersion}.md`);
    const downloadedPath = await markdownDownload.path();
    const downloadedDocument = await readFile(downloadedPath,"utf8");
    assert.equal(Buffer.byteLength(downloadedDocument,"utf8"),74599,"the downloaded Markdown must preserve the declared UTF-8 byte count");
    assert.equal(createHash("sha256").update(downloadedDocument,"utf8").digest("hex"),snapshotArtifactHash,
      "the downloaded Markdown must match the declared global artifact SHA-256");
    assert.equal(downloadedDocument,snapshotDocument,"the downloaded Markdown must be byte-for-byte identical to the reconstructed source");

    bSession = await signIn(browser,b,"Free Bridge B");
    const bPage = bSession.page;
    assert.equal(await bPage.locator(".task-row").filter({hasText:"FREE-BRIDGE-E2E-A"}).count(),0,
      "B's available queue must not list A's active lease");
    assert.equal(await bPage.locator(".task-row").filter({hasText:"FREE-BRIDGE-E2E-B"}).count(),1);

    const assignmentDenied = await browserRpc(bPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: bSession.accessToken,
      functionName: "agent_claim_task",
      args: {p_task_id:"FREE-BRIDGE-E2E-A",p_request_id:randomUUID()},
    });
    assert.equal(assignmentDenied.ok,false,"B must not claim A's explicitly assigned task");
    assert.equal(assignmentDenied.body.code,"42501","The assigned-agent guard must reject cross-operator claims");

    // Assigned tasks are hidden from another operator's queue but remain visible in shared memory.
    const sharedRead = await browserRpc(bPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: bSession.accessToken,
      functionName: "agent_read_task", args: {p_task_id:"FREE-BRIDGE-E2E-A"},
    });
    assert.equal(sharedRead.ok,true,"memory.read is intentionally project-wide");
    assert.equal(sharedRead.body.task_id,"FREE-BRIDGE-E2E-A","B must be able to read shared task context");

    const sharedClaim = await browserRpc(aPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: aSession.accessToken,
      functionName: "agent_claim_task",
      args: {p_task_id:"FREE-BRIDGE-E2E-SHARED",p_request_id:randomUUID()},
    });
    assert.equal(sharedClaim.ok,true,"A must claim the unassigned shared fixture");
    const sharedLeaseDenial = await browserRpc(bPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: bSession.accessToken,
      functionName: "agent_claim_task",
      args: {p_task_id:"FREE-BRIDGE-E2E-SHARED",p_request_id:randomUUID()},
    });
    assert.equal(sharedLeaseDenial.ok,false,"B must not take a lease currently held by A");
    assert.equal(sharedLeaseDenial.body.code,"55P03","The active-lease guard must reject B's claim");
    const sharedRelease = await browserRpc(aPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: aSession.accessToken,
      functionName: "agent_release_task_lease",
      args: {p_task_id:"FREE-BRIDGE-E2E-SHARED",p_lease_generation:sharedClaim.body.lease_generation,p_request_id:randomUUID()},
    });
    assert.equal(sharedRelease.ok,true,"A must release the shared lease after the negative test");

    await bPage.locator(".task-row").filter({hasText:"FREE-BRIDGE-E2E-B"})
      .getByRole("button",{name:"Tomar tarea"}).click();
    await bPage.getByRole("heading",{name:"Tarea B dedicada"}).waitFor({timeout:15000});
    assert.ok((await bPage.locator(".identity-card").innerText()).includes("free-bridge-b"));
    await bPage.getByRole("button",{name:"Copiar prompt"}).click();
    const promptB = await bPage.evaluate(() => navigator.clipboard.readText());
    assert.ok(promptB.includes(snapshotDocument),"B must receive the exact same complete reconstructed Markdown document");
    assert.ok(promptB.includes(snapshotArtifactHash),"B must receive the same global artifact SHA-256");
    assert.ok(promptB.includes(snapshotHash),"B must receive the same root manifest digest as A");
    assert.ok(promptB.includes("free-bridge-b"),"B's task prompt must retain B's independent identity");

    await aPage.locator("#report-summary").fill("Informe A guardado bajo la identidad autenticada.");
    const reportBody = "ChatGPT Free devolvió un resultado de prueba. La transferencia manual quedó registrada en SCRAPERCREATOR.\\n"
      + "EVIDENCIA DE RECUPERACIÓN DURABLE. ".repeat(1800);
    const reportChunks = splitUtf8Chunks(reportBody);
    const expectedParts = reportChunks.length;
    assert.ok(expectedParts >= 2, "the E2E report must span multiple durable chunks");
    await aPage.locator("#report-body").fill(reportBody);
    await aPage.locator("#report-next").fill("REY puede revisar el evento de prueba.");

    let appendCalls = 0;
    await aPage.route("**/rest/v1/rpc/agent_append_report_batch_part", async route => {
      appendCalls += 1;
      if (appendCalls === 2) {
        await route.abort();
        return;
      }
      await route.continue();
    });
    await aPage.getByRole("button",{name:"Guardar informe"}).click();
    await aPage.locator(".bridge-error").waitFor({timeout:15000});
    assert.equal(appendCalls,2,"the E2E must interrupt the upload after the first part has been persisted");
    let savedPartsBeforeReload = scalar(`
      SELECT count(*)::text
      FROM private.agent_report_batch_parts p
      JOIN private.agent_report_batches b ON b.batch_id=p.batch_id
      WHERE b.task_id='FREE-BRIDGE-E2E-A'
        AND b.status='receiving';
    `);
    assert.equal(savedPartsBeforeReload,"1","exactly one part must be durable before the concurrent retry test");

    await aPage.unroute("**/rest/v1/rpc/agent_append_report_batch_part");
    const manifestRetryTab = await aSession.context.newPage();
    await manifestRetryTab.goto(`${APP_URL}/bridge`,{waitUntil:"domcontentloaded"});
    await manifestRetryTab.getByRole("heading",{name:"Tarea A dedicada"}).waitFor({timeout:20000});

    const manifestBatchId = scalar(`
      SELECT batch_id::text FROM private.agent_report_batches
      WHERE task_id='FREE-BRIDGE-E2E-A' AND status='receiving';
    `);
    const leaseGeneration = Number(scalar(`
      SELECT lease_generation::text FROM private.agent_task_leases
      WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A'
        AND released_at IS NULL;
    `));
    assert.ok(manifestBatchId,"the receiving manifest must be durable before the two-tab retry");

    const concurrentAppendArgs = requestId => ({
      p_task_id:"FREE-BRIDGE-E2E-A",
      p_lease_generation:leaseGeneration,
      p_batch_id:manifestBatchId,
      p_part_number:2,
      p_parts_total:expectedParts,
      p_report:reportChunks[1],
      p_request_id:requestId,
    });
    const concurrentAppends = await Promise.all([
      browserRpc(aPage,{
        apiUrl:API_URL,publishableKey:PUBLISHABLE_KEY,accessToken:aSession.accessToken,
        functionName:"agent_append_report_batch_part",
        args:concurrentAppendArgs(randomUUID()),
      }),
      browserRpc(manifestRetryTab,{
        apiUrl:API_URL,publishableKey:PUBLISHABLE_KEY,accessToken:aSession.accessToken,
        functionName:"agent_append_report_batch_part",
        args:concurrentAppendArgs(randomUUID()),
      }),
    ]);
    assert.ok(concurrentAppends.every(result=>result.ok),"both same-part requests from two tabs must complete");
    assert.equal(concurrentAppends[0].body.event_id,concurrentAppends[1].body.event_id,
      "both tabs must receive the exact same persisted report event");
    assert.deepEqual(
      concurrentAppends.map(result=>result.body.replayed_part).sort(),
      [false,true],
      "one tab appends the part and the other observes the idempotent existing part"
    );
    await manifestRetryTab.close();

    savedPartsBeforeReload = scalar(`
      SELECT count(*)::text
      FROM private.agent_report_batch_parts p
      JOIN private.agent_report_batches b ON b.batch_id=p.batch_id
      WHERE b.task_id='FREE-BRIDGE-E2E-A'
        AND b.status='receiving';
    `);
    assert.equal(savedPartsBeforeReload,"2","concurrent same-part retries must create only one additional durable part");

    await aPage.reload({waitUntil:"domcontentloaded"});
    await aPage.getByRole("heading",{name:"Tarea A dedicada"}).waitFor({timeout:20000});
    await aPage.getByText(new RegExp(`Se recuperó un envío parcial: 2/${expectedParts} fragmentos están guardados`))
      .waitFor({timeout:15000});
    await aPage.locator("#report-body").fill(reportBody);
    await aPage.getByRole("button",{name:"Guardar informe"}).click();
    const completionState = await aPage.waitForFunction(() => {
      const successText = "Informe completo registrado y enviado a revisión de REY";
      const statusText = Array.from(document.querySelectorAll('[role="status"]'))
        .map(node => node.textContent || "")
        .join("\\n");
      if (statusText.includes(successText)) return {kind:"success"};
      const errorText = document.querySelector(".bridge-error")?.textContent?.trim();
      if (errorText) return {kind:"error",message:errorText};
      return false;
    }, null, {timeout:30000}).then(handle => handle.jsonValue()).catch(async error => ({
      kind:"timeout",
      message:error.message,
    }));
    if (completionState.kind !== "success") {
      const diagnostics = scalar(`
        SELECT jsonb_build_object(
          'task_status',(
            SELECT status FROM private.agent_continuity_tasks
            WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A'
          ),
          'manifests',COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
              'batch_id',batch_id,'status',status,'part_count',part_count,
              'expected_parts',expected_parts,'target_status',target_status,
              'total_sha256',total_sha256,'lease_generation',lease_generation,
              'principal_id',principal_id,'connection_id',connection_id
            ) ORDER BY created_at DESC)
            FROM private.agent_report_batches
            WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A'
          ),'[]'::jsonb),
          'recent_actions',COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
              'action',action,'outcome',outcome,'details',details
            ) ORDER BY created_at DESC)
            FROM (
              SELECT action,outcome,details,created_at
              FROM private.agent_activity_log
              WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A'
              ORDER BY created_at DESC LIMIT 12
            ) recent
          ),'[]'::jsonb)
        )::text;
      `);
      throw new Error(
        `Durable report resume did not submit successfully: ${completionState.message ?? completionState.kind}; `
        + `database diagnostics=${diagnostics}`
      );
    }

    const auditCount = scalar(`
      SELECT count(*)::text
      FROM private.agent_activity_log l
      JOIN private.agent_principals p ON p.principal_id=l.principal_id
      WHERE p.agent_key='free-bridge-a'
        AND l.action='agent_append_report_batch_part'
        AND l.task_id='FREE-BRIDGE-E2E-A'
        AND l.transport_kind='human_operator'
        AND l.outcome='success';
    `);
    assert.equal(auditCount,String(expectedParts),"Every durable report fragment must be attributed to A's separate human-operator connection");

    const reportCount = scalar(`
      SELECT count(*)::text
      FROM private.agent_report_batch_parts p
      JOIN private.agent_report_batches b ON b.batch_id=p.batch_id
      WHERE b.project_key='scrapercreator'
        AND b.task_id='FREE-BRIDGE-E2E-A'
        AND b.status='submitted';
    `);
    assert.equal(reportCount,String(expectedParts),"Every chunk must exist exactly once in the completed durable manifest");

    const manifestDigest = scalar(`
      SELECT total_sha256
      FROM private.agent_report_batches
      WHERE project_key='scrapercreator'
        AND task_id='FREE-BRIDGE-E2E-A'
        AND status='submitted';
    `);
    assert.match(manifestDigest,/^[0-9a-f]{64}$/u,"The submitted manifest must persist the server-calculated total SHA-256");

    const checkpointCount = scalar(`
      SELECT count(*)::text
      FROM private.agent_continuity_checkpoints
      WHERE project_key='scrapercreator'
        AND active_task_id='FREE-BRIDGE-E2E-A'
        AND status='handoff';
    `);
    assert.equal(checkpointCount,"1","A's report submission should save a shared checkpoint");

    const submittedTask = scalar(`
      SELECT status FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A';
    `);
    assert.equal(submittedTask,"submitted","report submission must enter review state rather than self-accept");

    const workerReviewQueueDenied = await browserRpc(aPage, {
      apiUrl: API_URL, publishableKey: PUBLISHABLE_KEY, accessToken: aSession.accessToken,
      functionName: "agent_list_submitted_tasks", args: {p_limit:50},
    });
    assert.equal(workerReviewQueueDenied.ok,false,"a worker must not list the coordinator review queue");
    assert.equal(workerReviewQueueDenied.body.code,"42501","review queue access must be denied by the server");
    await aPage.goto(`${APP_URL}/review`,{waitUntil:"domcontentloaded"});
    await aPage.getByRole("heading",{name:"Acceso restringido"}).waitFor({timeout:15000});

    reviewerSession = await signInReview(browser,reviewer,"free-bridge-reviewer");
    const reviewerPage = reviewerSession.page;
    await reviewerPage.locator(".review-task").filter({hasText:"FREE-BRIDGE-E2E-A"})
      .getByRole("button",{name:"Abrir informe"}).click();
    await reviewerPage.locator(".review-report").getByText("ChatGPT Free devolvió un resultado", {exact:false})
      .waitFor({timeout:15000});
    await reviewerPage.getByText("sha256_verified",{exact:true}).waitFor();
    reviewerPage.once("dialog", dialog => dialog.accept());
    await reviewerPage.getByRole("button",{name:"Aceptar informe"}).click();
    await reviewerPage.getByRole("status").filter({hasText:"Informe aceptado"}).waitFor({timeout:15000});

    const acceptedTask = scalar(`
      SELECT status FROM private.agent_continuity_tasks
      WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-A';
    `);
    assert.equal(acceptedTask,"completed","the coordinator review UI must accept only after reading the complete report");

    const reviewAuditCount = scalar(`
      SELECT count(*)::text
      FROM private.agent_activity_log l
      JOIN private.agent_principals p ON p.principal_id=l.principal_id
      WHERE p.agent_key='free-bridge-reviewer'
        AND l.action='agent_review_submitted_task'
        AND l.task_id='FREE-BRIDGE-E2E-A'
        AND l.outcome='success';
    `);
    assert.equal(reviewAuditCount,"1","the accept decision must be attributed to the authenticated coordinator identity");

    // A task with a forged snapshot digest must fail closed before a prompt becomes available.
    await bPage.getByRole("button",{name:"Liberar tarea"}).click();
    await bPage.locator(".task-row").filter({hasText:"FREE-BRIDGE-E2E-TAMPERED"})
      .getByRole("button",{name:"Tomar tarea"}).click();
    await bPage.locator(".bridge-error").filter({hasText:"snapshot"}).waitFor({timeout:15000});
    assert.equal(await bPage.locator(".prompt-panel").count(),0,
      "a task whose expected digest differs from the immutable snapshot must never expose a copyable prompt");
    const tamperedLeaseState = scalar(`
      SELECT count(*)::text FROM private.agent_task_leases
      WHERE project_key='scrapercreator' AND task_id='FREE-BRIDGE-E2E-TAMPERED'
        AND released_at IS NULL AND expires_at>now();
    `);
    assert.equal(tamperedLeaseState,"0","the failed snapshot validation must release the task lease");

    const secondTab = await aSession.context.newPage();
    await secondTab.goto(`${APP_URL}/bridge`,{waitUntil:"domcontentloaded"});
    await secondTab.locator(".identity-card").filter({hasText:"free-bridge-a"}).waitFor({state:"visible",timeout:15000});
    await secondTab.getByRole("button",{name:"Salir"}).click();
    await aPage.waitForURL(url => url.pathname === "/login", {timeout:15000});
    assert.equal(new URL(aPage.url()).pathname,"/login",
      "A second tab signing out must make the original bridge discard its authenticated identity");
    await secondTab.close();

    console.log(JSON.stringify({
      result:"passed",
      auth_identities:3,
      coordinator_review_queue_ui:"passed",
      worker_review_access_denial:"passed",
      report_acceptance_audit_attribution:"passed",
      manual_free_prompt_handoff:"passed",
      shared_context_snapshot_read_parity:"passed",
      tampered_snapshot_fail_closed:"passed",
      identity_isolation:"passed",
      separate_task_leases:"passed",
      assigned_task_claim_denial_from_browser:"passed",
      shared_memory_read_policy:"passed",
      active_lease_exclusion_from_browser:"passed",
      cross_tab_signout_reset:"passed",
      attributed_report_write:"passed",
      durable_manifest_upload:"passed",
      interrupted_upload_recovery_after_reload:"passed",
      two_tab_same_part_idempotency:"passed",
      server_sha256_verification:"passed",
      checkpoint_write:"passed",
      native_chatgpt_mcp_required:false,
      openai_api_required:false,
    },null,2));
  } finally {
    if (aSession?.context) await aSession.context.close();
    if (bSession?.context) await bSession.context.close();
    if (reviewerSession?.context) await reviewerSession.context.close();
    await browser.close();
  }
}
main().catch(error=>{console.error(error instanceof Error?error.stack:String(error));process.exitCode=1;});
