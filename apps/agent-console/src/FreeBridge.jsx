import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { supabase } from "./supabase.js";
import { readSharedContextSnapshot } from "./context-pack.js";
import "./free-bridge.css";

const requestId = () => crypto.randomUUID();
const hasCapability = (actor, capability) => (actor?.capabilities ?? []).includes(capability);

// Large reports are accepted once in the UI and split into safe RPC events.
const MAX_REPORT_CHARS = 250000;
const MAX_DETAILS_BYTES = 15000;
const REPORT_CHUNK_BYTES = 8000;

function splitReportByUtf8Bytes(value, maxBytes = REPORT_CHUNK_BYTES) {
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

async function sha256Hex(value) {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, "0")).join("");
}

function formatError(error) {
  return error?.message || "La operación no pudo completarse.";
}

async function readTaskSpecification(task) {
  const refs = task?.source_refs ?? {};
  const eventId = refs.execution_spec_event_id;
  const snapshotEventId = refs.shared_context_snapshot_event_id;
  const snapshotSha = refs.shared_context_snapshot_sha256;
  const coordinatorRef = refs.coordinator_project_ref;
  const checkpointNo = refs.source_checkpoint_no;
  const hasAnySnapshotPointer = Boolean(
    snapshotEventId || snapshotSha || coordinatorRef || checkpointNo !== undefined,
  );

  if (!eventId) {
    if (hasAnySnapshotPointer) {
      return { data: null, error: new Error("La tarea contiene referencias de snapshot incompletas; no se copiará un prompt.") };
    }
    return { data: null, error: null };
  }

  const { data, error } = await supabase.rpc("agent_read_event", { p_event_id: eventId });
  if (error) return { data: null, error };

  const details = data?.details;
  const structuredInstructions = Array.isArray(details?.operator_instructions)
    && details.operator_instructions.length > 0
    && details.operator_instructions.every((instruction) =>
      typeof instruction === "string" && instruction.trim()
    );
  const structuredSpecMatches =
    details?.record_kind === "execution_spec" &&
    details?.spec_id === task?.task_id &&
    details?.operator_agent_key === task?.assigned_agent_key &&
    typeof details?.objective === "string" &&
    details.objective.trim() &&
    Array.isArray(details?.acceptance_gate) &&
    structuredInstructions;

  const eventMatchesTask =
    data?.task_id === task?.task_id ||
    (data?.task_id == null && structuredSpecMatches);
  const storedPrompt =
    typeof details?.full_task_prompt === "string" && details.full_task_prompt.trim()
      ? details.full_task_prompt
      : "";
  const completePrompt = storedPrompt || (
    structuredSpecMatches ? JSON.stringify(details, null, 2) : ""
  );

  if (
    data?.event_id !== eventId ||
    data?.event_type !== "decision" ||
    !eventMatchesTask ||
    !structuredSpecMatches ||
    !completePrompt.trim()
  ) {
    return {
      data: null,
      error: new Error("La especificación completa no coincide con la tarea asignada o no está disponible."),
    };
  }

  let sharedContextSnapshot = null;
  if (hasAnySnapshotPointer) {
    if (
      !snapshotEventId ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(snapshotEventId) ||
      !/^[0-9a-f]{64}$/.test(snapshotSha ?? "") ||
      coordinatorRef !== "dqbutacrhqqdlvcaheuh" ||
      !Number.isInteger(Number(checkpointNo)) ||
      Number(checkpointNo) < 1
    ) {
      return {
        data: null,
        error: new Error("Las referencias del snapshot compartido están incompletas o no son válidas."),
      };
    }

    try {
      sharedContextSnapshot = await readSharedContextSnapshot(supabase, {
        eventId: snapshotEventId,
        expectedSha: snapshotSha,
        coordinatorRef,
        checkpointNo: Number(checkpointNo),
      });
    } catch (snapshotError) {
      return {
        data: null,
        error: new Error(
          "No se pudo reconstruir y verificar el contexto compartido. No se copiará el prompt. " +
          (snapshotError?.message || ""),
        ),
      };
    }

    if (
      details?.shared_context_snapshot_event_id !== snapshotEventId ||
      details?.shared_context_snapshot_sha256 !== snapshotSha ||
      details?.coordinator_project_ref !== coordinatorRef ||
      String(details?.source_checkpoint_no) !== String(checkpointNo)
    ) {
      return {
        data: null,
        error: new Error("La especificación de ejecución no está vinculada al mismo snapshot de la tarea."),
      };
    }
  }

  return {
    data: {
      ...data,
      details: {
        ...details,
        full_task_prompt: completePrompt,
        ...(sharedContextSnapshot ? { shared_context_snapshot: sharedContextSnapshot } : {}),
      },
    },
    error: null,
  };
}

