defmodule KsefHub.KsefClient.LiveTest do
  use ExUnit.Case, async: true

  alias KsefHub.KsefClient.Live

  describe "get_retry_after/1" do
    test "reads the first value of the lowercased header from Req's header map" do
      assert Live.get_retry_after(%{headers: %{"retry-after" => ["3389"]}}) == 3389
    end

    test "falls back to 5 when the header is missing or invalid" do
      assert Live.get_retry_after(%{headers: %{}}) == 5
      assert Live.get_retry_after(%{headers: %{"retry-after" => ["soon"]}}) == 5
    end
  end
end
