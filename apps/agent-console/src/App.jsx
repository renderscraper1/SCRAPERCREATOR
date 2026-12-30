import { useEffect, useMemo, useState } from "react";
import { supabase, supabaseConfigReady } from "./supabase.js";
import FreeBridgePage from "./FreeBridge.jsx";
import CoordinatorReviewPage from "./CoordinatorReview.jsx";
import CoordinatorDispatchPage from "./CoordinatorDispatch.jsx";
import CoordinatorContextPublisherPage from "./CoordinatorContextPublisher.jsx";

function safeNextPath(value, fallback = "/") {
  if (typeof value !== "string" || !value.startsWith("/") || value.startsWith("//")) {
    return fallback;
  }
  try {
    const url = new URL(value, window.location.origin);
    if (url.origin !== window.location.origin) return fallback;
    return `${url.pathname}${url.search}${url.hash}`;
  } catch {
    return fallback;
  }
}

function getQueryValue(name) {
  return new URLSearchParams(window.location.search).get(name);
}

function ConfigMissing() {
  return (
    <main className="page-shell">
      <section className="panel">
        <p className="eyebrow">SCRAPERCREATOR</p>
        <h1>La consola todavía no está configurada</h1>
        <p className="muted">
          Faltan la URL del proyecto y la clave publicable de Supabase.
          No se necesita ni se debe colocar una service-role key en esta aplicación.
        </p>
      </section>
    </main>
  );
}

function LoginPage() {
  const nextPath = useMemo(() => safeNextPath(getQueryValue("next"), "/bridge"), []);
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  useEffect(() => {
    let active = true;
    async function redirectIfSignedIn() {
      const { data } = await supabase.auth.getUser();
      if (active && data.user) window.location.replace(nextPath);
    }
    void redirectIfSignedIn();
    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, session) => {
      if (event === "SIGNED_IN" && session?.user) window.location.replace(nextPath);
    });
    return () => {
      active = false;
      subscription.unsubscribe();
    };
  }, [nextPath]);

  async function handleSubmit(event) {
    event.preventDefault();
    if (busy || !email.trim() || !password) return;
    setBusy(true);
    setError("");

    const { error: signInError } = await supabase.auth.signInWithPassword({
      email: email.trim(),
      password,
    });

    if (signInError) {
      setError(
        signInError.status === 429
          ? "Demasiados intentos. Esperá un momento y volvé a probar."
          : "No se pudo iniciar sesión. Verificá tus credenciales.",
      );
      setBusy(false);
      return;
    }

    window.location.replace(nextPath);
  }

  return (
    <main className="page-shell">
      <section className="panel auth-panel">
        <p className="eyebrow">SCRAPERCREATOR / IDENTIDAD DE AGENTE</p>
        <h1>Iniciar sesión</h1>
        <p className="muted">
          Entrá con la identidad individual que fue provisionada para este agente.
          Las cuentas no se crean desde esta pantalla.
        </p>
        <form onSubmit={handleSubmit} className="form-stack">
          <label htmlFor="email">Correo electrónico</label>
          <input
            id="email"
            type="email"
            autoComplete="username"
            autoCapitalize="none"
            spellCheck="false"
            required
            value={email}
            onChange={(event) => setEmail(event.target.value)}
            disabled={busy}
          />
          <label htmlFor="password">Contraseña</label>
          <input
            id="password"
            type="password"
            autoComplete="current-password"
            required
            value={password}
            onChange={(event) => setPassword(event.target.value)}
            disabled={busy}
          />
          {error && <p role="alert" className="error">{error}</p>}
          <button type="submit" disabled={busy || !email.trim() || !password}>
            {busy ? "Ingresando…" : "Ingresar"}
          </button>
        </form>
        <p className="footnote">
          El acceso se valida con Supabase Auth. Esta consola no solicita ni almacena
          claves privilegiadas.
        </p>
      </section>
    </main>
  );
}

