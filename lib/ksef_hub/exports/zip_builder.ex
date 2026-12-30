defmodule KsefHub.Exports.ZipBuilder do
  @moduledoc """
  Builds a ZIP archive in memory, one entry at a time. Pure functions, no side effects.

  Each entry is compressed as it is added, so the caller can drop the original
  content before loading the next file. `:zip.create/3` cannot be used for this:
  it needs every file up front, and in `:memory` mode it copies the whole archive
  on each write, peaking at several times the size of the content.

  Writes the classic (non-ZIP64) format, which is limited to 65,535 entries and
  4 GB — far above the 50 MB cap on stored export files.
  """

  import Bitwise

  @enforce_keys [:modified_at]
  defstruct [:modified_at, body: [], directory: [], offset: 0, count: 0]

  @type t :: %__MODULE__{
          modified_at: NaiveDateTime.t(),
          body: iodata(),
          directory: iodata(),
          offset: non_neg_integer(),
          count: non_neg_integer()
        }

  @local_header_signature 0x04034B50
  @directory_signature 0x02014B50
  @end_of_directory_signature 0x06054B50

  @version 20
  @made_by_unix 3 <<< 8 ||| @version
  @utf8_names 0x0800
  @deflate 8
  @regular_file_mode 0o100644 <<< 16

  @doc "Starts an empty archive."
  @spec new() :: t()
  def new, do: %__MODULE__{modified_at: NaiveDateTime.utc_now()}

  @doc "Compresses `content` and appends it to the archive under `filename`."
  @spec add(t(), String.t(), binary()) :: t()
  def add(%__MODULE__{} = zip, filename, content) do
    name = sanitize(filename)
    compressed = :zlib.zip(content)
    metadata = entry_metadata(zip.modified_at, name, content, compressed)

    local_header = <<@local_header_signature::little-32, metadata::binary>>

    directory_entry =
      <<@directory_signature::little-32, @made_by_unix::little-16, metadata::binary,
        _comment_length = 0::little-16, _disk = 0::little-16, _internal_attrs = 0::little-16,
        @regular_file_mode::little-32, zip.offset::little-32>>

    %{
      zip
      | body: [zip.body, local_header, name, compressed],
        directory: [zip.directory, directory_entry, name],
        offset: zip.offset + byte_size(local_header) + byte_size(name) + byte_size(compressed),
        count: zip.count + 1
    }
  end

  @doc "Closes the archive and returns it as a binary."
  @spec finish(t()) :: binary()
  def finish(%__MODULE__{} = zip) do
    end_of_directory =
      <<@end_of_directory_signature::little-32, _disk = 0::little-16,
        _directory_disk = 0::little-16, zip.count::little-16, zip.count::little-16,
        IO.iodata_length(zip.directory)::little-32, zip.offset::little-32,
        _comment_length = 0::little-16>>

    IO.iodata_to_binary([zip.body, zip.directory, end_of_directory])
  end

  # The run of fields shared by the local header and the central directory entry.
  @spec entry_metadata(NaiveDateTime.t(), binary(), binary(), binary()) :: binary()
  defp entry_metadata(modified_at, name, content, compressed) do
    <<@version::little-16, @utf8_names::little-16, @deflate::little-16,
      dos_time(modified_at)::little-16, dos_date(modified_at)::little-16,
      :erlang.crc32(content)::little-32, byte_size(compressed)::little-32,
      byte_size(content)::little-32, byte_size(name)::little-16, _extra_length = 0::little-16>>
  end

  @spec dos_time(NaiveDateTime.t()) :: non_neg_integer()
  defp dos_time(%{hour: hour, minute: minute, second: second}),
    do: hour <<< 11 ||| minute <<< 5 ||| div(second, 2)

  @spec dos_date(NaiveDateTime.t()) :: non_neg_integer()
  defp dos_date(%{year: year, month: month, day: day}),
    do: (year - 1980) <<< 9 ||| month <<< 5 ||| day

  @spec sanitize(String.t()) :: String.t()
  defp sanitize(filename) do
    filename
    |> String.replace("../", "")
    |> String.replace(~r"^/+", "")
  end
end
