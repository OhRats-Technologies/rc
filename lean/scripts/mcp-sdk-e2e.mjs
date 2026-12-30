#!/usr/bin/env node
// Official MCP SDK e2e against a live RC server (invoked by lean/scripts/node-e2e.py).
//
// Normal mode (RC_MCP_TOKEN_FILE set): connects with the official SDK Client +
// StreamableHTTPClientTransport using a static-token OAuthClientProvider, then
// exercises machines_list and process_run/process_input/process_status/process_cancel
// against RC_MCP_DEVICE_ID on the real `rc run` NodeAgent.
// Discovery mode (RC_MCP_DISCOVER_ONLY=1): connects without credentials (must throw
// UnauthorizedError), then fetches the OAuth protected-resource and
// authorization-server metadata documents.
import { readFileSync } from "node:fs";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { UnauthorizedError } from "@modelcontextprotocol/sdk/client/auth.js";

const MCP_URL = process.env.RC_MCP_URL || "http://127.0.0.1:18125/mcp";
const ORIGIN = new URL(MCP_URL).origin;
const DEVICE_ID = process.env.RC_MCP_DEVICE_ID || "";

function fail(msg) {
  throw new Error(msg);
}
function check(cond, msg) {
  if (!cond) fail(msg);
}
function chunkText(sc) {
  return (sc?.chunks ?? []).map((c) => {
    if (c.encoding === "base64") return Buffer.from(c.data ?? "", "base64").toString("utf8");
    return c.data ?? "";
  }).join("");
}
function statusOf(sc) {
  return sc?.status ?? sc?.state ?? "";
}

async function discoveryOnly() {
  const client = new Client({ name: "rc-sdk-e2e-discovery", version: "1.0.0" }, { capabilities: {} });
  const transport = new StreamableHTTPClientTransport(new URL(MCP_URL));
  let unauthorized = false;
  try {
    await client.connect(transport);
  } catch (e) {
    unauthorized = e instanceof UnauthorizedError || /401|unauthorized|invalid_token|Streamable HTTP error/i.test(String(e?.message ?? e));
    if (!unauthorized) throw e;
  } finally {
    await client.close().catch(() => {});
  }
  check(unauthorized, "unauthenticated SDK connect unexpectedly succeeded");
  console.log("PASS discovery connect rejected as UnauthorizedError");

  for (const suffix of ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"]) {
    const res = await fetch(ORIGIN + suffix);
    check(res.status === 200, `GET ${suffix} -> ${res.status}`);
    const meta = await res.json();
    check(meta.resource && meta.authorization_servers?.length && meta.scopes_supported?.length
      && meta.bearer_methods_supported?.length, `bad protected-resource metadata: ${JSON.stringify(meta)}`);
    console.log(`PASS discovery protected-resource ${suffix}: ${JSON.stringify(meta)}`);
  }
  const asRes = await fetch(ORIGIN + "/.well-known/oauth-authorization-server");
  check(asRes.status === 200, `GET authorization-server metadata -> ${asRes.status}`);
  const asMeta = await asRes.json();
  check(asMeta.response_types_supported?.includes("code"), "response_types_supported must include code");
  check(asMeta.grant_types_supported?.length, "grant_types_supported missing");
  check(asMeta.code_challenge_methods_supported?.includes("S256"), "code_challenge_methods_supported must include S256");
  check(asMeta.token_endpoint_auth_methods_supported?.includes("none"), "token_endpoint_auth_methods_supported must include none");
  check(asMeta.scopes_supported?.length, "scopes_supported missing");
  console.log(`PASS discovery authorization-server: ${JSON.stringify(asMeta)}`);
}

function loadToken() {
  const file = process.env.RC_MCP_TOKEN_FILE;
  check(file, "RC_MCP_TOKEN_FILE is required in SDK token mode");
  const raw = readFileSync(file, "utf8").trim();
  try {
    const j = JSON.parse(raw);
    check(j.access_token, "token file JSON has no access_token");
    return j;
  } catch (e) {
    if (e instanceof SyntaxError) return { access_token: raw };
    throw e;
  }
}

