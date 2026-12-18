defmodule DodoRouter.Pipelines.SentenceTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Pipelines.Sentence

  test "keeps exact Unicode script prefixes including quotes and speaker labels" do
    assert Sentence.first("Fox: “Ready?” And more") == "Fox: “Ready?”"
    assert Sentence.first("Fox: Dr. Fox paid 2.50 today. End") == "Fox: Dr. Fox paid 2.50 today."
    assert Sentence.first("Fox: مرحبا؟ نعم") == "Fox: مرحبا؟"
    assert Sentence.first("星が光る。続く") == "星が光る。"
    assert Sentence.first("Fox: Hello\nNarrator: More") == "Fox: Hello\n"
    refute Sentence.first("Fox:\n")
    refute Sentence.first("Still writing")
  end
end
