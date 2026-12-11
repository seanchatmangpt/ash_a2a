# Proto Provenance

Standing: PARTIAL (hashes verified 2026-12-11; no upstream commit SHA recorded for any file)

Three `a2a.proto` files are vendored. None records the upstream commit it was taken from, so
upstream byte equality is NOT claimed (see KD-V11-03 in
[known divergences](v1-1-known-divergences.md)).

| Path | Bytes | SHA-512 | Role |
|------|-------|---------|------|
| `priv/proto/a2a.proto` | 48846 | `e7cb97edf041dd2a8b0c95ce9208129ee4fec25f4fddb698c1b7bdff48346eaf1dcf5de47ad42a5195ede265be28a3d172ea602708bf90e97c728806ad1cc22f` | Source of generated `a2a.pb.ex` (working tree modified vs git) |
| `priv/a2a_v1_spec_corpus/a2a.proto` | 35942 | `336e5e855a529baf099ff04c12a05bf2539936b71baf8c7c0a0bbfcca45e970c266c00d81401633e1112ff40cd0ae9cb187d8080a6356599ed5d98d39d9392c2` | v1.0 reference corpus (published spec) |
| `priv/a2a_v1_1_spec_corpus/a2a.proto` | 46751 | `0fc02eb5cd320a2ab263dbeb40aad94d2e3311bd6828415a5e659200b234c6fa44f15f6a964b14a48430c60b195e7fb2d27257566f6c8829ce318f7b9f19e741` | 1.1 draft corpus pinned by the corpus court |

## What `priv/proto/a2a.proto` adds over v1.0

Read from the files; not an upstream-normative list.

- RPC: `SendLiveMessage(stream StreamRequest) returns (stream StreamResponse)`.
- Messages: `StreamRequest`, `StreamResponseExt`, `StreamError`, `TimelineEntry`,
  `TaskMessageUpdateEvent`.
- `SendMessageConfiguration`: `timeline_length`, `if_generation_match`.
- `Task`: `generation`, `timeline`.
- `Artifact`: `start_generation`, `end_generation`, `role`.
- `GetTaskRequest` / `SubscribeToTaskRequest`: `current_generation`, `last_seen_generation`
  (and `timeline_length` on Get/List).
- `AgentCapabilities`: `user_artifacts`; `AgentCard`/interface: `protocol_version`.
- Deprecation markers (`[deprecated = true]`) on `history_length` fields, `Task.history`,
  and the implicit / password OAuth flows.

## Rule

Update this table whenever any of the three files changes (bytes and SHA-512), and record the
upstream commit SHA here when one is established.

## See Also

[v1.1 conformance](a2a-v1-1-conformance.md) · [known divergences](v1-1-known-divergences.md)
