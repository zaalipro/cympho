defmodule CymphoWeb.ProjectResourceController do
  @moduledoc """
  Authenticated browser download for a project's private references.
  Writes go through `Cympho.ProjectResources` from the project LiveView.
  """

  use CymphoWeb, :controller

  alias Cympho.ProjectResources
  alias Cympho.Projects.Resource

  def download(conn, %{"project_id" => project_id, "id" => id}) do
    case ProjectResources.get_for_download(company_id(conn), project_id, id) do
      {:ok, %Resource{kind: kind, data: data, filename: filename}}
      when kind in [:document, :media] and is_binary(data) ->
        conn
        |> put_resp_header(
          "cache-control",
          "private, no-store, no-cache, must-revalidate, max-age=0"
        )
        |> put_resp_header("pragma", "no-cache")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_download({:binary, data},
          filename: safe_filename(filename),
          content_type: "application/octet-stream"
        )

      _ ->
        conn
        |> put_status(:not_found)
        |> put_format("json")
        |> put_view(json: CymphoWeb.ErrorJSON)
        |> render(:"404")
        |> halt()
    end
  end

  defp safe_filename(filename) when is_binary(filename) and filename != "" do
    filename |> String.replace(["\\", "\"", "\r", "\n"], "_") |> fallback_name()
  end

  defp safe_filename(_filename), do: "download"
  defp fallback_name(""), do: "download"
  defp fallback_name(name), do: name

  defp company_id(conn) do
    case conn.assigns[:current_company] do
      %{id: id} -> id
      _ -> nil
    end
  end
end
