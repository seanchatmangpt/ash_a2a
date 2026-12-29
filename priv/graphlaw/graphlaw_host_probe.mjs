// Minimal, dependency-free WASI preview1 host probe for graphlaw.wasm.
// Contract: argv = [op, ...file paths]. Prints ONE JSON object to stdout:
//   {"ok":true,"op":...,"result":...}   or   {"ok":false,"op":...,"error":...}

import fs from 'node:fs';
import { instantiateGraphlawWasm } from './wasi_abi.mjs';

function emit(obj) {
  process.stdout.write(JSON.stringify(obj));
}

const [, , op, ...rest] = process.argv;

if (!op) {
  emit({ ok: false, op: null, error: 'missing_op' });
  process.exit(0);
}

const wasmPath = process.env.GRAPHLAW_WASM;
if (!wasmPath) {
  emit({ ok: false, op, error: 'missing_GRAPHLAW_WASM_env' });
  process.exit(0);
}
if (!fs.existsSync(wasmPath)) {
  emit({ ok: false, op, error: 'wasm_not_found: ' + wasmPath });
  process.exit(0);
}

let rt;
try {
  const bytes = fs.readFileSync(wasmPath);
  rt = instantiateGraphlawWasm(bytes, { randomMode: 'deterministic' });
} catch (e) {
  emit({ ok: false, op, error: 'instantiate_failed: ' + String(e && e.message) });
  process.exit(0);
}

const readArg = (i) => {
  const p = rest[i];
  if (p === undefined) throw new Error('missing_arg_' + i);
  return fs.readFileSync(p, 'utf8');
};

try {
  let result;
  switch (op) {
    case 'version':
      result = rt.runNamed('graphlaw_version', []);
      break;
    case 'graph_hash':
      result = rt.runNamed('graph_hash', [readArg(0)]);
      break;
    case 'validate_all':
      result = rt.runNamed('validate_all', [readArg(0), readArg(1), readArg(2), readArg(3), readArg(4)]);
      break;
    case 'run_hooks':
      result = rt.runNamed('run_hooks', [readArg(0), readArg(1)]);
      break;
    default:
      emit({ ok: false, op, error: '0xE820: unknown_or_prohibited_op: ' + op });
      process.exit(0);
  }
  emit({ ok: true, op, result });
} catch (e) {
  emit({ ok: false, op, error: String((e && e.message) || e) });
}
