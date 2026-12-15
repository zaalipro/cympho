defmodule Cympho.SentryFinchClient do
  @moduledoc """
  Sentry's HTTP client on Finch (the `Sentry.HTTPClient` example in Sentry's
  docs), so the app needs no hackney. Sentry starts the pool under its own
  supervisor, before Cympho's children.
  """
  @behaviour Sentry.HTTPClient

  @impl true
  def child_spec do
    {:ok, _apps} = Application.ensure_all_started(:finch)
    Supervisor.child_spec({Finch, name: __MODULE__}, id: __MODULE__)
  end

  @impl true
  def post(url, headers, body) do
    case Finch.request(Finch.build(:post, url, headers, body), __MODULE__) do
      {:ok, %Finch.Response{status: status, headers: headers, body: body}} ->
        {:ok, status, headers, body}

      {:error, error} ->
        {:error, error}
    end
  end
end
