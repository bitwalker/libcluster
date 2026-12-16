defmodule Cluster.FakeKubernetesServer do
  @moduledoc false

  @doc """
  Starts a local HTTPS server for testing Kubernetes watch streams.

  `certificates` is the fixture certificate map, and `responses` is a list of
  response specs consumed in order, one per request:
    * `{200, body}` - normal JSON response
    * `{:status, code, body}` - non-200 response
    * `{:stream, chunks}` - chunked 200 watch stream followed by stream end
  """
  def start(certificates, responses) do
    {:ok, agent} = Agent.start_link(fn -> responses end)

    {:ok, listen} =
      :ssl.listen(
        0,
        Keyword.take(certificates, [:cert, :key, :versions]) ++
          [ip: {127, 0, 0, 1}, active: false, reuseaddr: true]
      )

    {:ok, {_addr, port}} = :ssl.sockname(listen)
    parent = self()
    pid = spawn(fn -> accept_loop(listen, agent, parent) end)

    %{pid: pid, listen: listen, agent: agent, port: port}
  end

  def stop(%{pid: pid, listen: listen, agent: agent}) do
    Process.exit(pid, :kill)
    :ssl.close(listen)

    if Process.alive?(agent) do
      Agent.stop(agent)
    end

    :ok
  end

  defp accept_loop(listen, agent, parent) do
    case :ssl.transport_accept(listen, 1_000) do
      {:ok, socket} ->
        spawn(fn -> handle_connection(socket, agent, parent) end)
        accept_loop(listen, agent, parent)

      {:error, :timeout} ->
        accept_loop(listen, agent, parent)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen, agent, parent)
    end
  end

  defp handle_connection(socket, agent, parent) do
    case :ssl.handshake(socket, 5_000) do
      {:ok, ssl_socket} ->
        case recv_request(ssl_socket) do
          {:ok, path} ->
            send(parent, {:fake_k8s_request, path})

            response =
              Agent.get_and_update(agent, fn
                [next | rest] -> {next, rest}
                [] -> {:no_response, []}
              end)

            send_response(ssl_socket, response)

          {:error, _reason} ->
            :ssl.close(ssl_socket)
        end

      {:error, _reason} ->
        :ssl.close(socket)
    end
  end

  defp recv_request(socket, buffer \\ "") do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} ->
        buffer = buffer <> IO.iodata_to_binary(data)

        if String.contains?(buffer, "\r\n\r\n") do
          [request_line | _] = String.split(buffer, "\r\n")
          [_method, path, _version] = String.split(request_line, " ", parts: 3)
          {:ok, path}
        else
          recv_request(socket, buffer)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_response(socket, body) when is_binary(body) do
    send_normal(socket, 200, "OK", body)
  end

  defp send_response(socket, {200, body}) do
    send_normal(socket, 200, "OK", body)
  end

  defp send_response(socket, {:status, status, body}) do
    send_normal(socket, status, status_reason(status), body)
  end

  defp send_response(socket, {:stream, chunks}) do
    header = [
      "HTTP/1.1 200 OK\r\n",
      "content-type: application/json\r\n",
      "transfer-encoding: chunked\r\n",
      "connection: close\r\n",
      "\r\n"
    ]

    :ssl.send(socket, header)

    Enum.each(chunks, fn chunk ->
      chunk = IO.iodata_to_binary(chunk)
      :ssl.send(socket, [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"])
    end)

    :ssl.send(socket, "0\r\n\r\n")
    :ssl.close(socket)
  end

  defp send_response(socket, :no_response) do
    :ssl.close(socket)
  end

  defp send_normal(socket, status, reason, body) do
    body = IO.iodata_to_binary(body)

    response = [
      "HTTP/1.1 #{status} #{reason}\r\n",
      "content-type: application/json\r\n",
      "content-length: #{byte_size(body)}\r\n",
      "connection: close\r\n",
      "\r\n",
      body
    ]

    :ssl.send(socket, response)
    :ssl.close(socket)
  end

  defp status_reason(410), do: "Gone"
  defp status_reason(403), do: "Forbidden"
  defp status_reason(500), do: "Internal Server Error"
  defp status_reason(_), do: "Error"
end
