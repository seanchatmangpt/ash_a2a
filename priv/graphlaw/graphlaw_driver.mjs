// Real host-side WASI preview1 driver for graphlaw.wasm.
// Protocol:
//   stdin  : {"wasm":"<abs path>","calls":[{"fn":"graph_hash","args":["..."]}]}
//   stdout : {"ok":true,"results":[{"ok":"<string>"}|{"error":"..."}]}
//   stdout : {"ok":false,"error":"..."}

import fs from 'node:fs';
import { instantiateGraphlawWasm } from './wasi_abi.mjs';

function readStdin() {
  return new Promise((resolve, reject) => {
    let buf = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', (d) => (buf += d));
    process.stdin.on('end', () => resolve(buf));
    process.stdin.on('error', reject);
  });
}

function fail(message) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(message) }));
  process.exit(0);
}

const raw = await readStdin();

let request;
try {
  request = JSON.parse(raw);
} catch (e) {
  fail(`stdin is not valid JSON: ${e.message}`);
}

const wasmPath = request.wasm;
if (typeof wasmPath !== 'string' || wasmPath.length === 0) {
  fail('request.wasm must be a non-empty absolute path string');
}
if (!fs.existsSync(wasmPath)) {
  fail(`wasm module not found at ${wasmPath}`);
}

const calls = Array.isArray(request.calls) ? request.calls : null;
if (calls === null) {
  fail('request.calls must be an array');
}

let rt;
try {
  const bytes = fs.readFileSync(wasmPath);
  rt = instantiateGraphlawWasm(bytes, { randomMode: 'deterministic' });
} catch (e) {
  fail(`wasm instantiation failed: ${e.message}`);
}

const results = [];
for (const call of calls) {
  try {
    if (call && typeof call.op === 'string') {
      results.push({ ok: JSON.stringify(rt.callJson(call)) });
      continue;
    }
    const fnName = call && call.fn;
    const args = (call && call.args) || [];
    if (typeof fnName !== 'string') {
      results.push({ error: 'call.fn must be a string' });
      continue;
    }
    if (!Array.isArray(args) || args.some((a) => typeof a !== 'string')) {
      results.push({ error: 'call.args must be an array of strings' });
      continue;
    }
    results.push({ ok: rt.runNamed(fnName, args) });
  } catch (e) {
    results.push({ error: String(e && e.message ? e.message : e) });
  }
}

process.stdout.write(JSON.stringify({ ok: true, results }));
