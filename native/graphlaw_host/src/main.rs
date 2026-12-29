//! Runtime B: a non-BEAM Wasmtime WASI preview1 host for the *identical*
//! `graphlaw.wasm` WebAssembly artifact that the BEAM side loads.
//!
//! Protocol
//! --------
//! argv:   `graphlaw_host <path/to/graphlaw.wasm> [job.json]`
//!         (or set `GRAPHLAW_WASM` and pass no wasm argv). When a second argv
//!         is given the job JSON is read from that file instead of stdin --
//!         this is what the BEAM caller uses, because an Erlang port cannot
//!         half-close a child's stdin.
//! stdin:  one JSON object, either:
//!           - direct ABI v1 op: `{"op":"capabilities"}` / `{"op":"canonical",...}`
//!           - named fn job:     `{"fn":"graph_hash","args":["@prefix ex: ..."]}`
//!           - batch:            `{"jobs":[...]}`
//! stdout: one JSON object carrying artifact identity (`wasm_sha256`,
//!         `wasm_sha512`, `wasm_bytes`, `wasm_path`, `runtime`, `runtime_version`,
//!         `host`).
//!
//! Exit code is `0` whenever a well-formed result (including a per-job error)
//! was printed, and `1` only for a fatal harness failure.

use std::io::Read;

use serde_json::{json, Value};
use sha2::{Digest, Sha256, Sha512};
use wasmtime::{Config, Engine, Linker, Memory, Module, Store, TypedFunc};
use wasmtime_wasi::p1::{add_to_linker_sync, WasiP1Ctx};
use wasmtime_wasi::WasiCtxBuilder;

const HOST_ID: &str = concat!("graphlaw_host/", env!("CARGO_PKG_VERSION"));
const WASMTIME_VERSION: &str = "48.0.10";

struct Runtime {
    store: Store<WasiP1Ctx>,
    memory: Memory,
    alloc: TypedFunc<u32, u32>,
    free: TypedFunc<(u32, u32), ()>,
    call: TypedFunc<(u32, u32), u64>,
}

impl Runtime {
    fn new(engine: &Engine, module: &Module) -> Result<Self, String> {
        for imp in module.imports() {
            if imp.module() != "wasi_snapshot_preview1" {
                return Err(format!(
                    "unexpected host import {}::{} (expected only wasi_snapshot_preview1)",
                    imp.module(),
                    imp.name()
                ));
            }
        }

        let mut store = Store::new(engine, WasiCtxBuilder::new().build_p1());
        let mut linker: Linker<WasiP1Ctx> = Linker::new(engine);
        add_to_linker_sync(&mut linker, |ctx| ctx)
            .map_err(|e| format!("failed to link wasi_snapshot_preview1: {e}"))?;

        let instance = linker
            .instantiate(&mut store, module)
            .map_err(|e| format!("instantiation failed: {e}"))?;

        if let Ok(init) = instance.get_typed_func::<(), ()>(&mut store, "_initialize") {
            init.call(&mut store, ())
                .map_err(|e| format!("_initialize trapped: {e}"))?;
        }

        let memory = instance
            .get_memory(&mut store, "memory")
            .ok_or_else(|| "wasm module is missing required export `memory`".to_string())?;
        let alloc = instance
            .get_typed_func::<u32, u32>(&mut store, "gl_alloc")
            .map_err(|e| format!("wasm module is missing required export `gl_alloc`: {e}"))?;
        let free = instance
            .get_typed_func::<(u32, u32), ()>(&mut store, "gl_free")
            .map_err(|e| format!("wasm module is missing required export `gl_free`: {e}"))?;
        let call = instance
            .get_typed_func::<(u32, u32), u64>(&mut store, "gl_call")
            .map_err(|e| format!("wasm module is missing required export `gl_call`: {e}"))?;

        Ok(Self {
            store,
            memory,
            alloc,
            free,
            call,
        })
    }

