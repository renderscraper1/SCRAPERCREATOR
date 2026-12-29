import test from "node:test";
import assert from "node:assert/strict";
import worker, {
  SupervisorKeyStore,
  bootstrapVaultSecret,
  bridgeRpc,
  getKeyMaterial,
  evaluateReport,
  mapRiskLevel,
  runCycle,
  signPayload,
} from "../../workers/supervisor-shadow/index.js";

const SECRET = "0123456789abcdef0123456789abcdef";
const SUPABASE_URL = "https://bridge.example.supabase.co";
const PUBLISHABLE = "sb_publishable_test_key";

test("maps Clef risk scores to the four documented risk bands", () => {
  assert.equal(mapRiskLevel({ score: 0 }), "low");
  assert.equal(mapRiskLevel({ score: 1 }), "moderate");
  assert.equal(mapRiskLevel({ score: 2 }), "high");
  assert.equal(mapRiskLevel({ score: 3 }), "critical");
  assert.equal(mapRiskLevel({ score: Number.NaN }), "high");
});

test("creates a fixed-length HMAC-SHA256 signature", async () => {
  const signature = await signPayload(SECRET, '{"action":"list_submitted"}');
  assert.match(signature, /^[0-9a-f]{64}$/);
});

test("rejects a manifest without sha256_verified before calling Workers AI", async () => {
  let calls = 0;
  const result = await evaluateReport(
    { AI: { run: async () => { calls++; return {}; } } },
    { task_id: "T-1" },
    { integrity_level: "legacy_sequence_only", sha256: "a".repeat(64), report: "report" },
  );
  assert.equal(result.decision, "escalate");
  assert.equal(result.shadow_only, true);
  assert.equal(calls, 0);
});

test("does not send over-sized reports to Workers AI", async () => {
  let calls = 0;
  const result = await evaluateReport(
    { AI: { run: async () => { calls++; return {}; } } },
    { task_id: "T-2" },
    { integrity_level: "sha256_verified", sha256: "a".repeat(64), report: "x".repeat(24001) },
  );
  assert.equal(result.decision, "escalate");
  assert.match(result.rationale, /no text was sent to the model/);
  assert.equal(calls, 0);
});

test("accepts the exact 24,000-character boundary for shadow evaluation", async () => {
  let calls = 0;
  let observedLength = 0;
  const reportText = "x".repeat(24000);
  const result = await evaluateReport(
    {
      AI: {
        run: async (_model, input) => {
          calls++;
          observedLength = input.state.untrusted_report.length;
          return {
            answers: {
              gate_decision: {
                choice: "accept",
                confidence: 0.9,
                probabilities: { accept: 0.94, return_for_revision: 0.03, escalate: 0.03 },
              },
              risk_level: { score: 0 },
              unsupported_claims: { noul: 0.02 },
            },
          };
        },
      },
    },
    { task_id: "T-BOUNDARY", title: "Boundary test", objective: "Check inclusive limit", acceptance_gate: "Exact limit is allowed" },
    { integrity_level: "sha256_verified", sha256: "e".repeat(64), report: reportText },
  );

  assert.equal(reportText.length, 24000);
  assert.equal(calls, 1);
  assert.equal(observedLength, 24000);
  assert.equal(result.decision, "accept");
  assert.equal(result.shadow_only, true);
});

test("fails closed for the real ATLAS report size and never sends it to Workers AI", async () => {
  // Same UTF-16 code-unit and UTF-8 byte lengths as the submitted ATLAS report.
  const reportText = "a".repeat(37123) + "á".repeat(416);
  assert.equal(reportText.length, 37539);
  assert.equal(new TextEncoder().encode(reportText).length, 37955);

  let calls = 0;
  const result = await evaluateReport(
    {
      AI: {
        run: async () => {
          calls++;
          throw new Error("Workers AI must not be invoked for this report");
        },
      },
    },
    { task_id: "SC-ORCH-ARCH-001" },
    { integrity_level: "sha256_verified", sha256: "d".repeat(64), report: reportText },
  );

  assert.equal(result.decision, "escalate");
  assert.equal(result.risk_level, "high");
  assert.match(result.rationale, /24000-character shadow-evaluation limit/);
  assert.match(result.rationale, /no text was sent to the model/);
  assert.equal(result.report_sha256, "d".repeat(64));
  assert.equal(result.shadow_only, true);
  assert.equal(calls, 0);
});

