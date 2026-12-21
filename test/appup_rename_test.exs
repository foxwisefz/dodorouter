defmodule DodoRouter.AppupRenameTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "a renamed LiveView changes module identity while a moved file can keep it", %{
    tmp_dir: tmp
  } do
    generator = Path.expand("scripts/generate_appup.exs")
    File.mkdir_p!(Path.join(tmp, "lib"))

    File.write!(Path.join(tmp, "lib/new.ex"), """
    defmodule DodoRouterWeb.RoutePerformanceLive do
      use DodoRouterWeb, :live_view
    end
    defmodule UnchangedName do
    end
    """)

    fake = Path.join(tmp, "git")

    File.write!(fake, """
    #!/bin/sh
    case "$*" in
      "tag -l v0.1.186") echo v0.1.186 ;;
      *--diff-filter=A*--no-renames*) echo lib/new.ex ;;
      *--diff-filter=A*) ;;
      "diff --name-only "*--no-renames*) printf 'lib/old.ex\\nlib/new.ex\\n' ;;
      "diff --name-only "*) echo lib/new.ex ;;
      "show v0.1.186:lib/old.ex") printf 'defmodule DodoRouterWeb.DashboardLive do\\nend\\ndefmodule UnchangedName do\\nend\\n' ;;
    esac
    """)

    File.chmod!(fake, 0o755)

    {out, 0} =
      System.cmd("elixir", [generator, "0.1.186", "0.1.187"],
        cd: tmp,
        env: [{"PATH", tmp <> ":" <> System.fetch_env!("PATH")}, {"ERL_FLAGS", "+S 2:2"}]
      )

    {{_, [{_, up}], [{_, down}]}, _} = Code.eval_string(out)
    assert {:add_module, DodoRouterWeb.RoutePerformanceLive} in up
    assert {:delete_module, DodoRouterWeb.RoutePerformanceLive} in down
    assert {:delete_module, DodoRouterWeb.DashboardLive} in up
    assert {:add_module, DodoRouterWeb.DashboardLive} in down

    for instructions <- [up, down] do
      assert [instruction] = Enum.filter(instructions, &(elem(&1, 1) == UnchangedName))
      assert elem(instruction, 0) in [:load_module, :update]
    end
  end
end
