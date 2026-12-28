import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { supabase } from "./supabase.js";
import "./free-bridge.css";

const requestId = () => crypto.randomUUID();
const hasCapability = (actor, capability) => (actor?.capabilities ?? []).includes(capability);

// Keep report submissions comfortably below the database 16 KiB JSONB limit.
const MAX_REPORT_CHARS = 5000;
const MAX_DETAILS_BYTES = 15000;

function formatError(error) {
  return error?.message || "La operación no pudo completarse.";
}

async function readTaskSpecification(task) {
  const eventId = task?.source_refs?.execution_spec_event_id;
  if (!eventId) return { data: null, error: null };

  const { data, error } = await supabase.rpc("agent_read_event", {
    p_event_id: eventId,
  });
  if (error) return { data: null, error };
  if (
    data?.task_id !== task?.task_id ||
    typeof data?.details?.full_task_prompt !== "string" ||
    !data.details.full_task_prompt.trim()
  ) {
    return {
      data: null,
      error: new Error("La especificación completa no coincide con la tarea asignada o no está disponible."),
    };
  }
  return { data, error: null };
}

function buildAgentPrompt(actor, task, packet, taskSpec) {
  const identity = actor?.principal ?? {};
  const taskData = packet?.task ?? task ?? {};
  const fullTaskPrompt = taskSpec?.details?.full_task_prompt;
  return [
    "Actuás como un agente independiente dentro de SCRAPERCREATOR.",
    `Identidad operativa: ${identity.display_name ?? identity.agent_key ?? "Agente"} (${identity.agent_key ?? "sin clave"}).`,
    `Rol asignado: ${identity.role_key ?? "sin rol"}.`,
    `Tarea: ${taskData.task_id ?? task?.task_id ?? "sin identificador"} — ${taskData.title ?? task?.title ?? "Sin título"}.`,
    "",
    "INSTRUCCIONES OBLIGATORIAS:",
    "1. Trabajá únicamente sobre el objetivo y los criterios de aceptación de esta tarea.",
    "2. No afirmes que modificaste Supabase, GitHub, archivos ni otros sistemas si no realizaste realmente esa acción.",
    "3. Este chat de ChatGPT Free NO está autenticado en Supabase ni en la consola. No intentes ejecutar SQL/RPC, abrir sitios externos, usar TinyFish/TinyFish u otros navegadores/agentes, ni solicitar contraseñas. El humano opera la consola desde el navegador.",
    "4. No intentes reclamar la tarea desde este chat. El claim y la lectura de la especificación los realiza la consola autenticada antes de copiarte este prompt.",
    "5. Al terminar, devolvé aquí el informe completo con resultado, trabajo realizado, evidencia verificable, bloqueos y próximo paso. No inventes UUID ni afirmes haber guardado el informe.",
    "6. No incluyas contraseñas, tokens, claves privadas ni otros secretos en el informe.",
    "7. No marques como completada una tarea. El humano/REY registrará el informe desde la consola y solo entonces se verificará el cierre.",
    "",
    "PAQUETE DE INICIO COMPARTIDO (fuente de verdad para esta tarea):",
    JSON.stringify(packet, null, 2),
    "",
    "ESPECIFICACIÓN COMPLETA DE LA TAREA:",
    typeof fullTaskPrompt === "string" && fullTaskPrompt.trim()
      ? fullTaskPrompt
      : "Esta tarea no tiene una especificación extendida referenciada. Usá el objetivo y criterio de aceptación del paquete.",
    "",
    "FLUJO DE DEVOLUCIÓN:",
    "Entregá el informe en esta conversación. El operador humano copiará tu respuesta completa y la pegará en el formulario de la consola SCRAPERCREATOR que ya tiene la sesión Supabase autenticada. La consola registrará la escritura bajo el connection_id del operador. No necesitás ni debés acceder a las credenciales del navegador.",
  ].join("\n");
}

