defmodule AshA2A.Transport.GRPC.Downgrade do
  @moduledoc """
  pb-level v1.1 -> v1.0 downgrade for the gRPC binding.

  `strip(struct, version)` clears the v1.1-only fields (Task `generation` /
  `timeline`, Artifact `start_generation` / `end_generation` / `role`, event
  and timeline-entry `generation`) to their pb zero values unless the client
  negotiated version >= 1.1.
  A `StreamResponse` carrying only a `message_update` is `:drop`ped. Any other
  version (including `nil`, no header) is treated as v1.0 and stripped; only an
  explicit version >= 1.1 returns the struct unchanged.
  """

  alias Lf.A2a.V1

  @spec strip(term(), String.t() | nil) :: term() | :drop
  def strip(struct, version) do
    if extension?(version), do: struct, else: do_strip(struct)
  end

  @doc """
  True only when the client explicitly negotiated version >= 1.1. A nil or
  unknown version is baseline v1.0.
  """
  @spec extension?(term()) :: boolean()
  def extension?(version) when is_binary(version),
    do: AshA2A.Protocol.Version.at_least?(version, "1.1")

  def extension?(_), do: false

  defp do_strip(%V1.StreamResponseExt{payload: {kind, _}}) when kind in [:message_update, :error],
    do: :drop

  defp do_strip(%V1.StreamResponseExt{payload: {kind, inner}} = resp),
    do: %{resp | payload: {kind, do_strip(inner)}}

  defp do_strip(%V1.StreamResponse{payload: {kind, inner}} = resp),
    do: %{resp | payload: {kind, do_strip(inner)}}

  defp do_strip(%V1.SendMessageResponse{payload: {kind, inner}} = resp),
    do: %{resp | payload: {kind, do_strip(inner)}}

  defp do_strip(%V1.ListTasksResponse{tasks: tasks} = resp),
    do: %{resp | tasks: Enum.map(tasks, &do_strip/1)}

  defp do_strip(%V1.Task{} = task) do
    %{
      task
      | generation: 0,
        timeline: [],
        artifacts: Enum.map(task.artifacts, &do_strip/1)
    }
  end

  defp do_strip(%V1.Artifact{} = artifact),
    do: %{artifact | start_generation: 0, end_generation: 0, role: :ROLE_UNSPECIFIED}

  defp do_strip(%V1.TaskStatusUpdateEvent{} = event), do: %{event | generation: 0}

  defp do_strip(%V1.TaskArtifactUpdateEvent{} = event),
    do: %{event | generation: 0, artifact: do_strip(event.artifact)}

  defp do_strip(%V1.TimelineEntry{} = entry), do: %{entry | generation: 0}

  defp do_strip(%V1.TaskPushNotificationConfig{} = cfg), do: %{cfg | protocol_version: ""}

  defp do_strip(%V1.ListTaskPushNotificationConfigsResponse{configs: configs} = resp),
    do: %{resp | configs: Enum.map(configs, &do_strip/1)}

  defp do_strip(other), do: other
end
