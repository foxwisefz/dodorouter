defmodule DodoRouter.ReleaseTransitionTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {json, 0} =
      System.cmd("ruby", [
        "-ryaml",
        "-rjson",
        "-e",
        ~S/puts YAML.load_file(ARGV.fetch(0)).fetch("jobs").fetch("build").fetch("steps").to_json/,
        Path.expand("../.github/workflows/build-release.yml", __DIR__)
      ])

    step = Enum.find(JSON.decode!(json), &(&1["name"] == "Generate .relup"))

    script =
      step["run"]
      |> String.replace("${{ steps.previous.outputs.prev_version }}", "0.1.75")
      |> String.replace("${{ steps.version.outputs.version }}", "0.1.76")
      |> String.replace("/tmp/prev-release/extracted", tmp)

    target = "_build/prod/rel/dodo_router/releases/0.1.76"
    File.mkdir_p!(Path.join(tmp, target))
    File.mkdir_p!(Path.join(tmp, "dodo_router/releases/0.1.75"))
    {:ok, script: script, target: target}
  end

  test "the dependency transition produces a restart marker instead of a broken relup", ctx do
    for {name, old, new} <- [
          {"decimal", "2.4.1", "3.2.1"},
          {"hackney", "1.25.0", "4.12.5"},
          {"attesto_phoenix", "2.12.0", "5.4.0"}
        ] do
      assert {_, 0} = build(ctx, name, old, new)
      assert File.exists?(Path.join([ctx.tmp_dir, ctx.target, "full-install-required"]))
      refute File.exists?(Path.join(ctx.tmp_dir, "relup"))
      File.rm!(Path.join([ctx.tmp_dir, ctx.target, "full-install-required"]))
    end
  end

  test "subsequent releases still require a real relup", ctx do
    assert {_, 0} = build(ctx, "decimal", "3.2.1", "3.2.1")
    assert File.exists?(Path.join([ctx.tmp_dir, ctx.target, "relup"]))
    refute File.exists?(Path.join([ctx.tmp_dir, ctx.target, "full-install-required"]))
  end

  defp build(ctx, name, old, new) do
    for {path, version} <- [{"dodo_router/releases/0.1.75", old}, {ctx.target, new}] do
      File.write!(
        Path.join([ctx.tmp_dir, path, "dodo_router.rel"]),
        ~s({#{name},"#{version}",permanent})
      )
    end

    System.cmd("bash", ["-e", "-c", "mix() { touch relup; }\n" <> ctx.script],
      cd: ctx.tmp_dir,
      stderr_to_stdout: true
    )
  end
end
