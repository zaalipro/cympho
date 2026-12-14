defmodule Cympho.Native.WebFetchTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.Native.WebFetch
  alias Cympho.Notifications.WebhookURL.Target

  @blocked "Web fetch blocked: only public HTTPS URLs are allowed."
  @redirect "Redirects are not followed; call fetch_url with the destination URL."
  @address {93, 184, 216, 34}

  defp public do
    fn
      _host, :inet -> {:ok, [@address]}
      _host, :inet6 -> {:error, :nxdomain}
    end
  end

  defp private do
    fn
      _host, :inet -> {:ok, [{10, 0, 0, 5}]}
      _host, :inet6 -> {:error, :nxdomain}
    end
  end

  defp answering(response) do
    test_pid = self()

    fn target, _deadline ->
      send(test_pid, {:target, target})
      response
    end
  end

  defp fetch_with(response, max_chars \\ nil, opts \\ []) do
    WebFetch.fetch(
      "https://example.com",
      max_chars,
      [resolver: public(), requester: answering(response)] ++ opts
    )
  end

  defp assert_pinned_target do
    assert_received {:target, %Target{address: @address, uri: %URI{host: "example.com"}}}
  end

  defp target(url, address \\ @address) do
    %Target{uri: URI.parse(url), address: address, addresses: [address]}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 5_000

  defp mint_mocks(recv_result, test_pid) do
    [
      connect: fn scheme, address, port, opts ->
        send(test_pid, {:connect, scheme, address, port, opts})
        {:ok, :conn}
      end,
      request: fn :conn, method, path, headers, body ->
        send(test_pid, {:request, method, path, headers, body})
        {:ok, :conn, :ref}
      end,
      recv: fn :conn, 0, _timeout -> recv_result end,
      close: fn :conn -> {:ok, :conn} end
    ]
  end

  defp responses(status, headers, body),
    do:
      {:ok, :conn,
       [{:status, :ref, status}, {:headers, :ref, headers}, {:data, :ref, body}, {:done, :ref}]}

  describe "fetch/3 SSRF rules" do
    test "blocks plain HTTP and private addresses without making a request" do
      no_request = fn _target, _deadline -> flunk("no request may be made") end

      assert WebFetch.fetch("http://example.com", nil, resolver: public(), requester: no_request) ==
               {:error, @blocked}

      assert WebFetch.fetch("https://internal.example", nil,
               resolver: private(),
               requester: no_request
             ) == {:error, @blocked}
    end
  end

  describe "fetch/3 responses" do
    test "a redirect is not followed" do
      assert fetch_with({:ok, 302, [], "", false}) == {:error, @redirect}
      assert_pinned_target()
    end

    test "a non-2xx status is reported" do
      assert fetch_with({:ok, 404, [], "", false}) == {:error, "Fetch failed: HTTP 404."}
      assert_pinned_target()
    end

    test "a connection error is reported" do
      assert fetch_with({:error, :econnrefused}) ==
               {:error, "Fetch failed: no response from the server."}

      assert_pinned_target()
    end

    test "oversized headers are reported" do
      assert fetch_with({:error, :headers_too_large}) ==
               {:error, "Fetch failed: response headers too large."}

      assert_pinned_target()
    end

    test "a slow resolver hits the deadline" do
      slow = fn _host, _family ->
        Process.sleep(500)
        {:ok, [@address]}
      end

      no_request = fn _target, _deadline -> flunk("no request may be made") end

      assert WebFetch.fetch("https://example.com", nil,
               resolver: slow,
               requester: no_request,
               deadline_ms: 100
             ) == {:error, "Fetch failed: no response within 15 seconds."}
    end

    test "a fetch whose caller died makes no request" do
      test_pid = self()

      resolver = fn _host, family ->
        send(test_pid, {:resolving, self()})

        receive do
          :go -> :ok
        end

        if family == :inet, do: {:ok, [@address]}, else: {:error, :nxdomain}
      end

      requester = fn _target, _deadline -> send(test_pid, :requested) end

      caller =
        spawn(fn ->
          WebFetch.fetch("https://example.com", nil, resolver: resolver, requester: requester)
        end)

      assert_receive {:resolving, resolving}, 1_000
      Process.exit(caller, :kill)
      send(resolving, :go)
      # The second address family may resolve too; let it through.
      receive do
        {:resolving, pid} -> send(pid, :go)
      after
        100 -> :ok
      end

      refute_receive :requested, 300
    end

    test "a caller cancelled during the TLS handshake gets no request sent" do
      test_pid = self()

      with_mock Mint.HTTP, [:passthrough],
        connect: fn _, _, _, _ ->
          send(test_pid, {:connecting, self()})

          receive do
            :go -> {:ok, :conn}
          end
        end,
        request: fn _, _, _, _, _ ->
          send(test_pid, :requested)
          {:error, :conn, :closed}
        end,
        close: fn _ -> {:ok, :conn} end do
        caller = spawn(fn -> WebFetch.fetch("https://example.com", nil, resolver: public()) end)

        assert_receive {:connecting, task}, 1_000
        Process.exit(caller, :kill)
        send(task, :go)
        refute_receive :requested, 300
      end
    end

    test "secrets are redacted before truncation" do
      body = "0123456789 SENTINEL-SECRET-1 tail"

      assert {:ok, text} =
               fetch_with({:ok, 200, [{"content-type", "text/plain"}], body, false}, 15,
                 secrets: ["SENTINEL-SECRET-1"]
               )

      assert_pinned_target()
      refute text =~ "SENT"
      refute text =~ "SECRET"
      assert text =~ "[truncated at 15 characters]"
    end

    test "a body cut by the receive cap drops the secret-length tail first" do
      body = String.duplicate("a", 999_990) <> "SENTINEL-S"

      assert {:ok, text} =
               fetch_with({:ok, 200, [{"content-type", "text/plain"}], body, true}, nil,
                 secrets: ["SENTINEL-SECRET-1"]
               )

      assert_pinned_target()
      refute text =~ "SENT"
      assert String.valid?(text)

      # A short cut body: without the tail drop the partial secret would be visible.
      assert fetch_with(
               {:ok, 200, [{"content-type", "text/plain"}], "safe prefix text SENTINEL-S", true},
               nil,
               secrets: ["SENTINEL-SECRET-1"]
             ) == {:ok, "safe prefi"}

      assert_pinned_target()

      # The tail drop lands inside "é": the split sequence becomes a replacement character.
      assert fetch_with(
               {:ok, 200, [{"content-type", "text/plain"}], "aé" <> String.duplicate("x", 16),
                true},
               nil,
               secrets: ["SENTINEL-SECRET-1"]
             ) == {:ok, "a�"}

      assert_pinned_target()
    end

    test "HTML is turned into text" do
      html = "<html><script>x()</script><p>Hello &amp; bye</p></html>"

      assert fetch_with({:ok, 200, [{"content-type", "text/html"}], html, false}) ==
               {:ok, "Hello & bye"}

      assert_pinned_target()
    end

    test "text is cut at max_chars" do
      body = String.duplicate("b", 25)

      assert fetch_with({:ok, 200, [{"content-type", "text/plain"}], body, false}, 10) ==
               {:ok, String.duplicate("b", 10) <> "\n[truncated at 10 characters]"}

      assert_pinned_target()
    end

    test "max_chars is clamped to 100,000" do
      body = String.duplicate("c", 100_001)

      assert {:ok, text} =
               fetch_with({:ok, 200, [{"content-type", "text/plain"}], body, false}, 500_000)

      assert_pinned_target()
      assert String.ends_with?(text, "[truncated at 100000 characters]")
    end
  end

  describe "pinned_get/2 and fetch/3 over a mocked Mint" do
    test "connects to the resolved address with the original hostname" do
      test_pid = self()

      resolver = fn host, family ->
        send(test_pid, {:resolve, host, family})
        public().(host, family)
      end

      with_mock Mint.HTTP,
                mint_mocks(responses(200, [{"content-type", "text/plain"}], "ok"), test_pid) do
        assert WebFetch.fetch("https://example.com", nil, resolver: resolver) == {:ok, "ok"}

        assert_received {:connect, :https, @address, 443, opts}
        assert opts[:hostname] == "example.com"
        assert_received {:resolve, "example.com", :inet}
        assert_received {:resolve, "example.com", :inet6}
        refute_received {:resolve, _, _}
        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end
    end

    test "a public IPv4 with a private IPv6 address is blocked" do
      mixed = fn
        _host, :inet -> {:ok, [@address]}
        _host, :inet6 -> {:ok, [{0xFD00, 0, 0, 0, 0, 0, 0, 1}]}
      end

      with_mock Mint.HTTP, mint_mocks(responses(200, [], "ok"), self()) do
        assert WebFetch.fetch("https://example.com", nil, resolver: mixed) == {:error, @blocked}
        refute_received {:connect, _, _, _, _}
      end
    end

    test "more than 100 headers is too large" do
      headers = for i <- 1..101, do: {"x-h#{i}", "v"}

      with_mock Mint.HTTP, mint_mocks(responses(200, headers, "ok"), self()) do
        assert WebFetch.pinned_get(target("https://example.com/"), deadline()) ==
                 {:error, :headers_too_large}

        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end
    end

    test "the request target and Host header keep path, query and port" do
      with_mock Mint.HTTP, mint_mocks(responses(200, [], "ok"), self()) do
        assert {:ok, 200, [], "ok", false} =
                 WebFetch.pinned_get(target("https://h.example:8443/p?q=1"), deadline())

        assert_received {:connect, :https, @address, 8443, opts}
        assert opts[:hostname] == "h.example"
        assert_received {:request, "GET", "/p?q=1", headers, nil}
        assert {"host", "h.example:8443"} in headers
      end
    end

    test "a body over 1,000,000 bytes is cut, a smaller one is not" do
      big = String.duplicate("d", 1_000_005)

      with_mock Mint.HTTP, mint_mocks(responses(200, [], big), self()) do
        assert {:ok, 200, _, body, true} =
                 WebFetch.pinned_get(target("https://example.com/"), deadline())

        assert byte_size(body) == 1_000_000
        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end

      with_mock Mint.HTTP, mint_mocks(responses(200, [], "small"), self()) do
        assert {:ok, 200, _, "small", false} =
                 WebFetch.pinned_get(target("https://example.com/"), deadline())
      end
    end

    test "a 302 makes no second request" do
      with_mock Mint.HTTP,
                mint_mocks(responses(302, [{"location", "https://other.example/"}], ""), self()) do
        assert WebFetch.fetch("https://example.com", nil, resolver: public()) ==
                 {:error, @redirect}

        assert_called_exactly(Mint.HTTP.request(:_, :_, :_, :_, :_), 1)
        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end
    end

    test "close is called on request and receive errors" do
      test_pid = self()

      mocks =
        Keyword.put(mint_mocks(nil, test_pid), :request, fn :conn, _m, _p, _h, _b ->
          {:error, :conn, %Mint.TransportError{reason: :closed}}
        end)

      with_mock Mint.HTTP, mocks do
        assert {:error, %Mint.TransportError{reason: :closed}} =
                 WebFetch.pinned_get(target("https://example.com/"), deadline())

        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end

      recv_error = {:error, :conn, %Mint.TransportError{reason: :econnreset}, []}

      with_mock Mint.HTTP, mint_mocks(recv_error, test_pid) do
        assert WebFetch.fetch("https://example.com", nil, resolver: public()) ==
                 {:error, "Fetch failed: no response from the server."}

        assert_called_exactly(Mint.HTTP.close(:conn), 1)
      end
    end
  end
end
