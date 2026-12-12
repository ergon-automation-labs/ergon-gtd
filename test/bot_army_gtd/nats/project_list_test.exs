defmodule BotArmyGtd.NATS.ProjectListTest do
  @moduledoc """
  `gtd.project.list` and its `status` filter.

  The door documented a `status` filter and then ignored it: a caller asking for the active
  projects got the archive too, and there was no way to tell that apart from a board with more
  projects on it than expected. Two facts have to hold, and each is asserted here on its own:

    * the request is read into a status (or refused, because a silently dropped filter is the
      defect being fixed);
    * the store actually narrows on it.
  """
  use ExUnit.Case, async: false

  alias BotArmyGtd.NATS.Consumer
  alias BotArmyGtd.ProjectStore

  # A request as the bus delivers it: the decoder validates a whole envelope, so a bare
  # `{"status": "active"}` never reaches the handler — it is dropped and the door answers the
  # default. Sending one here would test the decoder's refusal, not the filter.
  defp envelope(payload) do
    Jason.encode!(%{
      "event_id" => Ecto.UUID.generate(),
      "event" => "gtd.project.list",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "test_client",
      "source_node" => "test_node",
      "triggered_by" => "user",
      "schema_version" => "1.0",
      "payload" => payload
    })
  end

  describe "project_list_query/1" do
    test "no status means every status, which is what a board wants" do
      assert {:ok, %{status: nil}} = Consumer.project_list_query(envelope(%{}))
      assert {:ok, %{status: nil}} = Consumer.project_list_query("")
      assert {:ok, %{status: nil}} = Consumer.project_list_query("not json at all")
    end

    test "the tenant is read from the payload, then from the envelope, then defaulted" do
      assert {:ok, %{tenant_id: "from-payload"}} =
               Consumer.project_list_query(envelope(%{"tenant_id" => "from-payload"}))

      assert {:ok, %{tenant_id: tenant_id}} = Consumer.project_list_query(envelope(%{}))
      assert is_binary(tenant_id) and tenant_id != ""
    end

    test "each status the schema allows is read as itself" do
      for status <- ~w(active archived completed) do
        assert {:ok, %{status: ^status}} =
                 Consumer.project_list_query(envelope(%{"status" => status}))
      end
    end

    # A filter that does nothing is worse than a refusal, because the answer looks like one.
    test "an unknown status is refused, and the message says what to send instead" do
      assert {:error, message} =
               Consumer.project_list_query(envelope(%{"status" => "done-ish"}))

      assert message =~ "done-ish"
      assert message =~ "active, archived, completed"
      assert message =~ "omit it"
    end
  end

  describe "the store narrows on the filter" do
    setup do
      start_supervised!(ProjectStore)

      project = fn id, status ->
        %{
          "id" => id,
          "tenant_id" => "house",
          "user_id" => nil,
          "name" => id,
          "description" => nil,
          "status" => status,
          "area" => nil,
          "labels" => [],
          "metadata" => %{},
          "created_at" => "2026-12-12T00:00:00Z",
          "updated_at" => "2026-12-12T00:00:00Z"
        }
      end

      # Seeded through `:sys.replace_state`, not the database: the store reloads from Postgres
      # only when its state is empty, so a non-empty map is the fixture. The rows are what a
      # read returns, and the read is what this is about.
      :sys.replace_state(ProjectStore, fn _ ->
        %{
          "p-active" => project.("p-active", "active"),
          "p-archived" => project.("p-archived", "archived"),
          "p-other-house" => project.("p-other-house", "active") |> Map.put("tenant_id", "other")
        }
      end)

      :ok
    end

    test "no filter lists every status, and only this tenant's" do
      assert {:ok, projects} = ProjectStore.list("house")
      assert Enum.map(projects, & &1["id"]) |> Enum.sort() == ["p-active", "p-archived"]
    end

    test "a status filter narrows to that status" do
      assert {:ok, [%{"id" => "p-archived"}]} =
               ProjectStore.list("house", %{"status" => "archived"})

      assert {:ok, [%{"id" => "p-active"}]} = ProjectStore.list("house", %{"status" => "active"})
    end

    test "a status nobody holds is an empty list, not the whole archive" do
      assert {:ok, []} = ProjectStore.list("house", %{"status" => "completed"})
    end

    test "a list of statuses reads as the union" do
      assert {:ok, projects} =
               ProjectStore.list("house", %{"status" => ["active", "archived"]})

      assert length(projects) == 2
    end
  end
end