function buildAgentPrompt(actor, task, packet, taskSpec) {
  const identity = actor?.principal ?? {};
  const taskData = packet?.task ?? task ?? {};
  const fullTaskPrompt = taskSpec?.details?.full_task_prompt;
  const specDetails = taskSpec?.details ?? {};
  const structuredSpec = {
    record_kind: specDetails.record_kind,
    spec_id: specDetails.spec_id,
    version: specDetails.version,
    title: specDetails.title,
    objective: specDetails.objective,
    context: specDetails.context,
    acceptance_gate: specDetails.acceptance_gate,
    operator_agent_key: specDetails.operator_agent_key,
    operator_instructions: specDetails.operator_instructions,
    shared_context_snapshot_event_id: specDetails.shared_context_snapshot_event_id,
    shared_context_snapshot_sha256: specDetails.shared_context_snapshot_sha256,
    coordinator_project_ref: specDetails.coordinator_project_ref,
    source_checkpoint_no: specDetails.source_checkpoint_no,
  };
  const snapshot = taskSpec?.details?.shared_context_snapshot;
  const snapshotDocument = snapshot?.artifact
    ? [
      `Artefacto: ${snapshot.artifact.id} · ${snapshot.artifact.version}`,
      `SHA-256 global del documento: ${snapshot.artifact.content_sha256}`,
      `Bytes UTF-8 reconstruidos: ${snapshot.artifact.content_bytes}`,
      `Partes verificadas: ${snapshot.artifact.chunk_count}`,
    ]
    : ["Snapshot legado de un solo evento."];
  const snapshotSection = snapshot
    ? [
      "SNAPSHOT DE CONTEXTO COMPARTIDO VERIFICADO:",
      `Evento raíz Bridge: ${snapshot.event_id}`,
      `SHA-256 del manifiesto: ${snapshot.content_sha256}`,
      `Checkpoint Coordinator: ${snapshot.source_checkpoint_no}`,
      `Proyecto Coordinator: ${snapshot.coordinator_project_ref}`,
      "Proveniencia: operator_attested. Bridge verificó identidad del publicador, referencias y bytes; no existe todavía atestación criptográfica servidor-a-servidor del origen Coordinator.",
      ...snapshotDocument,
      "Contenido UTF-8 exacto reconstruido y verificado:",
      snapshot.content_utf8,
    ].join("\n")
    : "Esta tarea es histórica y no referencia un snapshot compartido versionado.";
  return [
    "Actuás como un agente independiente dentro de SCRAPERCREATOR.",
    `Identidad operativa: ${identity.display_name ?? identity.agent_key ?? "Agente"} (${identity.agent_key ?? "sin clave"}).`,
    `Rol asignado: ${identity.role_key ?? "sin rol"}.`,
    `Tarea: ${taskData.task_id ?? task?.task_id ?? "sin identificador"} — ${taskData.title ?? task?.title ?? "Sin título"}.`,
    "",
    "INSTRUCCIONES OBLIGATORIAS:",
    "1. Trabajá únicamente sobre el objetivo y los criterios de aceptación de esta tarea.",
    "2. No afirmes que modificaste Supabase, GitHub, archivos ni otros sistemas si no realizaste realmente esa acción.",
    "3. Este chat de ChatGPT Free NO está autenticado en Supabase ni en la consola. No intentes ejecutar SQL/RPC, abrir sitios externos, usar TinyFish ni otros navegadores/agentes, ni solicitar contraseñas. El humano opera la consola desde el navegador.",
    "4. No intentes reclamar la tarea desde este chat. El claim y la lectura de la especificación los realiza la consola autenticada antes de copiarte este prompt.",
    "5. No intentes simular escrituras en la memoria compartida ni afirmes que guardaste algo allí. Al terminar, devolvé aquí el informe completo con resultado, trabajo realizado, evidencia verificable, bloqueos y próximo paso. No inventes UUID ni afirmes haber guardado el informe.",
    "6. No incluyas contraseñas, tokens, claves privadas ni otros secretos en el informe.",
    "7. No marques como completada una tarea. El humano/REY registrará el informe desde la consola y solo entonces se verificará el cierre.",
    "",
    "PAQUETE DE INICIO COMPARTIDO (fuente de verdad para esta tarea):",
    JSON.stringify(packet, null, 2),
    "",
    "ESPECIFICACIÓN ESTRUCTURADA COMPLETA RECUPERADA DEL BRIDGE:",
    JSON.stringify(structuredSpec, null, 2),
    "",
    snapshotSection,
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
  const [reportStatus, setReportStatus] = useState("submitted");
  const [activeBatch, setActiveBatch] = useState(null);
  const [uploadProgress, setUploadProgress] = useState(null);
  const renewLock = useRef(false);
  const authUserIdRef = useRef(null);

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
    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, session) => {
      const nextUserId = session?.user?.id ?? null;
      const previousUserId = authUserIdRef.current;
      authUserIdRef.current = nextUserId;
      if (event === "INITIAL_SESSION" || !previousUserId || previousUserId === nextUserId) return;

      // Tabs in one browser profile share the Supabase session. Never keep an old actor visible.
      try {
        if (storageKey) localStorage.removeItem(storageKey);
      } catch {
        // The old server-side lease remains fenced and expires independently.
      }
      setActiveBatch(null);
      setActor(null);
      setTasks([]);
      setActive(null);
      setSummary("");
      setReport("");
      setNextAction("");
      setUploadProgress(null);
      setError("");
      setNotice("Cambió la sesión autenticada en otra pestaña. Se descartó el contexto anterior y se volverá a verificar la identidad.");
      window.location.replace(nextUserId ? "/bridge" : "/login?next=%2Fbridge");
    });
    return () => subscription.unsubscribe();
  }, [storageKey]);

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

      authUserIdRef.current = userData.user.id;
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
            const batchResult = await supabase.rpc("agent_get_active_report_batch", {
              p_task_id: saved.task_id,
              p_lease_generation: saved.lease_generation,
            });
            if (!alive) return;
            setActive({
              task: taskResult.data,
              packet: packetResult.data,
              taskSpec: specResult.data,
              specError: specResult.error?.message ?? "",
              lease_generation: saved.lease_generation,
              expires_at: renewed?.expires_at,
            });
            if (batchResult.error) {
              setActiveBatch(null);
              setNotice(`Se recuperó la tarea y su lease, pero no se pudo consultar el manifiesto del informe: ${formatError(batchResult.error)}`);
            } else if (batchResult.data?.found) {
              const recoveredBatch = batchResult.data;
              setActiveBatch(recoveredBatch);
              setSummary(recoveredBatch.summary ?? "");
              setNextAction(recoveredBatch.next_action ?? "");
              setReportStatus(recoveredBatch.target_status ?? "submitted");
              setUploadProgress({
                saved: recoveredBatch.part_count ?? 0,
                total: recoveredBatch.expected_parts ?? 0,
                batchId: recoveredBatch.batch_id,
              });
              setNotice(
                recoveredBatch.status === "complete"
                  ? "Se recuperó un informe completo y verificado. Podés reintentar el cierre sin volver a pegarlo."
                  : `Se recuperó un envío parcial: ${recoveredBatch.part_count}/${recoveredBatch.expected_parts} fragmentos están guardados. Pegá el mismo informe completo para continuar desde los fragmentos faltantes.`
              );
            } else {
              setActiveBatch(null);
              setUploadProgress(null);
              setNotice("Se recuperó tu tarea activa y se renovó su reserva.");
            }
            if (specResult.error) {
              setError(`La tarea se recuperó, pero no se pudo cargar su especificación completa: ${formatError(specResult.error)}`);
            }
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
    setActiveBatch(null);
    setUploadProgress(null);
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
    setReportStatus("submitted");
    setNotice("Tarea reservada. Copiá el prompt y trabajá en tu chat gratuito de ChatGPT.");
    setWorking(false);
    await loadTasks();
  }

  async function downloadVerifiedContext() {
    const snapshot = active?.taskSpec?.details?.shared_context_snapshot;
    const artifact = snapshot?.artifact;
    const documentText = snapshot?.content_utf8;
    if (!artifact || typeof documentText !== "string" || !documentText.length) {
      setError("No hay un documento compartido completo y verificado para descargar.");
      return;
    }

    try {
      const actualBytes = new TextEncoder().encode(documentText).byteLength;
      const actualSha = await sha256Hex(documentText);
      if (
        actualBytes !== artifact.content_bytes ||
        actualSha !== artifact.content_sha256
      ) {
        throw new Error("El documento reconstruido no coincide con el tamaño y SHA-256 declarados.");
      }

      const blob = new Blob([documentText], { type: "text/markdown;charset=utf-8" });
      const objectUrl = URL.createObjectURL(blob);
      const anchor = document.createElement("a");
      anchor.href = objectUrl;
      anchor.download = `${artifact.id}-${artifact.version}.md`;
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      window.setTimeout(() => URL.revokeObjectURL(objectUrl), 1000);
      setNotice(
        `Markdown completo descargado y verificado: ${actualBytes.toLocaleString("es-AR")} bytes · SHA-256 ${actualSha}.`,
      );
      setError("");
    } catch (downloadError) {
      setError(formatError(downloadError));
    }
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
    if (
      active.task?.source_refs?.shared_context_snapshot_event_id &&
      !active.taskSpec?.details?.shared_context_snapshot?.content_utf8
    ) {
      setError(active.specError || "El snapshot compartido no fue verificado. No copies el prompt.");
      return;
    }
    const prompt = buildAgentPrompt(actor, active.task, active.packet, active.taskSpec);
    const verifiedSnapshot = active.taskSpec?.details?.shared_context_snapshot;
    if (verifiedSnapshot?.artifact) {
      const documentText = verifiedSnapshot.content_utf8;
      const actualBytes = new TextEncoder().encode(documentText ?? "").byteLength;
      const actualSha = typeof documentText === "string" ? await sha256Hex(documentText) : "";
      if (
        typeof documentText !== "string" ||
        actualBytes !== verifiedSnapshot.artifact.content_bytes ||
        actualSha !== verifiedSnapshot.artifact.content_sha256 ||
        !prompt.includes(documentText)
      ) {
        setError("El prompt no contiene el documento completo o no coincide con su SHA-256 global. No se copió.");
        return;
      }
    }
    try {
      await navigator.clipboard.writeText(prompt);
      setNotice("Prompt copiado. Pegalo en la conversación de la cuenta ChatGPT Free asignada a esta identidad.");
    } catch {
      setError("El navegador no permitió copiar automáticamente. Seleccioná y copiá el texto del cuadro de prompt.");
    }
  }

  async function submitReport(event) {
    event.preventDefault();
    if (!active || working) return;

    const reportText = report.trim();
    const continuingCompletedBatch = activeBatch?.status === "complete";
    if (!continuingCompletedBatch && !reportText) return;
    if (reportText.length > MAX_REPORT_CHARS) {
      setError(`El informe supera el límite de ${MAX_REPORT_CHARS.toLocaleString("es-AR")} caracteres.`);
      return;
    }

    const summaryText = activeBatch?.summary
      ?? summary.trim()
      ?? `Informe completo devuelto por ${actor?.principal?.display_name ?? "el agente"}; pendiente de revisión del director.`;
    const normalizedSummary = summaryText || `Informe completo devuelto por ${actor?.principal?.display_name ?? "el agente"}; pendiente de revisión del director.`;
    const nextActionText = activeBatch?.next_action ?? nextAction.trim();
    const targetStatus = activeBatch?.target_status ?? reportStatus;

    if (activeBatch && (
      activeBatch.task_id !== active.task.task_id ||
      Number(activeBatch.lease_generation) !== Number(active.lease_generation)
    )) {
      setError("El manifiesto recuperado no coincide con la tarea y el lease activos. No se continuará el envío.");
      return;
    }

    let chunks = null;
    if (!continuingCompletedBatch) {
      chunks = splitReportByUtf8Bytes(reportText);
      if (chunks.length < 1 || chunks.length > 64) {
        setError("El informe debe dividirse en entre 1 y 64 fragmentos. Revisá su tamaño antes de continuar.");
        return;
      }
      for (let index = 0; index < chunks.length; index += 1) {
        const details = {
          report: chunks[index],
          submitted_via: "scrapercreator_free_bridge",
          next_action: nextActionText,
          handoff: "manual_copy_paste",
          report_part: index + 1,
          report_parts_total: chunks.length,
        };
        if (new TextEncoder().encode(JSON.stringify(details)).length > MAX_DETAILS_BYTES) {
          setError("Una parte del informe supera el límite seguro de almacenamiento. No se guardó ninguna parte.");
          return;
        }
      }
      if (activeBatch && chunks.length !== Number(activeBatch.expected_parts)) {
        setError(
          `El manifiesto pendiente espera ${activeBatch.expected_parts} fragmentos, pero el informe pegado ahora produce ${chunks.length}. Pegá exactamente el informe original o descartá el borrador para iniciar uno nuevo.`
        );
        return;
      }
    }

    setWorking(true);
    setError("");
    setNotice("");

    let manifest = activeBatch;
    if (!manifest || manifest.status !== "complete") {
      const { data, error: startError } = await supabase.rpc("agent_start_or_resume_report_batch", {
        p_task_id: active.task.task_id,
        p_lease_generation: active.lease_generation,
        p_batch_id: manifest?.batch_id ?? requestId(),
        p_expected_parts: manifest?.expected_parts ?? chunks.length,
        p_summary: normalizedSummary,
        p_next_action: nextActionText,
        p_target_status: targetStatus,
        p_request_id: requestId(),
      });
      if (startError) {
        setError(`No se pudo iniciar o recuperar el manifiesto del informe: ${formatError(startError)}`);
        setWorking(false);
        return;
      }
      manifest = data;
      setActiveBatch(manifest);
      setSummary(manifest.summary ?? "");
      setNextAction(manifest.next_action ?? "");
      setReportStatus(manifest.target_status ?? "submitted");
    }

    if (manifest.status === "receiving") {
      if (!chunks) {
        setError("El manifiesto tiene fragmentos pendientes. Pegá el informe original completo para verificarlo y continuar.");
        setWorking(false);
        return;
      }

      const savedParts = new Map(
        (Array.isArray(manifest.parts) ? manifest.parts : [])
          .map(part => [Number(part.part_number), part])
      );

      for (let index = 0; index < chunks.length; index += 1) {
        const partNumber = index + 1;
        const chunk = chunks[index];
        const chunkBytes = new TextEncoder().encode(chunk).length;
        const chunkHash = await sha256Hex(chunk);
        const savedPart = savedParts.get(partNumber);

        if (savedPart) {
          if (
            savedPart.part_sha256 !== chunkHash ||
            Number(savedPart.part_bytes) !== chunkBytes ||
            Number(savedPart.parts_total) !== chunks.length
          ) {
            setError(
              `El fragmento ${partNumber} no coincide con el que quedó guardado anteriormente. No se sobrescribió evidencia. Descartá el borrador para iniciar otro envío.`
            );
            setWorking(false);
            return;
          }
          setUploadProgress({
            saved: savedParts.size,
            total: chunks.length,
            batchId: manifest.batch_id,
          });
          continue;
        }

        setUploadProgress({
          saved: savedParts.size,
          total: chunks.length,
          batchId: manifest.batch_id,
        });
        setNotice(
          `Guardando informe en memoria compartida: ${savedParts.size + 1}/${chunks.length} fragmentos…`
        );

        const { data: partData, error: partError } = await supabase.rpc("agent_append_report_batch_part", {
          p_task_id: active.task.task_id,
          p_lease_generation: active.lease_generation,
          p_batch_id: manifest.batch_id,
          p_part_number: partNumber,
          p_parts_total: chunks.length,
          p_report: chunk,
          p_request_id: requestId(),
        });

        if (partError) {
          const { data: latest } = await supabase.rpc("agent_get_active_report_batch", {
            p_task_id: active.task.task_id,
            p_lease_generation: active.lease_generation,
          });
          if (latest?.found) {
            manifest = latest;
            setActiveBatch(latest);
            setUploadProgress({
              saved: latest.part_count ?? 0,
              total: latest.expected_parts ?? chunks.length,
              batchId: latest.batch_id,
            });
          }
          setError(
            `El servidor conserva ${latest?.part_count ?? savedParts.size} de ${chunks.length} fragmentos. El borrador queda guardado; podés volver a pulsar “Guardar informe” después de pegar el informe original. ${formatError(partError)}`
          );
          setWorking(false);
          return;
        }

        savedParts.set(partNumber, {
          part_number: partNumber,
          parts_total: chunks.length,
          part_bytes: chunkBytes,
          part_sha256: partData?.part_sha256 ?? chunkHash,
          event_id: partData?.event_id,
        });
        setUploadProgress({
          saved: savedParts.size,
          total: chunks.length,
          batchId: manifest.batch_id,
        });
        setActiveBatch({
          ...manifest,
          part_count: savedParts.size,
          parts: Array.from(savedParts.values()).sort((a, b) => a.part_number - b.part_number),
        });
      }

      const { data: finalized, error: finalizeError } = await supabase.rpc("agent_finalize_report_batch", {
        p_task_id: active.task.task_id,
        p_lease_generation: active.lease_generation,
        p_batch_id: manifest.batch_id,
        p_request_id: requestId(),
      });
      if (finalizeError) {
        const { data: latest } = await supabase.rpc("agent_get_active_report_batch", {
          p_task_id: active.task.task_id,
          p_lease_generation: active.lease_generation,
        });
        if (latest?.found) {
          manifest = latest;
          setActiveBatch(latest);
          setUploadProgress({
            saved: latest.part_count ?? 0,
            total: latest.expected_parts ?? chunks.length,
            batchId: latest.batch_id,
          });
        }
        setError(`Los fragmentos quedaron guardados, pero el servidor no pudo finalizar el manifiesto: ${formatError(finalizeError)}`);
        setWorking(false);
        return;
      }
      manifest = finalized;
      setActiveBatch(finalized);
      setUploadProgress({
        saved: finalized.part_count ?? chunks.length,
        total: finalized.expected_parts ?? chunks.length,
        batchId: finalized.batch_id,
      });
    } else if (manifest.status !== "complete") {
      setError(`El manifiesto quedó en un estado no enviable: ${manifest.status}.`);
      setWorking(false);
      return;
    }

    const refs = {
      transport: "human_operator",
      handoff: "manual_chatgpt_free",
      task_id: active.task.task_id,
      report_batch_id: manifest.batch_id,
      report_parts_total: manifest.expected_parts,
      report_sha256: manifest.total_sha256,
      manifest_version: 1,
    };

    let checkpointWarning = "";
    if (hasCapability(actor, "memory.checkpoint.write")) {
      const { error: checkpointError } = await supabase.rpc("agent_save_checkpoint", {
        p_checkpoint: {
          active_task_id: active.task.task_id,
          status: targetStatus === "submitted" ? "handoff" : targetStatus,
          summary: normalizedSummary.slice(0, 3500),
          next_action: nextActionText || "REY debe revisar el informe y definir la siguiente acción.",
          completed_since_last: "",
          blockers: targetStatus === "blocked" ? [normalizedSummary.slice(0, 500)] : [],
          open_loops: [],
          project_snapshot: {
            handoff: "manual_chatgpt_free",
            report_batch_id: manifest.batch_id,
            report_parts_saved: manifest.part_count,
            report_sha256: manifest.total_sha256,
            submitted_at: new Date().toISOString(),
          },
          source_refs: refs,
        },
        p_lease_generation: active.lease_generation,
        p_request_id: requestId(),
      });
      if (checkpointError) {
        checkpointWarning = ` El informe quedó completo y verificado, pero el checkpoint no: ${formatError(checkpointError)}`;
      }
    }

    const { error: statusError } = await supabase.rpc("agent_update_task_status", {
      p_task_id: active.task.task_id,
      p_status: targetStatus,
      p_blocker: targetStatus === "blocked" ? normalizedSummary.slice(0, 1000) : null,
      p_lease_generation: active.lease_generation,
      p_request_id: requestId(),
    });
    if (statusError) {
      setActiveBatch(manifest);
      setUploadProgress({
        saved: manifest.part_count ?? manifest.expected_parts,
        total: manifest.expected_parts,
        batchId: manifest.batch_id,
      });
      setNotice(
        `El informe completo quedó guardado y verificado (${manifest.part_count}/${manifest.expected_parts} fragmentos), pero no se pudo cerrar el estado de la tarea: ${formatError(statusError)}.${checkpointWarning} Volvé a pulsar “Guardar informe”; no se volverán a subir los fragmentos ya guardados.`
      );
      setWorking(false);
      return;
    }

    if (targetStatus === "in_progress") {
      setNotice(
        `Avance parcial guardado y verificado (${manifest.part_count} fragmentos). La reserva sigue activa.${checkpointWarning}`
      );
      await renewLease(false);
    } else {
      try { if (storageKey) localStorage.removeItem(storageKey); } catch {}
      setActive(null);
      setNotice(
        targetStatus === "submitted"
          ? `Informe completo registrado y enviado a revisión de REY (${manifest.part_count} fragmentos; SHA-256 verificado).${checkpointWarning}`
          : `Informe completo registrado; tarea bloqueada con evidencia verificable (${manifest.part_count} fragmentos).${checkpointWarning}`
      );
    }

    setActiveBatch(null);
    setUploadProgress(null);
    setSummary("");
    setReport("");
    setNextAction("");
    setReportStatus("submitted");
    setWorking(false);
    await loadTasks();
  }

  async function abandonReportDraft() {
    if (!active || !activeBatch || activeBatch.status !== "receiving" || working) return;
    setWorking(true);
    const { error: abandonError } = await supabase.rpc("agent_abandon_report_batch", {
      p_task_id: active.task.task_id,
      p_lease_generation: active.lease_generation,
      p_batch_id: activeBatch.batch_id,
      p_request_id: requestId(),
    });
    setWorking(false);
    if (abandonError) {
      setError(`No se pudo descartar el borrador. La evidencia guardada sigue intacta: ${formatError(abandonError)}`);
      return;
    }
    setActiveBatch(null);
    setUploadProgress(null);
    setSummary("");
    setReport("");
    setNextAction("");
    setReportStatus("submitted");
    setNotice("Borrador abandonado. Los fragmentos históricos permanecen en la memoria compartida; ya podés iniciar un informe nuevo.");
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
      setActiveBatch(null);
      setUploadProgress(null);
      setNotice("Reserva liberada. La tarea volvió a estar disponible según sus dependencias y estado.");
    }
    setWorking(false);
    await loadTasks();
  }

  async function signOut() {
    await supabase.auth.signOut({ scope: "local" });
    window.location.replace("/login?next=%2Fbridge");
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
          {hasCapability(actor, "task.review.read") && (
            <a className="text-link" href="/review">Revisar entregas</a>
          )}
          <button className="secondary" type="button" onClick={() => void signOut()}>Salir</button>
        </div>
      </header>

      <section className="free-bridge-explainer">
        <strong>Cómo funciona con ChatGPT Free</strong>
        <p>La consola administra identidad, memoria compartida y reservas. Copiás el paquete a la conversación de ChatGPT Free y pegás su informe aquí. No requiere MCP personalizado, GPT a medida ni API paga.</p>
        <p>Usá un perfil de navegador separado por identidad: las pestañas del mismo perfil comparten sesión. Si la sesión cambia en otra pestaña, esta consola descarta el contexto anterior y vuelve a verificar al operador.</p>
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
                disabled={Boolean(
                  (active.task?.source_refs?.execution_spec_event_id && !active.taskSpec?.details?.full_task_prompt) ||
                  (active.task?.source_refs?.shared_context_snapshot_event_id && !active.taskSpec?.details?.shared_context_snapshot?.content_utf8)
                )}
              >Copiar prompt</button>
            </div>
            {active.taskSpec?.details?.shared_context_snapshot?.artifact && (
              <div className="prompt-context-download">
                <div>
                  <strong>Contrato Markdown íntegro verificado</strong>
                  <span>
                    {Number(active.taskSpec.details.shared_context_snapshot.artifact.content_bytes).toLocaleString("es-AR")} bytes ·
                    {active.taskSpec.details.shared_context_snapshot.artifact.chunk_count} partes · SHA-256 global validado.
                  </span>
                </div>
                <button
                  type="button"
                  className="secondary"
                  disabled={working || !active.taskSpec.details.shared_context_snapshot.content_utf8}
                  onClick={() => void downloadVerifiedContext()}
                >
                  Descargar contrato verificado
                </button>
              </div>
            )}
            <textarea readOnly value={promptText} rows={12} aria-label="Prompt de tarea" />
          </div>

          {activeBatch && (
            <div className="bridge-notice" role="status">
              <strong>Manifiesto de informe recuperado del servidor</strong>
              <p>
                {activeBatch.part_count ?? 0}/{activeBatch.expected_parts} fragmentos guardados ·
                estado: {activeBatch.status} · lote {activeBatch.batch_id}
              </p>
              {activeBatch.status === "receiving" && (
                <>
                  <p>
                    Para continuar después de una recarga, pegá el mismo informe completo. La consola
                    compara cada fragmento con su SHA-256 y envía únicamente los que faltan. No se
                    sobrescriben fragmentos guardados.
                  </p>
                  <button type="button" className="secondary" onClick={() => void abandonReportDraft()} disabled={working}>
                    Descartar borrador y conservar evidencia
                  </button>
                </>
              )}
              {activeBatch.status === "complete" && (
                <p>
                  El informe ya está completo y verificado: SHA-256 {activeBatch.total_sha256}.
                  Podés reintentar el cambio de estado sin volver a pegarlo.
                </p>
              )}
            </div>
          )}

          <form className="report-form" onSubmit={submitReport}>
            <h3>Devolver el resultado a la memoria compartida</h3>
            <label htmlFor="report-status">Estado informado</label>
            <select id="report-status" value={reportStatus} onChange={event => setReportStatus(event.target.value)} disabled={working || Boolean(activeBatch)}>
              <option value="submitted">Entregar informe para revisión de REY</option>
              <option value="in_progress">Avance parcial (conservar la reserva)</option>
              <option value="blocked" disabled={!hasCapability(actor, "task.status.update")}>Bloqueada</option>
            </select>
            <label htmlFor="report-summary">Resumen verificable (opcional)</label>
            <input id="report-summary" value={summary} onChange={event => setSummary(event.target.value)} maxLength={600} disabled={working || Boolean(activeBatch)} placeholder="Podés dejarlo vacío; Bridge completará una descripción automática" />
            <label htmlFor="report-body">Informe devuelto por ChatGPT</label>
            <textarea id="report-body" value={report} onChange={event => setReport(event.target.value)} maxLength={MAX_REPORT_CHARS} rows={8} required={activeBatch?.status !== "complete"} disabled={working || activeBatch?.status === "complete"} placeholder={activeBatch?.status === "receiving" ? "Pegá aquí el mismo informe completo para verificar los fragmentos ya guardados y continuar..." : activeBatch?.status === "complete" ? "El informe ya está completo; no hace falta volver a pegarlo." : "Pegá aquí la respuesta completa del agente, aunque sea muy larga..."} />
            <span className="muted">{report.length.toLocaleString("es-AR")} / {MAX_REPORT_CHARS.toLocaleString("es-AR")} caracteres · Bridge la divide y guarda automáticamente en fragmentos seguros.</span>
            {uploadProgress && <span className="muted" role="status">Progreso durable en el servidor: {uploadProgress.saved}/{uploadProgress.total} fragmentos. {activeBatch?.status === "complete" ? "El informe está finalizado; podés reintentar el cierre sin volver a pegarlo." : "Después de una recarga, pegá el mismo informe completo para verificar los fragmentos guardados y continuar solo con los faltantes."}</span>}
            <label htmlFor="report-next">Próximo paso recomendado</label>
            <input id="report-next" value={nextAction} onChange={event => setNextAction(event.target.value)} maxLength={1000} disabled={working || Boolean(activeBatch)} placeholder="Qué debería hacer el siguiente agente" />
            <div className="report-footer">
              <span>La escritura queda atribuida a {actor.principal.agent_key} y protegida por el lease vigente.</span>
              <button type="submit" disabled={working || (!report.trim() && activeBatch?.status !== "complete")}>{working ? "Guardando…" : activeBatch?.status === "complete" ? "Reintentar cierre" : "Guardar informe"}</button>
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