async function sdkSession() {
  const stored = loadToken();
  const clientId = stored.client_id || process.env.RC_MCP_CLIENT_ID || "rc-sdk-e2e";
  const provider = {
    redirectUrl: "http://127.0.0.1:9/callback",
    clientMetadata: {
      client_name: "rc-sdk-e2e",
      redirect_uris: ["http://127.0.0.1:9/callback"],
      application_type: "native",
      token_endpoint_auth_method: "none",
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      scope: "mcp:observe mcp:terminal",
    },
    clientInformation: () => ({ client_id: clientId, issuer: ORIGIN }),
    saveClientInformation: async () => {},
    tokens: async () => ({ access_token: stored.access_token, token_type: "Bearer" }),
    saveTokens: async () => {},
    redirectToAuthorization: async () => {
      throw new Error("unexpected redirectToAuthorization: static token should have been accepted");
    },
    saveCodeVerifier: async () => {},
    codeVerifier: async () => {
      throw new Error("unexpected codeVerifier request: static token should have been accepted");
    },
    state: async () => "rc-sdk-e2e-state",
    invalidateCredentials: async () => {},
  };
  const client = new Client({ name: "rc-sdk-e2e", version: "1.0.0" }, { capabilities: {} });
  const transport = new StreamableHTTPClientTransport(new URL(MCP_URL), { authProvider: provider });
  await client.connect(transport);
  console.log("PASS sdk connect (initialize + notifications/initialized + protocol negotiation)");
  return client;
}

async function call(client, name, args) {
  const res = await client.callTool({ name, arguments: args });
  check(!res.isError, `${name} returned tool error: ${JSON.stringify(res)}`);
  return res.structuredContent ?? {};
}

async function main() {
  if (process.env.RC_MCP_DISCOVER_ONLY === "1") {
    await discoveryOnly();
    return;
  }
  check(DEVICE_ID, "RC_MCP_DEVICE_ID is required in SDK token mode");
  const client = await sdkSession();
  try {
    const { tools } = await client.listTools();
    const names = tools.map((t) => t.name);
    check(tools.length === 6, `expected 6 tools, got ${tools.length}: ${names.join(",")}`);
    check(tools.every((t) => t.outputSchema), "every tool must publish outputSchema");
    console.log("PASS sdk listTools (6 tools, every tool has outputSchema)");

    const listed = await call(client, "machines_list", {});
    check(Array.isArray(listed.machines), `machines_list structuredContent.machines missing: ${JSON.stringify(listed)}`);
    check(listed.machines.some((m) => m.id === DEVICE_ID),
      `machines_list does not include ${DEVICE_ID}: ${JSON.stringify(listed.machines)}`);
    console.log("PASS sdk machines_list (structuredContent.machines contains the enrolled device)");

    const echo = await call(client, "process_run", {
      deviceId: DEVICE_ID, argv: ["/bin/echo", "REMOTE_MCP_OK"], waitSeconds: 10,
    });
    check(statusOf(echo) === "exited", `process_run echo status=${statusOf(echo)}: ${JSON.stringify(echo)}`);
    check(echo.exitCode === 0, `process_run echo exitCode=${echo.exitCode}`);
    check(chunkText(echo).includes("REMOTE_MCP_OK"),
      `process_run echo chunks missing stdout: ${JSON.stringify(echo.chunks)}`);
    console.log("PASS sdk process_run echo (structuredContent.chunks stdout, exited, exitCode 0)");

    const cat = await call(client, "process_run", { deviceId: DEVICE_ID, argv: ["/bin/cat"] });
    const catId = cat.processId ?? cat.id;
    check(catId, `process_run /bin/cat returned no processId: ${JSON.stringify(cat)}`);
    await call(client, "process_input", {
      deviceId: DEVICE_ID, processId: catId, data: "sdk-cat-ok\n", encoding: "text", eof: true,
    });
    let status = {};
    for (let i = 0; i < 50; i++) {
      status = await call(client, "process_status", {
        deviceId: DEVICE_ID, processId: catId, cursor: 0, maxBytes: 65536,
      });
      if (statusOf(status) === "exited") break;
      await new Promise((r) => setTimeout(r, 100));
    }
    check(statusOf(status) === "exited", `process_status /bin/cat never exited: ${JSON.stringify(status)}`);
    check(chunkText(status).includes("sdk-cat-ok"),
      `process_status chunks missing echoed input: ${JSON.stringify(status.chunks)}`);
    console.log("PASS sdk process_input/process_status (/bin/cat echo, exited)");

    const sleep = await call(client, "process_run", { deviceId: DEVICE_ID, argv: ["/bin/sleep", "30"] });
    const sleepId = sleep.processId ?? sleep.id;
    check(sleepId, `process_run /bin/sleep returned no processId: ${JSON.stringify(sleep)}`);
    const cancelled = await call(client, "process_cancel", {
      deviceId: DEVICE_ID, processId: sleepId, signal: "TERM",
    });
    check(cancelled.accepted === true, `process_cancel not accepted: ${JSON.stringify(cancelled)}`);
    console.log("PASS sdk process_cancel (/bin/sleep TERM accepted)");
  } finally {
    await client.close().catch(() => {});
  }
}

main().catch((e) => {
  console.error(`FAIL sdk e2e: ${e?.stack ?? e}`);
  process.exit(1);
});
