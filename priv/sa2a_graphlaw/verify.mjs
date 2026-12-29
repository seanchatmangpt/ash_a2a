#!/usr/bin/env node
// Real GraphLaw WASI driver for the SA2A conformance corpus.
// Usage:  node verify.mjs <corpus-dir> <wasm-path>

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { instantiateGraphlawWasm } from '../graphlaw/wasi_abi.mjs';

const [, , CORPUS, WASM_PATH] = process.argv;
if (!CORPUS || !WASM_PATH) {
  console.log(JSON.stringify({ error: 'usage: verify.mjs <corpus-dir> <wasm-path>' }));
  process.exit(2);
}
if (!fs.existsSync(WASM_PATH)) {
  console.log(JSON.stringify({ error: `wasm not found: ${WASM_PATH}` }));
  process.exit(3);
}

const wasmBytes = fs.readFileSync(WASM_PATH);
let rt;
try {
  rt = instantiateGraphlawWasm(wasmBytes, { randomMode: 'deterministic' });
} catch (e) {
  console.log(JSON.stringify({ error: `wasm instantiate failed: ${e.message}` }));
  process.exit(3);
}

if (!fs.existsSync(path.join(CORPUS, 'MANIFEST.json'))) {
  console.log(JSON.stringify({ error: `corpus MANIFEST.json not found under: ${CORPUS}` }));
  process.exit(4);
}

const read = (rel) => fs.readFileSync(path.join(CORPUS, rel), 'utf8');

let manifest;
try {
  manifest = JSON.parse(read('MANIFEST.json'));
} catch (e) {
  console.log(JSON.stringify({ error: `unreadable MANIFEST.json: ${e.message}` }));
  process.exit(4);
}

const profile = read('profile.ttl');
const shapesFull = read('shapes.shacl.ttl');
const shapesViolations = read('shapes.violations.shacl.ttl');
const shapesWarnings = read('shapes.warnings.shacl.ttl');
const shexSchema = read('schema.shex');
const shapeMap = read('shape_map.json');
const rules = read('rules/denials.n3');
const hooks = read('hooks/admitted_hooks.ttl');
const event = read('event.ttl');

const lawGraph = (subject) => [subject, rules, hooks].join('\n');

function validate(subject, shapes) {
  const raw = rt.runNamed('validate_all', [lawGraph(subject), profile, shapes, shexSchema, shapeMap]);
  const o = JSON.parse(raw);
  if (o.error) return { error: o.error };
  const shacl = o.dialects.find((d) => d.dialect === 'SHACL');
  return {
    dialects: Object.fromEntries(o.dialects.map((d) => [d.dialect, d.status])),
    shacl: { status: shacl.status, results: (shacl.violations || []).length },
    replay: o.replay,
  };
}

const vectors = {};
try {
  for (const rel of Object.keys(manifest.files).filter((f) => f.endsWith('.expected.json'))) {
    const sidecar = JSON.parse(read(rel));
    const subject = read(sidecar.file);
    const full = validate(subject, shapesFull);
    const hooksRun = JSON.parse(rt.runNamed('run_hooks', [lawGraph(subject), event]));

    vectors[sidecar.vector] = {
      file: sidecar.file,
      graph_hash: rt.runNamed('graph_hash', [subject]),
      law_graph_hash: rt.runNamed('graph_hash', [lawGraph(subject)]),
      dialects: full.dialects,
      shacl_by_severity_partition: {
        full: full.shacl,
        violations_only: validate(subject, shapesViolations).shacl,
        warnings_only: validate(subject, shapesWarnings).shacl,
      },
      run_hooks: hooksRun.error
        ? { error: hooksRun.error }
        : {
            status: hooksRun.status,
            verdicts: hooksRun.verdicts.length,
            receipts: hooksRun.receipts.length,
            schedule: hooksRun.schedule,
          },
      replay: full.replay,
    };
  }
} catch (e) {
  console.log(JSON.stringify({ error: `measurement failed: ${e.message}` }));
  process.exit(5);
}

console.log(
  JSON.stringify({
    graphlaw_version: rt.runNamed('graphlaw_version', []),
    wasm_sha256: crypto.createHash('sha256').update(wasmBytes).digest('hex'),
    wasm_sha512: 'sha512:' + crypto.createHash('sha512').update(wasmBytes).digest('hex'),
    wasm_bytes: wasmBytes.length,
    vectors,
  }),
);