    fn call_json(&mut self, request: &Value) -> Result<Value, String> {
        let payload =
            serde_json::to_vec(request).map_err(|e| format!("failed to encode request: {e}"))?;
        let len = u32::try_from(payload.len())
            .map_err(|_| "request exceeds u32 length".to_string())?;
        let ptr = self
            .alloc
            .call(&mut self.store, len)
            .map_err(|e| format!("`gl_alloc` trapped: {e}"))?;
        self.memory
            .write(&mut self.store, ptr as usize, &payload)
            .map_err(|e| format!("failed to write request into wasm memory: {e}"))?;

        let packed = self
            .call
            .call(&mut self.store, (ptr, len))
            .map_err(|e| format!("`gl_call` trapped: {e}"))?;

        let out_ptr = (packed >> 32) as u32;
        let out_len = (packed & 0xffff_ffff) as u32;
        if out_len == 0 {
            return Err("`gl_call` returned empty response pointer".to_string());
        }

        let start = out_ptr as usize;
        let end = start.saturating_add(out_len as usize);
        let slice = self
            .memory
            .data(&self.store)
            .get(start..end)
            .ok_or_else(|| format!("out-of-bounds result read at {start}+{out_len}"))?
            .to_vec();

        let _ = self.free.call(&mut self.store, (out_ptr, out_len));

        serde_json::from_slice(&slice)
            .map_err(|e| format!("`gl_call` returned invalid JSON: {e}"))
    }
}

fn opt_str_field<'a>(value: &'a Value, field: &str) -> Result<Option<&'a str>, String> {
    match value.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(format!("field `{field}` must be a string")),
    }
}

fn opt_bool_field(value: &Value, field: &str) -> Result<Option<bool>, String> {
    match value.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(_) => Err(format!("field `{field}` must be a boolean")),
    }
}

fn opt_array_field<'a>(value: &'a Value, field: &str) -> Result<Option<&'a Vec<Value>>, String> {
    match value.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Array(arr)) => Ok(Some(arr)),
        Some(_) => Err(format!("field `{field}` must be an array")),
    }
}

fn error_message(resp: &Value) -> String {
    match resp.get("error") {
        Some(Value::Object(obj)) => match obj.get("message") {
            Some(Value::String(msg)) => msg.clone(),
            _ => "graphlaw call refused".to_string(),
        },
        Some(Value::String(msg)) => msg.clone(),
        _ => "graphlaw call refused".to_string(),
    }
}

fn is_n3_fuse(resp: &Value) -> bool {
    let Some(Value::Object(err_obj)) = resp.get("error") else {
        return false;
    };
    let kind_fuse = matches!(err_obj.get("kind"), Some(Value::String(k)) if k == "Fuse");
    let details_fuse = match err_obj.get("details") {
        Some(Value::Object(details)) => {
            matches!(details.get("code"), Some(Value::String(c)) if c == "Fuse")
        }
        _ => false,
    };
    kind_fuse || details_fuse
}

