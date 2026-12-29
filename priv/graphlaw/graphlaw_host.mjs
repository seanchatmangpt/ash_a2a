// Real WASI preview1 host for the vendored graphlaw.wasm module.
// Protocol:
//   argv[2] -> path to JSON request file:
//              {"wasm_path": "...", "calls": [{"fn": "graph_hash", "args": ["..."]}]}
//   stdout  -> {"ok": true,  "results": ["..."]}
//           |  {"ok": false, "error": "..."}

import fs from 'node:fs';
import { instantiateGraphlawWasm } from './wasi_abi.mjs';

function fail(message) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(message) }));
  process.exit(0);
}

async function main() {
  const requestPath = process.argv[2];
  if (typeof requestPath !== 'string' || requestPath === '') {
    fail('host invoked without a request file path');
    return;
  }

  let request;
  try {
    request = JSON.parse(fs.readFileSync(requestPath, 'utf8'));
  } catch (e) {
    fail(`host request is not readable JSON: ${e.message}`);
    return;
  }

  const wasmPath = request.wasm_path;
  if (typeof wasmPath !== 'string' || wasmPath === '') {
    fail('host request is missing wasm_path');
    return;
  }
  if (!fs.existsSync(wasmPath)) {
    fail(`graphlaw wasm not found at ${wasmPath}`);
    return;
  }

  const calls = request.calls;
  if (!Array.isArray(calls)) {
    fail('host request is missing calls');
    return;
  }

  let rt;
  try {
    const bytes = fs.readFileSync(wasmPath);
    rt = instantiateGraphlawWasm(bytes, { randomMode: 'deterministic' });
  } catch (e) {
    fail(`graphlaw wasm instantiation failed: ${e.message}`);
    return;
  }

  const results = [];
  for (const entry of calls) {
    if (entry && typeof entry.op === 'string') {
      try {
        results.push(JSON.stringify(rt.callJson(entry)));
      } catch (e) {
        fail(`graphlaw op ${entry.op} trapped: ${e.message}`);
        return;
      }
      continue;
    }

    const fn = entry && entry.fn;
    const args = (entry && entry.args) || [];
    if (typeof fn !== 'string') {
      fail('unsupported graphlaw call: missing fn or op');
      return;
    }
    if (!Array.isArray(args) || !args.every((a) => typeof a === 'string')) {
      fail(`graphlaw call ${fn} received a non-string argument`);
      return;
    }
    try {
      results.push(rt.runNamed(fn, args));
    } catch (e) {
      fail(`graphlaw call ${fn} failed: ${e.message}`);
      return;
    }
  }

  process.stdout.write(JSON.stringify({ ok: true, results }));
}

main().catch((e) => fail(e && e.message ? e.message : e));
