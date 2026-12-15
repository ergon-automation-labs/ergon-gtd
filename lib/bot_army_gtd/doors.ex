defmodule BotArmyGTD.Doors do
  @moduledoc """
  Declarations of NATS subjects this bot interacts with, used for circuit visualization.
  """

  @says [
    "events.gtd.task.created",
    "events.gtd.project.created"
  ]

  @hears [
    "gtd.task.create",
    "gtd.project.create"
  ]

  def says, do: @says
  def hears, do: @hears
end
