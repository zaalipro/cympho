defmodule CymphoWeb.IssueLive.Sheet.DocumentTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CymphoWeb.IssueLive.Sheet.Document

  @issue_id "6f0c1d2e-0000-4000-8000-000000000007"
  @child_id "6f0c1d2e-0000-4000-8000-000000000008"

  # A `v` map in the R-A74 / §A.5.3 shape (only the keys the document reads,
  # plus the others with empty values), as `Sheet.view/1` returns it.
  defp v(overrides \\ %{}) do
    Map.merge(
      %{
        id: "LLM-7",
        writable?: true,
        admin?: false,
        kind: nil,
        owner: %{type: :agent, agent: nil, name: "CEO", initials: "CE", previous: nil},
        stage: %{kind: :progress, word: "In progress"},
        eyebrow: [{:text, "Zaali · Tue 15 Dec 16:16"}],
        title: "Lets find best selling cars of 2020s",
        editing_title?: false,
        plate: plate(),
        start: %{
          show?: false,
          options: [],
          default: nil,
          disabled_reason: nil,
          open?: false,
          pill?: false
        },
        others: [],
        card: nil,
        brief: %{text: nil, long?: false, editor: :none, draft: nil, template: nil},
        results: %{items: [], actions: [], form: :none, kinds: kinds()},
        todos: nil,
        subtasks: [],
        swarm?: false,
        thread: %{earlier: [], visible: []},
        composer: %{
          scope: "task:#{@issue_id}",
          hint: "Shared on LLM-7 · waiting while runs are off",
          mentions: [%{handle: "ceo", name: "CEO", initials: "CE"}],
          textarea_id: "task-composer-i",
          draft_key: "cy-draft:c1:u1:task:#{@issue_id}",
          badge: %{kind: :task, text: "LLM-7"}
        },
        inspector: %{},
        menu: [],
        prow: "In progress · CEO · Medium"
      },
      overrides
    )
  end

  defp plate(overrides \\ %{}) do
    Map.merge(
      %{
        tile: :agent,
        initials: "CE",
        live?: false,
        lead: "CEO hasn't started",
        rest: [{:text, "agent runs are off"}],
        why: [
          %{
            segs: [{:text, "Your message is waiting since "}, {:mono, "Tue 17:54"}],
            mode: :simple
          },
          %{segs: [{:text, "Agent runs off on this server"}], mode: :advanced}
        ],
        assign?: false
      },
      overrides
    )
  end

  defp kinds do
    [
      {"Document", "document"},
      {"Link", "url"},
      {"Code change", "code_change"},
      {"File", "artifact"},
      {"Other", "other"}
    ]
  end

  defp msg(overrides) do
    Map.merge(
      %{
        id: "c1",
        type: :msg,
        by: "Zaali",
        initials: "ZK",
        face: :person,
        at: ~U[2026-12-15 17:54:00Z],
        stamp: "Tue 17:54",
        html: Phoenix.HTML.raw("<p>how it goes?</p>"),
        tag: nil,
        deletable?: true
      },
      overrides
    )
  end

  defp sub(overrides) do
    Map.merge(
      %{
        depth: 0,
        issue_id: @child_id,
        pinned?: false,
        direct?: true,
        copy_command: nil,
        ref: %{
          id: @child_id,
          identifier: "LLM-8",
          title: "Collect 2020-2025 sales data",
          status: :in_progress,
          href: "/issues/#{@child_id}",
          next: nil,
          for_you: 0,
          priority: :medium,
          extra: nil
        }
      },
      overrides
    )
  end

  defp doc(rendered), do: Floki.parse_fragment!(rendered)
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  defp has_attr?(node, name), do: Floki.attribute(node, name) != []
  defp classes(node), do: node |> attr_of("class") |> to_string() |> String.split()
  defp one(html, selector), do: html |> Floki.find(selector) |> then(fn [n] -> n end)
  defp text(node), do: node |> Floki.text() |> String.split() |> Enum.join(" ")

  # A %JS{} attribute renders as its JSON op list: [["kind", %{args}], …].
  defp ops(node, attr), do: node |> attr_of(attr) |> Jason.decode!()

  defp head(v, flash \\ %{}), do: render_component(&Document.doc_head/1, v: v, flash: flash)

  describe "doc_head/1" do
    test "renders the eyebrow, the title button, the alias anchors, the plate and its Why? well" do
      rendered = head(v(), %{"info" => "Saved"})
      html = doc(rendered)

      assert text(one(html, "p.eyb.mono")) == "Zaali · Tue 15 Dec 16:16"

      title = one(html, "h1.ttl#ttl-h")
      refute has_attr?(title, "hidden")
      button = one(title, "button.ttl-b")
      assert attr_of(button, "phx-click") == "start_editing"
      assert attr_of(button, "phx-value-field") == "title"
      assert text(button) == "Lets find best selling cars of 2020s"
      assert Floki.find(html, "#ttl-f") == []

      # R-A67: the legacy hash targets sit just before the plate
      {panel, _} = :binary.match(rendered, ~s(id="issue-agent-panel"))
      {checklist, _} = :binary.match(rendered, ~s(id="issue-ceo-flow-checklist"))
      {plate_at, _} = :binary.match(rendered, ~s(id="plate"))
      assert panel < checklist and checklist < plate_at
      assert "anc" in classes(one(html, "#issue-agent-panel"))
      assert "anc" in classes(one(html, "#issue-ceo-flow-checklist"))

      plate = one(html, "div.plate#plate")
      assert attr_of(one(plate, ".tav"), "data-i") == "CE"
      refute has_attr?(one(plate, ".tav"), "data-live")
      assert text(one(plate, "p.pt b")) == "CEO hasn't started"
      assert text(one(plate, "p.pt .dt2")) == "·"
      assert text(one(plate, "p.pt .p2")) == "agent runs are off"

      why = one(plate, "button.why-b")
      assert attr_of(why, "aria-controls") == "why-t"
      assert attr_of(why, "aria-expanded") == "false"

      well = one(html, "div.why#why-t")
      assert has_attr?(well, "hidden")
      assert [simple, advanced] = Floki.find(well, "li")
      assert "ui-simple-only" in classes(simple)
      assert text(simple) == "Your message is waiting since Tue 17:54"
      assert "ui-advanced-only" in classes(advanced)

      assert text(one(html, ".flash-line .flash-msg")) == "Saved"
      assert Floki.find(html, ".pw") == []
    end

    test "a plate with no rest has no separator; a live run breathes; a paused task shows the pause tile" do
      html = doc(head(v(%{plate: plate(%{rest: [], live?: true, why: []})})))
      assert Floki.find(html, "#plate .dt2") == []
      assert Floki.find(html, "#plate .p2") == []
      assert has_attr?(one(html, "#plate .tav"), "data-live")
      assert Floki.find(html, "#plate .why-b") == []
      assert Floki.find(html, "#why-t") == []

      html = doc(head(v(%{plate: plate(%{tile: :pause, lead: "Paused"})})))
      tile = one(html, "#plate .tav")
      refute has_attr?(tile, "data-i")
      assert attr_of(one(tile, "use"), "href") == "#i-pause"
    end

    test "the blocker packet lines keep their .pk class in the Why? well (R-A57)" do
      why = [
        %{segs: [{:text, "Needs: API key"}], mode: :both, class: "pk"},
        %{segs: [{:text, "Next: retry the import"}], mode: :both, class: "pk"},
        %{segs: [{:text, "Cause: 401 from provider"}], mode: :advanced}
      ]

      html = doc(head(v(%{plate: plate(%{why: why})})))
      assert [needs, next] = Floki.find(html, "#why-t li.pk")
      assert text(needs) == "Needs: API key"
      assert text(next) == "Next: retry the import"
      assert [cause] = Floki.find(html, "#why-t li.ui-advanced-only")
      assert text(cause) == "Cause: 401 from provider"
      # a :both line shows the Why? in both modes
      refute "ui-advanced-only" in classes(one(html, "#plate .why-b"))
    end

    test "the title form opens in place: Escape cancels, Save is a filled secondary" do
      html = doc(head(v(%{editing_title?: true})))

      assert has_attr?(one(html, "h1#ttl-h"), "hidden")
      form = one(html, "form.ttl-f#ttl-f")
      assert attr_of(form, "phx-submit") == "save_title"

      input = one(form, "input#ttl-i.ttl-i")
      assert attr_of(input, "name") == "title"
      assert attr_of(input, "value") == "Lets find best selling cars of 2020s"
      assert attr_of(input, "phx-keydown") == "cancel_editing"
      assert attr_of(input, "phx-key") == "Escape"

      assert [cancel] = Floki.find(form, "button.pl:not(.fill)")
      assert attr_of(cancel, "phx-click") == "cancel_editing"
      assert attr_of(one(form, "button.pl.fill"), "type") == "submit"
    end

    test "Choose owner opens the inspector sheet and the owner pop (R-A68)" do
      html =
        doc(
          head(v(%{plate: plate(%{tile: :none, assign?: true, lead: "Nobody owns this task"})}))
        )

      tile = one(html, "#plate .tav")
      assert "none" in classes(tile)
      assert Floki.find(tile, ".tav-ring") == []

      [pill] =
        html
        |> Floki.find("#plate button.why-b.act")
        |> Enum.filter(&(text(&1) == "Choose owner"))

      assert attr_of(pill, "aria-controls") == "pop-owner"

      assert [
               ["add_class", %{"names" => ["is-sheet"], "to" => "#insp"}],
               ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#prow"}],
               ["remove_attr", %{"attr" => "hidden", "to" => "#pop-owner"}],
               ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#pv-owner"}],
               ["focus_first", %{"to" => "#pop-owner"}]
             ] = ops(pill, "phx-click")
    end

    test "the Start picker: an Advanced trigger, a pop that is not mode-gated, one radio per idle agent (R-A58)" do
      start = %{
        show?: true,
        options: [
          %{id: "a1", name: "CEO", sub: "Idle"},
          %{id: "a2", name: "Engineer 1", sub: "Idle"}
        ],
        default: "a1",
        disabled_reason: nil,
        open?: false,
        pill?: true
      }

      html = doc(head(v(%{start: start})))

      wrap = one(html, "#plate div.popw#start-w")
      refute "ui-advanced-only" in classes(wrap)

      trigger = one(wrap, "button#start-b")
      assert "ui-advanced-only" in classes(trigger)
      assert ["why-b", "act"] -- classes(trigger) == []
      assert text(trigger) == "Start…"
      assert attr_of(trigger, "aria-controls") == "pop-start"
      assert [["remove_attr", %{"to" => "#pop-start"}] | _] = ops(trigger, "phx-click")

      pop = one(wrap, "div.pop#pop-start")
      assert has_attr?(pop, "hidden")
      assert attr_of(pop, "aria-label") == "Start an agent"
      refute "ui-advanced-only" in classes(pop)
      # The server can open it later ("rooms:open"), so it carries its trigger's JS.
      assert ops(pop, "data-open") == ops(trigger, "phx-click")

      form = one(pop, "form#start-f")

      assert [["push", %{"event" => "spawn_agent"}] | closing] = ops(form, "phx-submit")
      assert ["set_attr", %{"attr" => ["hidden", "hidden"], "to" => "#pop-start"}] in closing

      assert [ceo, eng] = Floki.find(form, "label.st-o")
      assert attr_of(one(ceo, "input"), "name") == "agent_id"
      assert attr_of(one(ceo, "input"), "type") == "radio"
      assert attr_of(one(ceo, "input"), "value") == "a1"
      assert has_attr?(one(ceo, "input"), "checked")
      refute has_attr?(one(eng, "input"), "checked")
      assert text(one(eng, "small")) == "Idle"
      assert text(one(form, "button.pl.fill[type=submit]")) == "Start"
    end

    test "a server-opened Start picker shows, and closing it tells the server" do
      start = %{
        show?: true,
        options: [%{id: "a1", name: "CEO", sub: "Idle"}],
        default: nil,
        disabled_reason: nil,
        open?: true,
        pill?: true
      }

      html = doc(head(v(%{start: start})))
      pop = one(html, "#pop-start")
      refute has_attr?(pop, "hidden")
      assert [["push", %{"event" => "toggle_agent_panel"}] | _] = ops(pop, "phx-click-away")
      assert [["push", %{"event" => "toggle_agent_panel"}] | _] = ops(pop, "phx-window-keydown")
      assert attr_of(one(html, "#start-b"), "aria-expanded") == "true"
      # Start always closes the pop in the browser too (a browser-side open sticks)
      assert [["push", %{"event" => "spawn_agent"}] | closing] =
               ops(one(pop, "form#start-f"), "phx-submit")

      assert ["set_attr", %{"attr" => ["hidden", "hidden"], "to" => "#pop-start"}] in closing
    end

    test "VR 5: without the pill (in review) the server can still open the picker" do
      start = %{
        show?: true,
        options: [%{id: "a1", name: "CEO", sub: "Idle"}],
        default: "a1",
        disabled_reason: nil,
        open?: true,
        pill?: false
      }

      html = doc(head(v(%{start: start})))
      assert Floki.find(html, "#start-b") == []
      pop = one(html, "#start-w div.pop#pop-start")
      refute has_attr?(pop, "hidden")
      assert [_] = Floki.find(pop, "form#start-f")
    end

    test "a reason replaces the Start form, and no idle agent says so" do
      paused = %{
        show?: true,
        options: [%{id: "a1", name: "CEO", sub: "Idle"}],
        default: "a1",
        disabled_reason: "This task is paused. Resume it first.",
        open?: false,
        pill?: false
      }

      html = doc(head(v(%{start: paused})))
      assert text(one(html, "#pop-start p.pop-err")) == "This task is paused. Resume it first."
      assert Floki.find(html, "#start-f") == []
      # VR 5: no plate pill when a start cannot work; the pop stays for the server.
      assert Floki.find(html, "#start-b") == []

      html = doc(head(v(%{start: %{paused | disabled_reason: nil, options: []}})))
      assert text(one(html, "#pop-start p.pop-err")) == "No idle agents available."
      assert Floki.find(html, "#start-f") == []

      html = doc(head(v(%{start: %{paused | show?: false}})))
      assert Floki.find(html, "#start-w") == []
    end

    test "a viewer reads the title as text and gets no form, Choose owner or Start (R-A71)" do
      start = %{
        show?: true,
        options: [%{id: "a1", name: "CEO", sub: "Idle"}],
        default: "a1",
        disabled_reason: nil,
        open?: true,
        pill?: true
      }

      html =
        doc(
          head(
            v(%{
              writable?: false,
              editing_title?: true,
              start: start,
              plate: plate(%{tile: :none, assign?: true})
            })
          )
        )

      title = one(html, "h1#ttl-h")
      refute has_attr?(title, "hidden")
      assert Floki.find(title, "button") == []
      assert text(title) == "Lets find best selling cars of 2020s"
      assert Floki.find(html, "#ttl-f") == []
      assert Floki.find(html, "#plate button.act") == []
      assert Floki.find(html, "#start-w") == []
      # the facts still read
      assert text(one(html, "#plate p.pt b")) == "CEO hasn't started"
      assert Floki.find(html, "#why-t li") != []
    end
  end

  describe "brief/1" do
    test "the brief text opens its editor on click or Enter for members" do
      html =
        doc(render_component(&Document.brief/1, v: v(%{brief: brief(%{text: "Rank by units."})})))

      section = one(html, "section#brief.brf")
      p = one(section, "p.brf-t")
      # .brf-t keeps the owner's line breaks (pre-line): no whitespace of ours around the text
      assert Floki.text(p) == "Rank by units."
      assert attr_of(p, "role") == "button"
      assert attr_of(p, "tabindex") == "0"
      assert attr_of(p, "phx-click") == "start_editing"
      assert attr_of(p, "phx-keydown") == "start_editing"
      assert attr_of(p, "phx-key") == "Enter"
      assert attr_of(p, "phx-value-field") == "description"
      refute "clamp" in classes(p)
      assert Floki.find(section, ".brf-more") == []
      assert Floki.find(section, "#addc") == []
      assert Floki.find(section, "#bed") == []
    end

    test "a long brief folds to a clamp with Show all" do
      html =
        doc(
          render_component(&Document.brief/1,
            v: v(%{brief: brief(%{text: String.duplicate("Long line.\n", 20), long?: true})})
          )
        )

      assert "clamp" in classes(one(html, "#brief p.brf-t"))
      more = one(html, "#brief button.brf-more")
      assert text(more) == "Show all"

      assert [["toggle_class", %{"names" => ["clamp"], "to" => "#brief .brf-t"}]] =
               ops(more, "phx-click")
    end

    test "an empty brief is one dashed Add context row for members" do
      html = doc(render_component(&Document.brief/1, v: v()))

      addc = one(html, "section#brief button.addc#addc")
      assert text(addc) == "Add context"
      assert attr_of(addc, "phx-click") == "start_editing"
      assert attr_of(addc, "phx-value-field") == "description"
      assert Floki.find(html, "#brief p.brf-t") == []
    end

    test "the brief editor: AutoGrow textarea with the draft, Advanced Use template, Cancel and Save" do
      html =
        doc(
          render_component(&Document.brief/1,
            v: v(%{brief: brief(%{editor: :brief, draft: "Draft text", template: :delivery})})
          )
        )

      form = one(html, "#brief form.bed#bed")
      assert attr_of(form, "phx-submit") == "save_description"

      area = one(form, "textarea#bed-i")
      assert attr_of(area, "name") == "description"
      assert attr_of(area, "phx-hook") == "AutoGrow"
      assert attr_of(area, "aria-label") == "Context for CEO"
      assert Floki.text(area) == "Draft text"

      tpl = one(form, "button.pl.ui-advanced-only")
      assert text(tpl) == "Use template"
      assert attr_of(tpl, "phx-click") == "draft_delivery_brief_repair"

      assert attr_of(one(form, "button.pl:not(.fill):not(.ui-advanced-only)"), "phx-click") ==
               "cancel_editing"

      assert attr_of(one(form, "button.pl.fill"), "type") == "submit"
      assert Floki.find(html, "#addc") == []

      html =
        doc(
          render_component(&Document.brief/1,
            v: v(%{brief: brief(%{editor: :brief, template: :owner})})
          )
        )

      assert attr_of(one(html, "#bed button.ui-advanced-only"), "phx-click") ==
               "draft_owner_brief_repair"

      html = doc(render_component(&Document.brief/1, v: v(%{brief: brief(%{editor: :brief})})))
      assert Floki.find(html, "#bed .ui-advanced-only") == []
    end

    test "when the editor lives in the review card the brief region adds nothing" do
      html = doc(render_component(&Document.brief/1, v: v(%{brief: brief(%{editor: :card})})))
      assert Floki.find(html, "#brief") == []

      # the review card holds the "Brief is empty" row with its editor still closed
      card = %{kind: :review, rows: [%{key: :owner_request}, %{key: :work_product}]}
      html = doc(render_component(&Document.brief/1, v: v(%{card: card})))
      assert Floki.find(html, "#brief") == []
      assert Floki.find(html, "#addc") == []

      # a review card without that row leaves the dashed row in place
      html = doc(render_component(&Document.brief/1, v: v(%{card: %{card | rows: []}})))
      assert [_] = Floki.find(html, "#brief #addc")
    end

    test "a viewer reads the brief, with no editor and no Add context (R-A71)" do
      html =
        doc(
          render_component(&Document.brief/1,
            v: v(%{writable?: false, brief: brief(%{text: "Rank by units.", editor: :brief})})
          )
        )

      p = one(html, "#brief p.brf-t")
      for a <- ~w(role tabindex phx-click phx-keydown), do: refute(has_attr?(p, a))
      assert Floki.find(html, "#bed") == []

      html = doc(render_component(&Document.brief/1, v: v(%{writable?: false})))
      assert Floki.find(html, "#brief") == []
      assert Floki.find(html, "#addc") == []
    end
  end

  defp brief(overrides),
    do: Map.merge(%{text: nil, long?: false, editor: :none, draft: nil, template: nil}, overrides)

  describe "results/1" do
    defp results(v, form_value \\ nil),
      do: doc(render_component(&Document.results/1, v: v, form_value: form_value))

    defp with_results(overrides, base \\ %{}),
      do: v(Map.merge(base, %{results: Map.merge(v().results, overrides)}))

    test "a link opens in a new tab; a document opens in place" do
      items = [
        %{
          id: "w1",
          title: "Top 10 table",
          href: "https://example.com/t",
          sub: "Link · CEO",
          stamp: "Tue 18:02",
          body: nil
        },
        %{
          id: "w2",
          title: "Method notes",
          href: nil,
          sub: "Document",
          stamp: nil,
          body: "Units."
        },
        %{id: "w3", title: "Empty", href: nil, sub: nil, stamp: nil, body: nil}
      ]

      html = results(with_results(%{items: items}))
      section = one(html, "section#deliverables.res")
      assert text(one(section, "h2.res-h")) == "Results3"
      assert text(one(section, "h2.res-h .mono")) == "3"

      link = one(section, "a.res-r")
      assert attr_of(link, "href") == "https://example.com/t"
      assert attr_of(link, "target") == "_blank"
      assert attr_of(link, "rel") == "noopener"
      assert text(one(link, "b")) == "Top 10 table"
      assert text(one(link, ".mono")) == "Link · CEO · Tue 18:02"

      notes = one(section, "details.res-r#deliverable-w2")
      assert attr_of(notes, "phx-mounted") =~ "ignore_attrs"
      assert text(one(notes, "p.res-b")) == "Units."
      assert text(one(section, "#deliverable-w3 p.res-b")) == "Nothing was attached to read here."
      assert Floki.find(section, ".res-a") == []
      assert Floki.find(section, "form") == []
    end

    test "Attach result and Set PR link are quiet pills that resolve the gate (R-A55)" do
      actions = [
        %{type: :event, action: "work_product", enabled?: true},
        %{type: :event, action: "code_reference", enabled?: true}
      ]

      html = results(with_results(%{actions: actions}))
      section = one(html, "section#deliverables")
      assert Floki.find(section, ".res-h .mono") == []

      attach = one(section, ".res-a button.pl#res-attach")
      assert text(attach) == "Attach result"
      assert attr_of(attach, "phx-click") == "resolve_review_gate"
      assert attr_of(attach, "phx-value-action") == "work_product"

      pr = one(section, ".res-a button.pl#res-pr-b")
      assert text(pr) == "Set PR link"
      assert attr_of(pr, "phx-value-action") == "code_reference"
    end

    test "the attach form in Results: alias anchor first, kind chips in Advanced, Attach is filled" do
      form_value =
        Phoenix.Component.to_form(
          %{"title" => "Top 10", "url" => "", "description" => "n", "kind" => "url"},
          as: :work_product
        )

      rendered =
        render_component(&Document.results/1,
          v: with_results(%{form: :attach}),
          form_value: form_value
        )

      html = doc(rendered)
      {anchor, _} = :binary.match(rendered, ~s(id="issue-work-product-form"))
      {form_at, _} = :binary.match(rendered, ~s(id="attach-result"))
      assert anchor < form_at
      assert "anc" in classes(one(html, "#issue-work-product-form"))

      form = one(html, "section#deliverables form.res-f#attach-result")
      assert attr_of(form, "phx-submit") == "attach_work_product"
      title = one(form, "input[name='work_product[title]']")
      assert has_attr?(title, "required")
      assert attr_of(title, "value") == "Top 10"
      assert one(form, "input[name='work_product[url]']")
      assert Floki.text(one(form, "textarea[name='work_product[description]']")) == "n"

      chips = one(form, "fieldset.kc.ui-advanced-only")
      radios = Floki.find(chips, "input[type=radio][name='work_product[kind]']")

      assert Enum.map(radios, &attr_of(&1, "value")) ==
               ~w(document url code_change artifact other)

      assert [checked] = Enum.filter(radios, &has_attr?(&1, "checked"))
      assert attr_of(checked, "value") == "url"

      assert attr_of(one(form, "button.pl:not(.fill)"), "phx-click") == "cancel_work_product"
      assert text(one(form, "button.pl.fill[type=submit]")) == "Attach"
      assert Floki.find(html, ".pw") == []
    end

    test "the PR form in Results takes a link or a number (R-A55)" do
      rendered = render_component(&Document.results/1, v: with_results(%{form: :pr}))
      html = doc(rendered)

      {anchor, _} = :binary.match(rendered, ~s(id="issue-github-pr"))
      {form_at, _} = :binary.match(rendered, ~s(id="res-pr"))
      assert anchor < form_at

      form = one(html, "form.res-pr#res-pr")
      assert attr_of(form, "phx-submit") == "set_github_pr_url"
      input = one(form, "input[name=url]")
      assert attr_of(input, "type") == "text"
      assert attr_of(one(form, "button.pl:not(.fill)"), "phx-click") == "cancel_pr_form"
      assert text(one(form, "button.pl.fill[type=submit]")) == "Save"
    end

    test "a form that lives in the review card leaves Results alone" do
      html = results(with_results(%{form: :card}))
      assert Floki.find(html, "#deliverables") == []
      assert Floki.find(html, "#issue-work-product-form") == []
      assert Floki.find(html, "#issue-github-pr") == []
    end

    test "a viewer sees the results but no pills and no form (R-A71)" do
      actions = [%{type: :event, action: "work_product", enabled?: true}]
      item = %{id: "w2", title: "Notes", href: nil, sub: nil, stamp: nil, body: "x"}

      html =
        results(
          with_results(%{items: [item], actions: actions, form: :attach}, %{writable?: false})
        )

      assert one(html, "#deliverables #deliverable-w2")
      assert Floki.find(html, "#res-attach") == []
      assert Floki.find(html, "#attach-result") == []

      html = results(with_results(%{actions: actions, form: :attach}, %{writable?: false}))
      assert Floki.find(html, "#deliverables") == []
    end
  end

  describe "todos/1" do
    test "the native to-dos show in both modes" do
      html =
        doc(
          render_component(&Document.todos/1,
            v: v(%{todos: %{title: "To-dos", body: "- [x] gather\n- [ ] rank"}})
          )
        )

      section = one(html, "section#native-todos.todo-w")
      assert attr_of(section, "data-testid") == "native-todos"
      refute "ui-advanced-only" in classes(section)
      assert text(one(section, "h2")) == "To-dos"
      assert Floki.text(one(section, "pre")) == "- [x] gather\n- [ ] rank"

      assert render_component(&Document.todos/1, v: v()) |> String.trim() == ""
    end
  end

  describe "subtasks/1" do
    test "one task reference per child, indented by depth, with Advanced Queue runnable" do
      done = sub(%{issue_id: "c3", ref: %{sub(%{}).ref | identifier: "LLM-9", status: :done}})

      subs = [
        sub(%{}),
        sub(%{
          depth: 1,
          direct?: false,
          ref: %{sub(%{}).ref | identifier: "LLM-10", extra: "Next: rank"}
        }),
        done
      ]

      html = doc(render_component(&Document.subtasks/1, v: v(%{subtasks: subs})))

      section = one(html, "section#subtasks.sub")
      assert attr_of(section, "phx-hook") == "CopyToClipboard"
      assert text(one(section, "h2")) == "Sub-tasks2 open"

      queue = one(section, "button.pl.ui-advanced-only")
      assert text(queue) == "Queue runnable"
      assert attr_of(queue, "phx-click") == "resolve_review_gate"
      assert attr_of(queue, "phx-value-action") == "queue_child_dispatch"

      assert [first, nested, _done] = Floki.find(section, "li")
      assert attr_of(first, "data-depth") == "0"
      assert attr_of(nested, "data-depth") == "1"
      ticket = one(first, "a.tkt")
      assert attr_of(ticket, "data-t") == "LLM-8"
      assert attr_of(ticket, "href") == "/issues/#{@child_id}"
      assert text(one(nested, ".tk-x.ui-advanced-only")) == "Next: rank"
      assert Floki.find(section, ".tg") == []
    end

    test "a pinned direct child: Focus queued, Copy command and Clear (Advanced, R-A64)" do
      command = "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{@child_id} mix phx.server"
      pinned = sub(%{pinned?: true, copy_command: command})
      html = doc(render_component(&Document.subtasks/1, v: v(%{subtasks: [pinned]})))

      row = one(html, "#subtasks li")
      assert text(one(row, "span.tg.ui-advanced-only")) == "Focus queued"

      [copy] = row |> Floki.find("button.lnk") |> Enum.filter(&(text(&1) == "Copy command"))
      assert "ui-advanced-only" in classes(copy)
      assert attr_of(copy, "data-copy-text") =~ @child_id

      [clear] = row |> Floki.find("button.lnk") |> Enum.filter(&(text(&1) == "Clear"))
      assert attr_of(clear, "phx-click") == "clear_child_dispatch_focus"
      assert attr_of(clear, "phx-value-issue-id") == @child_id
    end

    test "a nested pinned child, or a viewer, shows the tag only (R-A71)" do
      command = "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{@child_id}"
      nested = sub(%{depth: 1, direct?: false, pinned?: true, copy_command: command})
      html = doc(render_component(&Document.subtasks/1, v: v(%{subtasks: [nested]})))
      assert one(html, "#subtasks li span.tg")
      assert Floki.find(html, "#subtasks li button") == []

      direct = sub(%{pinned?: true, copy_command: command})

      html =
        doc(render_component(&Document.subtasks/1, v: v(%{writable?: false, subtasks: [direct]})))

      assert one(html, "#subtasks li span.tg")
      assert Floki.find(html, "#subtasks button") == []
    end

    test "no children, no section; only closed children, no Queue runnable" do
      assert render_component(&Document.subtasks/1, v: v()) |> String.trim() == ""

      done = sub(%{ref: %{sub(%{}).ref | status: :done}})
      html = doc(render_component(&Document.subtasks/1, v: v(%{subtasks: [done]})))
      assert text(one(html, "#subtasks h2")) == "Sub-tasks"
      assert Floki.find(html, "#subtasks .pl") == []
    end
  end

  describe "swarm/1" do
    test "Advanced only, closed by default, swarm tasks only" do
      issue = %{monitor_state: %{}, origin_type: nil}

      html = doc(render_component(&Document.swarm/1, v: v(%{swarm?: true}), issue: issue))
      details = one(html, "details#swarm.adv-x.ui-advanced-only")
      refute has_attr?(details, "open")
      assert text(one(details, "summary")) == "Swarm"

      assert render_component(&Document.swarm/1, v: v(), issue: issue) |> String.trim() == ""
    end
  end

  describe "thread/1" do
    defp thread(v), do: doc(render_component(&Document.thread/1, v: v))

    test "messages with faces, the Latest update tag and system lines" do
      visible = [
        msg(%{}),
        msg(%{
          id: "c2",
          by: "CEO",
          initials: "CE",
          face: :agent,
          tag: "Latest update",
          html: Phoenix.HTML.raw("<p>Top 10 is <strong>ready</strong>.</p>")
        }),
        msg(%{id: "i1", type: :sys, face: :none, html: "CEO asked: Which market? · Answered"}),
        msg(%{id: "c4", by: "Cympho", initials: nil, face: :none})
      ]

      html = thread(v(%{thread: %{earlier: [], visible: visible}}))
      section = one(html, "section#thread.thr")
      assert text(one(section, "h2.thr-h")) == "Task thread LLM-7"
      assert text(one(section, "h2.thr-h .idb.mono")) == "LLM-7"
      assert Floki.find(section, "#thread-earlier") == []

      person = one(section, "li.tm#m-c1")
      assert attr_of(one(person, ".av2"), "data-i") == "ZK"
      assert text(one(person, "p.mh b")) == "Zaali"
      assert text(one(person, "p.mh .mono")) == "Tue 17:54"
      assert text(one(person, "div.mb")) == "how it goes?"

      agent = one(section, "li.tm#m-c2")
      assert attr_of(one(agent, ".tav"), "data-i") == "CE"
      assert text(one(agent, ".mh .tg")) == "Latest update"
      assert one(agent, "div.mb strong")

      sys = one(section, "li.tm.sys#m-i1")
      assert text(sys) == "CEO asked: Which market? · Answered · Tue 17:54"
      assert text(one(sys, ".mono")) == "· Tue 17:54"

      cympho = one(section, "li.tm#m-c4")
      assert Floki.find(cympho, ".tav, .av2") == []
    end

    test "older messages fold behind N earlier messages" do
      earlier = [msg(%{id: "e1"}), msg(%{id: "e2"})]
      html = thread(v(%{thread: %{earlier: earlier, visible: [msg(%{})]}}))

      fold = one(html, "#thread details.earlier#thread-earlier")
      refute has_attr?(fold, "open")
      assert attr_of(fold, "phx-mounted") =~ "ignore_attrs"
      assert text(one(fold, "summary")) == "2 earlier messages"
      assert length(Floki.find(fold, "ol.tl li.tm")) == 2
      assert one(html, "#thread > ol.tl #m-c1")

      html = thread(v(%{thread: %{earlier: [msg(%{id: "e1"})], visible: []}}))
      assert text(one(html, "#thread-earlier summary")) == "1 earlier message"
    end

    test "the scoped composer posts to the task; the alias anchor sits before it (R-A12, R-A67)" do
      rendered = render_component(&Document.thread/1, v: v())
      html = doc(rendered)

      {anchor, _} = :binary.match(rendered, ~s(id="issue-comments"))
      {form_at, _} = :binary.match(rendered, ~s(id="task-composer"))
      assert anchor < form_at

      form = one(html, "#thread form.cmp#task-composer")
      assert attr_of(form, "phx-submit") == "add_comment"
      assert attr_of(form, "phx-hook") == "ScopedComposer"
      assert attr_of(form, "data-scope") == "task:#{@issue_id}"
      assert attr_of(form, "data-draft-key") == "cy-draft:c1:u1:task:#{@issue_id}"
      assert attr_of(form, "data-mentions") =~ "ceo"
      assert text(one(form, "span.sc.mono")) == "LLM-7"

      area = one(form, "textarea#task-composer-i")
      assert attr_of(area, "name") == "comment[body]"
      assert attr_of(area, "placeholder") == "Add a task update"

      assert attr_of(area, "aria-label") ==
               "Add a task update on LLM-7 (everyone on the task sees it)"

      assert Floki.text(area) == ""

      assert text(one(form, "button.snd[type=submit]")) == "Post"
      assert text(one(form, "p.cmp-h span")) == "Shared on LLM-7 · waiting while runs are off"
      assert Floki.find(html, "#thread .ro-line") == []
    end

    test "Advanced Templates: a pill in the hint and a menu of the comment templates" do
      html = thread(v())

      pill = one(html, "#task-composer p.cmp-h button.pl#tpl-b")
      assert "ui-advanced-only" in classes(pill)
      assert attr_of(pill, "aria-controls") == "pop-tpl"
      assert [["remove_attr", %{"to" => "#pop-tpl"}] | _] = ops(pill, "phx-click")

      wrap = one(html, "#thread div.popw.ui-advanced-only")
      pop = one(wrap, "div.pop#pop-tpl")
      assert has_attr?(pop, "hidden")
      assert attr_of(pop, "role") == "menu"

      items = Floki.find(pop, "button.po[role=menuitem]")
      keys = CymphoWeb.IssueLive.Show.Helpers.comment_templates() |> Enum.map(& &1.key)
      assert length(items) == length(keys)

      for {item, key} <- Enum.zip(items, keys) do
        assert [
                 ["push", %{"event" => "use_comment_template", "value" => %{"template" => ^key}}]
                 | _
               ] =
                 ops(item, "phx-click")
      end
    end

    test "Delete is an Advanced inline confirm for admins only, never data-confirm" do
      visible = [msg(%{}), msg(%{id: "c2", deletable?: false})]

      rendered =
        render_component(&Document.thread/1,
          v: v(%{admin?: true, thread: %{earlier: [], visible: visible}})
        )

      html = doc(rendered)

      wrap = one(html, "#m-c1 p.mh span.ui-advanced-only")
      confirm = one(wrap, "span.icw#del-c1")
      assert text(one(confirm, "button#del-c1-t")) == "Delete"
      assert attr_of(one(confirm, ".ic"), "aria-label") == "Delete this message?"

      assert [["push", %{"event" => "delete_comment", "value" => %{"id" => "c1"}}] | _] =
               ops(one(confirm, "button.ic-y"), "phx-click")

      assert Floki.find(html, "#m-c2 .icw") == []
      refute rendered =~ "data-confirm"

      html = thread(v(%{thread: %{earlier: [], visible: visible}}))
      assert Floki.find(html, ".icw") == []
    end

    test "a viewer gets no composer, only View only (R-A13)" do
      html =
        thread(v(%{writable?: false, admin?: false, thread: %{earlier: [], visible: [msg(%{})]}}))

      assert Floki.find(html, "form.cmp") == []
      assert Floki.find(html, "#task-composer") == []
      assert Floki.find(html, "#pop-tpl") == []
      assert text(one(html, "#thread p.ro-line")) == "View only"
      assert one(html, "#thread #issue-comments")
      assert one(html, "#m-c1 div.mb")
    end
  end

  describe "prow/1" do
    test "the narrow details row opens the inspector sheet and focuses its close button (R-A68)" do
      html = doc(render_component(&Document.prow/1, v: v()))

      row = one(html, "button.prow.nar#prow")
      assert attr_of(row, "type") == "button"
      assert attr_of(row, "aria-controls") == "insp"
      assert attr_of(row, "aria-expanded") == "false"
      assert text(row) == "In progress · CEO · Medium"

      assert [
               ["add_class", %{"names" => ["is-sheet"], "to" => "#insp"}],
               ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#prow"}],
               ["focus", %{"to" => "#insp .sh-h .ib"}]
             ] = ops(row, "phx-click")
    end
  end

  test "the document carries no primary: the one .pw belongs to the decision card" do
    v =
      v(%{
        brief: brief(%{editor: :brief}),
        results: %{
          v().results
          | form: :attach,
            actions: [%{type: :event, action: "work_product"}]
        },
        subtasks: [sub(%{pinned?: true, copy_command: "x"})],
        thread: %{earlier: [], visible: [msg(%{})]},
        editing_title?: true,
        start: %{
          show?: true,
          options: [%{id: "a1", name: "CEO", sub: "Idle"}],
          default: "a1",
          disabled_reason: nil,
          open?: true,
          pill?: true
        }
      })

    html =
      [
        head(v),
        render_component(&Document.brief/1, v: v),
        render_component(&Document.results/1, v: v),
        render_component(&Document.subtasks/1, v: v),
        render_component(&Document.thread/1, v: v),
        render_component(&Document.prow/1, v: v)
      ]
      |> Enum.join()
      |> doc()

    assert Floki.find(html, ".pw") == []
    refute Floki.raw_html(html) =~ "data-confirm"
  end
end
