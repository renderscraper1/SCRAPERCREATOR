import assert from "node:assert/strict";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";
import { resolve } from "node:path";

const env = process.env;
const { API_URL, DB_URL, PUBLISHABLE_KEY, SERVICE_ROLE_KEY, MCP_URL } = env;
for (const [name, value] of Object.entries({ API_URL, DB_URL, PUBLISHABLE_KEY, SERVICE_ROLE_KEY, MCP_URL })) {
  assert.ok(value, `${name} is required`);
}
const root = resolve(new URL("..", import.meta.url).pathname);
const { chromium } = createRequire(resolve(root, "package.json"))("@playwright/test");
const { createClient } = createRequire(resolve(root, "apps/agent-console/package.json"))("@supabase/supabase-js");
const callbackUri = "http://127.0.0.1:8787/callback";

async function json(response, label) {
  const text = await response.text();
  let value;
  try { value = text ? JSON.parse(text) : {}; }
  catch { throw new Error(`${label}: invalid JSON HTTP ${response.status}: ${text.slice(0, 1000)}`); }
  if (!response.ok) throw new Error(`${label}: HTTP ${response.status}: ${JSON.stringify(value).slice(0, 1200)}`);
  return value;
}

async function createUser(label) {
  const email = `mcp-e2e-${label}-${randomUUID()}@scrapercreator.invalid`;
  const password = `${randomBytes(24).toString("base64url")}Aa1!`;
  const user = await json(await fetch(`${API_URL}/auth/v1/admin/users`, {
    method: "POST",
    headers: { apikey: SERVICE_ROLE_KEY, Authorization: `Bearer ${SERVICE_ROLE_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({ email, password, email_confirm: true, user_metadata: { e2e_fixture: true } }),
  }), `create user ${label}`);
  assert.match(user.id, /^[0-9a-f-]{36}$/iu);
  return { id: user.id, email, password };
}

function seedUsers(a, b) {
  const sql = `
    INSERT INTO private.agent_continuity_state(project_key) VALUES ('scrapercreator') ON CONFLICT DO NOTHING;
    INSERT INTO private.agent_continuity_tasks
      (project_key,task_id,title,status,priority,objective,acceptance_gate,next_action,dependencies,source_refs)
    VALUES
      ('scrapercreator','MCP-OAUTH-E2E-LEASE','Disposable OAuth/MCP task','queued',1,
       'Validate two independent OAuth users and fenced lease coordination.',
       'A claims the task; B cannot claim the same active lease.',
       'Complete shared-memory and revocation checks.',ARRAY[]::text[],
       jsonb_build_object('fixture','mcp-oauth-e2e'));
    INSERT INTO private.agent_principals(agent_key,display_name,role_key) VALUES
      ('mcp-oauth-e2e-a','MCP E2E A','coordinator'),
      ('mcp-oauth-e2e-b','MCP E2E B','data_architect');
    INSERT INTO private.agent_connections(principal_id,auth_user_id,transport_kind,claimed_account_label)
    SELECT p.principal_id,v.user_id,'chatgpt_mcp',v.account_label
    FROM (VALUES
      ('mcp-oauth-e2e-a','${a.id}'::uuid,'Disposable account A'),
      ('mcp-oauth-e2e-b','${b.id}'::uuid,'Disposable account B')
    ) AS v(agent_key,user_id,account_label)
    JOIN private.agent_principals p ON p.agent_key=v.agent_key;
  `;
  execFileSync("psql", [DB_URL,"-X","-v","ON_ERROR_STOP=1","-c",sql], { stdio:"pipe" });
}

function callbackServer() {
  const waiters = new Map();
  const server = createServer((req,res) => {
    const u = new URL(req.url ?? "/", callbackUri);
    const state = u.searchParams.get("state") ?? "";
    const resolveWaiter = waiters.get(state);
    if (!resolveWaiter) { res.writeHead(400).end("Unexpected callback"); return; }
    waiters.delete(state);
    resolveWaiter({ code:u.searchParams.get("code"), state, error:u.searchParams.get("error") });
    res.writeHead(200,{"Content-Type":"text/plain"}).end("OAuth callback received.");
  });
  return new Promise((resolveServer,reject) => {
    server.once("error",reject);
    server.listen(8787,"127.0.0.1",() => resolveServer({
      server,
      wait(state) {
        return new Promise((resolve,reject) => {
          const timer=setTimeout(() => { waiters.delete(state); reject(new Error("OAuth callback timed out")); },30000);
          waiters.set(state,value => { clearTimeout(timer); resolve(value); });
        });
      },
    }));
  });
}

async function registerClient(name) {
  const client = await json(await fetch(`${API_URL}/auth/v1/oauth/clients/register`, {
    method:"POST",
    headers:{"Content-Type":"application/json",Accept:"application/json"},
    body:JSON.stringify({
      client_name:name, redirect_uris:[callbackUri],
      grant_types:["authorization_code","refresh_token"], response_types:["code"],
      token_endpoint_auth_method:"none", scope:"email",
    }),
  }), `register ${name}`);
  assert.ok(client.client_id);
  return client;
}

async function authorize(client,user,receiver,browser) {
  const verifier=randomBytes(32).toString("base64url");
  const challenge=createHash("sha256").update(verifier).digest("base64url");
  const state=randomBytes(24).toString("base64url");
  const callback=receiver.wait(state);
  const u=new URL(`${API_URL}/auth/v1/oauth/authorize`);
  u.search=new URLSearchParams({
    response_type:"code",client_id:client.client_id,redirect_uri:callbackUri,
    scope:"email",state,code_challenge:challenge,code_challenge_method:"S256",
  }).toString();
  const context=await browser.newContext();
  try {
    const page=await context.newPage();
    const browserDiagnostics={pageErrors:[],consoleErrors:[],failedRequests:[],authResponses:[]};
    const pendingAuthResponses=[];
    page.on("pageerror",error=>browserDiagnostics.pageErrors.push(error.message));
    page.on("console",message=>{
      if(message.type()==="error") browserDiagnostics.consoleErrors.push(message.text().slice(0,500));
    });
    page.on("requestfailed",request=>{
      browserDiagnostics.failedRequests.push({
        method:request.method(),
        path:new URL(request.url()).pathname,
        error:request.failure()?.errorText??"unknown",
      });
    });
    page.on("response",response=>{
      let url;
      try { url=new URL(response.url()); } catch { return; }
      if(response.request().method()!=="POST" || url.pathname!=="/auth/v1/token" || response.status()<400) return;
      pendingAuthResponses.push((async()=>{
        let payload={};
        try {
          const value=await response.json();
          if(value && typeof value==="object" && !Array.isArray(value)) payload=value;
        } catch {}
        const safeText=(value)=>{
          if(typeof value!=="string" && typeof value!=="number") return undefined;
          return String(value)
            .replaceAll(user.email,"[redacted-email]")
            .replaceAll(user.password,"[redacted-password]")
            .replace(/eyJ[A-Za-z0-9_-]+[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+/gu,"[redacted-token]")
            .slice(0,240);
        };
        return {
          status:response.status(),
          error:safeText(payload.error),
          error_code:safeText(payload.error_code),
          code:safeText(payload.code),
          message:safeText(payload.msg ?? payload.message ?? payload.error_description),
        };
      })());
    });
    await page.goto(u.toString(),{waitUntil:"domcontentloaded"});
    await page.getByLabel("Correo electrónico").fill(user.email);
    await page.getByLabel("Contraseña").fill(user.password);
    await page.getByRole("button",{name:"Ingresar"}).click();
    try {
      await page.getByRole("heading",{name:"¿Autorizar esta conexión?"}).waitFor({timeout:20000});
    } catch (error) {
      browserDiagnostics.authResponses=await Promise.all(pendingAuthResponses);
      const currentUrl=new URL(page.url());
      const safeUrl=`${currentUrl.origin}${currentUrl.pathname}?keys=${[...currentUrl.searchParams.keys()].join(",")}`;
      const body=(await page.locator("body").innerText().catch(()=>"(body unavailable)")).slice(0,4000);
      throw new Error(
        `OAuth consent page did not render. url=${safeUrl}; title=${await page.title().catch(()=>"")}; body=${JSON.stringify(body)}; diagnostics=${JSON.stringify(browserDiagnostics)}; cause=${error.message}`,
      );
    }
    const userSession=await page.evaluate((expectedUserId)=>{
      for(let i=0;i<localStorage.length;i++){
        const key=localStorage.key(i);
        if(!key) continue;
        try {
          const value=JSON.parse(localStorage.getItem(key)??"null");
          if(value?.user?.id===expectedUserId &&
             typeof value.access_token==="string" &&
             typeof value.refresh_token==="string"){
            return {access_token:value.access_token,refresh_token:value.refresh_token};
          }
        } catch {}
      }
      return null;
    },user.id);
    assert.ok(
      userSession?.access_token&&userSession?.refresh_token,
      "Authenticated user session was not persisted before OAuth grant revocation",
    );
    await page.getByText(callbackUri,{exact:false}).first().waitFor({timeout:10000});
    await page.getByRole("button",{name:"Autorizar",exact:true}).click();
    const result=await callback;
    assert.equal(result.state,state);
    assert.ok(result.code,`OAuth callback error: ${result.error}`);
    return {code:result.code,verifier,userSession};
  } finally { await context.close(); }
}

async function tokenRequest(body,label) {
  return json(await fetch(`${API_URL}/auth/v1/oauth/token`,{
    method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded",Accept:"application/json"},
    body:new URLSearchParams(body),
  }),label);
}

async function codeExchange(client,authz) {
  const token=await tokenRequest({
    grant_type:"authorization_code",client_id:client.client_id,redirect_uri:callbackUri,
    code:authz.code,code_verifier:authz.verifier,
  },"exchange authorization code");
  assert.ok(token.access_token && token.refresh_token);
  const header=JSON.parse(Buffer.from(token.access_token.split(".")[0],"base64url").toString());
  assert.ok(["ES256","RS256"].includes(header.alg),`Expected asymmetric JWT, got ${header.alg}`);
  return token;
}

async function refresh(client,token) {
  const next=await tokenRequest({
    grant_type:"refresh_token",client_id:client.client_id,refresh_token:token.refresh_token,
  },"refresh OAuth token");
  assert.ok(next.access_token && next.refresh_token);
  return next;
}

async function parseMcp(response) {
  const body=await response.text();
  if (!response.ok) return {status:response.status,headers:response.headers,body};
  if ((response.headers.get("content-type")??"").includes("text/event-stream")) {
    const lines=body.split(/\r?\n/u).filter(x=>x.startsWith("data:")).map(x=>x.slice(5).trim()).filter(Boolean);
    for (const line of lines.reverse()) { try { return {status:response.status,headers:response.headers,message:JSON.parse(line)}; } catch {} }
    throw new Error(`Unparseable MCP SSE: ${body.slice(0,1000)}`);
  }
  return {status:response.status,headers:response.headers,message:body?JSON.parse(body):undefined};
}

let rpcId=0;
function mcpClient(accessToken) {
  let sessionId;
  let version="2025-06-18";
  async function send(message,notification=false) {
    const headers={Accept:"application/json, text/event-stream","Content-Type":"application/json",apikey:PUBLISHABLE_KEY,Authorization:`Bearer ${accessToken}`,"MCP-Protocol-Version":version};
    if(sessionId) headers["MCP-Session-Id"]=sessionId;
    const response=await fetch(MCP_URL,{method:"POST",headers,body:JSON.stringify(message)});
    if(notification && response.status===202) return {};
    const result=await parseMcp(response);
    if(result.status>=400) throw new Error(`MCP HTTP ${result.status}: ${result.body.slice(0,1000)}`);
    sessionId=result.headers.get("mcp-session-id")??sessionId;
    return result.message;
  }
  return {
    async init() {
      const init=await send({jsonrpc:"2.0",id:++rpcId,method:"initialize",params:{protocolVersion:version,capabilities:{},clientInfo:{name:"scrapercreator-oauth-e2e",version:"1.0.0"}}});
      assert.ok(init?.result?.protocolVersion);
      version=init.result.protocolVersion;
      await send({jsonrpc:"2.0",method:"notifications/initialized",params:{}},true);
    },
    async tools() { const r=await send({jsonrpc:"2.0",id:++rpcId,method:"tools/list",params:{}}); return r?.result?.tools??[]; },
    async call(name,args={}) { const r=await send({jsonrpc:"2.0",id:++rpcId,method:"tools/call",params:{name,arguments:args}}); return r?.result; },
  };
}

function toolJson(result,label) {
  assert.ok(result,`${label}: missing tool result`);
  const text=result.content?.find(x=>x.type==="text")?.text;
  assert.ok(text,`${label}: missing text content`);
  return JSON.parse(text);
}

async function revokeGrant(userSession,clientId) {
  const client=createClient(API_URL,PUBLISHABLE_KEY,{auth:{autoRefreshToken:false,detectSessionInUrl:false,persistSession:false}});
  const session=await client.auth.setSession({
    access_token:userSession.access_token,
    refresh_token:userSession.refresh_token,
  });
  if(session.error) throw session.error;
  const revoke=await client.auth.oauth.revokeGrant({ clientId });
  if(revoke.error) throw revoke.error;
}

function revokeConnection(connectionId) {
  assert.match(connectionId,/^[0-9a-f-]{36}$/iu);
  const sql=`UPDATE private.agent_connections SET status='revoked',revoked_at=clock_timestamp() WHERE connection_id='${connectionId}'::uuid;
    SELECT CASE WHEN status='revoked' AND revoked_at IS NOT NULL THEN 'revoked' ELSE 'not_revoked' END
    FROM private.agent_connections WHERE connection_id='${connectionId}'::uuid;`;
  const result=execFileSync("psql",[DB_URL,"-X","-A","-t","-v","ON_ERROR_STOP=1","-c",sql],{encoding:"utf8"}).trim().split(/\r?\n/u).at(-1);
  assert.equal(result,"revoked");
}

function assertAudit(connectionId,requestId) {
  const sql=`SELECT count(*)::text FROM private.agent_activity_log WHERE connection_id='${connectionId}'::uuid AND request_id='${requestId}'::uuid AND action='agent_append_event' AND outcome='success';`;
  const result=execFileSync("psql",[DB_URL,"-X","-A","-t","-v","ON_ERROR_STOP=1","-c",sql],{encoding:"utf8"}).trim();
  assert.equal(result,"1","Expected exactly one attributed event write");
}

async function main() {
  const receiver=await callbackServer();
  const browser=await chromium.launch({headless:true});
  try {
    const [a,b]=await Promise.all([createUser("a"),createUser("b")]);
    seedUsers(a,b);
    const [ca,cb]=await Promise.all([registerClient("SCRAPERCREATOR test identity A"),registerClient("SCRAPERCREATOR test identity B")]);
    assert.notEqual(ca.client_id,cb.client_id);
    const [aa,ab]=await Promise.all([authorize(ca,a,receiver,browser),authorize(cb,b,receiver,browser)]);
    const [ta,tb]=await Promise.all([codeExchange(ca,aa),codeExchange(cb,ab)]);
    const [ra,rb]=await Promise.all([refresh(ca,ta),refresh(cb,tb)]);

    const anonymous=await fetch(MCP_URL,{method:"POST",headers:{Accept:"application/json, text/event-stream","Content-Type":"application/json",apikey:PUBLISHABLE_KEY},body:JSON.stringify({jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"anonymous",version:"1"}}})});
    assert.equal(anonymous.status,401);
    assert.ok((anonymous.headers.get("www-authenticate")??"").toLowerCase().includes("bearer"));

    const ma=mcpClient(ra.access_token), mb=mcpClient(rb.access_token);
    await Promise.all([ma.init(),mb.init()]);
    const [toolsA,toolsB]=await Promise.all([ma.tools(),mb.tools()]);
    const expected=["agent_whoami","agent_startup_packet","agent_read_task","agent_read_event","agent_list_claimable_tasks","agent_claim_task","agent_renew_task_lease","agent_release_task_lease","agent_append_event","agent_save_checkpoint","agent_update_task_status"];
    for(const name of expected){assert.ok(toolsA.some(t=>t.name===name),`A missing ${name}`);assert.ok(toolsB.some(t=>t.name===name),`B missing ${name}`);}

    const [wa,wb]=await Promise.all([ma.call("agent_whoami"),mb.call("agent_whoami")]);
    const whoA=toolJson(wa,"whoami A"),whoB=toolJson(wb,"whoami B");
    assert.equal(whoA.principal.agent_key,"mcp-oauth-e2e-a");
    assert.equal(whoB.principal.agent_key,"mcp-oauth-e2e-b");
    assert.equal(whoA.connection.transport_kind,"chatgpt_mcp");
    assert.notEqual(whoA.connection.connection_id,whoB.connection.connection_id);

    const task=toolJson(await ma.call("agent_read_task",{task_id:"MCP-OAUTH-E2E-LEASE"}),"read task");
    assert.equal(task.task?.task_id??task.task_id,"MCP-OAUTH-E2E-LEASE");

    const claim=toolJson(await ma.call("agent_claim_task",{task_id:"MCP-OAUTH-E2E-LEASE",request_id:randomUUID()}),"claim A");
    assert.equal(claim.claimed,true);
    const generation=Number(claim.lease_generation);
    assert.ok(generation>0);
    const denied=await mb.call("agent_claim_task",{task_id:"MCP-OAUTH-E2E-LEASE",request_id:randomUUID()});
    assert.equal(denied?.isError,true,"B must not take A's active task lease");
    assert.equal(toolJson(denied,"lease conflict B").error,"task_lease_conflict",
      "B must be rejected by active-lease ownership, not by missing capability");

    const writeRequest=randomUUID();
    const appended=toolJson(await ma.call("agent_append_event",{
      event_type:"progress",summary:"OAuth/MCP E2E attributed event.",
      details:{fixture:"oauth-mcp-e2e",actor:"A"},
      task_id:"MCP-OAUTH-E2E-LEASE",lease_generation:generation,
      source_refs:{test:"agent-mcp-oauth-e2e.mjs"},tags:["oauth","mcp","e2e"],request_id:writeRequest,
    }),"append event");
    assert.ok(appended.event_id);
    assertAudit(whoA.connection.connection_id,writeRequest);
    const readEvent=toolJson(await mb.call("agent_read_event",{event_id:appended.event_id}),"read event B");
    assert.equal(readEvent.summary,"OAuth/MCP E2E attributed event.");

    await revokeGrant(aa.userSession,ca.client_id);
    const afterRevoke=await fetch(`${API_URL}/auth/v1/oauth/token`,{
      method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},
      body:new URLSearchParams({grant_type:"refresh_token",client_id:ca.client_id,refresh_token:ra.refresh_token}),
    });
    assert.ok(!afterRevoke.ok,"Revoked OAuth grant must invalidate refresh token");
    const survivingRefresh = await refresh(cb,rb);
    assert.ok(survivingRefresh.access_token,"Revoking A's OAuth grant must not invalidate B's independent grant");
    revokeConnection(whoA.connection.connection_id);
    const revokedWhoA = await ma.call("agent_whoami");
    assert.equal(revokedWhoA?.isError,true,"A's revoked connection must be rejected");
    assert.equal(toolJson(revokedWhoA,"revoked whoami A").error,"agent_authentication_required");
    const survivor=toolJson(await mb.call("agent_whoami"),"whoami B after A revoke");
    assert.equal(survivor.principal.agent_key,"mcp-oauth-e2e-b");

    console.log(JSON.stringify({
      result:"passed",users:2,dynamic_registration:"passed",pkce_and_consent:"passed",
      asymmetric_jwt:"passed",refresh_rotation:"passed",anonymous_mcp_challenge:"passed",
      mcp_tools:expected.length,identity_isolation:"passed",shared_memory:"passed",
      lease_exclusion:"passed",attributed_write_and_audit:"passed",
      oauth_grant_revocation:"passed",connection_revocation_isolation:"passed",
    },null,2));
  } finally {
    await browser.close();
    await new Promise(resolve=>receiver.server.close(resolve));
  }
}
main().catch(error=>{console.error(error instanceof Error?error.stack:String(error));process.exitCode=1;});
