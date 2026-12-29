import { useEffect, useRef, useState } from "react";
import { supabase } from "./supabase.js";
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
    execution_spec_event_id: "",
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

  async function dispatchTasks(event) {
    event.preventDefault();
    if (working || !actor) return;

    const tasks = rows.map((row) => ({
      task_id: row.task_id.trim(),
      title: row.title.trim(),
      priority: Number(row.priority),
      objective: row.objective.trim(),
      acceptance_gate: row.acceptance_gate.trim(),
      next_action: row.next_action.trim(),
      assigned_agent_key: row.assigned_agent_key,
      source_refs: { execution_spec_event_id: row.execution_spec_event_id.trim() },
      dependencies: parseDependencies(row.dependenciesText),
    }));

    if (tasks.some((task) =>
      !task.task_id || !task.title || !task.assigned_agent_key ||
      !UUID_PATTERN.test(task.source_refs.execution_spec_event_id) ||
      !Number.isInteger(task.priority) || task.priority < 1 || task.priority > 5
    )) {
      setError("Completá ID, título, prioridad, agente asignado y un UUID válido del evento de ejecución almacenado en Bridge.");
      return;
    }

    const normalizedIds = tasks.map((task) => task.task_id);
    if (new Set(normalizedIds).size !== normalizedIds.length) {
      setError("No puede repetirse el ID de una tarea dentro del mismo despacho.");
      return;
    }

    const payloadKey = JSON.stringify(tasks);
    if (!pendingRequest.current || pendingRequest.current.payloadKey !== payloadKey) {
      pendingRequest.current = {
        payloadKey,
        requestId: crypto.randomUUID(),
      };
    }

    setWorking(true);
    setError("");
    setNotice("");
    const { data, error: rpcError } = await supabase.rpc("agent_dispatch_tasks", {
      p_tasks: tasks,
      p_request_id: pendingRequest.current.requestId,
    });
    setWorking(false);

    if (rpcError) {
      setError(formatError(rpcError));
      return;
    }

    setLastDispatch(data);
    setNotice(
      (data?.task_count ?? tasks.length) +
      " tarea(s) despachada(s) en una sola transacción. Las dependencias se respetarán al reclamar.",
    );
    pendingRequest.current = null;
    setRows([newDraftTask()]);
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
                ID del evento de ejecución (execution_spec_event_id)
                <input
                  value={row.execution_spec_event_id}
                  onChange={(event) => updateRow(row.draftKey, "execution_spec_event_id", event.target.value)}
                  maxLength={36}
                  placeholder="UUID del evento completo guardado en Bridge"
                  required
                  disabled={working}
                />
                <span className="dispatch-hint">
                  Este vínculo permite que ATLAS recupere el prompt íntegro desde el mismo Bridge al iniciar la tarea.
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
