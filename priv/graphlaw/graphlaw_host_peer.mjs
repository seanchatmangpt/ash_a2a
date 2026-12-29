// Real WASI preview1 host shim for graphlaw.wasm.
// Protocol: one JSON request object (--request-file <path> or stdin):
//   {"fn":"graph_hash","args":["<ttl>"]} -> {"ok":true,"result":"..."}
// Any failure -> {"ok":false,"error":"..."} on stdout, exit 0.

import fs from 'node:fs';
import { instantiateGraphlawWasm } from './wasi_abi.mjs';

function fail(error) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(error) }));
  process.exit(0);
}

async function main() {
  const wasmPath = process.env.GRAPHLAW_WASM;
  if (!wasmPath) fail('GRAPHLAW_WASM not set');
  if (!fs.existsSync(wasmPath)) fail(`wasm not found: ${wasmPath}`);

  const flagIndex = process.argv.indexOf('--request-file');
  const requestSource = flagIndex !== -1 ? process.argv[flagIndex + 1] : 0;

  let request;
  try {
    request = JSON.parse(fs.readFileSync(requestSource, 'utf8'));
  } catch (e) {
    fail(`bad request json: ${e.message}`);
  }

  let rt;
  try {
    const bytes = fs.readFileSync(wasmPath);
    rt = instantiateGraphlawWasm(bytes, { randomMode: 'deterministic' });
  } catch (e) {
    fail(`instantiate failed: ${e.message}`);
  }

  try {
    if (typeof request.op === 'string') {
      const out = JSON.stringify(rt.callJson(request));
      process.stdout.write(JSON.stringify({ ok: true, result: out }));
      return;
    }
    const fn = request.fn;
    const args = request.args || [];
    const out = rt.runNamed(fn, args);
    process.stdout.write(JSON.stringify({ ok: true, result: out }));
  } catch (e) {
    fail(`call failed: ${e.message}`);
  }
}

main().catch((e) => fail(e.message));