export default function FreeBridgePage() {
  const [actor, setActor] = useState(null);
  const [tasks, setTasks] = useState([]);
  const [active, setActive] = useState(null);
  const [booting, setBooting] = useState(true);
  const [loadingTasks, setLoadingTasks] = useState(false);
  const [working, setWorking] = useState(false);
  const [notice, setNotice] = useState("");
  const [error, setError] = useState("");
  const [summary, setSummary] = useState("");
  const [report, setReport] = useState("");
  const [nextAction, setNextAction] = useState("");
  const [reportStatus, setReportStatus] = useState("in_progress");
  const renewLock = useRef(false);

  const storageKey = useMemo(
    () => actor?.principal?.agent_key ? `scrapercreator-free-active:${actor.principal.agent_key}` : null,
    [actor],
  );

  const loadTasks = useCallback(async () => {
    setLoadingTasks(true);
    const { data, error: rpcError } = await supabase.rpc("agent_list_claimable_tasks", {
      p_limit: 30,
    });
    setLoadingTasks(false);
    if (rpcError) {
      setTasks([]);
      setError(formatError(rpcError));
      return;
    }
    setTasks(Array.isArray(data) ? data : []);
  }, []);

  const renewLease = useCallback(async (showNotice = false) => {
    if (!active || renewLock.current) return;
    renewLock.current = true;
    const { data, error: rpcError } = await supabase.rpc("agent_renew_task_lease", {
      p_task_id: active.task.task_id,
      p_lease_generation: active.lease_generation,
      p_request_id: requestId(),
    });
    renewLock.current = false;
    if (rpcError) {
      setNotice(`No se pudo renovar el lease. Puede haber vencido: ${formatError(rpcError)}`);
      return;
    }
    const updated = { ...active, expires_at: data?.expires_at ?? active.expires_at };
    setActive(updated);
    try {
      if (storageKey) localStorage.setItem(storageKey, JSON.stringify({
        task_id: updated.task.task_id,
        lease_generation: updated.lease_generation,
      }));
    } catch {
      // The active page state remains usable even if browser storage is disabled.
    }
    if (showNotice) setNotice("Lease renovado. La tarea sigue reservada para esta identidad.");
  }, [active, storageKey]);

  useEffect(() => {
    let alive = true;
    async function boot() {
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (!alive) return;
      if (userError || !userData.user) {
        const next = `${window.location.pathname}${window.location.search}`;
        window.location.replace(`/login?next=${encodeURIComponent(next || "/bridge")}`);
        return;
      }

      const { data: identity, error: identityError } = await supabase.rpc("agent_whoami");
      if (!alive) return;
      if (identityError) {
        setError(`La cuenta inició sesión, pero no tiene una identidad activa en SCRAPERCREATOR: ${formatError(identityError)}`);
        setBooting(false);
        return;
      }
      setActor(identity);

      let saved = null;
      try {
        const raw = localStorage.getItem(`scrapercreator-free-active:${identity.principal.agent_key}`);
        saved = raw ? JSON.parse(raw) : null;
      } catch {
        saved = null;
      }

      if (saved?.task_id && Number.isInteger(saved.lease_generation)) {
        const { data: renewed, error: leaseError } = await supabase.rpc("agent_renew_task_lease", {
          p_task_id: saved.task_id,
          p_lease_generation: saved.lease_generation,
          p_request_id: requestId(),
        });
        if (!leaseError) {
          const [taskResult, packetResult] = await Promise.all([
            supabase.rpc("agent_read_task", { p_task_id: saved.task_id }),
            supabase.rpc("agent_startup_packet", { p_task_id: saved.task_id }),
          ]);
          if (!taskResult.error && !packetResult.error) {
            const specResult = await readTaskSpecification(taskResult.data);
            setActive({
              task: taskResult.data,
              packet: packetResult.data,
              taskSpec: specResult.data,
              specError: specResult.error?.message ?? "",
              lease_generation: saved.lease_generation,
              expires_at: renewed?.expires_at,
            });
            if (specResult.error) {
              setError(`La tarea se recuperó, pero no se pudo cargar su especificación completa: ${formatError(specResult.error)}`);
            }
            setNotice("Se recuperó tu tarea activa y se renovó su reserva.");
          }
        } else {
          try { localStorage.removeItem(`scrapercreator-free-active:${identity.principal.agent_key}`); } catch {}
          setNotice("La reserva anterior venció o fue liberada. Elegí una nueva tarea.");
        }
      }

      await loadTasks();
      if (alive) setBooting(false);
    }
    void boot();
    return () => { alive = false; };
  }, [loadTasks]);

  useEffect(() => {
    if (!active) return undefined;
    const timer = window.setInterval(() => { void renewLease(false); }, 120000);
    const onVisible = () => {
      if (document.visibilityState === "visible") void renewLease(false);
    };
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [active?.task?.task_id, active?.lease_generation, renewLease]);

  async function claimTask(task) {
    setWorking(true);
    setError("");
    setNotice("");
    const { data: claim, error: claimError } = await supabase.rpc("agent_claim_task", {
      p_task_id: task.task_id,
      p_request_id: requestId(),
    });
    if (claimError || !claim?.claimed) {
      setError(formatError(claimError) || "La tarea ya no está disponible.");
      setWorking(false);
      await loadTasks();
      return;
    }

    const [taskResult, packetResult] = await Promise.all([
      supabase.rpc("agent_read_task", { p_task_id: task.task_id }),
      supabase.rpc("agent_startup_packet", { p_task_id: task.task_id }),
    ]);
    const specResult = taskResult.error
      ? { data: null, error: null }
      : await readTaskSpecification(taskResult.data);
    if (taskResult.error || packetResult.error || specResult.error) {
      const { error: releaseError } = await supabase.rpc("agent_release_task_lease", {
        p_task_id: task.task_id,
        p_lease_generation: Number(claim.lease_generation),
        p_request_id: requestId(),
      });
      const failure = taskResult.error || packetResult.error || specResult.error;
      setError(`${formatError(failure)}${releaseError ? ` No se pudo liberar la reserva: ${formatError(releaseError)}` : " La reserva fallida fue liberada."}`);
      setWorking(false);
      return;
    }

    const next = {
      task: taskResult.data,
      packet: packetResult.data,
      taskSpec: specResult.data,
      specError: "",
      lease_generation: Number(claim.lease_generation),
      expires_at: claim.expires_at,
    };
    setActive(next);
    try {
      if (storageKey) localStorage.setItem(storageKey, JSON.stringify({
        task_id: task.task_id,
        lease_generation: next.lease_generation,
      }));
    } catch {}
    setSummary("");
    setReport("");
    setNextAction("");
    setReportStatus("in_progress");
    setNotice("Tarea reservada. Copiá el prompt y trabajá en tu chat gratuito de ChatGPT.");
    setWorking(false);
    await loadTasks();
  }

  async function copyPrompt() {
    if (!active) return;
    if (
      active.task?.source_refs?.execution_spec_event_id &&
      !active.taskSpec?.details?.full_task_prompt
    ) {
      setError(active.specError || "La especificación completa todavía no está disponible. No copies un prompt incompleto.");
      return;
    }
    const prompt = buildAgentPrompt(actor, active.task, active.packet, active.taskSpec);
    try {
      await navigator.clipboard.writeText(prompt);
      setNotice("Prompt copiado. Pegalo en la conversación de la cuenta ChatGPT Free asignada a esta identidad.");
    } catch {
      setError("El navegador no permitió copiar automáticamente. Seleccioná y copiá el texto del cuadro de prompt.");
    }
  }

  async function submitReport(event) {
    event.preventDefault();
    if (!active || working || !summary.trim() || !report.trim()) return;
    if (report.length > MAX_REPORT_CHARS) {
      setError(`El informe supera el límite de ${MAX_REPORT_CHARS.toLocaleString("es-AR")} caracteres por envío.`);
      return;
    }
    setWorking(true);
    setError("");
    setNotice("");

    const eventType = reportStatus === "blocked"
      ? "blocker"
      : reportStatus === "completed" ? "test_result" : "progress";
    const refs = {
      transport: "human_operator",
      handoff: "manual_chatgpt_free",
      task_id: active.task.task_id,
    };
    const reportDetails = {
      report: report.trim(),
      submitted_via: "scrapercreator_free_bridge",
      next_action: nextAction.trim(),
      handoff: "manual_copy_paste",
    };
    const reportDetailsBytes = new TextEncoder().encode(JSON.stringify(reportDetails)).length;
    if (reportDetailsBytes > MAX_DETAILS_BYTES) {
      setError("El informe es demasiado grande para un envío seguro. Reducí su extensión o dividilo en dos entregas.");
      setWorking(false);
      return;
    }

    const { error: eventError } = await supabase.rpc("agent_append_event", {
      p_event_type: eventType,
      p_summary: summary.trim().slice(0, 2000),
      p_details: reportDetails,
      p_task_id: active.task.task_id,
      p_lease_generation: active.lease_generation,
      p_source_refs: refs,
      p_tags: ["free_bridge", "manual_handoff"],
      p_request_id: requestId(),
    });
    if (eventError) {
      setError(`No se guardó el informe: ${formatError(eventError)}`);
      setWorking(false);
      return;
    }

    let checkpointWarning = "";
    if (hasCapability(actor, "memory.checkpoint.write")) {
      const { error: checkpointError } = await supabase.rpc("agent_save_checkpoint", {
        p_checkpoint: {
          active_task_id: active.task.task_id,
          status: reportStatus,
          summary: summary.trim().slice(0, 3500),
          next_action: nextAction.trim() || "REY debe revisar el informe y definir la siguiente acción.",
          completed_since_last: reportStatus === "completed" ? summary.trim().slice(0, 1000) : "",
          blockers: reportStatus === "blocked" ? [summary.trim().slice(0, 500)] : [],
          open_loops: [],
          project_snapshot: { handoff: "manual_chatgpt_free", submitted_at: new Date().toISOString() },
          source_refs: refs,
        },
        p_lease_generation: active.lease_generation,
        p_request_id: requestId(),
      });
      if (checkpointError) checkpointWarning = ` El evento quedó guardado, pero el checkpoint no: ${formatError(checkpointError)}`;
    }

    if (reportStatus !== "in_progress") {
      const { error: statusError } = await supabase.rpc("agent_update_task_status", {
        p_task_id: active.task.task_id,
        p_status: reportStatus,
        p_blocker: reportStatus === "blocked" ? summary.trim().slice(0, 1000) : null,
        p_lease_generation: active.lease_generation,
        p_request_id: requestId(),
      });
      if (statusError) {
        setNotice(`El informe sí quedó registrado, pero no se pudo cambiar el estado de la tarea: ${formatError(statusError)}.${checkpointWarning}`);
        setWorking(false);
        return;
      }
      try { if (storageKey) localStorage.removeItem(storageKey); } catch {}
      setActive(null);
      setNotice(`Informe registrado y tarea ${reportStatus === "completed" ? "completada" : "bloqueada"}.${checkpointWarning}`);
    } else {
      setNotice(`Informe registrado en la memoria compartida.${checkpointWarning}`);
      await renewLease(false);
    }

    setSummary("");
    setReport("");
    setNextAction("");
    setWorking(false);
    await loadTasks();
  }

  async function releaseTask() {
    if (!active || working) return;
    setWorking(true);
    const { error: releaseError } = await supabase.rpc("agent_release_task_lease", {
      p_task_id: active.task.task_id,
      p_lease_generation: active.lease_generation,
      p_request_id: requestId(),
    });
    if (releaseError) {
      setError(formatError(releaseError));
    } else {
      try { if (storageKey) localStorage.removeItem(storageKey); } catch {}
      setActive(null);
      setNotice("Reserva liberada. La tarea volvió a estar disponible según sus dependencias y estado.");
    }
    setWorking(false);
    await loadTasks();
  }

  async function signOut() {
    await supabase.auth.signOut();
    window.location.replace("/login");
  }

  if (booting) {
    return <main className="page-shell"><section className="panel"><h1>Abriendo la consola Free</h1><p className="muted">Verificando tu identidad y recuperando la tarea activa.</p></section></main>;
  }

  if (!actor) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / FREE BRIDGE</p>
          <h1>Esta cuenta no tiene una identidad activa</h1>
          <p role="alert" className="error">{error}</p>
          <p className="muted">La cuenta de la consola debe ser vinculada previamente a un agente por un administrador. No se permite autoasignar roles.</p>
          <button type="button" onClick={() => void signOut()}>Cerrar sesión</button>
        </section>
      </main>
    );
  }

  const promptText = active ? buildAgentPrompt(actor, active.task, active.packet, active.taskSpec) : "";

  return (
    <main className="free-bridge-shell">
      <header className="free-bridge-header">
        <div>
          <p className="eyebrow">SCRAPERCREATOR / FREE BRIDGE</p>
          <h1>Consola de agentes</h1>
          <p className="muted">Coordiná varias identidades independientes con cuentas ChatGPT Free mediante copia y pegado entre cada conversación y esta consola.</p>
        </div>
        <div className="identity-card">
          <strong>{actor.principal.display_name}</strong>
          <span>{actor.principal.agent_key} · {actor.principal.role_key}</span>
          <button className="secondary" type="button" onClick={() => void signOut()}>Salir</button>
        </div>
      </header>

      <section className="free-bridge-explainer">
        <strong>Cómo funciona con ChatGPT Free</strong>
        <p>La consola administra identidad, memoria compartida y reservas. Copiás el paquete a la conversación de ChatGPT Free y pegás su informe aquí. No requiere MCP personalizado, GPT a medida ni API paga.</p>
      </section>

      {error && <p className="bridge-error" role="alert">{error}</p>}
      {notice && <p className="bridge-notice" role="status">{notice}</p>}

      {active ? (
        <section className="bridge-card">
          <div className="bridge-card-heading">
            <div>
              <p className="eyebrow">TAREA RESERVADA</p>
              <h2>{active.task.title ?? active.task.task_id}</h2>
              <p className="muted">{active.task.task_id} · lease #{active.lease_generation}</p>
            </div>
            <div className="bridge-card-actions">
              <button type="button" className="secondary" onClick={() => void renewLease(true)} disabled={working}>Renovar reserva</button>
              <button type="button" className="secondary" onClick={() => void releaseTask()} disabled={working}>Liberar tarea</button>
            </div>
          </div>

          <div className="task-facts">
            <div><span>Objetivo</span><p>{active.task.objective || "No especificado"}</p></div>
            <div><span>Criterio de aceptación</span><p>{active.task.acceptance_gate || "No especificado"}</p></div>
            <div><span>Próxima acción</span><p>{active.task.next_action || "No especificada"}</p></div>
          </div>

          <div className="prompt-panel">
            <div className="prompt-heading">
              <div><strong>Prompt listo para ChatGPT Free</strong><span>Incluye identidad, paquete de inicio y especificación completa leída por la sesión autenticada del navegador.</span></div>
              <button
                type="button"
                onClick={() => void copyPrompt()}
                disabled={Boolean(active.task?.source_refs?.execution_spec_event_id && !active.taskSpec?.details?.full_task_prompt)}
              >Copiar prompt</button>
            </div>
            <textarea readOnly value={promptText} rows={12} aria-label="Prompt de tarea" />
          </div>

          <form className="report-form" onSubmit={submitReport}>
            <h3>Devolver el resultado a la memoria compartida</h3>
            <label htmlFor="report-status">Estado informado</label>
            <select id="report-status" value={reportStatus} onChange={event => setReportStatus(event.target.value)}>
              <option value="in_progress">Avance / resultado parcial</option>
              <option value="completed" disabled={!hasCapability(actor, "task.status.update")}>Completada</option>
              <option value="blocked" disabled={!hasCapability(actor, "task.status.update")}>Bloqueada</option>
            </select>
            <label htmlFor="report-summary">Resumen verificable</label>
            <input id="report-summary" value={summary} onChange={event => setSummary(event.target.value)} maxLength={600} required placeholder="Qué se hizo o qué resultado se obtuvo" />
            <label htmlFor="report-body">Informe devuelto por ChatGPT</label>
            <textarea id="report-body" value={report} onChange={event => setReport(event.target.value)} maxLength={MAX_REPORT_CHARS} rows={8} required placeholder="Pegá aquí la respuesta completa del agente..." />
            <span className="muted">{report.length.toLocaleString("es-AR")} / {MAX_REPORT_CHARS.toLocaleString("es-AR")} caracteres</span>
            <label htmlFor="report-next">Próximo paso recomendado</label>
            <input id="report-next" value={nextAction} onChange={event => setNextAction(event.target.value)} maxLength={1000} placeholder="Qué debería hacer el siguiente agente" />
            <div className="report-footer">
              <span>La escritura queda atribuida a {actor.principal.agent_key} y protegida por el lease vigente.</span>
              <button type="submit" disabled={working || !summary.trim() || !report.trim()}>{working ? "Guardando…" : "Guardar informe"}</button>
            </div>
          </form>
        </section>
      ) : (
        <section className="bridge-card">
          <div className="bridge-card-heading">
            <div>
              <p className="eyebrow">COLA COMPARTIDA</p>
              <h2>Tareas disponibles</h2>
              <p className="muted">Cada identidad puede reservar una tarea. El servidor impide que dos agentes mantengan el mismo lease activo.</p>
            </div>
            <button className="secondary" type="button" onClick={() => void loadTasks()} disabled={loadingTasks}>{loadingTasks ? "Actualizando…" : "Actualizar"}</button>
          </div>
          {tasks.length ? (
            <div className="task-list">
              {tasks.map(task => (
                <article className="task-row" key={task.task_id}>
                  <div>
                    <div className="task-title">{task.title}</div>
                    <div className="task-id">{task.task_id} · prioridad {task.priority}</div>
                    <p>{task.objective || "Sin objetivo detallado"}</p>
                    <span className="task-acceptance">Aceptación: {task.acceptance_gate || "No especificada"}</span>
                  </div>
                  <button type="button" onClick={() => void claimTask(task)} disabled={working}>{working ? "Reservando…" : "Tomar tarea"}</button>
                </article>
              ))}
            </div>
          ) : (
            <p className="muted">{loadingTasks ? "Consultando la cola…" : "No hay tareas disponibles para esta identidad o su rol no tiene permiso para reservarlas."}</p>
          )}
        </section>
      )}

      <footer className="bridge-footer">
        <span>Memoria compartida: Supabase · Identidad: autenticada · Transporte: operador humano con ChatGPT Free</span>
        <a href="/login?next=%2Fbridge">Cambiar identidad</a>
      </footer>
    </main>
  );
}
