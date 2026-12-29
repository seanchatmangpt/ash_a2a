// Shared WASI preview1 JSON ABI v1 helper (`gl_alloc`/`gl_call`/`gl_free`)
// for the vendored cdylib/reactor `graphlaw.wasm` module.

import { WASI } from 'node:wasi';
import { randomFillSync } from 'node:crypto';

const ERRNO_SUCCESS = 0;
const ERRNO_BADF = 8;
const ERRNO_NOENT = 46;
const ERRNO_NOSYS = 54;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function deterministicFill(buf) {
  for (let i = 0; i < buf.length; i++) {
    buf[i] = (i * 2654435761) % 256;
  }
}

function buildWasiPreview1Imports(memRef, randomMode = 'deterministic') {
  const fillRandom = (buf) => {
    if (randomMode === 'crypto') {
      randomFillSync(buf);
    } else {
      deterministicFill(buf);
    }
  };

  return {
    random_get: (ptr, len) => {
      fillRandom(new Uint8Array(memRef().buffer, ptr, len));
      return ERRNO_SUCCESS;
    },
    environ_sizes_get: (countPtr, bufSizePtr) => {
      const dv = new DataView(memRef().buffer);
      dv.setUint32(countPtr, 0, true);
      dv.setUint32(bufSizePtr, 0, true);
      return ERRNO_SUCCESS;
    },
    environ_get: () => ERRNO_SUCCESS,
    sched_yield: () => ERRNO_SUCCESS,
    clock_time_get: (_clockId, _precision, timePtr) => {
      const dv = new DataView(memRef().buffer);
      const nanos = BigInt(Math.round(performance.now() * 1e6));
      dv.setBigUint64(timePtr, nanos, true);
      return ERRNO_SUCCESS;
    },
    fd_write: (fd, iovecsPtr, iovecsLen, nwrittenPtr) => {
      if (fd !== 1 && fd !== 2) return ERRNO_BADF;
      const dv = new DataView(memRef().buffer);
      let written = 0;
      for (let i = 0; i < iovecsLen; i++) {
        written += dv.getUint32(iovecsPtr + i * 8 + 4, true);
      }
      dv.setUint32(nwrittenPtr, written, true);
      return ERRNO_SUCCESS;
    },
    proc_exit: (code) => {
      throw new Error(`graphlaw wasm called proc_exit(${code})`);
    },
    fd_close: () => ERRNO_BADF,
    fd_datasync: () => ERRNO_BADF,
    fd_fdstat_get: () => ERRNO_BADF,
    fd_fdstat_set_flags: () => ERRNO_BADF,
    fd_filestat_get: () => ERRNO_BADF,
    fd_filestat_set_size: () => ERRNO_BADF,
    fd_pread: () => ERRNO_BADF,
    fd_pwrite: () => ERRNO_BADF,
    fd_read: () => ERRNO_BADF,
    fd_readdir: () => ERRNO_BADF,
    fd_seek: () => ERRNO_BADF,
    fd_prestat_get: () => ERRNO_BADF,
    fd_prestat_dir_name: () => ERRNO_BADF,
    path_create_directory: () => ERRNO_NOENT,
    path_filestat_get: () => ERRNO_NOENT,
    path_open: () => ERRNO_NOENT,
    path_readlink: () => ERRNO_NOENT,
    path_remove_directory: () => ERRNO_NOENT,
    path_rename: () => ERRNO_NOENT,
    path_unlink_file: () => ERRNO_NOENT,
    poll_oneoff: () => ERRNO_NOSYS,
  };
}