test("maps structured Clef answers into a shadow-only evaluation", async () => {
  let modelId;
  const result = await evaluateReport(
    {
      AI: {
        run: async (model, input) => {
          modelId = model;
          assert.equal(input.state.task_id, "T-3");
          assert.equal(input.state.report_integrity, "sha256_verified");
          return {
            answers: {
              gate_decision: {
                choice: "accept",
                confidence: 0.91,
                probabilities: { accept: 0.95, return_for_revision: 0.02, escalate: 0.03 },
              },
              risk_level: { score: 0.1 },
              unsupported_claims: { noul: 0.05 },
            },
            usage: { input_tokens: 400 },
          };
        },
      },
    },
    { task_id: "T-3", title: "Audit", objective: "Read-only", acceptance_gate: "Complete" },
    { integrity_level: "sha256_verified", sha256: "b".repeat(64), report: "Evidence" },
  );
  assert.equal(modelId, "@cf/cloudflare/clef");
  assert.equal(result.decision, "accept");
  assert.equal(result.confidence, 0.91);
  assert.equal(result.risk_level, "low");
  assert.equal(result.shadow_only, true);
  assert.equal(result.report_sha256, "b".repeat(64));
});

test("Durable Object creates a persistent key once and returns only its fingerprint to external readers", async () => {
  const records = new Map();
  const state = {
    storage: {
      get: async (key) => records.get(key),
      put: async (key, value) => { records.set(key, value); },
    },
    blockConcurrencyWhile: async (callback) => await callback(),
  };
  const object = new SupervisorKeyStore(state, {});
  const material = await object.getKeyMaterial();
  assert.match(material.secret, /^[0-9a-f]{64}$/);
  assert.match(material.fingerprint, /^[0-9a-f]{64}$/);
  assert.equal(records.get("hmac-key-v1"), material.secret);
  assert.equal(records.get("hmac-fingerprint-v1"), material.fingerprint);
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(material.secret));
  const expected = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
  assert.equal(material.fingerprint, expected);

  const reloaded = new SupervisorKeyStore(state, {});
  const repeated = await reloaded.getKeyMaterial();
  assert.deepEqual(repeated, material);
});

test("Worker fingerprint route exposes only the non-secret SHA-256 commitment", async () => {
  const records = new Map();
  const state = {
    storage: {
      get: async (key) => records.get(key),
      put: async (key, value) => { records.set(key, value); },
    },
    blockConcurrencyWhile: async (callback) => await callback(),
  };
  const object = new SupervisorKeyStore(state, {});
  const env = {
    SUPERVISOR_KEY_STORE: {
      idFromName: () => "unit-test-do",
      get: () => object,
    },
  };
  const response = await worker.fetch(
    new Request("https://test.invalid/.well-known/supervisor-key-fingerprint"),
    env,
  );
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(Object.keys(body), ["fingerprint"]);
  assert.match(body.fingerprint, /^[0-9a-f]{64}$/);

  const hidden = await worker.fetch(new Request("https://test.invalid/anything-else"), env);
  assert.equal(hidden.status, 404);
});

test("one-time bootstrap POST transfers the DO-owned key to Bridge without returning key material", async (t) => {
  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });

  const records = new Map();
  const state = {
    storage: {
      get: async (key) => records.get(key),
      put: async (key, value) => { records.set(key, value); },
    },
    blockConcurrencyWhile: async (callback) => await callback(),
  };
  const object = new SupervisorKeyStore(state, {});
  const env = {
    SUPERVISOR_KEY_STORE: {
      idFromName: () => "unit-test-do",
      get: () => object,
    },
    SUPABASE_URL,
    SUPABASE_PUBLISHABLE_KEY: PUBLISHABLE,
  };

  let captured;
  globalThis.fetch = async (url, init) => {
    captured = { url, init, body: JSON.parse(init.body) };
    return new Response(JSON.stringify({ ok: true, registered: true }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };

  const response = await worker.fetch(
    new Request("https://test.invalid/.well-known/supervisor-bootstrap", { method: "POST" }),
    env,
  );
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(body, { ok: true, registered: true, already_registered: false });
  assert.equal("secret" in body, false);
  assert.equal("fingerprint" in body, false);
  assert.equal(captured.url, `${SUPABASE_URL}/rest/v1/rpc/agent_supervisor_register_hmac_secret`);
  assert.equal(captured.body.p_secret, records.get("hmac-key-v1"));
  assert.match(captured.body.p_secret, /^[0-9a-f]{64}$/);
  assert.equal("Authorization" in captured.init.headers, false);

  const wrongMethod = await worker.fetch(
    new Request("https://test.invalid/.well-known/supervisor-bootstrap"),
    env,
  );
  assert.equal(wrongMethod.status, 404);
});

