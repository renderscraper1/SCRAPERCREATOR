import { useCallback, useEffect, useState } from "react";
import { supabase } from "./supabase.js";

const TASK_ID = "SC-MULTIAGENT-ATLAS-DISPATCH-CANARY-001";
const REPORT_BATCH_ID = "aa5677a1-bbda-4518-a378-7c557ffca07c";

const hasCapability = (identity, capability) =>
  Array.isArray(identity?.capabilities) && identity.capabilities.includes(capability);

function assertMatch(condition, message) {
  if (!condition) throw new Error(message);
}

export default function ReceiptReadbackPage() {
  const [identity, setIdentity] = useState(null);
  const [result, setResult] = useState(null);
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(true);
  const [copyNotice, setCopyNotice] = useState("");

  const runReadback = useCallback(async () => {
    setLoading(true);
    setError("");
    setResult(null);
    setCopyNotice("");

    try {
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (userError || !userData.user) {
        window.location.replace("/login?next=%2Freceipt-readback");
        return;
      }

      const { data: actor, error: actorError } = await supabase.rpc("agent_whoami");
      if (actorError || actor?.authenticated !== true || !actor?.principal?.agent_key) {
        throw new Error("No se pudo validar una identidad SCRAPERCREATOR autenticada.");
      }
      setIdentity(actor);

      assertMatch(
        actor.principal.role_key === "coordinator" &&
        hasCapability(actor, "memory.read") &&
        hasCapability(actor, "task.review.read"),
        "Esta lectura requiere una identidad coordinadora con memory.read y task.review.read.",
      );

      const [taskResponse, evidenceResponse] = await Promise.all([
        supabase.rpc("agent_read_task", { p_task_id: TASK_ID }),
        supabase.rpc("agent_read_accepted_report_evidence", {
          p_task_id: TASK_ID,
          p_report_batch_id: REPORT_BATCH_ID,
        }),
      ]);

      if (taskResponse.error) throw taskResponse.error;
      if (evidenceResponse.error) throw evidenceResponse.error;

      const task = taskResponse.data;
      const evidence = evidenceResponse.data;
      assertMatch(task?.task_id === TASK_ID && task.status === "completed",
        "La tarea no coincide o no está completed.");
      assertMatch(
        evidence?.found === true &&
        evidence?.accepted === true &&
        evidence?.decision === "accept" &&
        evidence.task_id === TASK_ID &&
        evidence.report_batch_id === REPORT_BATCH_ID &&
        evidence.task_status === "completed" &&
        evidence.integrity_level === "sha256_verified" &&
        /^[0-9a-f]{64}$/.test(evidence.sha256 ?? "") &&
        evidence.sha256 === evidence.expected_sha256,
        "El Bridge no devolvió evidencia aceptada con hash íntegro.",
      );

      const { data: reviewEvent, error: eventError } = await supabase.rpc("agent_read_event", {
        p_event_id: evidence.review_event_id,
      });
      if (eventError) throw eventError;

      assertMatch(
        reviewEvent?.event_id === evidence.review_event_id &&
        reviewEvent?.task_id === TASK_ID &&
        reviewEvent?.event_type === "decision",
        "El evento de revisión no corresponde a la tarea aceptada.",
      );

      const details = reviewEvent.details ?? {};
      const refs = reviewEvent.source_refs ?? {};
      assertMatch(
        details.decision === "accept" &&
        details.status === "completed" &&
        details.report_batch_id === REPORT_BATCH_ID &&
        details.report_sha256 === evidence.sha256 &&
        details.integrity_level === "sha256_verified" &&
        details.reviewer_agent_key === evidence.reviewer_agent_key &&
        details.reviewer_principal_id === evidence.reviewer_principal_id &&
        details.reviewer_connection_id === evidence.reviewer_connection_id &&
        details.reviewed_at === evidence.reviewed_at &&
        details.submitter_agent_key === evidence.submitter_agent_key &&
        details.submitter_principal_id === evidence.submitter_principal_id &&
        refs.reviewed_batch_id === REPORT_BATCH_ID &&
        refs.reviewed_report_sha256 === evidence.sha256,
        "Los metadatos del evento de decisión no coinciden con el recibo de evidencia.",
      );

      const safePacket = {
        schema_version: 1,
        readback_status: "verified",
        provenance: "authenticated_bridge_rpc_readback",
        bridge_project_ref: "qlquioytgeaokppljocr",
        reader: {
          agent_key: actor.principal.agent_key,
          role_key: actor.principal.role_key,
          principal_id: actor.principal.principal_id,
          connection_id: actor.connection?.connection_id ?? null,
        },
        task: {
          task_id: task.task_id,
          status: task.status,
        },
        report: {
          report_batch_id: evidence.report_batch_id,
          batch_status: evidence.batch_status,
          part_count: evidence.part_count,
          expected_parts: evidence.expected_parts,
          report_bytes: evidence.report_bytes,
          report_chars: evidence.report_chars,
          sha256: evidence.sha256,
          integrity_level: evidence.integrity_level,
        },
        review: {
          decision: evidence.decision,
          review_event_id: evidence.review_event_id,
          review_event_created_at: evidence.review_event_created_at,
          review_activity_id: evidence.review_activity_id,
          review_activity_outcome: evidence.review_activity_outcome,
          reviewer_agent_key: evidence.reviewer_agent_key,
          reviewer_principal_id: evidence.reviewer_principal_id,
          reviewer_connection_id: evidence.reviewer_connection_id,
          reviewed_at: evidence.reviewed_at,
          submitter_agent_key: evidence.submitter_agent_key,
          submitter_principal_id: evidence.submitter_principal_id,
          submitter_connection_id: evidence.submitter_connection_id,
        },
        checks: {
          authenticated_identity: true,
          coordinator_role_and_capabilities: true,
          task_read_rpc: true,
          accepted_report_metadata_rpc: true,
          manifest_parts_rehashed_server_side: true,
          review_event_read_rpc: true,
          event_metadata_matches: true,
          report_body_returned: false,
          coordinator_receipt_written: false,
        },
        provenance_note:
          "Bridge authenticated RPCs verified the stored accepted report, event and reviewer activity. This is not a cryptographic Coordinator-to-Bridge origin attestation.",
      };

      setResult(safePacket);
    } catch (readError) {
      setError(readError?.message || "No se pudo completar la lectura autenticada.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void runReadback();
  }, [runReadback]);

  async function copyPacket() {
    if (!result) return;
    try {
      await navigator.clipboard.writeText(JSON.stringify(result, null, 2));
      setCopyNotice("Paquete copiado. Pegalo en el chat para continuar la validación del recibo.");
    } catch {
      setCopyNotice("No se pudo copiar automáticamente. Seleccioná y copiá el JSON mostrado.");
    }
  }

  async function signOut() {
    await supabase.auth.signOut({ scope: "local" });
    window.location.replace("/login?next=%2Freceipt-readback");
  }

  return (
    <main className="page-shell">
      <section className="panel">
        <p className="eyebrow">SCRAPERCREATOR / EVIDENCIA DE ACEPTACIÓN</p>
        <h1>Lectura autenticada del Bridge</h1>
        <p className="muted">
          Esta pantalla verifica una aceptación histórica con la sesión Supabase real.
          Sólo devuelve IDs, hash, tamaños y atribución de revisión; nunca trae el cuerpo
          del informe y no escribe el recibo en Coordinator.
        </p>

        {identity && (
          <p className="notice">
            Sesión: {identity.principal.agent_key} · {identity.principal.role_key}
          </p>
        )}
        {loading && <p className="muted" role="status">Verificando tarea, manifiesto y evento de revisión…</p>}
        {error && <p className="error" role="alert">{error}</p>}
        {result && (
          <>
            <p className="notice">
              Evidencia verificada. El informe sigue almacenado únicamente en Bridge.
              Todavía no se creó ningún recibo en Coordinator.
            </p>
            <pre className="break-all" style={{ whiteSpace: "pre-wrap", overflowWrap: "anywhere" }}>
              {JSON.stringify(result, null, 2)}
            </pre>
            <div className="actions">
              <button type="button" onClick={() => void copyPacket()}>
                Copiar paquete verificado
              </button>
            </div>
            {copyNotice && <p className="muted" role="status">{copyNotice}</p>}
          </>
        )}
        <div className="actions">
          <button className="secondary" type="button" disabled={loading} onClick={() => void runReadback()}>
            {loading ? "Verificando…" : "Volver a verificar"}
          </button>
          <span className="action-spacer" />
          <button className="secondary" type="button" onClick={() => void signOut()}>
            Cerrar sesión
          </button>
        </div>
        <a className="text-link" href="/identity">Verificar identidad</a>
      </section>
    </main>
  );
}
