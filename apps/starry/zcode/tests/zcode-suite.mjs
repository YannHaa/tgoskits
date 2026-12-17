#!/usr/bin/env node
/**
 * Cross-OS automated functional test suite for ZCode CLI (`apps/starry/zcode`).
 * Runs identically on Linux hosts and StarryOS QEMU guests using local loopback
 * Mock OpenAI SSE and HTTP servers (offline, deterministic, zero real secrets).
 */

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";

const ZCODE_SCRIPT = process.env.ZCODE_SCRIPT || "";
const ZCODE_BIN = process.env.ZCODE_BIN || "/usr/local/bin/zcode";
const MODEL_ID = "mock-model";
const INVOCATION_TIMEOUT_MS = Number(process.env.ZCODE_TEST_TIMEOUT_MS || 120_000);

function messageText(msg) {
  if (!msg) return "";
  if (typeof msg.content === "string") return msg.content;
  if (Array.isArray(msg.content)) {
    return msg.content
      .map((part) => (typeof part === "string" ? part : part?.text ?? JSON.stringify(part)))
      .join("\n");
  }
  return JSON.stringify(msg);
}

function lastToolOutput(messages) {
  for (let i = messages.length - 1; i >= 0; i--) {
    if (messages[i]?.role === "tool") {
      return messageText(messages[i]);
    }
  }
  return "";
}

function allMessagesText(messages) {
  return messages.map(messageText).join("\n");
}

function writeChatResponse(res, stream, reply, callId = "call_mock_1") {
  const isTool = typeof reply !== "string";
  const message = isTool
    ? {
        role: "assistant",
        content: "",
        tool_calls: [
          {
            id: callId,
            type: "function",
            function: {
              name: reply.tool,
              arguments: JSON.stringify(reply.input),
            },
          },
        ],
      }
    : { role: "assistant", content: reply };

  const usage = { prompt_tokens: 100, completion_tokens: 12, total_tokens: 112 };
  const id = `chatcmpl-${callId}`;

  if (!stream) {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(
      JSON.stringify({
        id,
        object: "chat.completion",
        created: 1,
        model: MODEL_ID,
        choices: [
          {
            index: 0,
            message,
            finish_reason: isTool ? "tool_calls" : "stop",
          },
        ],
        usage,
      }),
    );
    return;
  }

  const delta = isTool ? { tool_calls: [{ index: 0, ...message.tool_calls[0] }] } : message;
  const frame = (choices, extra = {}) =>
    `data: ${JSON.stringify({
      id,
      object: "chat.completion.chunk",
      created: 1,
      model: MODEL_ID,
      choices,
      ...extra,
    })}\n\n`;

  res.writeHead(200, {
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-cache",
    Connection: "close",
  });
  res.end(
    frame([{ index: 0, delta, finish_reason: null }]) +
      frame([{ index: 0, delta: {}, finish_reason: isTool ? "tool_calls" : "stop" }]) +
      frame([], { usage }) +
      "data: [DONE]\n\n",
  );
}

