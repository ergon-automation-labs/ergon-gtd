ExUnit.configure(exclude: [:integration, :load, :nats_live])
ExUnit.start()
Mox.defmock(BotArmyGtd.TaskStoreMock, for: BotArmyGtd.TaskStoreBehaviour)
Mox.defmock(BotArmyGtd.ProjectStoreMock, for: BotArmyGtd.ProjectStoreBehaviour)
Mox.defmock(BotArmyGtd.InboxItemStoreMock, for: BotArmyGtd.InboxItemStoreBehaviour)
Mox.defmock(BotArmyGtd.DecompositionStoreMock, for: BotArmyGtd.DecompositionStoreBehaviour)
Mox.defmock(BotArmyGtd.MockLogEntryStore, for: BotArmyGtd.LogEntryStoreBehaviour)
Mox.defmock(BotArmyGtd.PlanStoreMock, for: BotArmyGtd.PlanStoreBehaviour)

defmodule BotArmyGtd.TestSchema do
  @moduledoc """
  Where the published GTD JSON Schemas live, resolved in one place.

  `bot_army_schemas_gtd` is a sibling of the `bots/` directory — `~/code/schemas/...` — so
  from `test/bot_army_gtd/handlers/` it is five levels up, and from this file three. The
  count was done by hand in two files and went one short in 0.9.8, which turned three
  schema-parity tests into `File.Error` on every run while the commit claimed to have fixed
  the path. Raise here, naming the file, rather than three frames down in `File.read!/1`.
  """

  @dir Path.expand("../../../schemas/bot_army_schemas_gtd/schemas", __DIR__)

  def path(name) do
    file = Path.join(@dir, name)

    unless File.exists?(file) do
      raise "missing published schema #{name} (looked in #{@dir})"
    end

    file
  end
end
