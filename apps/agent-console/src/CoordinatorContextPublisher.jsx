import { useEffect, useRef, useState } from "react";
import { supabase } from "./supabase.js";
import {
  COORDINATOR_PROJECT_REF,
  CONTEXT_CHUNK_BYTES,
  MAX_CONTEXT_CHUNKS,
  readSharedContextSnapshot,
  sha256Hex,
  splitUtf8Text,
  utf8ByteLength,
} from "./context-pack.js";
import "./context-publisher.css";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const DEFAULT_CONTRACT_SHA256 = "6d9cf2fe11c1a0d90040872d8af49ed5e1917f33814c224b6cfb22df3c52916c";
const DEFAULT_CONTRACT_BYTES = "74599";
const DEFAULT_SOURCES = [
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
    record_key: "674c5789-f0d3-4bb4-b08d-fdffd50d109c",
    source_event_id: "674c5789-f0d3-4bb4-b08d-fdffd50d109c",
    source_content_sha256: DEFAULT_CONTRACT_SHA256,
  },
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "agent_continuity_events",
    record_key: "fa3a8f93-0bb4-418d-aa18-72632f5cc8c1",
    source_event_id: "fa3a8f93-0bb4-418d-aa18-72632f5cc8c1",
  },
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "agent_continuity_events",
    record_key: "5ebd32ad-a932-4403-a61a-ba633fc54726",
    source_event_id: "5ebd32ad-a932-4403-a61a-ba633fc54726",
  },
  {
    provider: "supabase",
    project_ref: COORDINATOR_PROJECT_REF,
    schema: "private",
    relation: "agent_continuity_checkpoints",
    record_key: "208",
  },
];

function hasCapability(actor, capability) {
  return Array.isArray(actor?.capabilities) && actor.capabilities.includes(capability);
}

function makeRequestId() {
  return crypto.randomUUID();
}

function parseSources(value) {
  let sources;
  try {
    sources = JSON.parse(value);
  } catch {
    throw new Error("Las fuentes canónicas deben ser un JSON válido.");
  }
  if (!Array.isArray(sources) || sources.length < 3 || sources.length > 32) {
    throw new Error("Se requieren entre 3 y 32 fuentes canónicas.");
  }
  const allowed = new Set([
    "project_memory",
    "agent_continuity_events",
    "agent_continuity_checkpoints",
    "agent_continuity_tasks",
  ]);
  for (const source of sources) {
    if (
      source?.provider !== "supabase" ||
      source?.project_ref !== COORDINATOR_PROJECT_REF ||
      source?.schema !== "private" ||
      !allowed.has(source?.relation) ||
      typeof source?.record_key !== "string" ||
      !source.record_key.trim()
    ) {
      throw new Error("Cada fuente debe apuntar al Coordinator y a una relación privada permitida.");
    }
  }
  const relations = new Set(sources.map((source) => source.relation));
  if (!["project_memory", "agent_continuity_events", "agent_continuity_checkpoints"]
    .every((relation) => relations.has(relation))) {
    throw new Error("Las fuentes deben citar project_memory, un evento de metodología/contrato y un checkpoint.");
  }
  return sources;
}

function makeDispatchReference(published) {
  return {
    published_snapshot_event_id: published.eventId,
    published_snapshot_sha256: published.snapshotSha256,
    coordinator_project_ref: COORDINATOR_PROJECT_REF,
    source_checkpoint_no: published.checkpointNo,
  };
}

