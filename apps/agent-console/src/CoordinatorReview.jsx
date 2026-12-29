import { useCallback, useEffect, useState } from "react";
import { supabase } from "./supabase.js";
import "./coordinator-review.css";

const hasCapability = (actor, capability) =>
  Array.isArray(actor?.capabilities) && actor.capabilities.includes(capability);

function formatError(error) {
  const message = error?.message || "La operación no pudo completarse.";
  if (message.includes("insufficient_privilege") || message.includes("42501")) {
    return "Esta identidad no tiene autorización para consultar la cola de revisión.";
  }
  return message;
}

function formatDate(value) {
  if (!value) return "Sin registro";
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? "Fecha desconocida" : date.toLocaleString("es-AR");
}

export default function CoordinatorReviewPage() {
  const [actor, setActor] = useState(null);
  const [tasks, setTasks] = useState([]);
  const [selectedTask, setSelectedTask] = useState(null);
  const [reportBatch, setReportBatch] = useState(null);
  const [reason, setReason] = useState("");
  const [booting, setBooting] = useState(true);
  const [loadingQueue, setLoadingQueue] = useState(false);
  const [loadingReport, setLoadingReport] = useState(false);
  const [working, setWorking] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");

  const refreshQueue = useCallback(async () => {
    setLoadingQueue(true);
    setError("");
    const { data, error: rpcError } = await supabase.rpc("agent_list_submitted_tasks", {
      p_limit: 50,
    });
    setLoadingQueue(false);
    if (rpcError) {
      setTasks([]);
      setError(formatError(rpcError));
      return;
    }
    const nextTasks = Array.isArray(data?.tasks) ? data.tasks : [];
    setTasks(nextTasks);
    if (selectedTask) {
      const refreshed = nextTasks.find((item) => item.task_id === selectedTask.task_id);
      if (!refreshed) {
        setSelectedTask(null);
        setReportBatch(null);
        setReason("");
      } else {
        setSelectedTask(refreshed);
      }
    }
  }, [selectedTask]);

  useEffect(() => {
    let active = true;

    async function boot() {
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (!active) return;
      if (userError || !userData.user) {
        window.location.replace("/login?next=%2Freview");
        return;
      }

      const { data, error: identityError } = await supabase.rpc("agent_whoami");
      if (!active) return;
      if (identityError || data?.authenticated !== true || !data?.principal?.agent_key) {
        setError("La sesión existe, pero no se pudo resolver una identidad SCRAPERCREATOR activa.");
        setBooting(false);
        return;
      }

      setActor(data);
      if (!hasCapability(data, "task.review.read")) {
        setBooting(false);
        return;
      }

      const { data: queue, error: queueError } = await supabase.rpc("agent_list_submitted_tasks", {
        p_limit: 50,
      });
      if (!active) return;
      if (queueError) {
        setError(formatError(queueError));
      } else {
        setTasks(Array.isArray(queue?.tasks) ? queue.tasks : []);
      }
      setBooting(false);
    }

    void boot();
    const { data: authListener } = supabase.auth.onAuthStateChange((event) => {
      if (event === "SIGNED_OUT" || event === "USER_DELETED") {
        window.location.replace("/login?next=%2Freview");
      }
    });

    return () => {
      active = false;
      authListener.subscription.unsubscribe();
    };
  }, []);

  async function openReport(task) {
    if (!task?.report_batch_id || loadingReport || working) return;
    setSelectedTask(task);
    setReportBatch(null);
    setReason("");
    setLoadingReport(true);
    setError("");
    setNotice("");

    const { data, error: rpcError } = await supabase.rpc("agent_read_report_batch", {
      p_task_id: task.task_id,
      p_report_batch_id: task.report_batch_id,
    });

    setLoadingReport(false);
    if (rpcError) {
      setError(formatError(rpcError));
      return;
    }
    setReportBatch(data);
  }

  async function decide(decision) {
    if (!selectedTask || !reportBatch || working) return;
    const returnForRevision = decision === "return_for_revision";
    const trimmedReason = reason.trim();

    if (returnForRevision && !trimmedReason) {
      setError("Es obligatorio explicar qué debe corregir el agente.");
      return;
    }
    if (returnForRevision && trimmedReason.length > 1500) {
      setError("El motivo no puede superar los 1.500 caracteres.");
      return;
    }

    const prompt = returnForRevision
      ? `Devolver ${selectedTask.task_id} a ${selectedTask.submitter_agent_key} para revisión con el motivo indicado?`
      : `Aceptar el informe de ${selectedTask.task_id} y marcar la tarea como completed?`;
    if (!window.confirm(prompt)) return;

    setWorking(true);
    setError("");
    setNotice("");

    const { data, error: rpcError } = await supabase.rpc("agent_review_submitted_task", {
      p_task_id: selectedTask.task_id,
      p_report_batch_id: selectedTask.report_batch_id,
      p_decision: decision,
      p_reason: trimmedReason || null,
      p_request_id: crypto.randomUUID(),
    });

    setWorking(false);
    if (rpcError) {
      setError(formatError(rpcError));
      return;
    }

    setNotice(
      returnForRevision
        ? `Entrega devuelta a ${data?.submitter_agent_key ?? "su agente"} para corrección. La evidencia original quedó preservada.`
        : "Informe aceptado. La tarea pasó a completed y sus dependencias ya pueden continuar.",
    );
    setSelectedTask(null);
    setReportBatch(null);
    setReason("");
    await refreshQueue();
  }

  async function signOut() {
    await supabase.auth.signOut({ scope: "local" });
    window.location.replace("/login?next=%2Freview");
  }

  if (booting) {
    return (
      <main className="page-shell">
        <section className="panel">
          <h1>Abriendo la cola de revisión</h1>
          <p className="muted">Verificando la identidad y sus capacidades de coordinación.</p>
        </section>
      </main>
    );
  }

  if (!actor) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / REVISIÓN</p>
          <h1>No se pudo validar la identidad</h1>
          <p className="error" role="alert">{error}</p>
          <a className="text-link" href="/login?next=%2Freview">Volver a ingresar</a>
        </section>
      </main>
    );
  }

  if (!hasCapability(actor, "task.review.read")) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / REVISIÓN</p>
          <h1>Acceso restringido</h1>
          <p className="muted">
            La identidad <strong>{actor.principal.agent_key}</strong> no tiene la capacidad
            <code> task.review.read</code>. Los workers pueden entregar informes, pero no
            consultar la cola ni aceptar o devolver resultados.
          </p>
          {error && <p className="error" role="alert">{error}</p>}
          <div className="actions">
            <a className="text-link" href="/bridge">Volver a la consola de tareas</a>
            <span className="action-spacer" />
            <button className="secondary" type="button" onClick={() => void signOut()}>Cerrar sesión</button>
          </div>
        </section>
      </main>
    );
  }

  const canDecide = hasCapability(actor, "task.review.decide");
  const canAccept = canDecide && hasCapability(actor, "task.status.accept");

  return (
    <main className="review-shell">
      <header className="review-header">
        <div>
          <p className="eyebrow">SCRAPERCREATOR / COORDINACIÓN</p>
          <h1>Cola de revisión</h1>
          <p className="muted">
            Revisá el informe completo antes de aceptar o devolver una tarea.
            Las decisiones se registran con la identidad autenticada del coordinador.
          </p>
        </div>
        <div className="review-identity">
          <strong>{actor.principal.display_name}</strong>
          <span>{actor.principal.agent_key} · {actor.principal.role_key}</span>
          <a className="text-link" href="/bridge">Consola de tareas</a>
          {hasCapability(actor, "task.dispatch") && (
            <a className="text-link" href="/dispatch">Despachar tareas</a>
          )}
          <button className="secondary" type="button" onClick={() => void signOut()}>Salir</button>
        </div>
      </header>

      {error && <p className="review-error" role="alert">{error}</p>}
      {notice && <p className="review-notice" role="status">{notice}</p>}

      <section className="review-card">
        <div className="review-section-heading">
          <div>
            <p className="eyebrow">ENTREGAS PENDIENTES</p>
            <h2>{tasks.length} {tasks.length === 1 ? "tarea" : "tareas"} para revisar</h2>
          </div>
          <button className="secondary" type="button" disabled={loadingQueue || working} onClick={() => void refreshQueue()}>
            {loadingQueue ? "Actualizando…" : "Actualizar cola"}
          </button>
        </div>

        {tasks.length ? (
          <div className="review-task-list">
            {tasks.map((task) => (
              <article className={selectedTask?.task_id === task.task_id ? "review-task active" : "review-task"} key={task.task_id}>
                <div className="review-task-main">
                  <strong>{task.title || task.task_id}</strong>
                  <span className="review-task-id">{task.task_id} · prioridad {task.priority}</span>
                  <p>{task.objective || "Sin objetivo detallado"}</p>
                  <div className="review-meta">
                    <span>Enviado por: <strong>{task.submitter_agent_key || "No identificado"}</strong></span>
                    <span>{formatDate(task.submitted_at)}</span>
                    <span>
                      Partes: {task.report_parts_stored ?? 0}/{task.report_parts_total ?? "?"}
                    </span>
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() => void openReport(task)}
                  disabled={!task.report_batch_id || loadingReport || working}
                >
                  {loadingReport && selectedTask?.task_id === task.task_id ? "Abriendo…" : "Abrir informe"}
                </button>
              </article>
            ))}
          </div>
        ) : (
          <p className="muted">
            {loadingQueue ? "Consultando entregas…" : "No hay entregas pendientes de revisión."}
          </p>
        )}
      </section>

      {selectedTask && (
        <section className="review-card report-review-card">
          <div className="review-section-heading">
            <div>
              <p className="eyebrow">INFORME COMPLETO</p>
              <h2>{selectedTask.title || selectedTask.task_id}</h2>
              <span className="review-task-id">{selectedTask.task_id}</span>
            </div>
            <button
              type="button"
              className="secondary"
              disabled={working}
              onClick={() => { setSelectedTask(null); setReportBatch(null); setReason(""); }}
            >
              Cerrar informe
            </button>
          </div>

          {loadingReport && <p className="muted" role="status">Reconstruyendo y validando los fragmentos del informe…</p>}

          {reportBatch && (
            <>
              <div className="report-integrity">
                <div><span>Partes verificadas</span><strong>{reportBatch.part_count}/{reportBatch.declared_parts_total}</strong></div>
                <div><span>Caracteres</span><strong>{Number(reportBatch.report_chars).toLocaleString("es-AR")}</strong></div>
                <div><span>SHA-256 calculado</span><strong className="hash-value">{reportBatch.sha256}</strong></div>
                <div><span>Nivel de integridad</span><strong>{reportBatch.integrity_level}</strong></div>
              </div>

              {reportBatch.integrity_level === "legacy_sequence_only" && (
                <p className="review-notice">
                  Este informe pertenece al formato anterior: se verificaron secuencia, cantidad y
                  orden de las partes, y se calculó un SHA-256 de lectura. No existe un hash de origen
                  guardado contra el cual comparar.
                </p>
              )}

              <pre className="review-report">{reportBatch.report}</pre>

              {canDecide ? (
                <div className="review-decision">
                  <label htmlFor="review-reason">Motivo o comentario de revisión</label>
                  <textarea
                    id="review-reason"
                    value={reason}
                    onChange={(event) => setReason(event.target.value)}
                    maxLength={1500}
                    rows={4}
                    disabled={working}
                    placeholder="Para devolver el informe, indicá qué evidencia falta o qué debe corregirse. Para aceptar, el comentario es opcional."
                  />
                  <div className="review-decision-actions">
                    <span className="muted">
                      Devolver conserva el informe y reencola la tarea para su agente original.
                      Aceptar marca completed y permite avanzar dependencias.
                    </span>
                    <div>
                      <button
                        type="button"
                        className="secondary"
                        disabled={working || !reason.trim()}
                        onClick={() => void decide("return_for_revision")}
                      >
                        {working ? "Procesando…" : "Devolver para corrección"}
                      </button>
                      {canAccept && (
                        <button
                          type="button"
                          disabled={working}
                          onClick={() => void decide("accept")}
                        >
                          {working ? "Procesando…" : "Aceptar informe"}
                        </button>
                      )}
                    </div>
                  </div>
                </div>
              ) : (
                <p className="muted">Tu identidad tiene permiso de lectura, pero no de decisión.</p>
              )}
            </>
          )}
        </section>
      )}

      <footer className="review-footer">
        <span>Acceso a la revisión protegido por capacidades Supabase y RPC de servidor.</span>
        <a href="/bridge">Volver al Bridge</a>
      </footer>
    </main>
  );
}