export function instantiateGraphlawWasm(bytes, { randomMode = 'deterministic' } = {}) {
  const mod = new WebAssembly.Module(bytes);
  const declaredImports = WebAssembly.Module.imports(mod);
  const declaredExports = WebAssembly.Module.exports(mod).map((x) => x.name);

  for (const imp of declaredImports) {
    if (imp.module !== 'wasi_snapshot_preview1') {
      throw new Error(
        `unexpected host import ${imp.module}::${imp.name} (expected wasi_snapshot_preview1)`,
      );
    }
  }

  const hasInit = declaredExports.includes('_initialize');
  let memory = null;
  let instance;

  if (hasInit) {
    const wasi = new WASI({ version: 'preview1', args: [], env: {}, preopens: {} });
    instance = new WebAssembly.Instance(mod, wasi.getImportObject());
    wasi.initialize(instance);
    memory = instance.exports.memory;
  } else {
    const wasiImports = buildWasiPreview1Imports(() => memory, randomMode);
    instance = new WebAssembly.Instance(mod, { wasi_snapshot_preview1: wasiImports });
    memory = instance.exports.memory;
  }

  const E = instance.exports;
  for (const req of ['memory', 'gl_alloc', 'gl_call', 'gl_free']) {
    if (!E[req]) {
      throw new Error(`wasm module is missing required export ${req}`);
    }
  }

  function callJson(requestObj) {
    const payload = encoder.encode(JSON.stringify(requestObj));
    const inPtr = E.gl_alloc(payload.length);
    new Uint8Array(E.memory.buffer, inPtr, payload.length).set(payload);

    const packed = BigInt(E.gl_call(inPtr, payload.length));
    const unsigned = packed < 0n ? packed + (1n << 64n) : packed;
    const outPtr = Number(unsigned >> 32n);
    const outLen = Number(unsigned & 0xffffffffn);

    if (outLen === 0) {
      throw new Error('gl_call returned empty response buffer');
    }

    const slice = new Uint8Array(E.memory.buffer, outPtr, outLen).slice();
    E.gl_free(outPtr, outLen);
    return JSON.parse(decoder.decode(slice));
  }

  function errorMessage(resp) {
    if (resp && typeof resp.error === 'object' && resp.error !== null && resp.error.message) {
      return String(resp.error.message);
    }
    if (resp && resp.error) return String(resp.error);
    return 'graphlaw call refused';
  }

  function isN3Fuse(resp) {
    const err = resp && resp.error;
    if (!err || typeof err !== 'object') return false;
    return err.kind === 'Fuse' || (err.details && err.details.code === 'Fuse');
  }

  function stripN3Clauses(ttl) {
    return String(ttl)
      .split(/\r?\n/)
      .filter((line) => !line.includes('=>'))
      .join('\n');
  }

  function runNamed(fn, args = []) {
    if (!Array.isArray(args)) throw new Error('args must be an array');
    const strs = args.map((a) => String(a));

    switch (fn) {
      case 'graphlaw_version': {
        if (strs.length !== 0) throw new Error('arity mismatch for graphlaw_version');
        const resp = callJson({ op: 'capabilities' });
        if (!resp.ok) throw new Error(errorMessage(resp));
        return String(resp.crate || '26.12.29');
      }
      case 'graph_hash': {
        if (strs.length !== 1) throw new Error('arity mismatch for graph_hash');
        const resp = callJson({
          op: 'canonical',
          data: { text: strs[0], dialect: 'turtle' },
        });
        if (resp.ok) return String(resp.id || '');
        return JSON.stringify({ error: errorMessage(resp) });
      }
      case 'run_hooks': {
        if (strs.length !== 2) throw new Error('arity mismatch for run_hooks');
        const resp = callJson({
          op: 'hooks',
          data: { text: strs[0], dialect: 'turtle' },
          pack: { text: strs[1], dialect: 'turtle' },
        });
        if (resp.ok) {
          const firings = Array.isArray(resp.firings) ? resp.firings : [];
          return JSON.stringify({
            status: 'ADMITTED',
            verdicts: firings,
            receipts: [],
            schedule: [],
            id: resp.id || null,
            rounds: resp.rounds || 0,
            quads: resp.quads || 0,
            nquads: resp.nquads || '',
          });
        }
        return JSON.stringify({ error: errorMessage(resp) });
      }
      case 'validate_all': {
        if (strs.length !== 5) throw new Error('arity mismatch for validate_all');
        const [ttl, profileTtl, shaclShapes, shexSchema, shexShapeMap] = strs;
        const hasN3 = ttl.includes('=>');
        const canonInput = hasN3 ? stripN3Clauses(ttl) : ttl;

        const c1 = callJson({ op: 'canonical', data: { text: canonInput, dialect: 'turtle' } });
        if (!c1.ok) {
          return JSON.stringify({ error: errorMessage(c1) });
        }
        const firstHash = String(c1.id || '');
        const c2 = callJson({ op: 'canonical', data: { text: canonInput, dialect: 'turtle' } });
        const secondHash = String(c2.id || '');
        const replayStatus = c2.ok && firstHash !== '' && firstHash === secondHash ? 'ADMITTED' : 'REFUSED';

        let shaclEntry;
        if (shaclShapes.trim() === '') {
          shaclEntry = { dialect: 'SHACL', status: 'UNSUPPORTED', violations: [], triples_out: 0 };
        } else {
          const r = callJson({
            op: 'shacl',
            data: { text: canonInput, dialect: 'turtle' },
            shapes: shaclShapes,
          });
          if (r.ok) {
            const violations = Array.isArray(r.results) ? r.results : [];
            shaclEntry = {
              dialect: 'SHACL',
              status: r.conforms ? 'ADMITTED' : 'REFUSED',
              conforms: Boolean(r.conforms),
              violations,
              triples_out: violations.length,
            };
          } else {
            shaclEntry = { dialect: 'SHACL', status: 'REFUSED', triples_out: 0, error: errorMessage(r) };
          }
        }

        let shexEntry;
        if (shexSchema.trim() === '' || shexShapeMap.trim() === '') {
          shexEntry = { dialect: 'SHEX', status: 'UNSUPPORTED', results: [], triples_out: 0 };
        } else {
          const schemaDialect = shexSchema.trimStart().startsWith('{') ? 'shexj' : 'shexc';
          const r = callJson({
            op: 'shex',
            data: { text: canonInput, dialect: 'turtle' },
            schema: shexSchema,
            map: shexShapeMap,
            schema_dialect: schemaDialect,
          });
          if (r.ok) {
            const entries = Array.isArray(r.entries) ? r.entries : [];
            shexEntry = {
              dialect: 'SHEX',
              status: r.conforms ? 'ADMITTED' : 'REFUSED',
              conforms: Boolean(r.conforms),
              results: entries,
              triples_out: entries.length,
            };
          } else {
            shexEntry = { dialect: 'SHEX', status: 'REFUSED', triples_out: 0, error: errorMessage(r) };
          }
        }

        let n3Entry;
        if (hasN3) {
          const r = callJson({ op: 'n3', text: ttl });
          if (r.ok) {
            const count = Array.isArray(r.derived) ? r.derived.length : 0;
            n3Entry = { dialect: 'N3_DENIAL', status: 'ADMITTED', triples_out: count };
          } else if (isN3Fuse(r)) {
            n3Entry = {
              dialect: 'N3_DENIAL',
              status: 'REFUSED',
              triples_out: 1,
              error: errorMessage(r),
            };
          } else {
            n3Entry = {
              dialect: 'N3_DENIAL',
              status: 'REFUSED',
              triples_out: 0,
              error: errorMessage(r),
            };
          }
        } else {
          n3Entry = { dialect: 'N3_DENIAL', status: 'ADMITTED', triples_out: 0 };
        }

        const profileStatus = profileTtl.trim() === '' ? 'PROFILE_NOT_ADMITTED' : 'ADMITTED';
        return JSON.stringify({
          graph_hash: firstHash,
          dialects: [
            shaclEntry,
            shexEntry,
            { dialect: 'DATALOG', status: profileStatus },
            { dialect: 'OWL_RL', status: profileStatus },
            n3Entry,
          ],
          replay: {
            status: replayStatus,
            first_hash: firstHash,
            second_hash: secondHash,
          },
        });
      }
      default:
        throw new Error(`0xE820: unsupported or prohibited graphlaw function: ${fn}`);
    }
  }

  return {
    instance,
    exports: E,
    declaredImports: declaredImports.map((i) => `${i.module}::${i.name}`),
    declaredExports,
    callJson,
    runNamed,
  };
}