async function startMockOpenAiServer() {
  let handler = null;
  let error = null;
  let step = 0;

  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      try {
        if (req.method !== "POST" || !req.url?.startsWith("/v1/chat/completions")) {
          res.writeHead(404, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: { message: `unexpected path ${req.method} ${req.url}` } }));
          return;
        }
        const payload = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
        if (!handler) {
          throw new Error("no active mock handler");
        }
        step += 1;
        const reply = handler({ step, payload, messages: payload.messages || [] });
        writeChatResponse(res, Boolean(payload.stream), reply, `call_s${step}`);
      } catch (err) {
        error ??= err;
        res.writeHead(400, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: { message: String(err?.stack || err) } }));
      }
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}/v1`,
    setHandler(fn) {
      handler = fn;
      error = null;
      step = 0;
    },
    assertNoError() {
      if (error) throw error;
    },
    getStep() {
      return step;
    },
    close() {
      server.closeAllConnections?.();
      return new Promise((resolve) => server.close(resolve));
    },
  };
}

async function startLoopbackTargetServer() {
  let pingHits = 0;
  const echoBodies = [];

  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const body = Buffer.concat(chunks).toString("utf8");
      if (req.method === "GET" && req.url === "/ping") {
        pingHits += 1;
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end("PONG_STARRY");
        return;
      }
      if (req.method === "POST" && req.url === "/echo") {
        echoBodies.push(body);
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(`ECHO:${body}`);
        return;
      }
      res.writeHead(404, { "Content-Type": "text/plain" });
      res.end("NOT_FOUND");
    });
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    stats() {
      return { pingHits, echoBodies: [...echoBodies] };
    },
    close() {
      server.closeAllConnections?.();
      return new Promise((resolve) => server.close(resolve));
    },
  };
}

function writeIsolatedConfig(homeDir, mockBaseUrl) {
  fs.mkdirSync(path.join(homeDir, ".zcode", "cli"), { recursive: true });
  fs.writeFileSync(
    path.join(homeDir, "builtin.json"),
    JSON.stringify({
      schemaVersion: 1,
      revision: 1,
      config: {
        providerConfigRules: { templateRules: [], providerRules: [] },
        modelConfigRules: {
          modelRules: [
            {
              modelMatch: ".*",
              config: {
                enabled: true,
                properties: {
                  contextWindow: 1_000_000,
                  requiresMfjsToolSchema: false,
                  inputFormat: {
                    supportsText: true,
                    supportsImage: false,
                    supportsVideo: false,
                    supportsAudio: false,
                    supportsPdf: false,
                  },
                  outputFormat: { supportsText: true },
                  supportsToolCall: true,
                  supportsJsonSchemaOutput: false,
                  supportsNativeWebSearch: false,
                  supportsMidConversationSystem: false,
                },
                optionSpecs: {
                  reasoningLevel: { values: ["disabled"], map: "{}" },
                  maxOutputTokens: { max: 8192, map: "{'max_tokens': maxOutputTokens}" },
                },
              },
            },
          ],
          modelApiRules: [],
          providerSiteRules: [],
          templateModelRules: [],
          builtinProviderModelRules: [],
        },
      },
    }),
  );

  fs.writeFileSync(
    path.join(homeDir, "personal.json"),
    JSON.stringify({
      schemaVersion: 1,
      config: {
        providerConfigRules: {
          providerRules: [
            {
              providerId: "fixture",
              config: {
                group: "standard-personal",
                personalModelIds: [MODEL_ID],
                access: { type: "api-key", apiKey: "local-fixture-key" },
                api: { type: "openai-chat-completions", baseUrl: mockBaseUrl },
              },
            },
          ],
        },
        modelConfigRules: { providerModelRules: [], manualProviderModelRules: [] },
        defaultModelSelection: { providerId: "fixture", modelId: MODEL_ID },
      },
    }),
  );

  fs.writeFileSync(
    path.join(homeDir, ".zcode", "cli", "config.json"),
    JSON.stringify({
      features: { memory: false, mcp: false, subagent: false, skill: false },
      plugins: { enabled: false },
      skills: { enabled: false },
    }),
  );
}

function buildZcodeEnv(homeDir) {
  return {
    ...process.env,
    PATH: process.env.PATH || "/usr/local/bin:/usr/bin:/bin:/sbin",
    HOME: homeDir,
    ZCODE_ENV: "test",
    ZCODE_DATA_BASE_DIR: homeDir,
    ZCODE_STORAGE_DIR: path.join(homeDir, "storage"),
    ZCODE_SESSION_DB_PATH: path.join(homeDir, "sessions.db"),
    ZCODE_BUILTIN_PROVIDER_CONFIG_FILE: path.join(homeDir, "builtin.json"),
    ZCODE_PERSONAL_PROVIDER_CONFIG_FILE: path.join(homeDir, "personal.json"),
    ZCODE_MODEL_TELEMETRY_ENABLED: "false",
  };
}

function spawnZcode(args, { cwd, env }) {
  const cmd = ZCODE_SCRIPT ? process.execPath : ZCODE_BIN;
  const fullArgs = ZCODE_SCRIPT ? [ZCODE_SCRIPT, ...args] : args;

  return new Promise((resolve, reject) => {
    const child = spawn(cmd, fullArgs, {
      cwd,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => {
      stdout += d;
    });
    child.stderr.on("data", (d) => {
      stderr += d;
    });
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error(`zcode timed out after ${INVOCATION_TIMEOUT_MS}ms: ${args.join(" ")}\nSTDERR:${stderr}`));
    }, INVOCATION_TIMEOUT_MS);

    child.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal, stdout, stderr });
    });
  });
}

async function runZcodeJson(prompt, { workDir, homeDir, mockBaseUrl, extraArgs = [] }) {
  writeIsolatedConfig(homeDir, mockBaseUrl);
  const env = buildZcodeEnv(homeDir);
  const args = [
    "-p",
    prompt,
    "--mode",
    "yolo",
    "--output-format",
    "json",
    "--cwd",
    workDir,
    ...extraArgs,
  ];
  const res = await spawnZcode(args, { cwd: workDir, env });
  assert.equal(
    res.code,
    0,
    `expected exit 0, got code=${res.code} signal=${res.signal}\nSTDOUT:${res.stdout}\nSTDERR:${res.stderr}`,
  );
  const parsed = JSON.parse(res.stdout.trim());
  return { ...res, parsed };
}

function createScriptRunner(steps) {
  return ({ step, messages }) => {
    const idx = step - 1;
    assert.ok(idx < steps.length, `unexpected extra model call step=${step}`);
    const entry = steps[idx];
    return typeof entry === "function" ? entry({ step, messages }) : entry;
  };
}

async function main() {
  const rootTmp = fs.mkdtempSync(path.join(os.tmpdir(), "zcode-l2-"));
  const mockAi = await startMockOpenAiServer();
  const httpTarget = await startLoopbackTargetServer();

  let passed = 0;
  let failed = 0;

  async function runCase(name, fn) {
    const caseDir = fs.mkdtempSync(path.join(rootTmp, `${name}-`));
    const homeDir = path.join(caseDir, "home");
    const workDir = path.join(caseDir, "work");
    fs.mkdirSync(homeDir, { recursive: true });
    fs.mkdirSync(workDir, { recursive: true });
    const t0 = Date.now();
    try {
      await fn({ homeDir, workDir });
      mockAi.assertNoError();
      passed += 1;
      console.log(`PASS ${name} elapsed_ms=${Date.now() - t0}`);
    } catch (err) {
      failed += 1;
      console.log(`FAIL ${name} elapsed_ms=${Date.now() - t0} error=${err?.stack || err}`);
    }
  }

  try {
    // T01: Offline CLI commands
    await runCase("T01_offline_cli", async ({ homeDir, workDir }) => {
      const env = buildZcodeEnv(homeDir);
      const ver = await spawnZcode(["--version"], { cwd: workDir, env });
      assert.equal(ver.code, 0, ver.stderr);
      assert.equal(ver.stdout.trim(), "0.18.4");

      const help = await spawnZcode(["--help"], { cwd: workDir, env });
      assert.equal(help.code, 0, help.stderr);
      assert.match(help.stdout, /--prompt/);
      assert.match(help.stdout, /--json/);

      const doc = await spawnZcode(["doctor", "--json"], { cwd: workDir, env });
      assert.equal(doc.code, 0, doc.stderr);
      const info = JSON.parse(doc.stdout);
      assert.equal(info.cli.version, "0.18.4");
      assert.equal(info.runtime.processTitle, "zcode-cli");
    });

    // T02: Headless JSON prompt round-trip
    await runCase("T02_headless_prompt", async ({ homeDir, workDir }) => {
      mockAi.setHandler(createScriptRunner(["ZCODE_T02_OK"]));
      const { parsed } = await runZcodeJson("Reply with ZCODE_T02_OK", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.match(parsed.sessionId, /^sess_/);
      assert.equal(parsed.response, "ZCODE_T02_OK");
      assert.equal(mockAi.getStep(), 1);
    });

    // T03: Write -> Read -> Edit file lifecycle
    await runCase("T03_fs_write_read_edit", async ({ homeDir, workDir }) => {
      const target = path.join(workDir, "notes.txt");
      mockAi.setHandler(
        createScriptRunner([
          { tool: "Write", input: { file_path: target, content: "alpha\nbeta\ngamma\n" } },
          { tool: "Read", input: { file_path: target } },
          ({ messages }) => {
            assert.match(lastToolOutput(messages), /beta/);
            return {
              tool: "Edit",
              input: { file_path: target, old_string: "beta", new_string: "BETA_EDITED" },
            };
          },
          () => "T03_FS_OK",
        ]),
      );
      const { parsed } = await runZcodeJson("Create, read, and edit notes.txt", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(parsed.response, "T03_FS_OK");
      assert.equal(fs.readFileSync(target, "utf8"), "alpha\nBETA_EDITED\ngamma\n");
    });

    // T04: Shell execution via Bash tool running Node.js script
    await runCase("T04_shell_exec", async ({ homeDir, workDir }) => {
      const script = path.join(workDir, "calc.mjs");
      mockAi.setHandler(
        createScriptRunner([
          {
            tool: "Write",
            input: { file_path: script, content: 'console.log("CALC_SUM=" + (20 + 22));\n' },
          },
          { tool: "Bash", input: { command: "node calc.mjs && echo SHELL_RC_OK" } },
          ({ messages }) => {
            const out = lastToolOutput(messages);
            assert.match(out, /CALC_SUM=42/);
            assert.match(out, /SHELL_RC_OK/);
            return "T04_SHELL_OK";
          },
        ]),
      );
      const { parsed } = await runZcodeJson("Write and execute calc.mjs", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(parsed.response, "T04_SHELL_OK");
    });

    // T05: Code search with ripgrep via Bash tool
    await runCase("T05_code_search", async ({ homeDir, workDir }) => {
      fs.mkdirSync(path.join(workDir, "src", "sub"), { recursive: true });
      fs.writeFileSync(path.join(workDir, "src", "a.js"), "export const a = 1;\n");
      fs.writeFileSync(
        path.join(workDir, "src", "sub", "b.js"),
        "export const x = 0;\nexport const needle = 'STARRY_NEEDLE_7741';\n",
      );
      fs.writeFileSync(path.join(workDir, "src", "c.js"), "export const c = 3;\n");

      mockAi.setHandler(
        createScriptRunner([
          { tool: "Bash", input: { command: "rg -n STARRY_NEEDLE_7741 src" } },
          ({ messages }) => {
            const out = lastToolOutput(messages);
            assert.match(out, /b\.js:2:/);
            assert.match(out, /STARRY_NEEDLE_7741/);
            return "T05_SEARCH_OK";
          },
        ]),
      );
      const { parsed } = await runZcodeJson("Search src for STARRY_NEEDLE_7741", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(parsed.response, "T05_SEARCH_OK");
    });

    // T06: Git repository operations (init, add, commit, Edit, diff, commit)
    await runCase("T06_git_ops", async ({ homeDir, workDir }) => {
      const appFile = path.join(workDir, "app.txt");
      mockAi.setHandler(
        createScriptRunner([
          {
            tool: "Bash",
            input: {
              command:
                "git init -b main && git config user.name test && git config user.email test@example.com && printf 'v1\\n' > app.txt && git add app.txt && git commit -m init",
            },
          },
          { tool: "Read", input: { file_path: appFile } },
          { tool: "Edit", input: { file_path: appFile, old_string: "v1", new_string: "v2" } },
          {
            tool: "Bash",
            input: {
              command:
                "git diff -- app.txt && git add app.txt && git commit -m update && git rev-list --count HEAD",
            },
          },
          ({ messages }) => {
            const out = lastToolOutput(messages);
            assert.match(out, /-v1/);
            assert.match(out, /\+v2/);
            assert.match(out, /\b2\b/);
            return "T06_GIT_OK";
          },
        ]),
      );
      const { parsed } = await runZcodeJson("Initialize git repo, commit v1, edit to v2, commit", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(parsed.response, "T06_GIT_OK");
      assert.equal(fs.readFileSync(appFile, "utf8"), "v2\n");
      const count = execFileSync("git", ["-C", workDir, "rev-list", "--count", "HEAD"], {
        encoding: "utf8",
      }).trim();
      assert.equal(count, "2");
      const dirty = execFileSync("git", ["-C", workDir, "status", "--porcelain"], {
        encoding: "utf8",
      }).trim();
      assert.equal(dirty, "");
    });

    // T07: Local loopback HTTP GET & POST via curl
    await runCase("T07_http_loopback", async ({ homeDir, workDir }) => {
      mockAi.setHandler(
        createScriptRunner([
          {
            tool: "Bash",
            input: {
              command: `curl -fsS ${httpTarget.baseUrl}/ping && echo && curl -fsS -X POST -d 'hello-net' ${httpTarget.baseUrl}/echo`,
            },
          },
          ({ messages }) => {
            const out = lastToolOutput(messages);
            assert.match(out, /PONG_STARRY/);
            assert.match(out, /ECHO:hello-net/);
            return "T07_NET_OK";
          },
        ]),
      );
      const { parsed } = await runZcodeJson("Query local HTTP endpoints", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(parsed.response, "T07_NET_OK");
      const netStats = httpTarget.stats();
      assert.equal(netStats.pingHits, 1);
      assert.deepEqual(netStats.echoBodies, ["hello-net"]);
    });

    // T08: Multi-process session persistence & --resume
    await runCase("T08_session_resume", async ({ homeDir, workDir }) => {
      const token = "TOKEN_98765_STARRY";
      mockAi.setHandler(createScriptRunner(["STORED_OK"]));
      const turn1 = await runZcodeJson(`Remember token ${token}`, {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
      });
      assert.equal(turn1.parsed.response, "STORED_OK");

      mockAi.setHandler(
        createScriptRunner([
          ({ messages }) => {
            const full = allMessagesText(messages);
            assert.ok(full.includes(token), "resumed history missing turn 1 user token");
            assert.ok(full.includes("STORED_OK"), "resumed history missing turn 1 assistant reply");
            return `RESUMED_${token}`;
          },
        ]),
      );
      const turn2 = await runZcodeJson("Repeat the remembered token", {
        workDir,
        homeDir,
        mockBaseUrl: mockAi.baseUrl,
        extraArgs: ["--resume", turn1.parsed.sessionId],
      });
      assert.equal(turn2.parsed.sessionId, turn1.parsed.sessionId);
      assert.equal(turn2.parsed.response, `RESUMED_${token}`);
    });
  } finally {
    await Promise.allSettled([mockAi.close(), httpTarget.close()]);
    fs.rmSync(rootTmp, { recursive: true, force: true });
  }

  console.log(`RESULT zcode-suite passed=${passed}/8 failed=${failed}`);
  if (failed > 0) {
    console.log("STARRY_ZCODE_L2_FAILED");
    process.exit(1);
  }
  console.log("STARRY_ZCODE_L2_PASSED");
}

main().catch((err) => {
  console.error(err?.stack || err);
  console.log("STARRY_ZCODE_L2_FAILED");
  process.exit(1);
});
