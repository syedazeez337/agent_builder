defmodule AB.Process.WarmProtocol do
  @moduledoc false

  @id ~r/\A[0-9a-f]{32}\z/
  @reply ~r/\A1 ([0-9a-f]{32}) (READY|FALLBACK|UNAVAILABLE|PONG|INPUT|CREATED|CLEANUP|DONE)(?: ([0-9a-f]{32}|[0-9]{1,20}))?(?: (CLEAN|SPAWN|JOB_FAILED|FAILED|TIMED_OUT|[0-9]{1,20}))?\z/

  def id?(value), do: is_binary(value) and Regex.match?(@id, value)

  def command(generation, sequence, operation) do
    ["1 ", generation, " ", Integer.to_string(sequence), " ", operation, "\n"]
  end

  def reply(line, generation) when byte_size(line) <= 128 do
    case Regex.run(@reply, line, capture: :all_but_first) do
      [^generation, "READY"] ->
        :ready

      [^generation, "FALLBACK"] ->
        :fallback

      [^generation, "UNAVAILABLE"] ->
        :unavailable

      [^generation, "PONG", seq] ->
        number(:pong, seq, 1..999_999_999_999_999_999)

      [^generation, "INPUT", id] ->
        job(:input, id)

      [^generation, "CREATED", id, ticks] ->
        job_number(:created, id, ticks, 1..3_155_378_975_999_999_999)

      [^generation, "CLEANUP", id, millis] ->
        job_number(:cleanup, id, millis, 0..4_294_967_295)

      [^generation, "DONE", id, "CLEAN"] ->
        job(:clean, id)

      [^generation, "DONE", id, "SPAWN"] ->
        job(:spawn, id)

      [^generation, "DONE", id, "JOB_FAILED"] ->
        job(:job_failed, id)

      [^generation, "DONE", id, "FAILED"] ->
        job(:failed, id)

      [^generation, "DONE", id, "TIMED_OUT"] ->
        job(:timed_out, id)

      [^generation, "DONE", id, status] ->
        job_number(:exit, id, status, 0..4_294_967_295)

      _ ->
        :invalid
    end
  end

  def reply(_line, _generation), do: :invalid

  defp number(type, text, bounds) do
    case Integer.parse(text) do
      {value, ""} ->
        if value in bounds and Integer.to_string(value) == text, do: {type, value}, else: :invalid

      _ ->
        :invalid
    end
  end

  defp job(type, id), do: if(id?(id), do: {type, id}, else: :invalid)

  defp job_number(type, id, text, bounds) do
    with true <- id?(id),
         {^type, value} <- number(type, text, bounds),
         do: {type, id, value},
         else: (_ -> :invalid)
  end
end
