// Runtime B of the SA2A conformance court: a standalone, out-of-BEAM
// WebAssembly WASI preview1 host for the real vendored graphlaw.wasm module.
//
// Speaks Erlang's {:packet, 4} framing on stdin/stdout.
// Request : {"id": <int>, "op": "call"|"descriptor"|"close",
//            "fn": "<name>", "args": ["<string>", ...]}
// Response: {"id": <int>, "ok": true, "result": "<string>"}
//         | {"id": <int>, "ok": false, "error": "<message>"}

import fs from 'node:fs';
import crypto from 'node:crypto';
import { instantiateGraphlawWasm } from '../graphlaw/wasi_abi.mjs';

const WASM_PATH = process.argv[2];
if (!WASM_PATH) {
  process.stderr.write('graphlaw_host: missing wasm path argument\n');
  process.exit(2);
}

const wasmBytes = fs.readFileSync(WASM_PATH);
const wasmDigest = crypto.createHash('sha256').update(wasmBytes).digest('hex');
const wasmSha512 = 'sha512:' + crypto.createHash('sha512').update(wasmBytes).digest('hex');

const rt = instantiateGraphlawWasm(wasmBytes, { randomMode: 'deterministic' });

function handle(request) {
  switch (request.op) {
    case 'descriptor':
      return {
        id: request.id,
        ok: true,
        result: JSON.stringify({
          wasm_digest: wasmDigest,
          wasm_sha512: wasmSha512,
          wasm_path: WASM_PATH,
          engine: engineIdentity(),
        }),
      };
    case 'call':
      return {
        id: request.id,
        ok: true,
        result: rt.runNamed(request.fn, Array.isArray(request.args) ? request.args : []),
      };
    case 'json_op':
      return {
        id: request.id,
        ok: true,
        result: JSON.stringify(rt.callJson(request.payload || {})),
      };
    case 'close':
      return { id: request.id, ok: true, result: 'closing' };
    default:
      throw new Error(`unknown op: ${request.op}`);
  }
}

function engineIdentity() {
  const v = process.versions || {};
  if (v.v8) return `v8-${v.v8}`;
  if (v.javascriptcore) return `javascriptcore-${v.javascriptcore}`;
  return 'unknown';
}

function writeFrame(obj) {
  const payload = Buffer.from(JSON.stringify(obj), 'utf8');
  const header = Buffer.alloc(4);
  header.writeUInt32BE(payload.length, 0);
  process.stdout.write(Buffer.concat([header, payload]));
}

let buffer = Buffer.alloc(0);

process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);

  for (;;) {
    if (buffer.length < 4) return;
    const len = buffer.readUInt32BE(0);
    if (buffer.length < 4 + len) return;

    const payload = buffer.subarray(4, 4 + len);
    buffer = buffer.subarray(4 + len);

    let request;
    try {
      request = JSON.parse(payload.toString('utf8'));
    } catch (e) {
      writeFrame({ id: -1, ok: false, error: `malformed request: ${e.message}` });
      continue;
    }

    try {
      writeFrame(handle(request));
      if (request.op === 'close') process.exit(0);
    } catch (e) {
      writeFrame({ id: request.id ?? -1, ok: false, error: e.message });
    }
  }
});

process.stdin.on('end', () => process.exit(0));
