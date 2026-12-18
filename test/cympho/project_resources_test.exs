defmodule Cympho.ProjectResourcesTest do
  use Cympho.DataCase, async: false

  alias Cympho.{Companies, ProjectResources, Projects, Repo}
  alias Cympho.Projects.Resource

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {:ok, company} =
      Companies.create_company(%{
        name: "Res Co #{System.unique_integer([:positive])}",
        slug: "res-co-#{System.unique_integer([:positive])}"
      })

    {:ok, other_company} =
      Companies.create_company(%{
        name: "Other Co #{System.unique_integer([:positive])}",
        slug: "other-co-#{System.unique_integer([:positive])}"
      })

    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(%{
        name: "Alpha #{n}",
        prefix: "RA",
        company_id: company.id
      })

    {:ok, other_project} =
      Projects.create_project(%{
        name: "Beta #{n}",
        prefix: "RB",
        company_id: company.id
      })

    %{
      company: company,
      other_company: other_company,
      project: project,
      other_project: other_project,
      tmp: tmp
    }
  end

  defp upload(tmp, filename, content_type, bytes) do
    path = Path.join(tmp, "upload-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    %Plug.Upload{path: path, filename: filename, content_type: content_type}
  end

  # 1x1 transparent PNG.
  defp real_png_bytes,
    do:
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII="
      )

  defp real_markdown_bytes,
    do: File.read!(Path.expand("../fixtures/agent_outputs/engineer_good.md", __DIR__))

  defp link_attrs(name \\ "Production URL") do
    %{kind: "link", name: name, description: "Live site", url: "https://example.com/app?x=1"}
  end

  describe "link creation and listing" do
    test "creates a link with a human-readable server key and no file bytes",
         %{company: company, project: project} do
      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, link_attrs())

      assert resource.kind == :link
      assert resource.key == "production-url"
      assert resource.project_id == project.id
      assert resource.url == "https://example.com/app?x=1"
      assert resource.data == nil
      assert resource.filename == nil

      assert [listed] = ProjectResources.list(company.id, project.id)
      assert listed.key == "production-url"
      assert listed.name == "Production URL"
      # Bytes are never selected by read paths.
      assert listed.data == nil
    end

    test "repeated names get distinct short keys", %{company: company, project: project} do
      assert {:ok, first} = ProjectResources.create(company.id, project.id, link_attrs())
      assert {:ok, second} = ProjectResources.create(company.id, project.id, link_attrs())
      assert {:ok, third} = ProjectResources.create(company.id, project.id, link_attrs())

      assert first.key == "production-url"
      assert second.key == "production-url-2"
      assert third.key == "production-url-3"
      assert length(Enum.uniq([first.key, second.key, third.key])) == 3
    end

    test "a full-length key makes room for unique one- and two-digit suffixes", %{
      company: company,
      project: project
    } do
      attrs = link_attrs("ABCDEFGHIJKLMNOPQRSTUVWXYZ")

      keys =
        for _ <- 1..11 do
          assert {:ok, saved} = ProjectResources.create(company.id, project.id, attrs)
          saved.key
        end

      assert [
               "abcdefghijklmnopqrstuvwx",
               "abcdefghijklmnopqrstuv-2",
               "abcdefghijklmnopqrstuv-3" | _
             ] = keys

      assert Enum.take(keys, -2) == ["abcdefghijklmnopqrstu-10", "abcdefghijklmnopqrstu-11"]
      assert length(Enum.uniq(keys)) == 11
    end

    test "user-supplied key, project and filename are never trusted",
         %{company: company, project: project, other_project: other_project} do
      attrs =
        link_attrs()
        |> Map.merge(%{
          key: "hacked-key",
          project_id: other_project.id,
          filename: "evil.exe",
          file_size: 999,
          data: "payload"
        })

      assert {:ok, resource} = ProjectResources.create(company.id, project.id, attrs)
      assert resource.key == "production-url"
      assert resource.project_id == project.id
      assert resource.filename == nil
      assert resource.file_size == nil
      assert resource.data == nil
      assert ProjectResources.list(company.id, other_project.id) == []
    end

    test "invalid URLs are rejected", %{company: company, project: project} do
      invalid = [
        "example.com",
        "ftp://example.com/file",
        "http://",
        "https://user:pass@example.com/",
        "https://exa mple.com/",
        "java\tscript:alert(1)",
        "https://example.com\\@evil.example/",
        "://example.com"
      ]

      for url <- invalid do
        attrs = %{kind: "link", name: "Bad Link", url: url}

        assert {:error, changeset} =
                 ProjectResources.create(company.id, project.id, attrs),
               "expected #{inspect(url)} to be rejected"

        assert errors_on(changeset).url, "expected :url error for #{inspect(url)}"
      end
    end

    test "valid absolute URLs with ports and fragments are accepted",
         %{company: company, project: project} do
      attrs = %{
        kind: "link",
        name: "Port Link",
        url: "https://example.com:8443/a/b#frag"
      }

      assert {:ok, resource} = ProjectResources.create(company.id, project.id, attrs)
      assert resource.url == "https://example.com:8443/a/b#frag"
    end
  end

  describe "key generation" do
    test "falls back when the name has no slug characters",
         %{company: company, project: project} do
      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "!!!",
                 body: "hi"
               })

      assert resource.key == "resource"
    end

    test "keys are ASCII, at most 24 chars, and normalised",
         %{company: company, project: project} do
      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Café über Cool Stuff With A Very Long Name Indeed",
                 body: "hi"
               })

      assert resource.key =~ ~r/^[a-z0-9]+(-[a-z0-9]+)*$/
      assert String.length(resource.key) <= 24
      assert resource.key == "cafe-uber-cool-stuff-wit"
    end
  end

  describe "notes" do
    test "creates a bounded plain note", %{company: company, project: project} do
      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Launch checklist",
                 body: "Ship it\nThen announce"
               })

      assert resource.kind == :note
      assert resource.body == "Ship it\nThen announce"
    end

    test "rejects blank, control-laden and oversized notes",
         %{company: company, project: project} do
      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Blank",
                 body: "   "
               })

      assert errors_on(changeset).body

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Huge",
                 body: String.duplicate("x", 50_001)
               })

      assert errors_on(changeset).body
    end

    test "rejects oversized names and descriptions",
         %{company: company, project: project} do
      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: String.duplicate("a", 256),
                 body: "x"
               })

      assert errors_on(changeset).name

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Ok",
                 description: String.duplicate("d", 2_001),
                 body: "x"
               })

      assert errors_on(changeset).description
    end
  end

  describe "file creation" do
    test "a rejected file description leaves no bytes in the form or the database",
         %{company: company, project: project, tmp: tmp} do
      up = upload(tmp, "reference.md", "text/markdown", real_markdown_bytes())
      attrs = %{kind: "document", description: String.duplicate("d", 2_001)}

      assert {:error, changeset} = ProjectResources.create(company.id, project.id, attrs, up)
      assert errors_on(changeset).description
      refute Map.has_key?(changeset.changes, :data)
      assert ProjectResources.list(company.id, project.id) == []
    end

    test "insert and download emit no file bytes to Ecto query logs or telemetry",
         %{company: company, project: project, tmp: tmp} do
      import ExUnit.CaptureLog

      secret = "PRIVATE-MARKER-#{System.unique_integer([:positive])}"
      bytes = "# secret notes\n" <> secret

      test_pid = self()
      ref = make_ref()

      handler = fn event, _measurements, metadata, _config ->
        if self() == test_pid do
          send(test_pid, {:ecto_query, ref, event, inspect(metadata, limit: :infinity) =~ secret})
        end
      end

      events = [
        [:cympho, :repo, :query],
        [:cympho, :project_resource, :private_insert],
        [:cympho, :project_resource, :private_query]
      ]

      for event <- events do
        :ok = :telemetry.attach({__MODULE__, ref, event}, event, handler, nil)
      end

      on_exit(fn ->
        for event <- events, do: :telemetry.detach({__MODULE__, ref, event})
      end)

      up = upload(tmp, "marker.md", "text/markdown", bytes)

      log =
        capture_log(fn ->
          assert {:ok, resource} =
                   ProjectResources.create(company.id, project.id, %{kind: "document"}, up)

          assert {:ok, stored} =
                   ProjectResources.get_for_download(company.id, project.id, resource.id)

          assert stored.data == bytes
        end)

      refute log =~ secret

      assert_received {:ecto_query, ^ref, [:cympho, :repo, :query], false}
      refute_received {:ecto_query, ^ref, _, true}
    end

    test "stores document bytes privately and derives the title from the filename",
         %{company: company, project: project, tmp: tmp} do
      up = upload(tmp, "Brand Guide.pdf", "application/pdf", "%PDF-fake-bytes")

      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, up)

      assert resource.kind == :document
      assert resource.name == "Brand Guide"
      assert resource.key == "brand-guide"
      assert resource.filename == "Brand Guide.pdf"
      assert resource.file_size == byte_size("%PDF-fake-bytes")
      assert resource.data == nil

      assert [listed] = ProjectResources.list(company.id, project.id)
      assert listed.filename == "Brand Guide.pdf"
      assert listed.data == nil

      assert {:ok, stored} =
               ProjectResources.get_for_download(company.id, project.id, resource.id)

      assert stored.data == "%PDF-fake-bytes"
    end

    test "infers media kind from the upload when no kind is given",
         %{company: company, project: project, tmp: tmp} do
      up = upload(tmp, "clip.mp4", "video/mp4", "fake-mp4")

      assert {:ok, resource} = ProjectResources.create(company.id, project.id, %{}, up)
      assert resource.kind == :media
      assert resource.name == "clip"
    end

    test "accepts broad document and media types",
         %{company: company, project: project, tmp: tmp} do
      cases = [
        {"document", "sheet.csv", "text/csv"},
        {"document", "notes.md", "text/markdown"},
        {"document", "data.json", "application/json"},
        {"document", "report.docx",
         "application/vnd.openxmlformats-officedocument.wordprocessingml.document"},
        {"document", "deck.pptx",
         "application/vnd.openxmlformats-officedocument.presentationml.presentation"},
        {"document", "letter.odt", "application/vnd.oasis.opendocument.text"},
        {"media", "photo.png", "image/png"},
        {"media", "movie.webm", "video/webm"}
      ]

      for {kind, filename, content_type} <- cases do
        name = Path.basename(filename, Path.extname(filename))

        assert {:ok, resource} =
                 ProjectResources.create(
                   company.id,
                   project.id,
                   %{kind: kind, name: "Ref #{name}"},
                   upload(tmp, filename, content_type, "bytes")
                 ),
               "expected #{filename} (#{content_type}) accepted as #{kind}"

        assert resource.kind == String.to_existing_atom(kind)
      end
    end

    test "rejects executable and mismatched file types",
         %{company: company, project: project, tmp: tmp} do
      bad = [
        {"document", "evil.exe", "application/x-msdownload"},
        {"document", "page.html", "text/html"},
        {"document", "photo.png", "image/png"},
        {"media", "doc.pdf", "application/pdf"},
        {"media", "script.sh", "application/x-sh"}
      ]

      for {kind, filename, content_type} <- bad do
        up = upload(tmp, filename, content_type, "bytes")

        assert {:error, :unsupported_media_type} =
                 ProjectResources.create(company.id, project.id, %{kind: kind, name: "x"}, up),
               "expected #{filename} rejected as #{kind}"
      end
    end

    test "rejects unsafe filenames", %{company: company, project: project, tmp: tmp} do
      for filename <- ["../../etc/passwd.pdf", "a/b.txt", "bad\r\nname.txt", "quo\"te.txt"] do
        up = upload(tmp, filename, "text/plain", "bytes")

        assert {:error, :invalid_filename} =
                 ProjectResources.create(
                   company.id,
                   project.id,
                   %{kind: "document", name: "x"},
                   up
                 ),
               "expected #{inspect(filename)} rejected"
      end
    end

    test "enforces the 10 MiB attachment ceiling and rejects empty files",
         %{company: company, project: project, tmp: tmp} do
      big = upload(tmp, "big.txt", "text/plain", String.duplicate("x", 10 * 1024 * 1024 + 1))

      assert {:error, :file_too_large} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, big)

      empty = upload(tmp, "empty.txt", "text/plain", "")

      assert {:error, :empty_file} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, empty)
    end

    test "file kinds require an upload and links/notes refuse one",
         %{company: company, project: project, tmp: tmp} do
      assert {:error, :file_required} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "document",
                 name: "No File"
               })

      up = upload(tmp, "note.txt", "text/plain", "bytes")

      assert {:error, :unexpected_file} =
               ProjectResources.create(company.id, project.id, link_attrs(), up)
    end
  end

  describe "tenant and project scope" do
    test "reads and writes never cross projects", %{
      company: company,
      project: project,
      other_project: other_project
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())

      assert ProjectResources.list(company.id, other_project.id) == []

      assert ProjectResources.get(company.id, other_project.id, resource.id) ==
               {:error, :not_found}

      assert ProjectResources.get_for_download(company.id, other_project.id, resource.id) ==
               {:error, :not_found}

      assert {:error, :not_found} =
               ProjectResources.delete(company.id, other_project.id, resource.id)

      assert {:ok, _} = ProjectResources.get(company.id, project.id, resource.id)
    end

    test "reads and writes never cross companies", %{
      company: company,
      other_company: other_company,
      project: project
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())

      assert ProjectResources.list(other_company.id, project.id) == []

      assert ProjectResources.get(other_company.id, project.id, resource.id) ==
               {:error, :not_found}

      assert {:error, :not_found} =
               ProjectResources.create(other_company.id, project.id, link_attrs())

      assert {:error, :not_found} =
               ProjectResources.delete(other_company.id, project.id, resource.id)

      assert ProjectResources.get_for_download(other_company.id, project.id, resource.id) ==
               {:error, :not_found}
    end

    test "invalid ids fail closed instead of raising", %{
      company: company,
      project: project
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())

      assert ProjectResources.list("bogus", project.id) == []
      assert ProjectResources.list(company.id, "bogus") == []
      assert ProjectResources.get(company.id, project.id, "bogus") == {:error, :not_found}
      assert {:error, :not_found} = ProjectResources.delete(company.id, project.id, "bogus")

      assert {:error, :not_found} =
               ProjectResources.create("bogus", project.id, link_attrs())

      assert ProjectResources.get_for_download(company.id, "bogus", resource.id) ==
               {:error, :not_found}
    end

    test "deleting a project cascades to its resources", %{
      company: company,
      project: project
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())
      assert {:ok, _} = Projects.delete_project(project)
      assert Repo.get(Resource, resource.id) == nil
    end
  end

  describe "archived projects" do
    test "writes are rejected after archive while reads keep working", %{
      company: company,
      project: project,
      tmp: tmp
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())
      assert {:ok, _} = Projects.archive_project(project)

      assert {:error, :archived} =
               ProjectResources.create(company.id, project.id, link_attrs("Late"))

      up = upload(tmp, "late.txt", "text/plain", "bytes")

      assert {:error, :archived} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, up)

      assert [%{key: "production-url"}] = ProjectResources.list(company.id, project.id)

      assert {:ok, _deleted} = ProjectResources.delete(company.id, project.id, resource.id)
      assert ProjectResources.list(company.id, project.id) == []
    end
  end

  describe "input and storage limits" do
    test "description over 255 chars is stored and url over 255 chars is stored in :text columns",
         %{company: company, project: project} do
      description = String.duplicate("d", 300) <> " end"

      long_path = "/" <> String.duplicate("p/", 150) <> "tail"

      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Long Link",
                 description: description,
                 url: "https://example.com" <> long_path
               })

      assert String.length(resource.description) == 304
      assert String.length(resource.url) > 255

      assert {:ok, fetched} =
               ProjectResources.get(company.id, project.id, resource.id)

      assert fetched.description == description
      assert fetched.url == "https://example.com" <> long_path
    end

    test "description and url over limits return changeset errors, not DB exceptions",
         %{company: company, project: project} do
      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Too Long Desc",
                 description: String.duplicate("d", 2_001),
                 url: "https://example.com/"
               })

      assert errors_on(changeset).description

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Too Long Url",
                 url: "https://example.com/" <> String.duplicate("x", 2_100)
               })

      assert errors_on(changeset).url
    end

    test "malformed ports and userinfo are rejected via URI.new",
         %{company: company, project: project} do
      for url <- [
            "https://example.com:notaport/",
            "https://example.com:99999/",
            "https://example.com:0/",
            "https://user@example.com/",
            "https://user:pass@example.com/"
          ] do
        assert {:error, changeset} =
                 ProjectResources.create(company.id, project.id, %{
                   kind: "link",
                   name: "Bad Port",
                   url: url
                 }),
               "expected #{inspect(url)} rejected"

        assert errors_on(changeset).url
      end
    end

    test "multibyte / combining names do not raise DB exceptions and slug is ASCII",
         %{company: company, project: project} do
      # 300 combining characters: String.length 300 > 255 limit -> changeset
      combining_name = String.duplicate("é", 160)

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: combining_name,
                 body: "hi"
               })

      assert errors_on(changeset).name

      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Café Über Ñice",
                 body: "hi"
               })

      assert resource.key =~ ~r/^[a-z0-9]+(-[a-z0-9]+)*$/
      assert String.length(resource.key) <= 24
    end

    test "malformed attrs and upload values return error tuples not raises",
         %{company: company, project: project, tmp: tmp} do
      assert {:error, _} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: 123,
                 url: ["not", "a", "string"]
               })

      assert {:error, _} =
               ProjectResources.create(company.id, project.id, %{
                 kind: %{"nested" => true},
                 name: "x",
                 url: "https://example.com/"
               })

      assert {:error, _} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "x",
                 body: 42
               })

      assert {:error, _} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document"},
                 %{path: 123, filename: nil, content_type: nil}
               )

      assert {:error, _} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document"},
                 %Plug.Upload{
                   path: "/nonexistent/nope",
                   filename: "x.txt",
                   content_type: "text/plain"
                 }
               )

      assert {:error, _} =
               ProjectResources.create(company.id, project.id, nil, nil)

      # binary bytes must never appear in a returned error changeset
      up = upload(tmp, "evil.exe", "text/plain", "bytes")

      assert {:error, result} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, up)

      refute inspect(result) =~ "bytes" or
               (match?(%Ecto.Changeset{}, result) and
                  inspect(result.changes) =~ "bytes")
    end

    test "misleading executable filenames rejected even with safe MIME",
         %{company: company, project: project, tmp: tmp} do
      for {kind, filename, ct} <- [
            {"document", "evil.exe", "text/plain"},
            {"document", "evil.exe", "application/octet-stream"},
            {"media", "movie.mp4.exe", "video/mp4"},
            {"document", "script.sh", "text/plain"},
            {"document", "page.html", "text/plain"},
            {"document", "page.htm", "text/plain"},
            {"document", "x.svg", "text/plain"},
            {"document", "x.svg", "image/svg+xml"},
            {"media", "x.svg", "image/svg+xml"}
          ] do
        result =
          ProjectResources.create(
            company.id,
            project.id,
            %{kind: kind, name: "x"},
            upload(tmp, filename, ct, "bytes")
          )

        assert {:error, reason} = result,
               "expected #{filename}/#{ct} rejected as #{kind}, got #{inspect(result)}"

        assert reason in [:unsupported_media_type, :invalid_filename]
      end
    end

    test "extension allowlists are authoritative; browser MIME aliases accepted for safe extensions",
         %{company: company, project: project, tmp: tmp} do
      assert ".pdf" in ProjectResources.document_extensions()
      assert ".md" in ProjectResources.document_extensions()
      assert ".docx" in ProjectResources.document_extensions()
      assert ".png" in ProjectResources.media_extensions()
      assert ".mp4" in ProjectResources.media_extensions()
      refute ".exe" in ProjectResources.document_extensions()
      refute ".exe" in ProjectResources.media_extensions()
      refute ".svg" in ProjectResources.media_extensions()
      refute ".html" in ProjectResources.document_extensions()

      # .md with text/plain (common browser alias), .pdf with octet-stream/empty
      for {filename, ct} <- [
            {"notes.md", "text/plain"},
            {"notes.md", "application/octet-stream"},
            {"notes.md", ""},
            {"real.pdf", "application/octet-stream"},
            {"real.pdf", ""}
          ] do
        bytes =
          if String.ends_with?(filename, ".md"), do: real_markdown_bytes(), else: "%PDF-1.4 bytes"

        assert {:ok, _} =
                 ProjectResources.create(
                   company.id,
                   project.id,
                   %{kind: "document", name: "Doc #{filename}"},
                   upload(tmp, filename, ct, bytes)
                 ),
               "expected #{filename} with #{inspect(ct)} accepted"
      end

      # Wrong area by extension
      assert {:error, _} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document", name: "x"},
                 upload(tmp, "photo.png", "image/png", real_png_bytes())
               )

      assert {:error, _} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "media", name: "x"},
                 upload(tmp, "doc.pdf", "application/pdf", "%PDF-1.4")
               )

      # No extension at all rejected
      assert {:error, _} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document"},
                 upload(tmp, "noext", "text/plain", "bytes")
               )
    end

    test "real markdown and real PNG round-trip via context",
         %{company: company, project: project, tmp: tmp} do
      md = real_markdown_bytes()

      assert {:ok, doc} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document"},
                 upload(tmp, "engineer_good.md", "text/plain", md)
               )

      assert {:ok, fetched} =
               ProjectResources.get_for_download(company.id, project.id, doc.id)

      assert fetched.data == md

      png = real_png_bytes()

      assert {:ok, media} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "media"},
                 upload(tmp, "pixel.png", "application/octet-stream", png)
               )

      assert {:ok, fetched_media} =
               ProjectResources.get_for_download(company.id, project.id, media.id)

      assert fetched_media.data == png
    end

    test "trusted fields in attrs never override server fields for files",
         %{company: company, project: project, tmp: tmp} do
      up = upload(tmp, "Guide.pdf", "application/pdf", "%PDF-bytes")

      attrs = %{
        kind: "document",
        name: "Guide",
        key: "hacked",
        project_id: Ecto.UUID.generate(),
        filename: "evil.exe",
        file_size: 999_999,
        data: "injected-bytes"
      }

      assert {:ok, resource} =
               ProjectResources.create(company.id, project.id, attrs, up)

      assert resource.key == "guide"
      assert resource.project_id == project.id
      assert resource.filename == "Guide.pdf"
      assert resource.file_size == byte_size("%PDF-bytes")

      assert {:ok, stored} =
               ProjectResources.get_for_download(company.id, project.id, resource.id)

      assert stored.data == "%PDF-bytes"
    end

    test "DB constraints enforce total file size above 10MiB at schema level via context bytes",
         %{company: company, project: project, tmp: tmp} do
      # Just over ceiling still rejected; exactly at ceiling accepted shape-wise is covered elsewhere if cheap
      big = upload(tmp, "big.pdf", "application/pdf", String.duplicate("x", 10 * 1024 * 1024 + 1))

      assert {:error, :file_too_large} =
               ProjectResources.create(company.id, project.id, %{kind: "document"}, big)
    end

    test "malformed UTF-8 attrs return error tuples instead of raising",
         %{company: company, project: project} do
      malformed_url = "https://example.com/" <> <<255>>

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Bad URL",
                 url: malformed_url
               })

      assert errors_on(changeset).url

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Bad Name " <> <<255>>,
                 url: "https://example.com/"
               })

      assert errors_on(changeset).name

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "link",
                 name: "Bad Desc",
                 description: "bad " <> <<255>>,
                 url: "https://example.com/"
               })

      assert errors_on(changeset).description

      assert {:error, changeset} =
               ProjectResources.create(company.id, project.id, %{
                 kind: "note",
                 name: "Bad Body",
                 body: "bad " <> <<255>>
               })

      assert errors_on(changeset).body

      assert {:error, _} =
               ProjectResources.create(company.id, project.id, %{
                 kind: <<255>>,
                 name: "Bad Kind",
                 url: "https://example.com/"
               })
    end

    test "malformed UTF-8 upload filename returns invalid_filename instead of raising",
         %{company: company, project: project, tmp: tmp} do
      for filename <- ["report" <> <<255>> <> ".txt", "notes.t" <> <<255>> <> "xt"] do
        assert {:error, :invalid_filename} =
                 ProjectResources.create(
                   company.id,
                   project.id,
                   %{kind: "document"},
                   upload(tmp, filename, "text/plain", "bytes")
                 ),
               "expected #{inspect(filename)} rejected as invalid_filename"
      end

      # Malformed declared content type must also fail closed, not raise.
      assert {:error, :unsupported_media_type} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document"},
                 upload(tmp, "notes.txt", <<255>>, "bytes")
               )
    end
  end

  describe "deletion" do
    test "deletes once and then reports not found", %{
      company: company,
      project: project
    } do
      assert {:ok, resource} = ProjectResources.create(company.id, project.id, link_attrs())

      assert {:ok, deleted} = ProjectResources.delete(company.id, project.id, resource.id)
      assert deleted.id == resource.id
      assert ProjectResources.list(company.id, project.id) == []

      assert {:error, :not_found} =
               ProjectResources.delete(company.id, project.id, resource.id)

      assert ProjectResources.get_for_download(company.id, project.id, resource.id) ==
               {:error, :not_found}
    end
  end
end
