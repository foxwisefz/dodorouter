defmodule DodoRouter.DeployWorkflowTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup_all do
    # Ruby's standard library reads the same YAML the Actions runner consumes.
    {json, 0} =
      System.cmd("ruby", [
        "-ryaml",
        "-rjson",
        "-e",
        ~S/puts YAML.load_file(ARGV.fetch(0)).fetch("jobs").fetch("deploy").fetch("steps").to_json/,
        Path.expand("../.github/workflows/deploy.yml", __DIR__)
      ])

    {:ok, steps: Map.new(JSON.decode!(json), &{&1["name"], &1})}
  end

  describe "release version selection" do
    setup %{tmp_dir: tmp} do
      stub(tmp, "sleep", "exit 0")

      stub(tmp, "gh", """
      case "$1 $2" in
        "run list")
          head -n 1 "$STATE"
          tail -n +2 "$STATE" > "$STATE.next"
          mv "$STATE.next" "$STATE"
          ;;
        "release view")
          if [[ -s "$STATE" ]]; then echo v0.1.152; else echo v0.1.153; fi
          ;;
        "api "*) echo "$COVERAGE" ;;
        *) exit 2 ;;
      esac
      """)

      :ok
    end

    test "a blank deploy waits through registration and publication before selecting latest",
         ctx do
      states = ["missing", "queued", "in_progress", "success"]
      assert {_, 0, "version=0.1.153\n"} = resolve(ctx, states)
    end

    test "a missing build record is fine when Latest already includes the commit", ctx do
      assert {_, 0, "version=0.1.153\n"} = resolve(ctx, ["missing"], coverage: "identical")
    end

    test "a failed build stops the deploy", ctx do
      assert {log, 1, ""} = resolve(ctx, ["failure"])
      assert log =~ "failure"
    end

    test "an unpublished build times out without selecting an older release", ctx do
      assert {log, 1, ""} = resolve(ctx, List.duplicate("in_progress", 30))
      assert log =~ "Timed out"
    end

    test "a pinned target bypasses an unfinished build", ctx do
      assert {_, 0, "version=0.1.151\n"} = resolve(ctx, ["in_progress"], tag: "v0.1.151")
    end
  end

  test "a repeat deploy skips installation and verifies health", context do
    assert {message, 0, ""} = plan(context, "0.1.152", "0.1.152")
    assert message =~ "already running"

    for name <- ["Download releases", "Check pending migrations", "Deploy to server"] do
      assert context.steps[name]["if"] == "steps.deploy_path.outputs.deploy_versions != ''"
    end

    refute Map.has_key?(Map.fetch!(context.steps, "Health check"), "if")
  end

  test "catalog RPC detects stale embedded literals and rejects a mismatched release version",
       ctx do
    script = ctx.steps["Verify live MCP catalog"]["run"]
    [_, rpc] = Regex.run(~r/rpc '(.*?)'/s, script)
    # Exercise actual release instructions against a disposable node with
    # identical source structure and two different embedded guide literals.
    rpc = String.replace(rpc, "~/dodorouter/current/dodo_router", ctx.tmp_dir)

    code = ~S"""
    :ok = :application.load({:application,:dodo_router,[vsn: ~c"0.1.182"]})
    Code.compiler_options(ignore_module_conflict: true)
    module=DodoRouter.MCP.Tools
    [{^module,beam}]=Code.compile_string("defmodule DodoRouter.MCP.Tools do def guide, do: :new end")
    path="lib/dodo_router-0.1.182/ebin/Elixir.DodoRouter.MCP.Tools.beam"
    File.mkdir_p!(Path.dirname(path))
    File.write!(path,beam)
    Code.compile_string("defmodule DodoRouter.MCP.Tools do def guide, do: :old end")
    check=fn version ->
      try do
        System.fetch_env!("RPC")
        |> String.replace("${VERSION}",version)
        |> Code.eval_string()
        :ok
      rescue
        MatchError -> :refused
      end
    end
    :refused=check.("0.1.183")
    :refused=check.("0.1.182")
    :old=module.guide()
    true=:code.soft_purge(module)
    {:module,^module}=:code.load_binary(module,String.to_charlist(path),beam)
    :new=module.guide()
    :ok=check.("0.1.182")
    """

    assert {_, 0} =
             System.cmd("elixir", ["-e", code],
               cd: ctx.tmp_dir,
               env: [{"RPC", rpc}, {"ERL_FLAGS", "+S 2:2"}],
               stderr_to_stdout: true
             )
  end

  test "a healthy endpoint cannot mask stale MCP code", ctx do
    check = Map.fetch!(ctx.steps, "Verify live MCP catalog")
    refute Map.has_key?(check, "if")
    script = check["run"] |> String.replace(~r/\$\{\{ [^}]+ \}\}/, "test")

    stub(ctx.tmp_dir, "ssh", ~S"""
    echo "$RPC_OUTPUT"
    exit "$RPC_STATUS"
    """)

    run = fn output, status ->
      System.cmd("bash", ["-e", "-c", script],
        env: [
          {"PATH", ctx.tmp_dir <> ":" <> System.fetch_env!("PATH")},
          {"RPC_OUTPUT", output},
          {"RPC_STATUS", to_string(status)}
        ],
        stderr_to_stdout: true
      )
    end

    assert {_, 0} = run.("mcp_catalog_verified", 0)
    assert {_, 1} = run.("stale", 0)
    assert {_, 1} = run.("mcp_catalog_verified", 1)
  end

  test "an older release is rejected", context do
    assert {_, 1, ""} = plan(context, "0.1.152", "0.1.151")
  end

  test "a newer release still schedules a hot upgrade", context do
    assert {_, 0, "deploy_versions=0.1.153\nfull_install=false\n"} =
             plan(context, "0.1.152", "0.1.153")
  end

  test "forcing a full install can reinstall the running version", context do
    assert {_, 0, "deploy_versions=0.1.152\nfull_install=true\n"} =
             plan(context, "0.1.152", "0.1.152", true)
  end

  test "a marked intermediate release stops a hot deploy before installation", ctx do
    path = "dodo_router/releases/0.1.153"
    File.mkdir_p!(Path.join(ctx.tmp_dir, path))
    File.touch!(Path.join([ctx.tmp_dir, path, "full-install-required"]))

    for version <- ["0.1.153", "0.1.154"] do
      {_, 0} =
        System.cmd("tar", ["czf", "dodo_router-#{version}.tar.gz", "dodo_router"],
          cd: ctx.tmp_dir
        )
    end

    script =
      ctx.steps["Download releases"]["run"]
      |> String.replace("/tmp/release", ctx.tmp_dir)
      |> String.replace("${{ steps.deploy_path.outputs.deploy_versions }}", "0.1.153,0.1.154")
      |> String.replace("${{ github.repository }}", "local/example")

    run = fn force, automatic ->
      body =
        script
        |> String.replace("${{ inputs.full_install }}", to_string(force))
        |> String.replace("${{ steps.deploy_path.outputs.full_install }}", to_string(automatic))

      System.cmd("bash", ["-e", "-c", "gh() { return 0; }\n" <> body], stderr_to_stdout: true)
    end

    assert {log, 1} = run.(false, false)
    assert log =~ "Force full install"
    assert {_, 1} = run.(false, true)
    assert {_, 0} = run.(true, true)
  end

  test "pending OAuth migrations require an explicit stopped install", ctx do
    output = Path.join(ctx.tmp_dir, "preflight")
    dir = Path.join(ctx.tmp_dir, "dodo_router/lib/dodo_router-0.1.154/priv/repo/migrations")
    File.mkdir_p!(dir)
    File.touch!(Path.join(dir, "20261211212925_upgrade_attesto_phoenix_to_4_19.exs"))

    {_, 0} =
      System.cmd("tar", ["czf", "dodo_router-0.1.154.tar.gz", "dodo_router"], cd: ctx.tmp_dir)

    script =
      ctx.steps["Check pending migrations"]["run"]
      |> String.replace("/tmp/release", ctx.tmp_dir)
      |> String.replace("${{ steps.version.outputs.version }}", "0.1.154")

    run = fn state, force ->
      File.write!(output, "")

      command =
        script
        |> String.replace("${{ inputs.full_install }}", to_string(force))
        |> String.replace(~r/\$\{\{ [^}]+ \}\}/, "test")

      {_, status} =
        System.cmd("bash", ["-e", "-c", "ssh() { echo \"$STATE\"; }\n" <> command],
          env: [{"STATE", state}, {"GITHUB_OUTPUT", output}],
          stderr_to_stdout: true
        )

      {status, File.read!(output)}
    end

    assert {1, _} = run.("oauth_pending", false)
    assert {0, "stop_first=true\n"} = run.("oauth_pending", true)
    assert {0, "stop_first=false\n"} = run.("oauth_ready", false)
    assert {1, _} = run.("unknown", false)
  end

  defp stub(dir, name, script) do
    path = Path.join(dir, name)
    File.write!(path, "#!/usr/bin/env bash\nset -eu\n" <> script)
    File.chmod!(path, 0o755)
  end

  defp resolve(context, states, opts \\ []) do
    output = Path.join(context.tmp_dir, "output")
    state = Path.join(context.tmp_dir, "build")
    File.write!(state, Enum.map(states, &(&1 <> "\n")))
    File.touch!(output)

    {log, status} =
      System.cmd("bash", ["-e", "-c", context.steps["Resolve release version"]["run"]],
        env: [
          {"PATH", context.tmp_dir <> ":" <> System.fetch_env!("PATH")},
          {"STATE", state},
          {"COVERAGE", Keyword.get(opts, :coverage, "behind")},
          {"RELEASE_TAG", Keyword.get(opts, :tag, "")},
          {"GITHUB_OUTPUT", output},
          {"GITHUB_REPOSITORY", "local/example"},
          {"GITHUB_REF", "refs/heads/main"},
          {"GITHUB_SHA", "abc123"}
        ],
        stderr_to_stdout: true
      )

    {log, status, File.read!(output)}
  end

  defp plan(context, current, target, force \\ false) do
    output = Path.join(context.tmp_dir, "outputs")
    File.touch!(output)

    script =
      context.steps["Determine deploy path"]["run"]
      |> String.replace("${{ steps.version.outputs.version }}", target)
      |> String.replace("${{ inputs.full_install }}", to_string(force))
      |> String.replace(~r/\$\{\{ [^}]+ \}\}/, "test")

    stubs = """
    ssh() { echo "$TEST_VERSION"; }
    gh() { return 0; }
    """

    {log, status} =
      System.cmd("bash", ["-e", "-c", stubs <> script],
        env: [
          {"TEST_VERSION", current},
          {"GITHUB_OUTPUT", output},
          {"GITHUB_STEP_SUMMARY", Path.join(context.tmp_dir, "summary")}
        ],
        stderr_to_stdout: true
      )

    {log, status, File.read!(output)}
  end
end