test("registers the Worker-owned HMAC key without returning the secret", async (t) => {
  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });
  let sent;
  globalThis.fetch = async (url, init) => {
    sent = { url, init, body: JSON.parse(init.body) };
    return new Response(JSON.stringify({ ok: true, registered: true }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };
  const result = await bootstrapVaultSecret({
    SUPABASE_URL,
    SUPABASE_PUBLISHABLE_KEY: PUBLISHABLE,
  }, SECRET);
  assert.equal(sent.url, `${SUPABASE_URL}/rest/v1/rpc/agent_supervisor_register_hmac_secret`);
  assert.equal(sent.init.headers.apikey, PUBLISHABLE);
  assert.equal("Authorization" in sent.init.headers, false);
  assert.equal(sent.body.p_secret, SECRET);
  assert.equal(result.registered, true);
});

test("Bridge calls are HMAC signed and use only the publishable apikey header", async (t) => {
  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });
  let captured;
  globalThis.fetch = async (url, init) => {
    captured = { url, init, body: JSON.parse(init.body) };
    return new Response(JSON.stringify({ ok: true, action: "list_submitted", tasks: [] }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };

  await bridgeRpc(
    { SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY: PUBLISHABLE },
    SECRET,
    "list_submitted",
    { limit: 1 },
  );

  assert.equal(captured.url, `${SUPABASE_URL}/rest/v1/rpc/agent_supervisor_shadow_gateway`);
  assert.equal(captured.init.headers.apikey, PUBLISHABLE);
  assert.equal("Authorization" in captured.init.headers, false);
  const payloadText = captured.body.p_payload_text;
  const expected = await signPayload(SECRET, payloadText);
  assert.equal(captured.body.p_signature, expected);
  const payload = JSON.parse(payloadText);
  assert.equal(payload.action, "list_submitted");
  assert.match(payload.nonce, /^[0-9a-f-]{36}$/i);
});

test("one cycle reads, evaluates and stores a shadow result without any task-transition call", async (t) => {
  const originalFetch = globalThis.fetch;
  t.after(() => { globalThis.fetch = originalFetch; });
  const actions = [];
  globalThis.fetch = async (url, init) => {
    const body = JSON.parse(init.body);
    let result;
    if (url.endsWith("/agent_supervisor_register_hmac_secret")) {
      assert.equal(body.p_secret, SECRET);
      actions.push("bootstrap");
      result = { ok: true, registered: true };
    } else {
      const payload = JSON.parse(body.p_payload_text);
      actions.push(payload.action);
      if (payload.action === "list_submitted") {
      result = {
        ok: true,
        tasks: [{
          task_id: "T-4",
          title: "Read-only audit",
          objective: "Check architecture",
          acceptance_gate: "Complete evidence",
          report_batch_id: "e2000000-0000-4000-8000-000000000001",
        }],
      };
    } else if (payload.action === "read_report") {
      result = {
        ok: true,
        report: {
          found: true,
          integrity_level: "sha256_verified",
          sha256: "c".repeat(64),
          report: "## Evidence\nVerified",
        },
      };
    } else if (payload.action === "record_shadow") {
      assert.equal(payload.evaluation.shadow_only, true);
      assert.equal(payload.report_sha256, "c".repeat(64));
      result = {
        ok: true,
        shadow_only: true,
        replayed: false,
        decision_id: "e3000000-0000-4000-8000-000000000001",
        task_status_changed: false,
      };
      } else {
        throw new Error(`Unexpected action ${payload.action}`);
      }
    }

    return new Response(JSON.stringify(result), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  };

  const keyStub = {
    getKeyMaterial: async () => ({
      secret: SECRET,
      fingerprint: "f".repeat(64),
    }),
  };
  const result = await runCycle({
    SUPABASE_URL,
    SUPABASE_PUBLISHABLE_KEY: PUBLISHABLE,
    SUPERVISOR_KEY_STORE: {
      idFromName: (name) => name,
      get: (_id) => keyStub,
    },
    AI: {
      run: async () => ({
        answers: {
          gate_decision: {
            choice: "accept",
            confidence: 0.88,
            probabilities: { accept: 0.9, return_for_revision: 0.04, escalate: 0.06 },
          },
          risk_level: { score: 0.2 },
          unsupported_claims: { noul: 0.07 },
        },
      }),
    },
  });

  assert.deepEqual(actions, ["bootstrap", "list_submitted", "read_report", "record_shadow"]);
  assert.equal(result.evaluated, 1);
  assert.equal(result.shadow_only, true);
  assert.equal(result.task_id, "T-4");
});
