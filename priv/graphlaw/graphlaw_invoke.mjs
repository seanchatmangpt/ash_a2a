// Real WASI preview1 host binding for graphlaw.wasm.
// Usage:  node graphlaw_invoke.mjs <wasm_path> <request_json_path>
// Request: {"calls": [{"fn": "graph_hash", "args": ["<ttl>"]}, ...]}
// Response (stdout): {"ok": true, "results": ["...", ...]}

import fs from 'node:fs';
import { instantiateGraphlawWasm } from './wasi_abi.mjs';

function fail(message) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(message) }));
  process.exit(0);
}

const wasmPath = process.argv[2];
const requestPath = process.argv[3];

if (!wasmPath || !requestPath) {
  fail('usage: graphlaw_invoke.mjs <wasm_path> <request_json_path>');
}

let bytes;
let request;
try {
  bytes = fs.readFileSync(wasmPath);
} catch (e) {
  fail(`cannot read wasm at ${wasmPath}: ${e.message}`);
}
try {
  request = JSON.parse(fs.readFileSync(requestPath, 'utf8'));
} catch (e) {
  fail(`cannot read request at ${requestPath}: ${e.message}`);
}

let rt;
try {
  rt = instantiateGraphlawWasm(bytes, { randomMode: 'crypto' });
} catch (e) {
  fail(`wasm instantiation failed: ${e.message}`);
}

try {
  const calls = Array.isArray(request.calls) ? request.calls : [];
  const results = calls.map((c) => {
    if (c && typeof c.op === 'string') {
      return JSON.stringify(rt.callJson(c));
    }
    return rt.runNamed(c.fn, Array.isArray(c.args) ? c.args : []);
  });
  process.stdout.write(
    JSON.stringify({ ok: true, results, exports: rt.declaredExports.length }),
  );
} catch (e) {
  fail(e.message);
}