function ConsentPage() {
  const authorizationId = useMemo(() => getQueryValue("authorization_id"), []);
  const [details, setDetails] = useState(null);
  const [email, setEmail] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  useEffect(() => {
    let active = true;

    async function loadRequest() {
      if (!authorizationId) {
        setError("Falta el identificador de autorización. Iniciá la conexión desde el cliente.");
        return;
      }

      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (userError || !userData.user) {
        const next = `${window.location.pathname}${window.location.search}`;
        window.location.replace(`/login?next=${encodeURIComponent(safeNextPath(next, "/"))}`);
        return;
      }

      const { data, error: detailsError } =
        await supabase.auth.oauth.getAuthorizationDetails(authorizationId);

      if (!active) return;
      if (detailsError) {
        setError("No se pudo recuperar la solicitud de autorización. Volvé a iniciar la conexión.");
        return;
      }

      if (!("authorization_id" in data)) {
        if (data.redirect_url) window.location.replace(data.redirect_url);
        else setError("La solicitud ya no está disponible. Iniciá la conexión nuevamente.");
        return;
      }

      setDetails(data);
      setEmail(userData.user.email ?? "Cuenta autenticada");
    }

    void loadRequest();
    return () => {
      active = false;
    };
  }, [authorizationId]);

  async function decide(action) {
    if (!authorizationId || busy) return;
    setBusy(true);
    setError("");

    const result = action === "approve"
      ? await supabase.auth.oauth.approveAuthorization(authorizationId, {
          skipBrowserRedirect: true,
        })
      : await supabase.auth.oauth.denyAuthorization(authorizationId, {
          skipBrowserRedirect: true,
        });

    if (result.error || !result.data?.redirect_url) {
      setError("No se pudo registrar la decisión. Actualizá la página o iniciá la conexión nuevamente.");
      setBusy(false);
      return;
    }

    window.location.assign(result.data.redirect_url);
  }

  async function changeAccount() {
    if (busy) return;
    setBusy(true);
    await supabase.auth.signOut({ scope: "local" });
    const next = `${window.location.pathname}${window.location.search}`;
    window.location.replace(`/login?next=${encodeURIComponent(safeNextPath(next, "/"))}`);
  }

  if (error && !details) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / AUTORIZACIÓN</p>
          <h1>No se pudo cargar la solicitud</h1>
          <p role="alert" className="error">{error}</p>
          <p className="muted">Volvé al cliente que inició la conexión y comenzá el proceso nuevamente.</p>
        </section>
      </main>
    );
  }

  if (!details) {
    return (
      <main className="page-shell">
        <section className="panel">
          <p className="eyebrow">SCRAPERCREATOR / AUTORIZACIÓN</p>
          <h1>Verificando solicitud</h1>
          <p className="muted">Estamos comprobando la identidad y los permisos solicitados.</p>
        </section>
      </main>
    );
  }

  const scopes = (details.scope ?? "").split(" ").filter(Boolean);

  return (
    <main className="page-shell">
      <section className="panel consent-panel">
        <p className="eyebrow">SCRAPERCREATOR / AUTORIZACIÓN OAUTH</p>
        <h1>¿Autorizar esta conexión?</h1>
        <p className="muted">
          Revisá el cliente y la dirección de retorno antes de conceder acceso.
          Las herramientas disponibles seguirán limitadas por el rol de tu identidad.
        </p>

        <dl className="details">
          <div>
            <dt>Aplicación</dt>
            <dd>{details.client?.name ?? "Cliente MCP"}</dd>
          </div>
          <div>
            <dt>Redirige a</dt>
            <dd className="break-all">{details.redirect_uri}</dd>
          </div>
          <div>
            <dt>Sesión</dt>
            <dd>{email}</dd>
          </div>
          <div>
            <dt>Permisos OAuth solicitados</dt>
            <dd>{scopes.length ? scopes.join(", ") : "Los permisos predeterminados de la conexión"}</dd>
          </div>
        </dl>

        <p className="notice">
          Autorizar OAuth no eleva privilegios. La API verifica en cada operación
          la conexión activa, el rol, la capacidad y, cuando corresponde, el lease de la tarea.
        </p>

        {error && <p role="alert" className="error">{error}</p>}

        <div className="actions">
          <button className="secondary" type="button" disabled={busy} onClick={() => void changeAccount()}>
            Cambiar cuenta
          </button>
          <span className="action-spacer" />
          <button className="secondary" type="button" disabled={busy} onClick={() => void decide("deny")}>
            Denegar
          </button>
          <button type="button" disabled={busy} onClick={() => void decide("approve")}>
            {busy ? "Procesando…" : "Autorizar"}
          </button>
        </div>
      </section>
    </main>
  );
}