export default function CoordinatorContextPublisherPage() {
  const [actor, setActor] = useState(null);
  const [booting, setBooting] = useState(true);
  const [working, setWorking] = useState(false);
  const [title, setTitle] = useState("Bridge-to-Coordinator Receipt Protocol");
  const [artifactId, setArtifactId] = useState("SC-BRIDGE-RECEIPT-PROTOCOL-V1");
  const [artifactVersion, setArtifactVersion] = useState("1.0.0-draft.8");
  const [checkpointNo, setCheckpointNo] = useState("208");
  const [expectedSha, setExpectedSha] = useState(DEFAULT_CONTRACT_SHA256);
  const [expectedBytes, setExpectedBytes] = useState(DEFAULT_CONTRACT_BYTES);
  const [content, setContent] = useState("");
  const [fileName, setFileName] = useState("");
  const [sourcesText, setSourcesText] = useState(JSON.stringify(DEFAULT_SOURCES, null, 2));
  const [progress, setProgress] = useState("");
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [published, setPublished] = useState(null);
  const pending = useRef(null);
  const fileInput = useRef(null);

  useEffect(() => {
    let active = true;

    async function boot() {
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (!active) return;
      if (userError || !userData.user) {
        window.location.replace("/login?next=%2Fcontext");
        return;
      }

      const { data: identity, error: identityError } = await supabase.rpc("agent_whoami");
      if (!active) return;
      if (
        identityError ||
        identity?.authenticated !== true ||
        identity?.principal?.role_key !== "coordinator" ||
        !hasCapability(identity, "memory.snapshot.publish")
      ) {
        setError("La sesión no tiene la identidad coordinator y la capacidad memory.snapshot.publish requeridas.");
        setBooting(false);
        return;
      }

      setActor(identity);
      setBooting(false);
    }

    void boot();
    const { data: authListener } = supabase.auth.onAuthStateChange((event) => {
      if (event === "SIGNED_OUT" || event === "USER_DELETED") {
        window.location.replace("/login?next=%2Fcontext");
      }
    });

    return () => {
      active = false;
      authListener.subscription.unsubscribe();
    };
  }, []);

  function invalidatePending() {
    pending.current = null;
    setPublished(null);
    setProgress("");
    setNotice("");
    setError("");
  }

  async function loadFile(event) {
    const file = event.target.files?.[0];
    if (!file) return;
    invalidatePending();
    try {
      const text = await file.text();
      setContent(text);
      setFileName(file.name);
      setNotice("Archivo cargado. El publicador comprobará el hash y los bytes exactos antes de escribir.");
    } catch {
      setError("No se pudo leer el archivo. Usá UTF-8 en formato .md o .txt.");
    }
  }

  async function publishContextOnly(event) {
    event.preventDefault();
    if (working || !actor) return;

    setWorking(true);
    setError("");
    setNotice("");
    setPublished(null);

    try {
      const checkpoint = Number(checkpointNo);
      if (!Number.isInteger(checkpoint) || checkpoint < 1) {
        throw new Error("El checkpoint debe ser un entero positivo.");
      }
      if (!artifactId.trim() || !artifactVersion.trim() || !title.trim()) {
        throw new Error("Completá título, ID y versión del artefacto.");
      }
      if (!content) {
        throw new Error("Cargá el archivo o pegá el contenido exacto del contrato.");
      }

      const sources = parseSources(sourcesText);
      const byteCount = utf8ByteLength(content);
      const actualSha = await sha256Hex(content);
      if (!/^[0-9a-f]{64}$/i.test(expectedSha.trim())) {
        throw new Error("Ingresá el SHA-256 esperado del documento fuente.");
      }
      if (actualSha !== expectedSha.trim().toLowerCase()) {
        throw new Error("El SHA-256 del texto cargado no coincide con el evento canónico de Coordinator. No se publicó nada.");
      }
      if (!/^\d+$/.test(expectedBytes.trim()) || byteCount !== Number(expectedBytes)) {
        throw new Error("La cantidad de bytes UTF-8 no coincide con el valor esperado de Coordinator. No se publicó nada.");
      }

      const chunks = splitUtf8Text(content, CONTEXT_CHUNK_BYTES);
      if (chunks.length > MAX_CONTEXT_CHUNKS) {
        throw new Error("El documento supera el límite seguro de " + MAX_CONTEXT_CHUNKS + " partes.");
      }

      const fingerprint = JSON.stringify({
        artifactId: artifactId.trim(),
        artifactVersion: artifactVersion.trim(),
        title: title.trim(),
        checkpoint,
        expectedSha: actualSha,
        byteCount,
        sources,
        chunkCount: chunks.length,
      });

      if (!pending.current || pending.current.fingerprint !== fingerprint) {
        pending.current = {
          fingerprint,
          chunkRequestIds: chunks.map(() => makeRequestId()),
          rootRequestId: makeRequestId(),
          parts: [],
          root: null,
        };
      }

      const attempt = pending.current;
      const partReferences = [];

      for (let index = 0; index < chunks.length; index += 1) {
        let part = attempt.parts[index];
        if (!part) {
          setProgress("Publicando parte " + (index + 1) + " de " + chunks.length + "…");
          const payload = {
            record_kind: "shared_context_chunk",
            chunk_schema_version: 1,
            artifact_id: artifactId.trim(),
            artifact_version: artifactVersion.trim(),
            artifact_sha256: actualSha,
            artifact_bytes: byteCount,
            chunk_index: index + 1,
            chunk_count: chunks.length,
            payload_sha256: await sha256Hex(chunks[index]),
            payload_bytes: utf8ByteLength(chunks[index]),
            payload_utf8: chunks[index],
          };
          const contentUtf8 = JSON.stringify(payload);
          if (utf8ByteLength(contentUtf8) > 65536) {
            throw new Error("Una parte supera el límite de 65.536 bytes después de serializarse.");
          }

          const { data, error: rpcError } = await supabase.rpc("agent_publish_shared_context_snapshot", {
            p_snapshot: {
              snapshot_version: 1,
              source_checkpoint_no: checkpoint,
              sources,
              content_utf8: contentUtf8,
            },
            p_request_id: attempt.chunkRequestIds[index],
          });
          if (rpcError) throw rpcError;
          if (
            data?.published !== true ||
            !UUID_PATTERN.test(data.snapshot_event_id ?? "") ||
            !/^[0-9a-f]{64}$/.test(data.content_sha256 ?? "")
          ) {
            throw new Error("Bridge no devolvió una referencia verificable para la parte " + (index + 1) + ".");
          }
          part = {
            chunk_index: index + 1,
            chunk_count: chunks.length,
            event_id: data.snapshot_event_id,
            snapshot_sha256: data.content_sha256,
            snapshot_bytes: utf8ByteLength(contentUtf8),
            payload_sha256: payload.payload_sha256,
            payload_bytes: payload.payload_bytes,
          };
          attempt.parts[index] = part;

          const readback = await readSharedContextSnapshot(supabase, {
            eventId: part.event_id,
            expectedSha: part.snapshot_sha256,
            coordinatorRef: COORDINATOR_PROJECT_REF,
            checkpointNo: checkpoint,
          });
          if (readback.content_utf8 !== contentUtf8 || readback.parsed_content?.record_kind !== "shared_context_chunk") {
            throw new Error("La lectura de vuelta de la parte " + (index + 1) + " no coincide con los bytes publicados.");
          }
        }
        partReferences.push(part);
      }

      let root = attempt.root;
      if (!root) {
        setProgress("Publicando el manifiesto raíz…");
        const manifest = {
          record_kind: "shared_context_manifest",
          manifest_version: 1,
          artifact: {
            id: artifactId.trim(),
            version: artifactVersion.trim(),
            title: title.trim(),
            mime_type: fileName.toLowerCase().endsWith(".md") ? "text/markdown" : "text/plain",
            content_sha256: actualSha,
            content_bytes: byteCount,
            chunk_count: chunks.length,
          },
          chunks: partReferences,
        };
        const manifestUtf8 = JSON.stringify(manifest);
        if (utf8ByteLength(manifestUtf8) > 65536) {
          throw new Error("El manifiesto raíz supera el límite de 65.536 bytes.");
        }

        const { data, error: rpcError } = await supabase.rpc("agent_publish_shared_context_snapshot", {
          p_snapshot: {
            snapshot_version: 1,
            source_checkpoint_no: checkpoint,
            sources,
            content_utf8: manifestUtf8,
          },
          p_request_id: attempt.rootRequestId,
        });
        if (rpcError) throw rpcError;
        if (
          data?.published !== true ||
          !UUID_PATTERN.test(data.snapshot_event_id ?? "") ||
          !/^[0-9a-f]{64}$/.test(data.content_sha256 ?? "")
        ) {
          throw new Error("Bridge no devolvió una referencia verificable para el manifiesto raíz.");
        }
        root = {
          eventId: data.snapshot_event_id,
          snapshotSha256: data.content_sha256,
        };
        attempt.root = root;
      }

      setProgress("Verificando el manifiesto y reconstruyendo el artefacto…");
      const verified = await readSharedContextSnapshot(supabase, {
        eventId: root.eventId,
        expectedSha: root.snapshotSha256,
        coordinatorRef: COORDINATOR_PROJECT_REF,
        checkpointNo: checkpoint,
      });
      if (
        verified.manifest?.record_kind !== "shared_context_manifest" ||
        verified.artifact?.content_sha256 !== actualSha ||
        verified.content_utf8 !== content ||
        verified.artifact?.content_bytes !== byteCount
      ) {
        throw new Error("La verificación final del manifiesto no reconstruyó exactamente el documento original.");
      }

      const result = {
        eventId: root.eventId,
        snapshotSha256: root.snapshotSha256,
        checkpointNo: checkpoint,
        artifactId: artifactId.trim(),
        artifactVersion: artifactVersion.trim(),
        artifactSha256: actualSha,
        artifactBytes: byteCount,
        chunkCount: chunks.length,
      };
      setPublished(result);
      setProgress("Contexto publicado y verificado. No se creó ni despachó ninguna tarea.");
      setNotice("El evento raíz y todas sus partes quedaron guardados como snapshots inmutables.");
    } catch (publishError) {
      setError(publishError?.message || "No se pudo publicar el contexto.");
      setProgress(pending.current?.parts?.length
        ? "La publicación quedó parcial. Podés reintentar: se reutilizarán los mismos request_id."
        : "");
    } finally {
      setWorking(false);
    }
  }

  async function copyDispatchReference() {
    if (!published) return;
    const reference = makeDispatchReference(published);
    try {
      await navigator.clipboard.writeText(JSON.stringify(reference, null, 2));
      setNotice("Referencia del manifiesto copiada. Pegala en /dispatch cuando decidas crear las tareas.");
    } catch {
      setNotice("No se pudo acceder al portapapeles. Copiá manualmente el JSON mostrado.");
    }
  }

  const actualBytes = content ? utf8ByteLength(content) : 0;

  if (booting) {
    return (
      <main className="page-shell">
        <section className="panel context-panel">
          <p className="eyebrow">SCRAPERCREATOR / CONTEXTO</p>
          <h1>Verificando identidad</h1>
          <p className="muted" role="status">Comprobando la sesión y la capacidad de publicación…</p>
        </section>
      </main>
    );
  }

  if (!actor) {
    return (
      <main className="page-shell">
        <section className="panel context-panel">
          <p className="eyebrow">SCRAPERCREATOR / CONTEXTO</p>
          <h1>Publicación no autorizada</h1>
          <p className="error" role="alert">{error || "Se requiere una identidad coordinator con memory.snapshot.publish."}</p>
          <a className="text-link" href="/identity">Volver a identidad</a>
        </section>
      </main>
    );
  }

  return (
    <main className="page-shell">
      <section className="panel context-panel">
        <p className="eyebrow">SCRAPERCREATOR / PUBLICACIÓN DE CONTEXTO</p>
        <h1>Publicar contexto sin despachar tareas</h1>
        <p className="muted">
          Esta operación publica solamente artefactos inmutables en el Bridge sandbox.
          Divide el documento en partes UTF-8, verifica cada SHA-256, publica un manifiesto raíz
          y reconstruye los bytes antes de mostrar una referencia para el dispatcher.
        </p>

        <div className="context-identity">
          <strong>{actor.principal.display_name} ({actor.principal.agent_key})</strong>
          <span>Rol coordinator · memory.snapshot.publish</span>
        </div>

        <form className="context-form" onSubmit={publishContextOnly}>
          <div className="context-grid">
            <label>
              Título del documento
              <input value={title} onChange={(event) => { invalidatePending(); setTitle(event.target.value); }} disabled={working} />
            </label>
            <label>
              ID del artefacto
              <input value={artifactId} onChange={(event) => { invalidatePending(); setArtifactId(event.target.value); }} disabled={working} />
            </label>
            <label>
              Versión
              <input value={artifactVersion} onChange={(event) => { invalidatePending(); setArtifactVersion(event.target.value); }} disabled={working} />
            </label>
            <label>
              Checkpoint Coordinator
              <input type="number" min="1" step="1" value={checkpointNo} onChange={(event) => { invalidatePending(); setCheckpointNo(event.target.value); }} disabled={working} />
            </label>
            <label className="context-full">
              SHA-256 esperado del documento fuente
              <input value={expectedSha} onChange={(event) => { invalidatePending(); setExpectedSha(event.target.value); }} spellCheck="false" disabled={working} />
            </label>
            <label>
              Bytes UTF-8 esperados
              <input value={expectedBytes} onChange={(event) => { invalidatePending(); setExpectedBytes(event.target.value); }} inputMode="numeric" disabled={working} />
            </label>
            <label>
              Archivo de contexto (.md o .txt)
              <input ref={fileInput} type="file" accept=".md,.txt,text/markdown,text/plain" onChange={loadFile} disabled={working} />
            </label>
            <label className="context-full">
              Fuentes canónicas (JSON)
              <textarea value={sourcesText} onChange={(event) => { invalidatePending(); setSourcesText(event.target.value); }} rows={8} spellCheck="false" disabled={working} />
            </label>
            <label className="context-full">
              Contenido UTF-8 exacto del contrato
              <textarea value={content} onChange={(event) => { invalidatePending(); setContent(event.target.value); setFileName(""); }} rows={14} spellCheck="false" disabled={working} placeholder="Cargá el archivo exportado desde Coordinator o pegá su contenido exacto." />
              <span className="context-hint">
                El SHA-256 y la longitud en bytes deben coincidir exactamente con la fuente de Coordinator.
                No se recortan espacios ni saltos de línea.
              </span>
            </label>
          </div>

          <div className="context-metrics">
            <span>{actualBytes.toLocaleString("es-AR")} bytes UTF-8 cargados</span>
            <span>{content ? splitUtf8Text(content, CONTEXT_CHUNK_BYTES).length : 0} parte(s) de hasta {CONTEXT_CHUNK_BYTES.toLocaleString("es-AR")} bytes</span>
            <span>{fileName || "Sin archivo seleccionado"}</span>
          </div>

          {error && <p className="error" role="alert">{error}</p>}
          {notice && <p className="notice" role="status">{notice}</p>}
          {progress && <p className="context-progress" role="status">{progress}</p>}

          <div className="context-actions">
            <button type="submit" disabled={working || !content || !expectedSha.trim() || !expectedBytes.trim()}>
              {working ? "Publicando…" : "Publicar contexto únicamente"}
            </button>
            <a className="text-link" href="/dispatch">Ir al dispatcher</a>
          </div>
        </form>
      </section>

      {published && (
        <section className="panel context-panel">
          <p className="eyebrow">MANIFIESTO PUBLICADO</p>
          <h2>Contexto completo verificado</h2>
          <dl className="details">
            <div><dt>Evento raíz</dt><dd className="break-all">{published.eventId}</dd></div>
            <div><dt>SHA-256 del manifiesto</dt><dd className="break-all">{published.snapshotSha256}</dd></div>
            <div><dt>Artefacto</dt><dd>{published.artifactId} · {published.artifactVersion}</dd></div>
            <div><dt>SHA-256 global del documento</dt><dd className="break-all">{published.artifactSha256}</dd></div>
            <div><dt>Bytes / partes</dt><dd>{published.artifactBytes.toLocaleString("es-AR")} / {published.chunkCount}</dd></div>
          </dl>
          <div className="context-actions">
            <button type="button" onClick={() => void copyDispatchReference()}>Copiar referencia para /dispatch</button>
          </div>
          <label className="context-full">
            Referencia para el dispatcher
            <textarea readOnly rows={6} value={JSON.stringify(makeDispatchReference(published), null, 2)} />
          </label>
          <p className="footnote">
            Esta publicación no creó tareas, no reclamó leases y no modificó decisiones ni informes históricos.
          </p>
        </section>
      )}

      <footer className="review-footer">
        <span>La publicación requiere Auth coordinator; no usa service_role desde el navegador.</span>
        <a href="/identity">Identidad</a>
        <a href="/bridge">Bridge</a>
      </footer>
    </main>
  );
}
