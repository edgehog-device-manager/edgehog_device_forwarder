# Copyright 2024-2026 SECO Mind Srl
# SPDX-License-Identifier: Apache-2.0

defmodule EdgehogDeviceForwarderWeb.UserControllerTest do
  use EdgehogDeviceForwarder.ForwarderCase
  use EdgehogDeviceForwarderWeb.ConnCase

  alias EdgehogDeviceForwarder.{Forwarder, Tokens}
  alias EdgehogDeviceForwarder.Tokens.Data
  alias EdgehogDeviceForwarderProto.Edgehog.Device.Forwarder.Message
  alias EdgehogDeviceForwarderProto.Edgehog.Device.Forwarder.Http, as: HTTP

  @cookie_name "edgehog_forwarder_session"

  describe "handle_in/2" do
    test "removes hop-by-hop and connection-nominated request and response headers", %{conn: conn} do
      upstream = %HTTP.Response{
        status_code: 200,
        body: "response",
        headers: %{
          "Connection" => " X-Remove, keep-alive",
          "cOnNection" => "x-other",
          "Transfer-Encoding" => "chunked",
          "Content-Length" => "999",
          "Keep-Alive" => "timeout=5",
          "Proxy-Authenticate" => "Basic",
          "Proxy-Authorization" => "Basic",
          "TE" => "trailers",
          "Trailer" => "X-Trailer",
          "Upgrade" => "other",
          "X-Remove" => "private",
          "X-Other" => "private",
          "X-Keep" => "public"
        }
      }

      token = register_response_device(upstream)

      conn =
        conn
        |> put_session_cookie(token, "http", 80)
        |> Map.update!(:req_headers, fn headers ->
          [
            {"connection", " keep-alive, X-Remove "},
            {"connection", "x-other"},
            {"x-remove", "private"},
            {"x-other", "private"},
            {"x-keep", "public"},
            {"keep-alive", "timeout=5"},
            {"proxy-authenticate", "Basic"},
            {"proxy-authorization", "Basic"},
            {"te", "trailers"},
            {"trailer", "x-trailer"},
            {"transfer-encoding", "chunked"},
            {"upgrade", "other"}
            | headers
          ]
        end)
        |> get("/")

      assert response(conn, 200) == "response"
      assert_receive {:forwarded_request, request}
      assert request.headers["x-keep"] == "public"

      for name <-
            ~w(connection keep-alive proxy-authenticate proxy-authorization te trailer transfer-encoding upgrade x-remove x-other) do
        refute Map.has_key?(request.headers, name)
      end

      assert get_resp_header(conn, "x-keep") == ["public"]

      for name <-
            ~w(connection keep-alive proxy-authenticate proxy-authorization te trailer transfer-encoding upgrade x-remove x-other content-length) do
        assert get_resp_header(conn, name) == []
      end
    end

    test "sends a buffered chunked upstream response with only content-length on HTTP/1.1" do
      body = String.duplicate("x", 4857)

      token =
        register_response_device(%HTTP.Response{
          status_code: 200,
          body: body,
          headers: %{"transfer-encoding" => "chunked"}
        })

      ref = make_ref()

      {:ok, _pid} =
        Plug.Cowboy.http(EdgehogDeviceForwarderWeb.ForwarderEndpoint, [], port: 0, ref: ref)

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
      {_address, port} = :ranch.get_addr(ref)
      {:ok, socket} = :gen_tcp.connect(~c"localhost", port, [:binary, active: false])
      jwt = encode_jwt(%{session: token, protocol: "http", port: 80})

      :ok =
        :gen_tcp.send(socket, [
          "POST / HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
          "transfer-encoding: chunked\r\ncookie: ",
          @cookie_name,
          "=",
          jwt,
          "\r\n\r\n5\r\ninput\r\n0\r\n\r\n"
        ])

      raw = receive_http_response(socket)
      [headers, received_body] = String.split(raw, "\r\n\r\n", parts: 2)
      assert headers =~ ~r/\r\ncontent-length: 4857(?:\r\n|$)/i
      refute headers =~ ~r/\r\ntransfer-encoding:/i
      assert received_body == body
      assert_receive {:forwarded_request, request}
      assert request.body == "input"
      refute Map.has_key?(request.headers, "transfer-encoding")
    end

    test "preserves websocket upgrade while removing other connection options", %{
      conn: conn,
      http_upgrade_request: request
    } do
      token =
        register_response_device(%HTTP.Response{
          status_code: 101,
          headers: %{
            "upgrade" => "websocket",
            "connection" => "upgrade, x-remove",
            "x-remove" => "private"
          },
          body: ""
        })

      conn =
        conn
        |> put_session_cookie(token, "http", 80)
        |> add_request_headers(request.headers)
        |> put_req_header("connection", "keep-alive, Upgrade, x-remove")
        |> put_req_header("x-remove", "private")

      conn = %{conn | req_headers: [{"host", "localhost"} | conn.req_headers]}
      conn = get(conn, "/")

      assert conn.state == :upgraded
      assert_receive {:forwarded_request, forwarded}
      assert forwarded.headers["connection"] == "upgrade"
      assert forwarded.headers["upgrade"] == "websocket"
      refute Map.has_key?(forwarded.headers, "x-remove")
      assert get_resp_header(conn, "x-remove") == []
    end

    test "redirects the request to the forwarder", %{
      conn: conn,
      ping_pong_token: token,
      http_request: request
    } do
      conn = put_session_cookie(conn, token, "http", 80)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(200)
    end

    test "works with https", %{
      conn: conn,
      ping_pong_token: token,
      http_request: request
    } do
      conn = put_session_cookie(conn, token, "https", 80)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(200)
    end

    test "upgrades to websocket on 101 upgrade websocket", %{
      conn: conn,
      ping_pong_token: token,
      http_upgrade_request: request
    } do
      conn = conn |> put_session_cookie(token, "http", 80) |> add_request_headers(request.headers)

      conn = %{conn | req_headers: [{"host", "localhost"} | conn.req_headers]}

      conn = get(conn, "/", request.body)

      assert conn.state == :upgraded
    end

    test "upgrades to websocket when the session JWT is in the query parameter", %{
      conn: conn,
      ping_pong_token: token,
      http_upgrade_request: request
    } do
      jwt = encode_jwt(%{session: token, protocol: "http", port: 80})

      conn = add_request_headers(conn, request.headers)
      conn = %{conn | req_headers: [{"host", "localhost"} | conn.req_headers]}

      conn = get(conn, "/?x-edgehog-forwarder-session=" <> jwt, request.body)

      assert conn.state == :upgraded

      # headers Plug.Cowboy.Handler copies verbatim into cowboy via
      # set_resp_header/3; a set-cookie here exits with
      # {:response_error, :invalid_header, ...} and kills the handshake
      refute "set-cookie" in for({k, _} <- conn.resp_headers, do: String.downcase(k))
    end

    test "returns 404 when no device is connected with the given token", %{
      conn: conn,
      http_request: request
    } do
      conn = put_session_cookie(conn, "not_connected_token", "http", 80)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(404)
    end

    test "returns 400 with an invalid request port", %{
      conn: conn,
      http_request: request,
      ping_pong_token: token
    } do
      conn = put_session_cookie(conn, token, "http", 70000)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(400)
    end

    test "returns 501 for an unsupported protocol", %{
      conn: conn,
      http_request: request
    } do
      conn = put_session_cookie(conn, "some_token", "ftp", 80)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(501)
    end

    test "returns 401 when the session cookie is missing", %{
      conn: conn,
      http_request: request
    } do
      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(401)
    end

    test "returns 401 when the session cookie is invalid", %{
      conn: conn,
      http_request: request
    } do
      conn = put_req_cookie(conn, @cookie_name, "invalid_cookie")

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(401)
    end

    test "returns 408 if it reaches timeout", %{
      conn: conn,
      http_request: request,
      timeout_token: token
    } do
      conn = put_session_cookie(conn, token, "http", 80)

      conn
      |> add_request_headers(request.headers)
      |> get("/", request.body)
      |> response(408)
    end
  end

  def add_header({header, value}, conn), do: Plug.Conn.put_req_header(conn, header, value)
  def add_request_headers(conn, headers), do: Enum.reduce(headers, conn, &add_header/2)

  defp register_response_device(response) do
    parent = self()

    socket =
      spawn(fn ->
        receive do
          {:binary, encoded} ->
            %Message{protocol: {protocol, http}} = Message.decode(encoded)
            {:request, request} = http.message
            send(parent, {:forwarded_request, request})
            message = %Message{protocol: {protocol, %{http | message: {:response, response}}}}
            Forwarder.to_user(Message.encode(message))
        end
      end)

    token = UUID.uuid4()
    cache = EdgehogDeviceForwarder.Caches.cache_id_for(Tokens)
    :ok = ConCache.put(cache, token, %Data{socket: socket})
    token
  end

  defp receive_http_response(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> receive_http_response(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
