defmodule KsefHub.Exports.ZipBuilderTest do
  use ExUnit.Case, async: true

  alias KsefHub.Exports.ZipBuilder

  @spec unzip(binary()) :: [{String.t(), binary()}]
  defp unzip(zip_binary) do
    {:ok, entries} = :zip.unzip(zip_binary, [:memory])
    Enum.map(entries, fn {name, content} -> {to_string(name), content} end)
  end

  test "keeps entries in order with their exact content" do
    pdf = :crypto.strong_rand_bytes(100_000)
    text = String.duplicate("header;row\r\n", 1_000)

    zip_binary =
      ZipBuilder.new()
      |> ZipBuilder.add("summary.csv", text)
      |> ZipBuilder.add("0001_invoice.pdf", pdf)
      |> ZipBuilder.add("empty.txt", "")
      |> ZipBuilder.finish()

    assert unzip(zip_binary) == [
             {"summary.csv", text},
             {"0001_invoice.pdf", pdf},
             {"empty.txt", ""}
           ]
  end

  test "produces a valid archive with no entries" do
    assert ZipBuilder.new() |> ZipBuilder.finish() |> unzip() == []
  end

  test "supports Polish characters in filenames" do
    zip_binary =
      ZipBuilder.new() |> ZipBuilder.add("0001_FV_żółć.pdf", "pdf") |> ZipBuilder.finish()

    assert unzip(zip_binary) == [{"0001_FV_żółć.pdf", "pdf"}]
  end

  test "strips path traversal from filenames" do
    zip_binary =
      ZipBuilder.new() |> ZipBuilder.add("/../../etc/passwd", "x") |> ZipBuilder.finish()

    assert unzip(zip_binary) == [{"etc/passwd", "x"}]
  end
end
