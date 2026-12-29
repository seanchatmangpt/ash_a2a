// Minimal, dependency-free WASI preview1 host for graphlaw.wasm.
// Protocol:
//   argv[2]: path to JSON request file, OR stdin:
//            {"wasm":"<abs path>","calls":[{"fn":"graph_hash","args":["..."]}]}
//   stdout : {"ok":true,"results":["..."],"exports":[...],"imports":[...]}
//            {"ok":false,"code":"...","message":"..."}
// Exit code is 0 on {"ok":true} and 1 otherwise.

import fs from 'node:fs';
import { instantiateGraphlawWasm } from '../wasi_abi.mjs';

function fail(code, message) {
  process.stdout.write(JSON.stringify({ ok: false, code, message }) + '\n');
  process.exit(1);
}

function readRequest() {
  const fromFile = process.argv[2];
  try {
    return fs.readFileSync(fromFile === undefined ? 0 : fromFile, 'utf8');
  } catch (e) {
    fail('request_read_failed', String(e && e.message ? e.message : e));
  }
}

const raw = readRequest();
let req;
try {
  req = JSON.parse(raw);
} catch (e) {
  fail('bad_request_json', String(e && e.message ? e.message : e));
}

if (!req || typeof req.wasm !== 'string') {
  fail('bad_request_shape', 'request must be {"wasm": path, "calls": [...]}');
}

let bytes;
try {
  bytes = fs.readFileSync(req.wasm);
} catch (e) {
  fail('wasm_read_failed', String(e && e.message ? e.message : e));
}

let rt;
try {
  rt = instantiateGraphlawWasm(bytes, { randomMode: 'crypto' });
} catch (e) {
  fail('wasm_instantiate_failed', String(e && e.message ? e.message : e));
}

const calls = Array.isArray(req.calls) ? req.calls : [];
const results = [];
for (const c of calls) {
  if (c && typeof c.op === 'string') {
    try {
      results.push(JSON.stringify(rt.callJson(c)));
    } catch (e) {
      fail('wasm_call_failed', `${c.op}: ${String(e && e.message ? e.message : e)}`);
    }
    continue;
  }
  if (!c || typeof c.fn !== 'string') {
    fail('bad_call_shape', 'each call must be {"fn": name, "args": [strings]}');
  }
  const args = Array.isArray(c.args) ? c.args : [];
  try {
    results.push(rt.runNamed(c.fn, args));
  } catch (e) {
    fail('wasm_call_failed', `${c.fn}: ${String(e && e.message ? e.message : e)}`);
  }
}

process.stdout.write(
  JSON.stringify({
    ok: true,
    results,
    exports: rt.declaredExports,
    imports: rt.declaredImports,
  }) + '\n',
);
