defmodule AB.Data do
  @moduledoc """
  Core data primitives, schema contracts, and content-addressed blob storage.

  `ab_data` provides the boundary data layer shared across agent_builder:

    * `AB.Data.JSON` - strict JSON encoding, decoding, and term validation built
      on Elixir's `JSON` module, with default duplicate-key rejection, payload
      size limits, float underflow checks, and RFC 8785 canonical encoding.
    * `AB.Data.Field` - explicit distinction between missing keys, explicit
      `null` values, and non-null values.
    * `AB.Data.ID` - monotonic, time-sortable UUIDv7 identifiers (RFC 9562) with
      optional domain prefixes.
    * `AB.Data.Hash` - streaming SHA-256 digests for binaries, iodata, streams,
      files, and canonical JSON values.
    * `AB.Data.Schema` - data-only, offline JSON Schema Draft 2020-12
      compilation and validation backed by `JSV`, with bounded isolated tasks.
    * `AB.Data.Contracts` - pre-compiled built-in schemas and validators for
      tool definitions, tool calls and arguments, worker reports, and plugin
      results.
    * `AB.Data.BlobStore` and `AB.Data.BlobStore.Disk` - cross-platform,
      streaming, content-addressed disk storage publishing via
      `AB.Platform.Files.write_new/3` with digest verification on deduplication.
    * `AB.Data.Telemetry` - boundary `:telemetry` event definitions and helpers.
  """

  @doc "Returns the JSON Schema dialect URI supported by `ab_data`."
  @spec schema_dialect() :: String.t()
  def schema_dialect do
    AB.Data.Schema.dialect()
  end
end
