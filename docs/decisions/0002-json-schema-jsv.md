# 0002. JSON Schema dialect and validator (Draft 2020-12 with jsv)

- Status: Accepted
- Date: 2026-11-22
- Rung: 3 (`apps/ab_data`)

## Context

`agent_builder` validates machine-read boundaries across the stack: tool definitions and arguments (rung 8), durable worker reports (rungs 10, 11, 13), plugin results (rung 11), and MCP schemas (rung 17). Rung 3 needed to choose a JSON Schema dialect and decide whether to depend on `jsv` or maintain a custom validator.

The project enforces three constraints:

1. All dependencies must be pure Erlang or Elixir with zero native code (`mix ab.audit_native`).
2. Schema compilation and validation must run offline, deterministically, and strictly data-only on Windows, macOS, and Linux, without reaching BEAM module callbacks or remote networks.
3. Untrusted schema work must have explicit structural bounds and a supervised crash and timeout boundary.

## Decision

1. Standardize on **JSON Schema Draft 2020-12** (`https://json-schema.org/draft/2020-12/schema`). This matches MCP, OpenAPI 3.1, and current model tool-calling schemas, and provides clean applicator and annotation keywords (`prefixItems`, `unevaluatedProperties`, `unevaluatedItems`, `$defs`, `$dynamicRef`).
2. Implement `AB.Data.Schema` on top of the Hex package `jsv` (`~> 0.28`), with a thin pure-Elixir validation vocabulary override for exact rational/decimal `multipleOf` arithmetic and ECMA-262 strict `$` end-of-input regex matching (no trailing newline match).
3. Keep `AB.Data.Schema` as the public behaviour and boundary facade (`compile/2`, `validate/3`, `%AB.Data.Schema.Compiled{}`, `%AB.Data.Schema.Error{}`), translating `JSV.ValidationError` into `%AB.Data.Schema.Error{}` structs whose `schema_path` preserves the resolved `schemaLocation` (including external resource URIs) and whose `details` include `evaluation_path`.
4. Enforce a data-only, offline policy before calling `JSV`:
   - Validate all schema documents (root, nested resources, and `:registry` entries) against the JSON data model, structural bounds (bytes, depth, nodes, reference count and depth), and the embedded Draft 2020-12 meta-schema.
   - Reject `$vocabulary`, non-Draft-2020-12 `$schema` dialects, and `jsv:` URIs before JSV build runs.
   - Reject `jsv-cast` and `x-jsv-cast` cast specs anywhere in every document, not only at schema keywords. JSV always loads its cast vocabulary, which calls a BEAM module while building, and a JSON pointer `$ref` can make JSV build any location (for example under `const` or an unknown keyword) as a schema.
   - Abort resolver lookup immediately on misses so `JSV.Resolver.Internal` and non-Draft-2020-12 embedded schemas are unreachable.
   - Build every `$defs` and legacy `definitions` entry up front so broken references in unused definitions fail at compile time. Definitions inside an embedded resource whose `$id` cannot be resolved to an absolute URI are built only when referenced. Apply the meta-schema to referenced JSON Pointer targets under extension keywords too.
   - Run `compile_isolated/2` and `validate_isolated/3` under `AB.Data.TaskSupervisor`. Bound active workers, waiting callers, and worker heap size. One deadline covers admission and execution. The Isolator links to and monitors one starter per active job. The starter requests the supervised worker and cancels it if the caller exits or the deadline expires.

## Consequences

- `jsv` 0.28.0 and its transitive dependencies (`abnf_parsec`, `idna`, `texture`, `nimble_parsec`) are pure Erlang/Elixir and pass `mix ab.audit_native` with zero findings.
- We get jsv's Draft 2020-12 support (including `unevaluatedProperties`, `unevaluatedItems`, `$defs`, `$ref`, `$anchor`, and `$dynamicRef`) plus exact `multipleOf` and strict `$` regex semantics without maintaining a full validator engine or adding native/decimal dependencies.
- Untrusted schemas cannot invoke local BEAM callbacks (`json_schema/0` or `__jsv__/2`) or trigger network fetches, and build diagnostics stay bounded without leaking schema or registry contents.
- Downstream rungs depend only on `AB.Data.Schema` and `%AB.Data.Schema.Error{}`, keeping `jsv` internals encapsulated inside `ab_data`.