function IdentityPage() {
  const identityPath = window.location.pathname === "/verify" ? "/verify" : "/identity";
  const [loading, setLoading] = useState(true);
  const [identity, setIdentity] = useState(null);
  const [error, setError] = useState("");

  async function verifyIdentity() {
    setLoading(true);
    setIdentity(null);
    setError("");

    try {
      // This page deliberately performs only Auth lookup + read-only identity RPC.
      // Do not add task, lease, event, checkpoint, or localStorage operations here.
      const { data: userData, error: userError } = await supabase.auth.getUser();
      if (userError || !userData.user) {
        window.location.replace(`/login?next=${encodeURIComponent(identityPath)}`);
        return;
      }

      const { data, error: rpcError } = await supabase.rpc("agent_whoami");
      if (rpcError) {
        setError("La sesión inició correctamente, pero Supabase no pudo resolver una identidad SCRAPERCREATOR activa.");
        return;
      }
      if (data?.authenticated !== true || !data?.principal?.agent_key || !data?.connection?.connection_id) {
        setError("La RPC respondió, pero no devolvió una identidad y conexión completas.");
        return;
      }

      setIdentity(data);
    } catch {
      setError("No se pudo completar la verificación. Revisá tu conexión e intentá nuevamente.");
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    let active = true;
    async function run() {
      await verifyIdentity();
    }
    if (active) void run();
    return () => {
      active = false;
    };
  }, []);

  async function signOut() {
    await supabase.auth.signOut({ scope: "local" });
    window.location.replace(`/login?next=${encodeURIComponent(identityPath)}`);
  }

  const capabilities = Array.isArray(identity?.capabilities) ? identity.capabilities : [];

  return (
    <main className="page-shell">
      <section className="panel">
        <p className="eyebrow">SCRAPERCREATOR / VERIFICACIÓN DE IDENTIDAD</p>
        <h1>Identidad operativa</h1>
        <p className="muted">
          Esta pantalla comprueba la sesión Supabase Auth y consulta agent_whoami().
          No carga tareas ni modifica, reclama, renueva o libera leases.
        </p>

        {loading && <p className="muted" role="status">Verificando la sesión autenticada…</p>}
        {error && <p className="error" role="alert">{error}</p>}

        {identity && (
          <>
            <dl className="details">
              <div>
                <dt>Resultado de autenticación</dt>
                <dd>Sesión Supabase Auth válida</dd>
              </div>
              <div>
                <dt>Identidad operativa</dt>
                <dd>{identity.principal.display_name} ({identity.principal.agent_key})</dd>
              </div>
              <div>
                <dt>Rol</dt>
                <dd>{identity.principal.role_key} · {identity.principal.role_name}</dd>
              </div>
              <div>
                <dt>Connection ID</dt>
                <dd className="break-all">{identity.connection.connection_id}</dd>
              </div>
              <div>
                <dt>Transporte registrado</dt>
                <dd>{identity.connection.transport_kind}</dd>
              </div>
              <div>
                <dt>Capacidades</dt>
                <dd>{capabilities.length ? capabilities.join(", ") : "Sin capacidades devueltas"}</dd>
              </div>
            </dl>
            <p className="notice">
              Esto verifica la correspondencia entre el usuario autenticado de Supabase y
              la identidad SCRAPERCREATOR. No verifica automáticamente qué cuenta de ChatGPT
              se utilizó en la conversación manual.
            </p>
            <a className="text-link" href="/bridge">Continuar a la consola de tareas</a>
            {capabilities.includes("memory.snapshot.publish") && (
              <a className="text-link" href="/context">Publicar contexto compartido</a>
            )}
            {capabilities.includes("task.review.read") && (
              <a className="text-link" href="/review">Abrir cola de revisión</a>
            )}
          </>
        )}

        <div className="actions">
          <button className="secondary" type="button" onClick={() => void signOut()}>
            Cerrar sesión
          </button>
          <span className="action-spacer" />
          <button type="button" onClick={() => void verifyIdentity()} disabled={loading}>
            {loading ? "Verificando…" : "Volver a verificar"}
          </button>
        </div>
      </section>
    </main>
  );
}

export default function App() {
  if (!supabaseConfigReady || !supabase) return <ConfigMissing />;

  const path = window.location.pathname;
  if (path === "/login") return <LoginPage />;
  if (path === "/identity" || path === "/verify") return <IdentityPage />;
  if (path === "/bridge" || path === "/workspace") return <FreeBridgePage />;
  if (path === "/review") return <CoordinatorReviewPage />;
  if (path === "/dispatch") return <CoordinatorDispatchPage />;
  if (path === "/context") return <CoordinatorContextPublisherPage />;
  if (path === "/oauth/consent") return <ConsentPage />;

  return (
    <main className="page-shell">
      <section className="panel">
        <p className="eyebrow">SCRAPERCREATOR / CUENTAS GRATUITAS</p>
        <h1>Una memoria compartida para varios agentes</h1>
        <p className="muted">
          Cada agente inicia sesión con su propia identidad, toma una tarea,
          copia su contexto a una conversación normal de ChatGPT Free y devuelve
          el informe a esta consola. No requiere un plan pago, GPT personalizado,
          conexión MCP nativa ni API de OpenAI.
        </p>
        <a className="text-link" href="/login?next=%2Fbridge">Ingresar a la consola de agentes</a>
      </section>
    </main>
  );
}