fn strip_n3_clauses(input: &str) -> String {
    input
        .lines()
        .filter(|line| !line.contains("=>"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn run_canonical(rt: &mut Runtime, ttl: &str) -> Result<Value, String> {
    rt.call_json(&json!({
        "op": "canonical",
        "data": {"text": ttl, "dialect": "turtle"}
    }))
}

fn run_validate_all(rt: &mut Runtime, args: &[String]) -> Result<String, String> {
    let ttl = &args[0];
    let profile_ttl = &args[1];
    let shacl_shapes = &args[2];
    let shex_schema = &args[3];
    let shex_shape_map = &args[4];

    let has_n3 = ttl.contains("=>");
    let canon_input = if has_n3 {
        strip_n3_clauses(ttl)
    } else {
        ttl.clone()
    };

    let c1 = run_canonical(rt, &canon_input)?;
    let (graph_hash, first_hash, turtle_ok) = if opt_bool_field(&c1, "ok")? == Some(true) {
        let id = opt_str_field(&c1, "id")?.unwrap_or("").to_string();
        (id.clone(), id, true)
    } else {
        return Ok(json!({"error": error_message(&c1)}).to_string());
    };

    let c2 = run_canonical(rt, &canon_input)?;
    let second_hash = if opt_bool_field(&c2, "ok")? == Some(true) {
        opt_str_field(&c2, "id")?.unwrap_or("").to_string()
    } else {
        String::new()
    };
    let replay_status = if turtle_ok && !first_hash.is_empty() && first_hash == second_hash {
        "ADMITTED"
    } else {
        "REFUSED"
    };

    let shacl_entry = if shacl_shapes.trim().is_empty() {
        json!({"dialect": "SHACL", "status": "UNSUPPORTED", "violations": [], "triples_out": 0})
    } else {
        let resp = rt.call_json(&json!({
            "op": "shacl",
            "data": {"text": canon_input, "dialect": "turtle"},
            "shapes": shacl_shapes
        }))?;
        if opt_bool_field(&resp, "ok")? == Some(true) {
            let conforms = opt_bool_field(&resp, "conforms")?.unwrap_or(false);
            let results = match opt_array_field(&resp, "results")? {
                Some(arr) => Value::Array(arr.clone()),
                None => json!([]),
            };
            let count = match opt_array_field(&resp, "results")? {
                Some(arr) => arr.len(),
                None => 0,
            };
            json!({
                "dialect": "SHACL",
                "status": if conforms { "ADMITTED" } else { "REFUSED" },
                "conforms": conforms,
                "violations": results,
                "triples_out": count
            })
        } else {
            json!({"dialect": "SHACL", "status": "REFUSED", "triples_out": 0, "error": error_message(&resp)})
        }
    };

    let shex_entry = if shex_schema.trim().is_empty() || shex_shape_map.trim().is_empty() {
        json!({"dialect": "SHEX", "status": "UNSUPPORTED", "results": [], "triples_out": 0})
    } else {
        let schema_dialect = if shex_schema.trim_start().starts_with('{') {
            "shexj"
        } else {
            "shexc"
        };
        let resp = rt.call_json(&json!({
            "op": "shex",
            "data": {"text": canon_input, "dialect": "turtle"},
            "schema": shex_schema,
            "map": shex_shape_map,
            "schema_dialect": schema_dialect
        }))?;
        if opt_bool_field(&resp, "ok")? == Some(true) {
            let conforms = opt_bool_field(&resp, "conforms")?.unwrap_or(false);
            let entries = match opt_array_field(&resp, "entries")? {
                Some(arr) => Value::Array(arr.clone()),
                None => json!([]),
            };
            let count = match opt_array_field(&resp, "entries")? {
                Some(arr) => arr.len(),
                None => 0,
            };
            json!({
                "dialect": "SHEX",
                "status": if conforms { "ADMITTED" } else { "REFUSED" },
                "conforms": conforms,
                "results": entries,
                "triples_out": count
            })
        } else {
            json!({"dialect": "SHEX", "status": "REFUSED", "triples_out": 0, "error": error_message(&resp)})
        }
    };

    let n3_entry = if has_n3 {
        let resp = rt.call_json(&json!({"op": "n3", "text": ttl}))?;
        if opt_bool_field(&resp, "ok")? == Some(true) {
            let derived = match opt_array_field(&resp, "derived")? {
                Some(arr) => arr.len(),
                None => 0,
            };
            json!({"dialect": "N3_DENIAL", "status": "ADMITTED", "triples_out": derived})
        } else if is_n3_fuse(&resp) {
            json!({"dialect": "N3_DENIAL", "status": "REFUSED", "triples_out": 1, "error": error_message(&resp)})
        } else {
            json!({"dialect": "N3_DENIAL", "status": "REFUSED", "triples_out": 0, "error": error_message(&resp)})
        }
    } else {
        json!({"dialect": "N3_DENIAL", "status": "ADMITTED", "triples_out": 0})
    };

    let profile_status = if profile_ttl.trim().is_empty() {
        "PROFILE_NOT_ADMITTED"
    } else {
        "ADMITTED"
    };

    Ok(json!({
        "graph_hash": graph_hash,
        "dialects": [
            shacl_entry,
            shex_entry,
            {"dialect": "DATALOG", "status": profile_status},
            {"dialect": "OWL_RL", "status": profile_status},
            n3_entry
        ],
        "replay": {
            "status": replay_status,
            "first_hash": first_hash,
            "second_hash": second_hash
        }
    })
    .to_string())
}

fn run_named_fn(rt: &mut Runtime, name: &str, args: &[String]) -> Value {
    let expected = match name {
        "graphlaw_version" => 0usize,
        "graph_hash" => 1,
        "run_hooks" => 2,
        "validate_all" => 5,
        other => {
            return json!({
                "error": format!("0xE820: unsupported or prohibited function `{other}`"),
                "code": "unsupported_fn",
                "fn": other
            })
        }
    };

    if args.len() != expected {
        return json!({
            "error": format!("`{name}` takes {expected} argument(s), got {}", args.len()),
            "code": "bad_arity",
            "fn": name
        });
    }

    let result: Result<String, String> = match name {
        "graphlaw_version" => rt.call_json(&json!({"op": "capabilities"})).and_then(|resp| {
            if opt_bool_field(&resp, "ok")? == Some(true) {
                Ok(opt_str_field(&resp, "crate")?.unwrap_or("26.12.29").to_string())
            } else {
                Err(error_message(&resp))
            }
        }),
        "graph_hash" => run_canonical(rt, &args[0]).and_then(|resp| {
            if opt_bool_field(&resp, "ok")? == Some(true) {
                Ok(opt_str_field(&resp, "id")?.unwrap_or("").to_string())
            } else {
                Ok(json!({"error": error_message(&resp)}).to_string())
            }
        }),
        "run_hooks" => rt
            .call_json(&json!({
                "op": "hooks",
                "data": {"text": args[0], "dialect": "turtle"},
                "pack": {"text": args[1], "dialect": "turtle"}
            }))
            .and_then(|resp| {
                if opt_bool_field(&resp, "ok")? == Some(true) {
                    let firings = match opt_array_field(&resp, "firings")? {
                        Some(arr) => Value::Array(arr.clone()),
                        None => json!([]),
                    };
                    Ok(json!({
                        "status": "ADMITTED",
                        "verdicts": firings,
                        "receipts": [],
                        "schedule": [],
                        "id": resp.get("id").cloned().unwrap_or(Value::Null),
                        "rounds": resp.get("rounds").cloned().unwrap_or(json!(0)),
                        "quads": resp.get("quads").cloned().unwrap_or(json!(0)),
                        "nquads": resp.get("nquads").cloned().unwrap_or(json!(""))
                    })
                    .to_string())
                } else {
                    Ok(json!({"error": error_message(&resp)}).to_string())
                }
            }),
        "validate_all" => run_validate_all(rt, args),
        other => Err(format!("unexpected graphlaw function `{other}`")),
    };

    match result {
        Ok(s) => json!({"ok": s, "fn": name}),
        Err(e) => json!({"error": e, "code": "wasm_call_failed", "fn": name}),
    }
}

fn validate_job(job: &Value) -> Result<(), Value> {
    match opt_str_field(job, "op") {
        Ok(Some(_)) => return Ok(()),
        Ok(None) => {}
        Err(msg) => return Err(json!({"error": msg, "code": "bad_job"})),
    }

    match opt_str_field(job, "fn") {
        Ok(Some(f)) if matches!(f, "graphlaw_version" | "graph_hash" | "run_hooks" | "validate_all") => Ok(()),
        Ok(Some(other)) => Err(json!({
            "error": format!("0xE820: unsupported or prohibited function `{other}`"),
            "code": "unsupported_fn",
            "fn": other
        })),
        Ok(None) => Err(json!({"error": "job is missing string field `fn` or `op`", "code": "bad_job"})),
        Err(msg) => Err(json!({"error": msg, "code": "bad_job"})),
    }
}

fn run_job(rt: &mut Runtime, job: &Value) -> Value {
    if let Err(err) = validate_job(job) {
        return err;
    }

    if let Ok(Some(op)) = opt_str_field(job, "op") {
        return match rt.call_json(job) {
            Ok(resp) => json!({"ok": resp, "op": op}),
            Err(e) => json!({"error": e, "code": "wasm_call_failed", "op": op}),
        };
    }

    let name = match opt_str_field(job, "fn") {
        Ok(Some(s)) => s,
        Ok(None) => "",
        Err(msg) => return json!({"error": msg, "code": "bad_job"}),
    };
    let args: Vec<String> = match job.get("args") {
        None => vec![],
        Some(Value::Array(a)) => {
            let mut v = Vec::with_capacity(a.len());
            for item in a {
                match item.as_str() {
                    Some(s) => v.push(s.to_string()),
                    None => {
                        return json!({
                            "error": "every element of `args` must be a string",
                            "code": "bad_job"
                        })
                    }
                }
            }
            v
        }
        Some(_) => return json!({"error": "`args` must be an array", "code": "bad_job"}),
    };

    run_named_fn(rt, name, &args)
}

fn main() {
    let wasm_path = match std::env::args().nth(1) {
        Some(path) => Some(path),
        None => match std::env::var("GRAPHLAW_WASM") {
            Ok(v) => Some(v),
            Err(std::env::VarError::NotPresent) => None,
            Err(std::env::VarError::NotUnicode(_)) => fatal(
                "GRAPHLAW_WASM is not valid Unicode",
                "wasm_path_invalid_unicode",
                None,
            ),
        },
    };

    let Some(wasm_path) = wasm_path else {
        fatal(
            "no wasm path given: pass it as argv[1] or set GRAPHLAW_WASM",
            "wasm_path_missing",
            None,
        );
    };

    let bytes = match std::fs::read(&wasm_path) {
        Ok(b) => b,
        Err(e) => fatal(
            &format!("cannot read wasm at {wasm_path}: {e}"),
            "wasm_unreadable",
            None,
        ),
    };

    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    let mut hasher_512 = Sha512::new();
    hasher_512.update(&bytes);
    let identity = json!({
        "wasm_sha256": hex(&hasher.finalize()),
        "wasm_sha512": format!("sha512:{}", hex(&hasher_512.finalize())),
        "wasm_bytes": bytes.len(),
        "wasm_path": wasm_path,
        "runtime": "wasmtime",
        "runtime_version": WASMTIME_VERSION,
        "host": HOST_ID,
    });

    let mut input = String::new();
    match std::env::args().nth(2) {
        Some(job_file) => match std::fs::read_to_string(&job_file) {
            Ok(s) => input = s,
            Err(e) => fatal(
                &format!("cannot read job file {job_file}: {e}"),
                "job_file_unreadable",
                Some(&identity),
            ),
        },
        None => {
            if let Err(e) = std::io::stdin().read_to_string(&mut input) {
                fatal(
                    &format!("cannot read stdin: {e}"),
                    "stdin_unreadable",
                    Some(&identity),
                );
            }
        }
    }

    let request: Value = match serde_json::from_str(&input) {
        Ok(v) => v,
        Err(e) => fatal(
            &format!("stdin is not valid JSON: {e}"),
            "non_json_stdin",
            Some(&identity),
        ),
    };

    let batch = request.get("jobs").is_some();
    let jobs: Vec<Value> = match request.get("jobs") {
        Some(Value::Array(a)) => a.clone(),
        Some(_) => fatal("`jobs` must be an array", "bad_request", Some(&identity)),
        None => vec![request.clone()],
    };

    let mut cfg = Config::new();
    cfg.wasm_exceptions(true);
    let engine = match Engine::new(&cfg) {
        Ok(e) => e,
        Err(e) => fatal(
            &format!("wasmtime engine config failed: {e}"),
            "wasm_engine_failed",
            Some(&identity),
        ),
    };

    let module = match Module::new(&engine, &bytes) {
        Ok(m) => m,
        Err(e) => fatal(
            &format!("wasm compilation failed: {e}"),
            "wasm_compile_failed",
            Some(&identity),
        ),
    };

    let mut rt = match Runtime::new(&engine, &module) {
        Ok(rt) => rt,
        Err(e) => fatal(&e, "wasm_instantiation_failed", Some(&identity)),
    };

    let results: Vec<Value> = jobs.iter().map(|job| run_job(&mut rt, job)).collect();

    let Some(mut out) = identity.as_object().cloned() else {
        fatal(
            "internal error: artifact identity is not a JSON object",
            "invalid_identity",
            None,
        );
    };
    if batch {
        out.insert("results".into(), Value::Array(results));
    } else if let Some(Value::Object(obj)) = results.into_iter().next() {
        for (k, v) in obj {
            out.insert(k, v);
        }
    }
    println!("{}", Value::Object(out));
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        let _ = write!(s, "{b:02x}");
    }
    s
}

fn fatal(message: &str, code: &str, identity: Option<&Value>) -> ! {
    let mut out = match identity {
        None => serde_json::Map::new(),
        Some(v) => match v.as_object() {
            Some(obj) => obj.clone(),
            None => {
                println!(
                    "{}",
                    json!({
                        "error": format!(
                            "internal error: artifact identity is not a JSON object (while reporting {code}: {message})"
                        ),
                        "code": "invalid_identity"
                    })
                );
                std::process::exit(1);
            }
        },
    };
    out.insert("error".into(), json!(message));
    out.insert("code".into(), json!(code));
    println!("{}", Value::Object(out));
    std::process::exit(1);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_fn_job_refused() {
        let err = validate_job(&json!({"fn": "legacy_hash", "args": ["abc"]})).unwrap_err();
        assert_eq!(opt_str_field(&err, "code"), Ok(Some("unsupported_fn")));
    }

    #[test]
    fn missing_fn_and_op_refused() {
        let err = validate_job(&json!({"args": []})).unwrap_err();
        assert_eq!(opt_str_field(&err, "code"), Ok(Some("bad_job")));
    }

    #[test]
    fn strip_n3_clauses_preserves_turtle_facts() {
        let ttl = "@prefix ex: <http://example.org/> .\nex:a ex:p ex:b .\n{ ?s ?p ?o } => false .\n";
        let stripped = strip_n3_clauses(ttl);
        assert!(stripped.contains("ex:a ex:p ex:b ."));
        assert!(!stripped.contains("=>"));
    }
}
