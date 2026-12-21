defmodule DodoRouter.MCPUpgradeTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @catalog DodoRouter.MCP.Tools

  for {scenario, files} <- [
        {"guide-only release", []},
        {"external definitions", ["lib/dodo_router/pipelines/tools.ex"]},
        {"direct and external changes",
         ["lib/dodo_router/mcp/tools.ex", "lib/dodo_router/traces/tools.ex"]}
      ] do
    test "refreshes the catalog exactly once in both directions for #{scenario}", %{tmp_dir: tmp} do
      # The generator asks for lib/ changes only. Guide-only edits produce
      # an empty diff. No repository or tags are required for this test.
      fake = Path.join(tmp, "git")

      File.write!(fake, """
      #!/bin/sh
      case "$*" in
        "tag -l v0.1.181") echo v0.1.181 ;;
        *--diff-filter=A*) ;;
        "show v0.1.181:"*) cat "${2#*:}" ;;
        "diff --name-only "*) echo "#{Enum.join(unquote(files), "\n")}" ;;
      esac
      """)

      File.chmod!(fake, 0o755)

      {out, 0} =
        System.cmd("elixir", ["scripts/generate_appup.exs", "0.1.181", "0.1.182"],
          env: [{"PATH", tmp <> ":" <> System.fetch_env!("PATH")}, {"ERL_FLAGS", "+S 2:2"}]
        )

      {{~c"0.1.182", [{_, up}], [{_, down}]}, _} = Code.eval_string(out)

      for instructions <- [up, down] do
        assert Enum.count(instructions, &(&1 == {:load_module, @catalog})) == 1
      end
    end
  end
end
