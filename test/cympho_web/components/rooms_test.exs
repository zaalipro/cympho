defmodule CymphoWeb.Components.RoomsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import CymphoWeb.Components.Rooms

  alias Phoenix.LiveView.JS

  defp doc(html) when is_binary(html), do: Floki.parse_fragment!(html)
  defp doc(rendered), do: rendered |> rendered_to_string() |> Floki.parse_fragment!()
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  defp classes(node), do: node |> attr_of("class") |> String.split() |> Enum.sort()
  defp has_attr?(node, name), do: Floki.attribute(node, name) != []

  # A %JS{} attribute renders as its JSON op list: [["kind", %{args}], …].
  defp ops(node, attr), do: node |> attr_of(attr) |> Jason.decode!()
  defp op_kinds(node, attr), do: node |> ops(attr) |> Enum.map(&hd/1)
  defp json_round_trip(term), do: term |> Jason.encode!() |> Jason.decode!()

  describe "stage/1" do
    test "stage/1 maps all seven statuses" do
      assert stage(:backlog) == %{kind: :idle, word: "Later"}
      assert stage(:todo) == %{kind: :idle, word: "To do"}
      assert stage(:in_progress) == %{kind: :progress, word: "In progress"}
      assert stage(:in_review) == %{kind: :waiting, word: "In review"}
      assert stage(:blocked) == %{kind: :stopped, word: "Blocked"}
      assert stage(:done) == %{kind: :done, word: "Done"}
      assert stage(:cancelled) == %{kind: :idle, word: "Cancelled"}
    end

    test "stage_glyph draws the stage's still glyph and never spins" do
      for {status, symbol} <- [
            in_progress: "#g-half",
            in_review: "#g-wait",
            blocked: "#g-stop",
            done: "#g-done",
            todo: "#g-idle"
          ] do
        html = doc(render_component(&stage_glyph/1, status: status))
        assert [svg] = Floki.find(html, "svg.g")
        assert attr_of(hd(Floki.find(svg, "use")), "href") == symbol
        refute attr_of(svg, "class") =~ "spin"
      end

      html = doc(render_component(&stage_glyph/1, status: :in_progress, class: "x"))
      assert classes(hd(Floki.find(html, "svg"))) == ["c-work", "g", "x"]
    end
  end

  describe "words, paths and keys" do
    test "initials/1 and mention_handle/1" do
      assert initials("Zaali Kavelashvili") == "ZK"
      assert initials("Engineer 1") == "E1"
      assert initials("CEO") == "CE"
      assert initials("  ada  ") == "AD"
      assert initials(nil) == "?"
      assert initials("") == "?"

      assert mention_handle("Engineer 1") == "engineer-1"
      assert mention_handle("CEO") == "ceo"
      assert mention_handle("  Ada  Lovelace!! ") == "ada-lovelace"
      assert mention_handle("Q&A bot_2") == "q-a-bot-2"
    end

    test "room_path/2 and draft_key/3" do
      assert room_path("a1") == "/agents/a1"
      assert room_path("a1", nil) == "/agents/a1"
      assert room_path("a1", "i9") == "/agents/a1?task=i9"
      assert draft_key("c1", "u1", "task:i9") == "cy-draft:c1:u1:task:i9"
    end

    test "segs renders text, mono and links with no space added between them" do
      html =
        render_component(&segs/1,
          segs: [{:text, "Waiting on "}, {:mono, "LLM-7"}, {:text, " · "}, {:link, "Fix", "/x"}]
        )

      assert String.trim(html) ==
               ~s(Waiting on <span class="mono">LLM-7</span> · <a href="/x" data-phx-link="redirect" data-phx-link-state="push" class="ul">Fix</a>)
    end
  end

  describe "tav" do
    test "tav renders ring and live only when asked" do
      plain = doc(render_component(&tav/1, name: "CEO"))
      assert [tile] = Floki.find(plain, "span.tav")
      assert classes(tile) == ["tav"]
      assert attr_of(tile, "data-i") == "CE"
      assert attr_of(tile, "aria-hidden") == "true"
      refute has_attr?(tile, "data-live")
      assert Floki.find(tile, ".tav-ring") == []

      ringed = doc(render_component(&tav/1, name: "CEO", size: :xl, ring: true, live: true))
      assert [tile] = Floki.find(ringed, "span.tav")
      assert classes(tile) == ["tav", "xl"]
      assert has_attr?(tile, "data-live")
      assert [_] = Floki.find(tile, "i.tav-ring")
      # MK's .ring is renamed: Tailwind generates a .ring utility
      assert Floki.find(ringed, ".ring") == []

      still = doc(render_component(&tav/1, name: "CEO", ring: true))
      assert Floki.find(still, "i.tav-ring") != []
      refute has_attr?(hd(Floki.find(still, "span.tav")), "data-live")
    end

    test "tav sizes, the dashed nobody tile and the pause tile" do
      assert classes(
               hd(Floki.find(doc(render_component(&tav/1, name: "Ada", size: :sm)), ".tav"))
             ) ==
               ["sm", "tav"]

      none = hd(Floki.find(doc(render_component(&tav/1, none: true)), ".tav"))
      assert classes(none) == ["none", "tav"]
      refute has_attr?(none, "data-i")

      pause = hd(Floki.find(doc(render_component(&tav/1, name: "CEO", pause: true)), ".tav"))
      refute has_attr?(pause, "data-i")
      assert attr_of(hd(Floki.find(pause, "use")), "href") == "#i-pause"
    end

    test "exec_plate holds the ringed tile, the one line and the tail" do
      assigns = %{}

      html =
        doc(~H"""
        <.exec_plate name="CEO">
          <:line><b>CEO hasn't started</b><span class="p2">agent runs are off</span></:line>
          <:tail><button class="why-b" type="button">Why?</button></:tail>
        </.exec_plate>
        """)

      assert [plate] = Floki.find(html, "div.plate#plate")
      assert [tile, pt, why] = Enum.filter(Floki.children(plate), &is_tuple/1)
      assert attr_of(tile, "data-i") == "CE"
      assert Floki.find(tile, "i.tav-ring") != []
      assert classes(pt) == ["pt"]
      assert Floki.text(Floki.find(pt, "b")) == "CEO hasn't started"
      assert classes(why) == ["why-b"]

      live = doc(~H|<.exec_plate id="p2" name="CEO" live>
  <:line>CEO is working</:line>
</.exec_plate>|)
      assert has_attr?(hd(Floki.find(live, "#p2 .tav")), "data-live")

      nobody = doc(~H|<.exec_plate tile={:none}>
  <:line>Nobody owns this task</:line>
</.exec_plate>|)
      assert [tile] = Floki.find(nobody, ".plate .tav.none")
      assert Floki.find(tile, ".tav-ring") == []

      paused = doc(~H|<.exec_plate name="CEO" tile={:pause}>
  <:line>Paused</:line>
</.exec_plate>|)
      assert attr_of(hd(Floki.find(paused, ".plate .tav use")), "href") == "#i-pause"
    end
  end

  describe "task_ref" do
    defp ref(extra),
      do:
        Map.merge(
          %{
            id: "i7",
            identifier: "LLM-7",
            title: "Find the best cars",
            status: :in_progress,
            href: "/issues/i7"
          },
          extra
        )

    test "task_ref shows id, stage, title and for-you" do
      html = doc(render_component(&task_ref/1, ref: ref(%{for_you: 2, next: "2 for you"})))

      assert [a] = Floki.find(html, "a.tkt")
      assert attr_of(a, "href") == "/issues/i7"
      assert attr_of(a, "data-t") == "LLM-7"
      assert Floki.text(Floki.find(a, ".tk-s .tk-id.mono")) == "LLM-7"
      assert [st] = Floki.find(a, ".tk-s .tk-st")
      assert String.trim(Floki.text(st)) == "In progress"
      assert attr_of(hd(Floki.find(st, "use")), "href") == "#g-half"
      assert Floki.text(Floki.find(a, ".tk-b .tk-t")) == "Find the best cars"
      assert [n] = Floki.find(a, ".tk-n")
      assert Floki.text(Floki.find(n, ".fy")) == "2 for you"
      assert Floki.find(a, ".tk-x") == []
    end

    test "task_ref draws the priority bars, a next word, or nothing" do
      prio =
        doc(
          render_component(&task_ref/1,
            ref: ref(%{status: :todo, next: :priority, priority: :critical, for_you: 0})
          )
        )

      assert [n] = Floki.find(prio, ".tk-n")
      assert length(Floki.find(n, ".pri[aria-hidden='true'] i.on")) == 4
      assert String.trim(Floki.text(n)) == "Critical"

      high = doc(render_component(&task_ref/1, ref: ref(%{next: :priority, priority: :medium})))
      assert length(Floki.find(high, ".pri i")) == 4
      assert length(Floki.find(high, ".pri i.on")) == 2

      word =
        doc(
          render_component(&task_ref/1,
            ref: ref(%{next: "CEO hasn't started", extra: "0 runs · 4 to close"})
          )
        )

      assert Floki.text(Floki.find(word, ".tk-n")) == "CEO hasn't started"
      assert [x] = Floki.find(word, ".tk-x")
      assert classes(x) == ["mono", "tk-x", "ui-advanced-only"]
      assert Floki.text(x) == "0 runs · 4 to close"

      bare = doc(render_component(&task_ref/1, ref: ref(%{}), class: "sub-r"))
      assert Floki.find(bare, ".tk-n") == []
      assert classes(hd(Floki.find(bare, "a"))) == ["sub-r", "tkt"]
    end
  end

  describe "why" do
    @simple %{segs: [{:text, "Agent runs are off here"}], mode: :simple}
    @advanced %{
      segs: [{:text, "CEO at its limit ("}, {:mono, "1"}, {:text, " slot)"}],
      mode: :advanced
    }
    @both %{segs: [{:text, "Needs: a key"}], mode: :both, class: "pk"}

    test "why_button toggles its well and its own aria-expanded" do
      html = doc(render_component(&why_button/1, controls: "why-t", lines: [@simple, @advanced]))

      assert [b] = Floki.find(html, "button.why-b")
      assert attr_of(b, "type") == "button"
      assert attr_of(b, "aria-controls") == "why-t"
      assert attr_of(b, "aria-expanded") == "false"
      assert classes(b) == ["why-b"]
      assert String.trim(Floki.text(b)) == "Why?"
      assert attr_of(hd(Floki.find(b, "use")), "href") == "#i-chev-down"

      assert [["toggle_attr", hidden], ["toggle_attr", expanded]] = ops(b, "phx-click")
      assert hidden == %{"attr" => ["hidden", "hidden"], "to" => "#why-t"}
      assert expanded == %{"attr" => ["aria-expanded", "true", "false"]}
    end

    test "why_button hides in Simple when only Advanced lines exist" do
      adv = doc(render_component(&why_button/1, controls: "w", lines: [@advanced]))
      assert classes(hd(Floki.find(adv, "button"))) == ["ui-advanced-only", "why-b"]

      simple = doc(render_component(&why_button/1, controls: "w", lines: [@simple]))
      assert classes(hd(Floki.find(simple, "button"))) == ["ui-simple-only", "why-b"]

      both = doc(render_component(&why_button/1, controls: "w", lines: [@both, @advanced]))
      assert classes(hd(Floki.find(both, "button"))) == ["why-b"]

      assert doc(render_component(&why_button/1, controls: "w", lines: [])) == []
    end

    test "why_button on a delivery ticket is the quiet .dt-b pill" do
      html =
        doc(
          render_component(&why_button/1, controls: "why-c", lines: [@simple], variant: :ticket)
        )

      assert classes(hd(Floki.find(html, "button"))) == ["dt-b", "ui-simple-only"]
    end

    test "why_well renders one hidden list, each line classed by its mode" do
      html = doc(render_component(&why_well/1, id: "why-t", lines: [@simple, @advanced, @both]))

      assert [well] = Floki.find(html, "div.why#why-t")
      assert has_attr?(well, "hidden")
      assert [ul] = Floki.find(well, "ul")
      assert [s, a, b] = Floki.find(ul, "li")
      assert classes(s) == ["ui-simple-only"]
      assert classes(a) == ["ui-advanced-only"]
      assert classes(b) == ["pk"]
      assert Floki.text(s) =~ "Agent runs are off here"
      assert Floki.text(Floki.find(a, ".mono")) == "1"
      assert String.trim(Floki.text(a)) == "CEO at its limit (1 slot)"

      assert doc(render_component(&why_well/1, id: "why-t", lines: [])) == []
    end
  end

  describe "inline_confirm" do
    test "inline_confirm keeps the server event on Yes only, never data-confirm" do
      assigns = %{}

      raw =
        rendered_to_string(~H"""
        <.inline_confirm
          id="wd-1"
          label="Withdraw"
          question="Withdraw?"
          confirm={JS.push("chat_withdraw", value: %{id: "1"})}
        />
        """)

      refute raw =~ "data-confirm"
      refute raw =~ "window.confirm"
      html = doc(raw)

      assert [wrap] = Floki.find(html, "span.icw#wd-1")
      assert [trigger] = Floki.find(wrap, "button#wd-1-t")
      assert classes(trigger) == ["pd"]
      assert attr_of(trigger, "type") == "button"
      assert String.trim(Floki.text(trigger)) == "Withdraw"
      assert op_kinds(trigger, "phx-click") == ["set_attr", "remove_attr", "focus"]

      assert [_, ["remove_attr", %{"to" => "#wd-1-c"}], ["focus", %{"to" => "#wd-1-n"}]] =
               ops(trigger, "phx-click")

      assert [group] = Floki.find(wrap, "span.ic#wd-1-c")
      assert has_attr?(group, "hidden")
      assert attr_of(group, "role") == "group"
      assert attr_of(group, "aria-label") == "Withdraw?"
      assert Floki.text(Floki.find(group, "b")) == "Withdraw?"

      assert [yes] = Floki.find(group, "button.ic-y")
      assert String.trim(Floki.text(yes)) == "Yes"
      assert [["push", push] | restore] = ops(yes, "phx-click")
      assert push["event"] == "chat_withdraw"
      assert push["value"] == %{"id" => "1"}
      assert Enum.map(restore, &hd/1) == ["set_attr", "remove_attr"]

      assert [no] = Floki.find(group, "button.ic-n#wd-1-n")
      assert String.trim(Floki.text(no)) == "No"
      refute "push" in op_kinds(no, "phx-click")
      assert List.last(ops(no, "phx-click")) == ["focus", %{"to" => "#wd-1-t"}]
    end

    test "inline_confirm takes a trigger class and a Yes word" do
      assigns = %{}

      html =
        doc(~H"""
        <.inline_confirm
          id="pause"
          label="Pause task"
          question="Pause this task?"
          confirm={JS.push("pause_issue")}
          trigger_class="po"
          yes="Pause"
        />
        """)

      assert classes(hd(Floki.find(html, "#pause-t"))) == ["po"]
      assert String.trim(Floki.text(Floki.find(html, ".ic-y"))) == "Pause"
    end

    test "inline_confirm draws an icon before the trigger's label only when asked" do
      assigns = %{}

      html =
        doc(~H"""
        <.inline_confirm
          id="pause"
          label="Pause task"
          question="Pause this task?"
          confirm={JS.push("pause_issue")}
          trigger_class="po"
          icon="i-pause"
        />
        """)

      assert [trigger] = Floki.find(html, "button#pause-t")
      assert [svg | _] = Enum.filter(Floki.children(trigger), &is_tuple/1)
      assert classes(svg) == ["ico", "s16"]
      assert attr_of(svg, "aria-hidden") == "true"
      assert attr_of(hd(Floki.find(svg, "use")), "href") == "#i-pause"
      assert String.trim(Floki.text(trigger)) == "Pause task"
      assert Floki.find(html, ".ic svg") == []

      plain =
        doc(~H"""
        <.inline_confirm id="wd" label="Withdraw" question="Withdraw?" confirm={JS.push("x")} />
        """)

      assert Floki.find(plain, "button#wd-t svg") == []
    end
  end

  describe "pop" do
    test "pop starts hidden with click-away and Escape" do
      assigns = %{}

      html =
        doc(~H"""
        <.pop id="pop-status" label="Status" role="listbox" align={:end}>
          <button class="po" type="button">Done</button>
        </.pop>
        """)

      assert [pop] = Floki.find(html, "div.pop#pop-status")
      assert has_attr?(pop, "hidden")
      assert attr_of(pop, "role") == "listbox"
      assert attr_of(pop, "aria-label") == "Status"
      assert attr_of(pop, "data-align") == "end"
      assert attr_of(pop, "phx-key") == "Escape"
      refute has_attr?(pop, "phx-mounted")

      close = ops(pop, "phx-click-away")

      assert ops(pop, "phx-window-keydown") == [
               ["focus", %{"to" => ~s([aria-controls="pop-status"][aria-expanded="true"])}]
               | close
             ]

      assert close == [
               ["set_attr", %{"attr" => ["hidden", "hidden"], "to" => "#pop-status"}],
               [
                 "set_attr",
                 %{"attr" => ["aria-expanded", "false"], "to" => ~s([aria-controls="pop-status"])}
               ]
             ]
    end

    test "a server-opened pop shows, focuses its first control and closes through on_close" do
      assigns = %{}

      html =
        doc(~H"""
        <.pop
          id="chat-pop"
          label="Message actions"
          role="menu"
          open
          on_close={JS.push("chat_menu", value: %{step: "close"})}
          class="mp"
        >
          <button class="po" type="button">New task</button>
        </.pop>
        """)

      assert [pop] = Floki.find(html, "div.pop#chat-pop")
      refute has_attr?(pop, "hidden")
      assert classes(pop) == ["mp", "pop"]
      assert attr_of(pop, "role") == "menu"
      assert attr_of(pop, "data-align") == "start"
      assert op_kinds(pop, "phx-mounted") == ["focus_first"]
      assert [["push", %{"event" => "chat_menu"}]] = ops(pop, "phx-click-away")
      assert ops(pop, "phx-window-keydown") == ops(pop, "phx-click-away")
    end

    test "data-open carries the trigger's open ops only when a trigger is given" do
      assigns = %{}

      plain =
        doc(~H"""
        <.pop id="pop-status" label="Status" role="listbox">
          <button class="po" type="button">Done</button>
        </.pop>
        """)

      refute has_attr?(hd(Floki.find(plain, "#pop-status")), "data-open")

      html =
        doc(~H"""
        <.pop id="pop-start" label="Start" trigger="pv-start">
          <button class="po" type="button">Start</button>
        </.pop>
        """)

      assert [pop] = Floki.find(html, "div.pop#pop-start")
      assert has_attr?(pop, "hidden")

      assert ops(pop, "data-open") == [
               ["remove_attr", %{"attr" => "hidden", "to" => "#pop-start"}],
               ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#pv-start"}],
               ["focus_first", %{"to" => "#pop-start"}]
             ]

      assert ops(pop, "data-open") ==
               "pop-start" |> open_pop("pv-start") |> Map.fetch!(:ops) |> json_round_trip()

      # Escape returns focus to the open trigger; a click away leaves focus be
      assert op_kinds(pop, "phx-window-keydown") == ["focus", "set_attr", "set_attr"]
      assert op_kinds(pop, "phx-click-away") == ["set_attr", "set_attr"]
      assert ops(pop, "phx-window-keydown") == json_round_trip(close_pop("pop-start").ops)
      assert ops(pop, "phx-click-away") == json_round_trip(hide_pop("pop-start").ops)
      refute has_attr?(pop, "phx-mounted")
    end

    test "open_pop/2 and close_pop/1 drive the pop and its trigger; both pipe" do
      assert %JS{ops: open} = open_pop("pop-owner", "pv-owner")

      assert open == [
               ["remove_attr", %{attr: "hidden", to: "#pop-owner"}],
               ["set_attr", %{attr: ["aria-expanded", "true"], to: "#pv-owner"}],
               ["focus_first", %{to: "#pop-owner"}]
             ]

      piped = JS.add_class("is-sheet", to: "#insp") |> open_pop("pop-owner", "pv-owner")
      assert [["add_class", _] | ^open] = piped.ops

      assert %JS{ops: [["push", _] | close]} = JS.push("set_status") |> close_pop("pop-status")
      assert close == close_pop("pop-status").ops

      # Close focuses only the trigger still expanded, so a hidden pop's
      # window Escape moves nothing; then it hides like hide_pop.
      assert [["focus", %{to: ~s([aria-controls="pop-status"][aria-expanded="true"])}] | hide] =
               close

      assert hide == [
               ["set_attr", %{attr: ["hidden", "hidden"], to: "#pop-status"}],
               [
                 "set_attr",
                 %{attr: ["aria-expanded", "false"], to: ~s([aria-controls="pop-status"])}
               ]
             ]

      assert hide == hide_pop("pop-status").ops
    end
  end

  describe "scoped_composer" do
    test "scoped_composer renders badge, verb, hint, scope, hook and mentions" do
      assigns = %{}

      html =
        doc(~H"""
        <.scoped_composer
          id="cmp-chat"
          scope="chat:a1"
          draft_key="cy-draft:c1:u1:chat:a1"
          event="chat_send"
          badge={%{kind: :agent, name: "CEO"}}
          placeholder="Message CEO"
          label="Message CEO (only you and CEO see this)"
          verb="Send"
          hint="Only you and CEO"
          lock
          shortcut
          mentions={[%{handle: "engineer-1", name: "Engineer 1", initials: "E1"}]}
        />
        """)

      assert [form] = Floki.find(html, "form.cmp#cmp-chat")
      assert has_attr?(form, "data-composer")
      assert attr_of(form, "data-scope") == "chat:a1"
      assert attr_of(form, "data-draft-key") == "cy-draft:c1:u1:chat:a1"
      assert attr_of(form, "phx-submit") == "chat_send"
      assert attr_of(form, "phx-hook") == "ScopedComposer"
      assert ops(form, "phx-mounted") == [["ignore_attrs", %{"attrs" => ["data-has-text"]}]]

      assert Jason.decode!(attr_of(form, "data-mentions")) == [
               %{"handle" => "engineer-1", "name" => "Engineer 1", "initials" => "E1"}
             ]

      assert [badge] = Floki.find(form, ".cmp-b span.sc.tav")
      assert attr_of(badge, "data-i") == "CE"
      assert attr_of(badge, "aria-hidden") == "true"

      assert [ta] = Floki.find(form, ".cmp-b textarea#cmp-chat-i")
      assert attr_of(ta, "name") == "body"
      assert attr_of(ta, "rows") == "1"
      assert attr_of(ta, "phx-update") == "ignore"
      assert attr_of(ta, "aria-label") == "Message CEO (only you and CEO see this)"
      assert attr_of(ta, "placeholder") == "Message CEO"
      assert has_attr?(ta, "data-room-shortcut")
      assert Floki.text(ta) == ""

      assert [snd] = Floki.find(form, ".cmp-b button.snd[type='submit']")
      assert Floki.text(snd) == "Send"

      assert [hint] = Floki.find(form, "p.cmp-h")
      assert attr_of(hd(Floki.find(hint, "svg use")), "href") == "#i-lock"
      assert Floki.text(Floki.find(hint, "span")) == "Only you and CEO"
      assert Floki.text(Floki.find(hint, "kbd")) == "⌘↵"
    end

    test "a task composer: mono badge, own field name and textarea id, extra slot, no lock" do
      assigns = %{}

      html =
        doc(~H"""
        <.scoped_composer
          id="task-composer"
          scope="task:i7"
          draft_key="cy-draft:c1:u1:task:i7"
          event="add_comment"
          name="comment[body]"
          textarea_id="task-composer-i"
          badge={%{kind: :task, text: "LLM-7"}}
          placeholder="Add a task update"
          label="Add a task update on LLM-7 (everyone on the task sees it)"
          verb="Post"
          hint="Shared on LLM-7 · asks CEO to read it"
        >
          <:extra><button id="tpl-b" type="button" class="pl">Templates</button></:extra>
        </.scoped_composer>
        """)

      assert [form] = Floki.find(html, "form.cmp#task-composer")
      refute has_attr?(form, "data-mentions")
      assert Floki.text(Floki.find(form, ".cmp-b span.sc.mono")) == "LLM-7"
      assert Floki.find(form, ".sc.tav") == []
      assert [ta] = Floki.find(form, "textarea#task-composer-i")
      assert attr_of(ta, "name") == "comment[body]"
      refute has_attr?(ta, "data-room-shortcut")
      assert Floki.find(form, ".cmp-h svg") == []
      assert Floki.find(form, ".cmp-h kbd + button#tpl-b") != []
      assert Floki.text(Floki.find(form, ".snd")) == "Post"
    end
  end

  describe "private_chat_pill" do
    test "private_chat_pill links to the room for this task with its data attrs" do
      html =
        doc(
          render_component(&private_chat_pill/1,
            agent: %{id: "a1", name: "CEO"},
            issue: %{id: "i7"}
          )
        )

      assert [a] = Floki.find(html, "a#ow-chat.msgb")
      assert attr_of(a, "href") == "/agents/a1?task=i7"
      assert attr_of(a, "data-phx-link") == "redirect"
      assert has_attr?(a, "data-room-shortcut")
      assert attr_of(a, "data-issue-id") == "i7"
      assert attr_of(a, "aria-keyshortcuts") == "m"
      assert attr_of(a, "title") == "Only you and CEO (m)"
      assert attr_of(a, "phx-hook") == "PrivateChatReturn"
      assert attr_of(hd(Floki.find(a, "svg use")), "href") == "#i-lock"
      assert String.trim(Floki.text(a)) == "Private chat"
    end
  end
end
