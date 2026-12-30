import { useEffect, useRef, useState } from "react";
import { supabase } from "./supabase.js";
import { COORDINATOR_PROJECT_REF, readSharedContextSnapshot } from "./context-pack.js";
import "./coordinator-dispatch.css";

const hasCapability = (actor, capability) =>
  Array.isArray(actor?.capabilities) && actor.capabilities.includes(capability);

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function newDraftTask() {
  return {
    draftKey: crypto.randomUUID(),
    task_id: "",
    title: "",
    priority: "3",
    objective: "",
    acceptance_gate: "",
    next_action: "",
    assigned_agent_key: "",
    instructionsText: "Revisá el objetivo, usá el snapshot compartido como contexto de esta tarea y devolvé evidencia verificable.",
    dependenciesText: "",
  };
}

function parseDependencies(value) {
  return [...new Set(
    value.split(/[\n,]/).map((item) => item.trim()).filter(Boolean),
  )];
}

function formatError(error) {
  const message = error?.message || "La operación no pudo completarse.";
  if (message.includes("42501") || message.includes("insufficient_privilege")) {
    return "La identidad autenticada no tiene permiso para despachar tareas o el agente elegido no está habilitado.";
  }
  return message;
}

export default function CoordinatorDispatchPage() {
  const [actor, setActor] = useState(null);
  const [targets, setTargets] = useState([]);
  const [rows, setRows] = useState([newDraftTask()]);
  const [booting, setBooting] = useState(true);
  const [working, setWorking] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [lastDispatch, setLastDispatch] = useState(null);
  const [snapshotDraft, setSnapshotDraft] = useState("");
  const pendingRequest = useRef(null);

  useEffect(() => {
    let active = true;

    async function boot() {
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (!active) return;
      if (userError || !userData.user) {
        window.location.replace("/login?next=%2Fdispatch");
        return;
      }

      const { data: identity, error: identityError } = await supabase.rpc("agent_whoami");
      if (!active) return;
      if (identityError || identity?.authenticated !== true || !identity?.principal?.agent_key) {
        setError("La sesión existe, pero no se pudo validar una identidad SCRAPERCREATOR activa.");
        setBooting(false);
        return;
      }
      setActor(identity);

      if (
        identity.principal.role_key !== "coordinator" ||
        !hasCapability(identity, "task.dispatch")
      ) {
        setBooting(false);
        return;
      }

      const { data, error: targetError } = await supabase.rpc("agent_list_dispatch_targets");
      if (!active) return;
      if (targetError) {
        setError(formatError(targetError));
      } else {
        setTargets(Array.isArray(data?.targets) ? data.targets : []);
      }
      setBooting(false);
    }

    void boot();
    const { data: authListener } = supabase.auth.onAuthStateChange((event) => {
      if (event === "SIGNED_OUT" || event === "USER_DELETED") {
        window.location.replace("/login?next=%2Fdispatch");
      }
    });

    return () => {
      active = false;
      authListener.subscription.unsubscribe();
    };
  }, []);

  function updateRow(draftKey, field, value) {
    setRows((current) => current.map((row) =>
      row.draftKey === draftKey ? { ...row, [field]: value } : row
    ));
    pendingRequest.current = null;
    setLastDispatch(null);
  }

  function addRow() {
    if (rows.length >= 25) return;
    setRows((current) => [...current, newDraftTask()]);
    pendingRequest.current = null;
    setLastDispatch(null);
  }

  function removeRow(draftKey) {
    setRows((current) => current.length > 1
      ? current.filter((row) => row.draftKey !== draftKey)
      : current
    );
    pendingRequest.current = null;
    setLastDispatch(null);
  }

  function updateSnapshotDraft(value) {
    setSnapshotDraft(value);
    pendingRequest.current = null;
    setLastDispatch(null);
  }

  async function dispatchTasks(event) {
    event.preventDefault();
    if (working || !actor) return;

    let snapshotEnvelope;
    let snapshotPayload = null;
    let snapshotReference = null;
    try {
      snapshotEnvelope = JSON.parse(snapshotDraft);
    } catch {
      setError("Pegá una referencia publicada de /context o un snapshot JSON pequeño.");
      return;
    }

    const rootEventId = snapshotEnvelope?.published_snapshot_event_id;
    const rootSha = snapshotEnvelope?.published_snapshot_sha256;
    if (rootEventId || rootSha) {
      if (
        !UUID_PATTERN.test(rootEventId ?? "") ||
        !/^[0-9a-f]{64}$/.test(rootSha ?? "") ||
        snapshotEnvelope.coordinator_project_ref !== COORDINATOR_PROJECT_REF ||
        !Number.isInteger(Number(snapshotEnvelope.source_checkpoint_no)) ||
        Number(snapshotEnvelope.source_checkpoint_no) < 1
      ) {
        setError("La referencia del manifiesto publicado está incompleta o no es válida.");
        return;
      }
      snapshotReference = {
        eventId: rootEventId,
        expectedSha: rootSha,
        coordinatorRef: snapshotEnvelope.coordinator_project_ref,
        checkpointNo: Number(snapshotEnvelope.source_checkpoint_no),
      };
    } else {
      if (
        !snapshotEnvelope ||
        typeof snapshotEnvelope !== "object" ||
        Array.isArray(snapshotEnvelope) ||
        !Number.isInteger(snapshotEnvelope.source_checkpoint_no) ||
        snapshotEnvelope.source_checkpoint_no < 1 ||
        !Array.isArray(snapshotEnvelope.sources) ||
        snapshotEnvelope.sources.length < 3 ||
        !snapshotEnvelope.content ||
        typeof snapshotEnvelope.content !== "object" ||
        Array.isArray(snapshotEnvelope.content)
      ) {
        setError("El snapshot requiere checkpoint positivo, fuentes canónicas y content como objeto JSON.");
        return;
      }

      snapshotPayload = {
        snapshot_version: 1,
        source_checkpoint_no: snapshotEnvelope.source_checkpoint_no,
        sources: snapshotEnvelope.sources,
        content_utf8: JSON.stringify(snapshotEnvelope.content),
      };
      if (new TextEncoder().encode(snapshotPayload.content_utf8).length > 65536) {
        setError("El snapshot inline supera el límite de 65.536 bytes. Publicá el documento grande desde /context.");
        return;
      }
    }

    const tasks = rows.map((row) => ({
      draftKey: row.draftKey,
      task_id: row.task_id.trim(),
      title: row.title.trim(),
      priority: Number(row.priority),
      objective: row.objective.trim(),
      acceptance_gate: row.acceptance_gate.trim(),
      next_action: row.next_action.trim(),
      assigned_agent_key: row.assigned_agent_key,
      operator_instructions: row.instructionsText
        .split(/\n/)
        .map((instruction) => instruction.trim())
        .filter(Boolean),
      dependencies: parseDependencies(row.dependenciesText),
    }));

    if (tasks.some((task) =>
      !task.task_id ||
      !task.title ||
      !task.assigned_agent_key ||
      !task.objective ||
      !task.acceptance_gate ||
      task.operator_instructions.length === 0 ||
      task.operator_instructions.length > 20 ||
      task.operator_instructions.some((instruction) => instruction.length > 2000) ||
      !Number.isInteger(task.priority) ||
      task.priority < 1 ||
      task.priority > 5
    )) {
      setError("Completá ID, título, objetivo, aceptación, agente, prioridad e instrucciones válidas para cada tarea.");
      return;
    }

    const normalizedIds = tasks.map((task) => task.task_id);
    if (new Set(normalizedIds).size !== normalizedIds.length) {
      setError("No puede repetirse el ID de una tarea dentro del mismo despacho.");
      return;
    }

    const payloadKey = JSON.stringify({ snapshotPayload, snapshotReference, tasks });
    if (!pendingRequest.current || pendingRequest.current.payloadKey !== payloadKey) {
      pendingRequest.current = {
        payloadKey,
        snapshotRequestId: crypto.randomUUID(),
        dispatchRequestId: crypto.randomUUID(),
        specRequestIds: {},
        specEventIds: {},
        snapshot: null,
      };
    }

    setWorking(true);
    setError("");
    setNotice("");

    try {
      if (!pendingRequest.current.snapshot) {
        let snapshot;
        if (snapshotReference) {
          const verified = await readSharedContextSnapshot(supabase, snapshotReference);
          snapshot = {
            published: true,
            snapshot_event_id: verified.event_id,
            content_sha256: verified.content_sha256,
            source_checkpoint_no: verified.source_checkpoint_no,
            artifact_sha256: verified.artifact?.content_sha256 ?? null,
            artifact_bytes: verified.artifact?.content_bytes ?? null,
            chunk_count: verified.artifact?.chunk_count ?? 1,
          };
        } else {
          const { data, error: snapshotError } = await supabase.rpc(
            "agent_publish_shared_context_snapshot",
            {
              p_snapshot: snapshotPayload,
              p_request_id: pendingRequest.current.snapshotRequestId,
            },
          );
          if (snapshotError) throw snapshotError;
          snapshot = data;
          if (
            !snapshot?.published ||
            !UUID_PATTERN.test(snapshot.snapshot_event_id ?? "") ||
            !/^[0-9a-f]{64}$/.test(snapshot.content_sha256 ?? "")
          ) {
            throw new Error("Bridge no devolvió una referencia verificable para el snapshot publicado.");
          }
        }
        pendingRequest.current.snapshot = snapshot;
      }

      const snapshot = pendingRequest.current.snapshot;
      const preparedTasks = [];

      for (const task of tasks) {
        let specEventId = pendingRequest.current.specEventIds[task.draftKey];
        if (!specEventId) {
          const fullTaskPrompt = [
            `Tarea: ${task.task_id} — ${task.title}`,
            `Agente asignado: ${task.assigned_agent_key}`,
            `Objetivo: ${task.objective}`,
            `Criterio de aceptación: ${task.acceptance_gate}`,
            `Próxima acción: ${task.next_action || "Comenzar por el objetivo y la evidencia requerida."}`,
            "Instrucciones específicas:",
            ...task.operator_instructions.map((instruction, index) => `${index + 1}. ${instruction}`),
            "",
            `Contexto compartido: snapshot ${snapshot.snapshot_event_id}, SHA-256 del manifiesto ${snapshot.content_sha256}, checkpoint ${snapshot.source_checkpoint_no}.`,
            ...(snapshot.artifact_sha256 ? [`Documento reconstruido: SHA-256 ${snapshot.artifact_sha256}, ${snapshot.artifact_bytes} bytes, ${snapshot.chunk_count} parte(s).`] : []),
            "El prompt solo debe ser ejecutado por el operador autenticado al que Bridge asignó la tarea.",
          ].join("\n");
          const specDetails = {
            record_kind: "execution_spec",
            spec_id: task.task_id,
            version: 1,
            title: task.title,
            objective: task.objective,
            context: {
              snapshot_event_id: snapshot.snapshot_event_id,
              snapshot_sha256: snapshot.content_sha256,
              coordinator_project_ref: "dqbutacrhqqdlvcaheuh",
              source_checkpoint_no: snapshot.source_checkpoint_no,
              provenance_kind: "operator_attested",
            },
            acceptance_gate: [task.acceptance_gate],
            operator_agent_key: task.assigned_agent_key,
            operator_instructions: task.operator_instructions,
            full_task_prompt: fullTaskPrompt,
            shared_context_snapshot_event_id: snapshot.snapshot_event_id,
            shared_context_snapshot_sha256: snapshot.content_sha256,
            coordinator_project_ref: "dqbutacrhqqdlvcaheuh",
            source_checkpoint_no: snapshot.source_checkpoint_no,
          };
          if (new TextEncoder().encode(JSON.stringify(specDetails)).length > 15000) {
            setError(`La especificación de ${task.task_id} supera el límite seguro de 15.000 bytes.`);
            setWorking(false);
            return;
          }
          if (!pendingRequest.current.specRequestIds[task.draftKey]) {
            pendingRequest.current.specRequestIds[task.draftKey] = crypto.randomUUID();
          }
          const { data: spec, error: specError } = await supabase.rpc("agent_append_event", {
            p_event_type: "decision",
            p_summary: `Execution spec for ${task.task_id}`,
            p_details: specDetails,
            p_task_id: null,
            p_lease_generation: null,
            p_source_refs: {
              shared_context_snapshot_event_id: snapshot.snapshot_event_id,
              shared_context_snapshot_sha256: snapshot.content_sha256,
              coordinator_project_ref: "dqbutacrhqqdlvcaheuh",
              source_checkpoint_no: snapshot.source_checkpoint_no,
            },
            p_tags: ["execution_spec", "coordinator_dispatch"],
            p_request_id: pendingRequest.current.specRequestIds[task.draftKey],
          });
          if (specError) {
            setError(`No se pudo guardar la especificación de ${task.task_id}: ${formatError(specError)}`);
            setWorking(false);
            return;
          }
          specEventId = spec?.event_id;
          if (!UUID_PATTERN.test(specEventId ?? "")) {
            setError(`Bridge no devolvió un evento válido para la especificación de ${task.task_id}.`);
            setWorking(false);
            return;
          }
          pendingRequest.current.specEventIds[task.draftKey] = specEventId;
        }

        preparedTasks.push({
          task_id: task.task_id,
          title: task.title,
          priority: task.priority,
          objective: task.objective,
          acceptance_gate: task.acceptance_gate,
          next_action: task.next_action,
          assigned_agent_key: task.assigned_agent_key,
          dependencies: task.dependencies,
          source_refs: {
            execution_spec_event_id: specEventId,
            shared_context_snapshot_event_id: snapshot.snapshot_event_id,
            shared_context_snapshot_sha256: snapshot.content_sha256,
            coordinator_project_ref: "dqbutacrhqqdlvcaheuh",
            source_checkpoint_no: snapshot.source_checkpoint_no,
          },
        });
      }

      const { data, error: rpcError } = await supabase.rpc("agent_dispatch_tasks", {
        p_tasks: preparedTasks,
        p_request_id: pendingRequest.current.dispatchRequestId,
      });
      if (rpcError) {
        setError(formatError(rpcError));
        setWorking(false);
        return;
      }

      setLastDispatch({
        ...data,
        snapshot_event_id: snapshot.snapshot_event_id,
        snapshot_sha256: snapshot.content_sha256,
        source_checkpoint_no: snapshot.source_checkpoint_no,
      });
      setNotice(
        (data?.task_count ?? preparedTasks.length) +
        " tarea(s) despachada(s) en una sola operación, vinculadas al mismo snapshot inmutable. Proveniencia: operator_attested.",
      );
      pendingRequest.current = null;
      setRows([newDraftTask()]);
      setSnapshotDraft("");
    } catch (dispatchError) {
      setError(formatError(dispatchError));
    } finally {
      setWorking(false);
    }
  }

  async function signOut() {
    await supabase.auth.signOut({ scope: "local" });
    window.location.replace("/login?next=%2Fdispatch");
  }

  if (booting) {
    return (
      <main className="page-shell">
        <section className="panel">
          <h1>Abriendo el despachador</h1>
          <p className="muted">Verificando la identidad del coordinador y los agentes disponibles.</p>
        </section>
      </main>
    );
  }

  if (!actor) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / DESPACHO</p>
          <h1>No se pudo validar la identidad</h1>
          {error && <p className="error" role="alert">{error}</p>}
          <a className="text-link" href="/login?next=%2Fdispatch">Volver a ingresar</a>
        </section>
      </main>
    );
  }

  if (
    actor.principal.role_key !== "coordinator" ||
    !hasCapability(actor, "task.dispatch")
  ) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / DESPACHO</p>
          <h1>Acceso restringido</h1>
          <p className="muted">
            La identidad <strong>{actor.principal.agent_key}</strong> no tiene permiso para crear
            y asignar tareas. El despacho está limitado al rol coordinador.
          </p>
          <div className="actions">
            <a className="text-link" href="/bridge">Consola de tareas</a>
            <span className="action-spacer" />
            <button className="secondary" type="button" onClick={() => void signOut()}>Salir</button>
          </div>
        </section>
      </main>
    );
  }

  return (
    <main className="review-shell">
      <header className="review-header">
        <div>
          <p className="eyebrow">SCRAPERCREATOR / COORDINACIÓN</p>
          <h1>Despacho de tareas</h1>
          <p className="muted">
            Creá y asigná entre 1 y 25 tareas en una única operación. El Bridge valida
            los agentes, dependencias y ciclos antes de guardar cualquier tarea.
          </p>
        </div>
        <div className="review-identity">
          <strong>{actor.principal.display_name}</strong>
          <span>{actor.principal.agent_key} · {actor.principal.role_key}</span>
          <a className="text-link" href="/review">Cola de revisión</a>
          <a className="text-link" href="/bridge">Consola de tareas</a>
          <button className="secondary" type="button" onClick={() => void signOut()}>Salir</button>
        </div>
      </header>

      {error && <p className="review-error" role="alert">{error}</p>}
      {notice && <p className="review-notice" role="status">{notice}</p>}

      <section className="review-card">
        <div className="review-section-heading">
          <div>
            <p className="eyebrow">AGENTES HABILITADOS</p>
            <h2>{targets.length} agentes disponibles</h2>
          </div>
          <span className="dispatch-limit">Máximo 25 tareas por lote</span>
        </div>
        {targets.length ? (
          <div className="dispatch-target-list">
            {targets.map((target) => (
              <span className="dispatch-target" key={target.agent_key}>
                <strong>{target.display_name}</strong>
                <span>{target.agent_key} · {target.role_key}</span>
              </span>
            ))}
          </div>
        ) : (
          <p className="muted">No hay agentes activos con permiso para reclamar tareas.</p>
        )}
      </section>

      <form className="dispatch-form" onSubmit={dispatchTasks}>
        <section className="review-card dispatch-task-card">
          <div className="review-section-heading">
            <div>
              <p className="eyebrow">CONTEXTO AUTORITATIVO</p>
              <h2>Snapshot del Coordinator</h2>
            </div>
            <span className="dispatch-limit">Inmutable · compartido por lote</span>
          </div>
          <div className="dispatch-grid">
          <label className="dispatch-full">
            Snapshot JSON pequeño o referencia publicada desde /context
            <textarea
              value={snapshotDraft}
              onChange={(event) => updateSnapshotDraft(event.target.value)}
              maxLength={100000}
              rows={9}
              required
              disabled={working}
              placeholder={'{\n  "source_checkpoint_no": 177,\n  "sources": [\n    {"provider":"supabase","project_ref":"dqbutacrhqqdlvcaheuh","schema":"private","relation":"project_memory","record_key":"scrapercreator"},\n    {"provider":"supabase","project_ref":"dqbutacrhqqdlvcaheuh","schema":"private","relation":"agent_continuity_events","record_key":"EVENT_UUID","source_event_id":"EVENT_UUID"},\n    {"provider":"supabase","project_ref":"dqbutacrhqqdlvcaheuh","schema":"private","relation":"agent_continuity_checkpoints","record_key":"177"}\n  ],\n  "content": {"project_id":"SC-AI-ECOSYSTEM-001","charter":{},"methodology":{},"checkpoint":{}}\n}'}
            />
            <span className="dispatch-hint">
              Para documentos grandes, publicalos primero en <a href="/context">Publicar contexto</a>. Pegá aquí el JSON de referencia que genera esa pantalla; /dispatch verifica el manifiesto y reconstruye todas las partes antes de crear las tareas. Los snapshots inline pequeños siguen admitidos.
            </span>
          </label>
          </div>
        </section>
        {rows.map((row, index) => (
          <section className="review-card dispatch-task-card" key={row.draftKey}>
            <div className="review-section-heading">
              <div>
                <p className="eyebrow">NUEVA TAREA {index + 1}</p>
                <h2>Definición y asignación</h2>
              </div>
              <button
                className="secondary"
                type="button"
                onClick={() => removeRow(row.draftKey)}
                disabled={working || rows.length === 1}
              >
                Quitar
              </button>
            </div>

            <div className="dispatch-grid">
              <label>
                ID único
                <input
                  value={row.task_id}
                  onChange={(event) => updateRow(row.draftKey, "task_id", event.target.value)}
                  maxLength={128}
                  placeholder="SC-TAREA-001"
                  required
                  disabled={working}
                />
              </label>
              <label>
                Título
                <input
                  value={row.title}
                  onChange={(event) => updateRow(row.draftKey, "title", event.target.value)}
                  maxLength={500}
                  placeholder="Implementar verificación de ..."
                  required
                  disabled={working}
                />
              </label>
              <label>
                Prioridad (1 = más alta)
                <select
                  value={row.priority}
                  onChange={(event) => updateRow(row.draftKey, "priority", event.target.value)}
                  disabled={working}
                >
                  <option value="1">1 — Crítica</option>
                  <option value="2">2 — Alta</option>
                  <option value="3">3 — Normal</option>
                  <option value="4">4 — Baja</option>
                  <option value="5">5 — Muy baja</option>
                </select>
              </label>
              <label>
                Asignar a
                <select
                  value={row.assigned_agent_key}
                  onChange={(event) => updateRow(row.draftKey, "assigned_agent_key", event.target.value)}
                  required
                  disabled={working || !targets.length}
                >
                  <option value="">Elegí un agente</option>
                  {targets.map((target) => (
                    <option value={target.agent_key} key={target.agent_key}>
                      {target.display_name} ({target.agent_key})
                    </option>
                  ))}
                </select>
              </label>
              <label className="dispatch-full">
                Objetivo
                <textarea
                  value={row.objective}
                  onChange={(event) => updateRow(row.draftKey, "objective", event.target.value)}
                  maxLength={20000}
                  rows={3}
                  placeholder="Qué resultado concreto debe conseguir..."
                  disabled={working}
                />
              </label>
              <label className="dispatch-full">
                Instrucciones concretas para el agente (una por línea)
                <textarea
                  value={row.instructionsText}
                  onChange={(event) => updateRow(row.draftKey, "instructionsText", event.target.value)}
                  maxLength={12000}
                  rows={3}
                  placeholder="Qué debe hacer, qué debe verificar y qué no debe asumir..."
                  required
                  disabled={working}
                />
                <span className="dispatch-hint">
                  Bridge guardará la especificación completa como evento inmutable y la vinculará al snapshot y a esta identidad.
                </span>
              </label>
              <label className="dispatch-full">
                Criterio de aceptación
                <textarea
                  value={row.acceptance_gate}
                  onChange={(event) => updateRow(row.draftKey, "acceptance_gate", event.target.value)}
                  maxLength={20000}
                  rows={3}
                  placeholder="Qué evidencia permitirá aceptar la entrega..."
                  disabled={working}
                />
              </label>
              <label className="dispatch-full">
                Próxima acción esperada
                <textarea
                  value={row.next_action}
                  onChange={(event) => updateRow(row.draftKey, "next_action", event.target.value)}
                  maxLength={4000}
                  rows={2}
                  placeholder="Primer paso concreto del agente..."
                  disabled={working}
                />
              </label>
              <label className="dispatch-full">
                Dependencias (IDs separados por coma o salto de línea)
                <textarea
                  value={row.dependenciesText}
                  onChange={(event) => updateRow(row.draftKey, "dependenciesText", event.target.value)}
                  rows={2}
                  placeholder="SC-TAREA-PREVIA"
                  disabled={working}
                />
                <span className="dispatch-hint">
                  Cada dependencia debe ser una tarea existente o una tarea de este mismo lote.
                  No se permiten ciclos; el agente solo podrá reclamar cuando todas estén completed.
                </span>
              </label>
            </div>
          </section>
        ))}

        <div className="dispatch-actions">
          <button
            className="secondary"
            type="button"
            onClick={addRow}
            disabled={working || rows.length >= 25}
          >
            Agregar otra tarea
          </button>
          <button type="submit" disabled={working || !targets.length}>
            {working ? "Despachando…" : "Despachar " + rows.length + " tarea(s)"}
          </button>
        </div>
      </form>

      {lastDispatch && (
        <section className="review-card">
          <p className="eyebrow">DESPACHO REGISTRADO</p>
          <h2>{lastDispatch.task_count} tarea(s) creadas</h2>
          <p className="muted">Snapshot {lastDispatch.snapshot_event_id} · SHA-256 {lastDispatch.snapshot_sha256} · checkpoint {lastDispatch.source_checkpoint_no} · operator_attested</p>
          <div className="dispatch-result-list">
            {(lastDispatch.tasks ?? []).map((task) => (
              <div className="dispatch-result" key={task.task_id}>
                <strong>{task.title}</strong>
                <span>{task.task_id} · {task.assigned_agent_key} · prioridad {task.priority}</span>
                {task.dependencies?.length > 0 && (
                  <span>Depende de: {task.dependencies.join(", ")}</span>
                )}
              </div>
            ))}
          </div>
        </section>
      )}

      <footer className="review-footer">
        <span>Los despachos se autentican por Supabase Auth y registran evento e identidad del coordinador.</span>
        <a href="/bridge">Volver al Bridge</a>
      </footer>
    </main>
  );
}
