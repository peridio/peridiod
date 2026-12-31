defmodule PeridiodTest.StaticRouter do
  use Plug.Router

  plug(Plug.Static,
    at: "/",
    from: "test/fixtures/binaries"
  )

  plug(:match)
  plug(:dispatch)

  # Error routes for testing HTTP error handling
  get "/error/400" do
    send_resp(conn, 400, "Bad Request - Expired Token")
  end

  get "/error/403" do
    send_resp(conn, 403, "Forbidden")
  end

  get "/error/404" do
    send_resp(conn, 404, "Not Found")
  end

  # A presigned URL that can expire, see PeridiodTest.FakeS3
  get "/sim/:token/:file" do
    PeridiodTest.FakeS3.serve(conn, token, file)
  end

  # Serves a firmware only up to `@held_after` bytes and then keeps the connection
  # open, so a download of it ends only when the device ends it. Ranges are honored,
  # which lets a chunk that lies below the limit complete.
  @held_after 16_384

  match "/held/:file", via: :head do
    send_resp(conn, 200, File.read!(Path.join("test/fixtures/binaries", file)))
  end

  get "/held/:file" do
    data = File.read!(Path.join("test/fixtures/binaries", file))
    size = byte_size(data)

    {status, first, last} =
      case get_req_header(conn, "range") do
        ["bytes=" <> spec] ->
          [first, last] = String.split(spec, "-")
          last = if last == "", do: size - 1, else: String.to_integer(last)
          {206, String.to_integer(first), last}

        _ ->
          {200, 0, size - 1}
      end

    conn =
      conn
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("content-length", Integer.to_string(last - first + 1))

    if last < @held_after do
      send_resp(conn, status, binary_part(data, first, last - first + 1))
    else
      conn = send_chunked(conn, status)

      conn =
        if first < @held_after do
          {:ok, conn} = chunk(conn, binary_part(data, first, @held_after - first))
          conn
        else
          conn
        end

      Process.sleep(:infinity)
      conn
    end
  end

  # A link that goes quiet: the first request gets `@held_after` bytes and its
  # connection is closed `@quiet_for` ms later. A resume gets the rest after
  # `@rest_after` ms, so the first connection closes while the resume is under way.
  @quiet_for 800
  @rest_after 400

  get "/quiet/:file" do
    data = File.read!(Path.join("test/fixtures/binaries", file))
    size = byte_size(data)

    case get_req_header(conn, "range") do
      ["bytes=" <> spec] ->
        [first, _last] = String.split(spec, "-")
        first = String.to_integer(first)
        conn = put_resp_header(conn, "content-length", Integer.to_string(size - first))
        conn = send_chunked(conn, 206)
        Process.sleep(@rest_after)
        {:ok, conn} = chunk(conn, binary_part(data, first, size - first))
        conn

      _ ->
        conn = put_resp_header(conn, "content-length", Integer.to_string(size))
        conn = send_chunked(conn, 200)
        {:ok, conn} = chunk(conn, binary_part(data, 0, @held_after))
        Process.sleep(@quiet_for)
        conn
    end
  end

  # Says how long the firmware is and then sends none of it
  match "/silent/:file", via: :head do
    send_resp(conn, 200, File.read!(Path.join("test/fixtures/binaries", file)))
  end

  get "/silent/:_file" do
    Process.sleep(:infinity)
    conn
  end

  # Sends a 4xx and then never finishes the body
  get "/s3/stall-4xx" do
    conn = conn |> put_resp_header("content-length", "100") |> send_chunked(400)
    Process.sleep(:infinity)
    conn
  end

  # S3 style error documents
  get "/s3/expired-token" do
    send_resp(
      conn,
      400,
      s3_error("ExpiredToken", "The provided token has expired.")
    )
  end

  get "/s3/request-expired" do
    send_resp(conn, 403, s3_error("AccessDenied", "Request has expired"))
  end

  get "/s3/invalid-argument" do
    send_resp(conn, 400, s3_error("InvalidArgument", "Invalid argument."))
  end

  defp s3_error(code, message) do
    ~s(<?xml version="1.0" encoding="UTF-8"?>\n) <>
      "<Error><Code>#{code}</Code><Message>#{message}</Message></Error>"
  end

  match _ do
    send_resp(conn, 404, "Not Found")
  end
end
