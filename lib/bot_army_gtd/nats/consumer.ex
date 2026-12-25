defmodule BotArmyGtd.NATS.Consumer do
  @moduledoc """
  NATS message consumer for the GTD bot.

  Subscribes to NATS subjects matching GTD message patterns:
  - `gtd.task.*` - Task-related events
  - `gtd.project.*` - Project-related events

  Messages are decoded using BotArmyLibraryCore.NATS.Decoder and routed to
  appropriate handlers based on the event type.

  ## Features

  - Automatic subscription to GTD topics
  - Message decoding and validation
  - Event-based routing to handlers
  - Graceful error handling and recovery
  - Comprehensive logging

  ## Connection Management

  The consumer maintains a persistent NATS connection. If the connection
  is lost, it will attempt to reconnect with exponential backoff.

  ## Implementation

  This implementation uses a GenServer to manage subscriptions. In production,
  this would connect to a real NATS broker. The structure supports dependency
  injection for testing and mocking.
  """

  use GenServer
  require Logger
  import Ecto.Query

  alias BotArmyLibraryCore.NATS.Decoder
  alias BotArmyGtd.NATS.{DecodeError, DeleteReceipt, WriteReceipt}

  alias BotArmyGtd.Handlers.{
    ClaudeHandler,
    ConversationHandler,
    DecompositionHandler,
    HealthHandler,
    InboxHandler,
    InboxParsingHandler,
    LogEnrichmentHandler,
    LogEntryHandler,
    NoteHandler,
    PlanHandler,
    ProjectHandler,
    SubtaskHandler,
    TaskHandler,
    WhatsNextHandler
  }

  alias BotArmyLibraryRuntime.Intent.ArmyOpinionVote
  alias BotArmyLibraryRuntime.NATS.{Connection, Reply, Requirements}
  alias BotArmyLibraryRuntime.Registry
  alias BotArmyLibraryRuntime.Tracing

  @version Mix.Project.config()[:version]
  @registry_heartbeat_ms 20_000

  # Register subjects for the registry
  @subjects [
    %{subject: "gtd.inbox.add", type: :subscribe, description: "Add items to inbox"},
    %{subject: "gtd.task.create", type: :request_reply, description: "Create a task"},
    %{subject: "gtd.task.update", type: :request_reply, description: "Update a task"},
    %{subject: "gtd.task.list", type: :request_reply, description: "List tasks"},
    %{subject: "gtd.task.get", type: :request_reply, description: "Get single task by id"},
    %{
      subject: "gtd.task.note.add",
      type: :request_reply,
      description: "Append a dated note to a task without rewriting its description"
    },
    %{
      subject: "gtd.task.note.list",
      type: :request_reply,
      description: "The notes on a task, newest first"
    },
    %{
      subject: "gtd.project.note.add",
      type: :request_reply,
      description: "Append a dated note to a project without rewriting its description"
    },
    %{
      subject: "gtd.project.note.list",
      type: :request_reply,
      description: "The notes on a project, newest first"
    },
    %{subject: "gtd.task.search", type: :request_reply, description: "Search tasks"},
    %{subject: "gtd.task.complete", type: :request_reply, description: "Complete a task"},
    %{
      subject: "gtd.task.checkout",
      type: :request_reply,
      description: "Checkout a task for active work"
    },
    %{
      subject: "gtd.task.checkin",
      type: :request_reply,
      description: "Checkin a previously checked-out task"
    },
    %{
      subject: "gtd.task.checkout.query",
      type: :request_reply,
      description: "Query active checkout for task or agent"
    },
    %{subject: "gtd.task.command.defer", type: :subscribe, description: "Defer task"},
    %{subject: "gtd.task.command.delete", type: :subscribe, description: "Delete task"},
    %{subject: "gtd.task.decompose", type: :subscribe, description: "Decompose task"},
    %{
      subject: "gtd.decomposition.approve",
      type: :subscribe,
      description: "Approve decomposition"
    },
    %{subject: "gtd.decomposition.reject", type: :subscribe, description: "Reject decomposition"},
    %{subject: "gtd.decomposition.review", type: :subscribe, description: "Review decomposition"},
    %{
      subject: "gtd.decomposition.request_review",
      type: :subscribe,
      description: "Request decomposition review"
    },
    %{
      subject: "gossip.intent.answer",
      type: :publish,
      description: "Answer a gossip intent proposal"
    },
    %{
      subject: "gossip.social.reply",
      type: :publish,
      description: "Reply to a social gossip invite"
    },
    %{
      subject: "gossip.poll.vote",
      type: :publish,
      description: "Vote in an army-wide poll"
    },
    %{
      subject: "gtd.task.decompose",
      type: :publish,
      description: "Publish a task decomposition event"
    },
    %{
      subject: "gossip.social.invite",
      type: :publish,
      description: "Invite others to a social gossip session"
    },
    %{
      subject: "events.bot_army.intent.aborted",
      type: :publish,
      description: "Event: bot army intent aborted"
    },
    %{subject: "gtd.project.create", type: :request_reply, description: "Create a project"},
    %{subject: "gtd.project.update", type: :request_reply, description: "Update a project"},
    %{subject: "gtd.project.list", type: :request_reply, description: "List projects"},
    %{subject: "gtd.log.create", type: :subscribe, description: "Create log entry"},
    %{
      subject: "gtd.decomposition.list_due",
      type: :request_reply,
      description: "List due decompositions"
    },
    %{
      subject: "events.llm.response.parsed",
      type: :subscribe,
      description: "LLM response parsed"
    },
    %{
      subject: "events.llm.chain.completed",
      type: :subscribe,
      description: "LLM chain completed"
    },
    %{subject: "claude.task.create", type: :subscribe, description: "Claude task creation"},
    %{
      subject: "claude.operation.success",
      type: :subscribe,
      description: "Claude operation success"
    },
    # Cross-bot conversation protocol
    %{
      subject: "conv.request.gtd.*",
      type: :subscribe,
      description: "Cross-bot conversation requests",
      capabilities: ["task.query", "task.count", "context.summary", "inbox.add"],
      conversation_support: %{
        supported: true,
        message_types: ["query", "command", "confirm", "gossip"],
        max_turns: 3
      }
    },
    %{
      subject: "conv.mailbox.gtd",
      type: :subscribe,
      description: "Cross-bot mailbox messages",
      capabilities: ["gossip.check_in"]
    },
    %{
      subject: "conv.followup.*",
      type: :subscribe,
      description: "Multi-turn conversation followups"
    },
    %{
      subject: "ops.deploy.>",
      type: :subscribe,
      description: "Deploy lifecycle events"
    },
    %{
      subject: "gossip.intent.proposed",
      type: :subscribe,
      description: "Topic-agnostic gossip intent proposals"
    },
    %{
      subject: "gossip.social.invite",
      type: :subscribe,
      description: "Adaptive social gossip invites"
    },
    %{
      subject: "gtd.whats_next",
      type: :request_reply,
      description: "Get what's-next ranking snapshot"
    },
    %{
      subject: "gtd.graph.series",
      type: :request_reply,
      description:
        "Every graph this bot can draw from the task log, with the points behind each one"
    },
    %{
      subject: "gtd.coach.chat",
      type: :request_reply,
      description:
        "Ask a question about her projects, tasks and notes, grounded in the stores and in " <>
          "her own docs — read-only, and it never chooses anything for her"
    },
    %{
      subject: "events.llm.job.completed",
      type: :subscribe,
      description:
        "the llm bot rings when a backgrounded chat job ends; the words are fetched by id, " <>
          "never carried here"
    },
    %{
      subject: "gtd.health",
      type: :request_reply,
      description: "Check system health - service metrics from aggregator"
    },
    %{
      subject: "gossip.poll.broadcast",
      type: :subscribe,
      description: "Army general poll broadcast messages"
    },
    %{
      subject: "synapse.army_general.poll.broadcast",
      type: :subscribe,
      description: "GTD poll broadcast from PollOrchestrator"
    },
    %{
      subject: "bot_army.gtd.intent.nudge",
      type: :subscribe,
      description: "Intent: nudge user about stale tasks"
    },
    %{
      subject: "bot_army.gtd.intent.remind",
      type: :subscribe,
      description: "Intent: remind user about deadlines/idle projects"
    },
    %{
      subject: "gtd.army.opinion.vote",
      type: :request_reply,
      description: "Army opinion collect voter (persona-style choice)"
    },
    %{
      subject: "gtd.para.backfill",
      type: :request_reply,
      description: "Backfill PARA folders for existing GTD projects"
    },
    %{
      subject: "gtd.para.cleanup",
      type: :request_reply,
      description: "Sweep and archive stale PARA projects"
    },
    %{
      subject: "gtd.review.weekly",
      type: :request_reply,
      description: "Generate weekly review summary"
    },
    %{
      subject: "gtd.review.inbox_aging",
      type: :request_reply,
      description: "Find stale inbox items"
    },
    %{
      subject: "gtd.work.weekly",
      type: :request_reply,
      description: "Arrivals and completions per project per week (no per-task event log)"
    },
    %{
      subject: "gtd.review.coherence",
      type: :request_reply,
      description: "Check project-task coherence"
    },
    %{
      subject: "gtd.goal.plan",
      type: :request_reply,
      description: "Decompose goal into tasks and create plan"
    },
    %{
      subject: "gtd.goal.status",
      type: :request_reply,
      description: "Get plan status"
    },
    %{
      subject: "gtd.goal.list",
      type: :request_reply,
      description: "List active plans"
    },
    %{
      subject: "gtd.goal.cancel",
      type: :request_reply,
      description: "Cancel a plan"
    },
    %{
      subject: "dispatcher.subtask.intent.bot_army_gtd",
      type: :subscribe,
      description: "Dispatcher subtask intent (Phase 2: autonomous execution)"
    }
  ]

  # ── Who serves these subjects ──────────────────────────────────────────────
  #
  # GTD runs on two hosts (air primary, mini standby) against one shared NATS
  # broker, and both instances used to subscribe to every subject below. A
  # request-reply is then delivered to BOTH, and the FIRST reply wins: the
  # standby's instant refusal beat the leader's database write, so a caller was
  # told the write had failed after it had landed (and would retry it). Mini's
  # database is also its own, so its reads answered from an empty world.
  #
  # Silence, not honesty, is the fix: a standby cannot answer what it must not
  # serve, so there is no race to lose. `role_changed/1` (called by
  # BotArmyGtd.LeaderMonitor from the leader election callback) subscribes on
  # promotion and unsubscribes on demotion.
  #
  # See docs/LEADER_ELECTION.md and monorepo
  # docs/runbooks/KNOWN_ISSUE_STANDBY_BOT_LIES_ABOUT_WRITES.md.
  @gtd_subjects [
    "gtd.inbox.add",
    "gtd.task.create",
    "gtd.task.update",
    "gtd.task.complete",
    "gtd.task.command.defer",
    "gtd.task.command.delete",
    "gtd.task.decompose",
    "gtd.decomposition.approve",
    "gtd.decomposition.reject",
    "gtd.decomposition.review",
    "gtd.decomposition.request_review",
    "gtd.project.create",
    "gtd.project.update",
    "gtd.project.list",
    "gtd.log.create",
    "events.llm.response.parsed",
    "events.llm.chain.completed",
    "events.llm.job.completed",
    "gtd.task.list",
    "gtd.task.get",
    "gtd.task.note.add",
    "gtd.task.note.list",
    "gtd.project.note.add",
    "gtd.project.note.list",
    "gtd.task.search",
    "gtd.task.checkout",
    "gtd.task.checkin",
    "gtd.task.checkout.query",
    "gtd.decomposition.list_due",
    "gtd.health",
    "claude.task.create",
    "claude.operation.success",
    "conv.request.gtd.>",
    "conv.mailbox.gtd",
    "conv.followup.>",
    "ops.deploy.>",
    "gossip.intent.proposed",
    "gossip.social.invite",
    "gossip.poll.broadcast",
    "gtd.whats_next",
    "gtd.graph.series",
    "gtd.coach.chat",
    "synapse.army_general.poll.broadcast",
    "gtd.army.opinion.vote",
    "gtd.para.backfill",
    "gtd.para.cleanup",
    "gtd.review.weekly",
    "gtd.review.inbox_aging",
    "gtd.work.weekly",
    "gtd.review.coherence",
    "gtd.goal.plan",
    "gtd.goal.status",
    "gtd.goal.list",
    "gtd.goal.cancel"
  ]

  @standby_subjects []

  @doc """
  Subjects this node subscribes to, given whether it holds the gtd leader lease.

  A standby serves none of them: every subject in `@gtd_subjects` either writes
  to gtd's database or answers a read from it, and the standby's database is not
  the leader's.
  """
  def served_subjects(true), do: @gtd_subjects

  def served_subjects(false), do: @standby_subjects

  @doc """
  The subjects to subscribe for a role, where `:unknown` is not `:standby`.

  A node whose lease read times out must keep serving what it already served: on
  2026-12-10 a primary that could not read its own role dropped all 54 subjects for
  fourteen minutes and every GTD door went silent while the bot was, in fact, the
  lease holder. Unknown with nothing held is still silence — a standby that has never
  been told it leads must not answer from a database it may not own.
  """
  def served_for_role(:primary, _held), do: @gtd_subjects
  def served_for_role(:standby, _held), do: @standby_subjects
  def served_for_role(:unknown, []), do: @standby_subjects
  def served_for_role(:unknown, held) when is_list(held), do: held

  @doc "Subjects to subscribe on promotion: served now minus what we already hold."
  def subjects_to_subscribe(is_leader?, already_subscribed) do
    Enum.reject(served_subjects(is_leader?), &(&1 in already_subscribed))
  end

  @doc "The registry's description of each subject served in this role."
  def served_descriptions(is_leader?) do
    served = served_subjects(is_leader?)
    Enum.filter(@subjects, &(&1.subject in served))
  end

  @doc "Subscriptions to drop on demotion: all of them; nothing on promotion."
  def subjects_to_unsubscribe(true, _subscribed), do: []
  def subjects_to_unsubscribe(false, subscribed), do: subscribed

  @doc """
  Called by `BotArmyGtd.LeaderMonitor.role_changed/1` on every role transition.

  No-op when the consumer is not running (leader election starts before it).
  """
  def role_changed(role) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, {:role_changed, role})
    end

    :ok
  end

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Route decoded message to appropriate handler based on event type.

  This is the core dispatch logic that routes incoming messages to handlers.
  Handles both GTD-internal events and cross-bot events from LLM bot.
  """
  def route_message(message) do
    event = message["event"]

    cond do
      is_binary(event) and String.starts_with?(event, "conv.request.gtd.") ->
        ConversationHandler.handle_request(message)

      is_binary(event) and String.starts_with?(event, "conv.followup.") ->
        ConversationHandler.handle_request(message)

      event == "conv.mailbox.gtd" ->
        ConversationHandler.handle_mailbox(message)

      true ->
        route_event(event, message)
    end
  end

  defp route_event("gtd.inbox.add", message) do
    InboxHandler.handle_add(message)
  end

  defp route_event("gtd.task.create", message) do
    TaskHandler.handle_create(message)
  end

  defp route_event("gtd.task.update", message) do
    TaskHandler.handle_update(message)
  end

  defp route_event("gtd.task.complete", message) do
    TaskHandler.handle_complete(message)
  end

  defp route_event("gtd.task.command.defer", message) do
    TaskHandler.handle_defer(message)
  end

  defp route_event("gtd.task.command.delete", message) do
    TaskHandler.handle_delete(message)
  end

  defp route_event("gtd.task.decompose", message) do
    DecompositionHandler.handle_decompose(message)
  end

  defp route_event("gtd.decomposition.approve", message) do
    DecompositionHandler.handle_approve(message)
  end

  defp route_event("gtd.decomposition.reject", message) do
    DecompositionHandler.handle_reject(message)
  end

  defp route_event("gtd.decomposition.review", message) do
    DecompositionHandler.handle_review(message)
  end

  defp route_event("gtd.decomposition.request_review", message) do
    DecompositionHandler.handle_request_review(message)
  end

  defp route_event("gtd.project.create", message) do
    ProjectHandler.handle_create(message)
  end

  defp route_event("gtd.project.update", message) do
    ProjectHandler.handle_update(message)
  end

  defp route_event("gtd.goal.plan", message) do
    PlanHandler.handle_goal_plan(message)
  end

  defp route_event("gtd.goal.status", message) do
    PlanHandler.handle_goal_status(message)
  end

  defp route_event("gtd.goal.list", message) do
    PlanHandler.handle_goal_list(message)
  end

  defp route_event("gtd.goal.cancel", message) do
    PlanHandler.handle_goal_cancel(message)
  end

  defp route_event("gtd.log.create", message) do
    LogEntryHandler.handle_create(message)
  end

  defp route_event("llm.response.parsed", message) do
    case get_in(message, ["payload", "enrichment_source"]) do
      "log_enrichment" ->
        LogEnrichmentHandler.handle_enriched(message)

      _ ->
        InboxParsingHandler.handle_parse(message)
    end
  end

  defp route_event("llm.chain.completed", message) do
    DecompositionHandler.handle_chain_completed(message)
  end

  defp route_event("llm.job.completed", message) do
    handle_job_bell(message)
  end

  defp route_event("claude.task.create", message) do
    ClaudeHandler.handle_task_create(message)
  end

  defp route_event("claude.operation.success", message) do
    ClaudeHandler.handle_operation_success(message)
  end

  defp route_event("dispatcher.subtask.intent", message) do
    SubtaskHandler.handle_subtask_intent(message)
  end

  defp route_event(event, _message) do
    Logger.debug("Unknown event type: #{event}")
  end

  # The llm bot's bell: a backgrounded job ended. It wakes whoever is waiting for that job id,
  # and tells them nothing else — the waiter reads the result from the llm bot's store, because
  # a bell is a wake-up and not a proof, and because the event deliberately carries no words.
  # The ring is a registry dispatch, so the one consumer process is never blocked by a waiter.
  defp handle_job_bell(%{"payload" => %{"job_id" => job_id}}) when is_binary(job_id) do
    BotArmyGtd.JobBell.ring(job_id)
  end

  defp handle_job_bell(_message) do
    Logger.warning("A job bell arrived without a job id")
  end

  defp parse_task_list_params(body) do
    case Jason.decode(body) do
      {:ok, params} ->
        tid = extract_tenant_id(params)
        lim = min(params["limit"] || 100, 500)
        off = params["offset"] || 0

        filters = %{
          "status" => params["status"],
          "labels" => params["labels"],
          "sort" => params["sort"],
          "order" => params["order"]
        }

        {tid, lim, off, filters}

      _ ->
        {Application.get_env(:bot_army_gtd, :default_tenant_id, "default"), 100, 0, %{}}
    end
  end

  defp extract_tenant_id(params) do
    case params["tenant_id"] do
      t when is_binary(t) and t != "" -> t
      _ -> Application.get_env(:bot_army_gtd, :default_tenant_id, "default")
    end
  end

  defp fetch_task_list_response(task_store, tenant_id, filters, limit, offset) do
    case task_store.list_prioritized(tenant_id, filters) do
      {:ok, all_tasks} ->
        page = all_tasks |> Enum.drop(offset) |> Enum.take(limit)

        Reply.ok(%{
          "tasks" => page,
          "total_count" => length(all_tasks),
          "limit" => limit,
          "offset" => offset
        })

      {:error, reason} ->
        Reply.error(inspect(reason), :list_failed)
    end
  end

  defp extract_decomposition_tenant_id(body) do
    case Jason.decode(body) do
      {:ok, %{"tenant_id" => tid}} when is_binary(tid) and tid != "" ->
        tid

      _ ->
        Application.get_env(:bot_army_gtd, :default_tenant_id, "default")
    end
  end

  defp fetch_due_decompositions_response(store, tenant_id) do
    now = DateTime.utc_now()

    case store.list(tenant_id) do
      {:ok, decompositions} ->
        due =
          decompositions
          |> Enum.filter(&due_for_review?(&1, now))
          |> Enum.sort_by(fn d -> d["due_at"] end)

        Reply.ok(%{"decompositions" => due})

      {:error, reason} ->
        Reply.error(inspect(reason), :list_failed)
    end
  end

  defp due_for_review?(decomposition, now) do
    decomposition["status"] in ["completed", "reviewed"] and
      decomposition["due_at"] != nil and
      case DateTime.from_iso8601(decomposition["due_at"]) do
        {:ok, due_at, _} -> DateTime.compare(due_at, now) in [:lt, :eq]
        _ -> false
      end
  end

  # Callbacks

  @impl true
  def init(opts) do
    # Ensure Logger is started (in case we're starting before app full initialization)
    case :application.start(:logger) do
      :ok -> :ok
      {:error, {:already_started, :logger}} -> :ok
    end

    # Log both to Logger and file for visibility
    File.write(
      "/tmp/gtd_consumer_init.log",
      "#{DateTime.utc_now() |> inspect} - Consumer init starting\n",
      [:append]
    )

    Logger.info("🟢 [Consumer] init() called - starting GTD NATS consumer")

    state = %{
      subscriptions: [],
      reconnect_attempt: 0,
      conn: nil,
      opts: opts
    }

    File.write(
      "/tmp/gtd_consumer_init.log",
      "#{DateTime.utc_now() |> inspect} - Consumer init returning {:continue, :connect}\n",
      [:append]
    )

    Logger.info("🟢 [Consumer] init() returning control flow to handle_continue(:connect)")

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    File.write(
      "/tmp/gtd_consumer_init.log",
      "#{DateTime.utc_now() |> inspect} - handle_continue(:connect) called\n",
      [:append]
    )

    Logger.info("🟢 [Consumer] handle_continue(:connect) starting")

    # credo:disable-for-next-line
    try do
      File.write(
        "/tmp/gtd_consumer_init.log",
        "#{DateTime.utc_now() |> inspect} - Checking if NATS.Connection is running\n",
        [:append]
      )

      Logger.info(
        "🟢 [Consumer] Checking GenServer.whereis(BotArmyLibraryRuntime.NATS.Connection)"
      )

      # Check if NATS.Connection is running before calling it
      case GenServer.whereis(BotArmyLibraryRuntime.NATS.Connection) do
        nil ->
          File.write(
            "/tmp/gtd_consumer_init.log",
            "#{DateTime.utc_now() |> inspect} - NATS.Connection not running, scheduling retry\n",
            [:append]
          )

          next_attempt = state.reconnect_attempt + 1

          delay =
            BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(state.reconnect_attempt, 1000)

          Logger.warning(
            "🔴 NATS.Connection not available, will retry in #{delay}ms (attempt #{next_attempt})"
          )

          Process.send_after(self(), :connect_retry, delay)
          {:noreply, %{state | reconnect_attempt: next_attempt}}

        _ ->
          File.write(
            "/tmp/gtd_consumer_init.log",
            "#{DateTime.utc_now() |> inspect} - NATS.Connection found, calling :get_connection\n",
            [:append]
          )

          Logger.info("🟢 [Consumer] NATS.Connection found, calling :get_connection")

          case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
            {:ok, conn} ->
              File.write(
                "/tmp/gtd_consumer_init.log",
                "#{DateTime.utc_now() |> inspect} - Got NATS connection successfully\n",
                [:append]
              )

              Logger.debug("Got NATS connection, subscribing to topics")
              Connection.subscribe_to_status()
              Logger.info("🟢 [Consumer] Connected to NATS, subscribing to GTD topics")

              # The role, with "the election did not answer" kept apart from "the
              # election says standby" (2026-12-10: a primary whose lease renewals
              # were rejected could not read its own role, and served 0 of 54
              # subjects for fourteen minutes). Unknown keeps the subscriptions this
              # process already held; only a definite standby drops them.
              held = Enum.map(state.subscriptions, & &1.subject)
              role = BotArmyGtd.LeaderMonitor.role()

              case role do
                :primary ->
                  Logger.info(
                    "GTD consumer is the leader: subscribing to #{length(@gtd_subjects)} subjects"
                  )

                :standby ->
                  Logger.warning(
                    "GTD consumer is a STANDBY: subscribing to no GTD subjects (the leader answers them)"
                  )

                :unknown when held == [] ->
                  Logger.warning(
                    "GTD role is UNKNOWN on connect and no subscriptions are held: " <>
                      "staying silent rather than answering from a database this node may not own"
                  )

                :unknown ->
                  Logger.warning(
                    "GTD role is UNKNOWN on connect: keeping the #{length(held)} subjects " <>
                      "this consumer already served (a slow lease read must not silence a primary)"
                  )
              end

              served = served_for_role(role, held)

              # Reconcile idempotently: drop whatever we still hold on this
              # connection before adding the role's set. GTD re-subscribes on every
              # {:nats, :connected} and :reconnect; without the drop each round
              # appended another copy of every subject to the SAME connection
              # (2026-10-13: 303 subs on one cid after an air broker restart).
              unsubscribe_all(conn, state.subscriptions)

              subscriptions = subscribe_all(conn, served, "connect")

              deployment_status =
                Application.get_env(:bot_army_gtd, :deployment_status, "deployed")

              Registry.register("gtd", @subjects, @version, deployment_status)
              Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
              {:noreply, %{state | subscriptions: subscriptions, conn: conn}}

            {:error, reason} ->
              File.write(
                "/tmp/gtd_consumer_init.log",
                "#{DateTime.utc_now() |> inspect} - NATS connection error: #{inspect(reason)}\n",
                [:append]
              )

              IO.puts(:stderr, "[Consumer] NATS connection error: #{inspect(reason)}, will retry")

              File.write("/tmp/gtd_startup.log", "NATS connection error: #{inspect(reason)}\n", [
                :append
              ])

              next_attempt = state.reconnect_attempt + 1

              delay =
                BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(
                  state.reconnect_attempt,
                  1000
                )

              Logger.error(
                "🔴 NATS connection error: #{inspect(reason)}, will retry in #{delay}ms (attempt #{next_attempt})"
              )

              Process.send_after(self(), :connect_retry, delay)
              {:noreply, %{state | reconnect_attempt: next_attempt}}
          end
      end
    rescue
      e ->
        File.write(
          "/tmp/gtd_consumer_init.log",
          "#{DateTime.utc_now() |> inspect} - RESCUE: #{inspect(e)}\n",
          [:append]
        )

        IO.puts(:stderr, "[Consumer] Rescue: Error connecting to NATS: #{inspect(e)}")

        next_attempt = state.reconnect_attempt + 1

        delay =
          BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(state.reconnect_attempt, 1000)

        Logger.error(
          "🔴 Rescue: Error connecting to NATS: #{inspect(e)}, will retry in #{delay}ms (attempt #{next_attempt}), stacktrace: #{inspect(__STACKTRACE__)}"
        )

        Process.send_after(self(), :connect_retry, delay)
        {:noreply, %{state | reconnect_attempt: next_attempt}}
    catch
      :exit, reason ->
        File.write(
          "/tmp/gtd_consumer_init.log",
          "#{DateTime.utc_now() |> inspect} - CATCH exit: #{inspect(reason)}\n",
          [:append]
        )

        next_attempt = state.reconnect_attempt + 1

        delay =
          BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(state.reconnect_attempt, 1000)

        Logger.error(
          "🔴 Exit while connecting to NATS: #{inspect(reason)}, will retry in #{delay}ms (attempt #{next_attempt})"
        )

        Process.send_after(self(), :connect_retry, delay)
        {:noreply, %{state | reconnect_attempt: next_attempt}}
    end
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.army.opinion.vote", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.army.opinion.vote",
      Map.get(msg, :headers, []),
      fn ->
        try do
          resp = ArmyOpinionVote.build_reply(:gtd, body)
          reply_traced(state.conn, reply_to, Jason.encode!(resp))
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "gtd.task.list", reply_to: reply_to, body: body} = msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.list", Map.get(msg, :headers, []), fn ->
      try do
        task_store = Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)

        {tenant_id, limit, offset, filters} = parse_task_list_params(body)

        # Schedule task expiration asynchronously (don't block on response)
        # Fire-and-forget: expiration happens in background, doesn't delay the response
        spawn_link(fn ->
          try do
            TaskHandler.expire_active_tasks(tenant_id, nil)
          rescue
            e ->
              Logger.debug("Background task expiration failed: #{inspect(e)}")
          end
        end)

        response = fetch_task_list_response(task_store, tenant_id, filters, limit, offset)
        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "gtd.task.get", reply_to: reply_to, body: body} = msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.get", Map.get(msg, :headers, []), fn ->
      try do
        task_store = Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)

        {tenant_id, task_id} =
          case Jason.decode(body) do
            {:ok, params} ->
              tid = extract_tenant_id_from_params(params)
              {tid, params["task_id"]}

            _ ->
              {Application.get_env(:bot_army_gtd, :default_tenant_id, "default"), nil}
          end

        response = build_task_get_response(task_store, tenant_id, task_id)
        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.search", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.search", Map.get(msg, :headers, []), fn ->
      try do
        task_store = Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)

        {tenant_id, query, filters, pagination} = parse_search_params(body)

        response =
          case task_store.search(tenant_id, query, filters, pagination) do
            {:ok, {tasks, total_count}} ->
              Reply.ok(%{
                "tasks" => tasks,
                "total_count" => total_count,
                "limit" => Map.get(pagination, "limit"),
                "offset" => Map.get(pagination, "offset"),
                "query" => query
              })

            {:error, reason} ->
              Reply.error(inspect(reason), :search_failed)
          end

        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.checkout", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.checkout", Map.get(msg, :headers, []), fn ->
      try do
        response = handle_task_checkout(body)
        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.checkin", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.checkin", Map.get(msg, :headers, []), fn ->
      try do
        response = handle_task_checkin(body)
        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.checkout.query", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.task.checkout.query", Map.get(msg, :headers, []), fn ->
      try do
        response = handle_task_checkout_query(body)
        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.decomposition.list_due", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.decomposition.list_due",
      Map.get(msg, :headers, []),
      fn ->
        try do
          decomposition_store =
            Application.get_env(
              :bot_army_gtd,
              :decomposition_store,
              BotArmyGtd.DecompositionStore
            )

          tenant_id = extract_decomposition_tenant_id(body)
          response = fetch_due_decompositions_response(decomposition_store, tenant_id)
          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  # --- GTD Voting V1 request/reply handlers ---

  @impl true
  def handle_info({:msg, %{topic: "gtd.whats_next", reply_to: reply_to, body: body} = msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.whats_next", Map.get(msg, :headers, []), fn ->
      try do
        params = decode_body(body)

        response =
          case WhatsNextHandler.handle_request(params) do
            {:ok, result} -> Reply.ok(result)
            {:error, reason} -> Reply.error(inspect(reason), :whats_next_failed)
          end

        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  # The graphs her task log can draw. Four bounded reads into the stores, bucketed into
  # weeks and months, answered in one message so a picker knows what could be drawn before
  # anybody picks one. No LLM, no spawned process: the reads are indexed counts over a
  # twelve-week window, and a menu that took a minute to open would be worse than no menu.
  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.graph.series", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.graph.series", Map.get(msg, :headers, []), fn ->
      try do
        response = BotArmyGtd.Handlers.GraphHandler.handle_graphs(decode_body(body))

        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  # The GTD coach. The LLM round trip is seconds long at best and a minute at worst, and every
  # GTD subscription rides on this one process, so the wait is spawned rather than blocking the
  # mailbox: her task lists and her writes must keep answering while a question is with the
  # model. The handler owns its own reply on every path, so a question is never left waiting.
  @impl true
  def handle_info({:msg, %{topic: "gtd.coach.chat", reply_to: reply_to, body: body} = msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.coach.chat", Map.get(msg, :headers, []), fn ->
      try do
        params = decode_body(body)

        spawn(fn ->
          BotArmyGtd.Handlers.CoachChatHandler.handle_chat(params, reply_to)
        end)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  # System health check - queries aggregator for service metrics
  @impl true
  def handle_info({:msg, %{topic: "gtd.health", reply_to: reply_to, body: body} = msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span("gtd.health", Map.get(msg, :headers, []), fn ->
      try do
        params = decode_body(body)

        response =
          case HealthHandler.handle_health_check(params) do
            {:ok, health_data} -> Reply.ok(health_data)
            {:error, reason} -> Reply.error(inspect(reason), :health_check_failed)
          end

        reply_traced(state.conn, reply_to, response)
      rescue
        e -> refuse_raised(msg, state, e)
      catch
        kind, reason -> refuse_raised(msg, state, {kind, reason})
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.para.backfill", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.para.backfill",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          skip_slugs = params["skip_slugs"] || []
          apply? = params["apply"] == true

          response =
            case BotArmyGtd.ParaExporter.backfill_projects(tenant_id,
                   skip_slugs: skip_slugs,
                   apply: apply?
                 ) do
              {:ok, result} -> Reply.ok(result)
              {:error, reason} -> Reply.error(inspect(reason), :backfill_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.para.cleanup", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.para.cleanup",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          existing_archive_slugs = params["existing_archive_slugs"] || []
          apply? = params["apply"] == true

          response =
            case BotArmyGtd.ParaExporter.sweep_stale(tenant_id,
                   existing_archive_slugs: existing_archive_slugs,
                   apply: apply?
                 ) do
              {:ok, result} -> Reply.ok(result)
              {:error, reason} -> Reply.error(inspect(reason), :cleanup_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.review.weekly", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.review.weekly",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          window_days = params["window_days"]
          opts = if window_days, do: [window_days: window_days], else: []

          response =
            case BotArmyGtd.ReviewEngine.weekly_review(tenant_id, opts) do
              {:ok, result} -> Reply.ok(result)
              {:error, reason} -> Reply.error(inspect(reason), :review_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.review.inbox_aging", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.review.inbox_aging",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          threshold = params["threshold_hours"]
          opts = if threshold, do: [threshold_hours: threshold], else: []

          response =
            case BotArmyGtd.ReviewEngine.inbox_aging(tenant_id, opts) do
              {:ok, result} ->
                Reply.ok(result)

              {:error, reason} ->
                Reply.error(inspect(reason), :inbox_aging_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.review.coherence", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.review.coherence",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          response =
            case BotArmyGtd.ReviewEngine.project_coherence(tenant_id) do
              {:ok, result} ->
                Reply.ok(result)

              {:error, reason} ->
                Reply.error(inspect(reason), :coherence_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.work.weekly", reply_to: reply_to, body: body} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Tracing.with_consumer_span(
      "gtd.work.weekly",
      Map.get(msg, :headers, []),
      fn ->
        try do
          params = decode_body(body)

          tenant_id =
            params["tenant_id"] ||
              Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

          opts = if params["weeks"], do: [weeks: params["weeks"]], else: []

          response =
            case BotArmyGtd.WorkPulse.weekly(tenant_id, opts) do
              {:ok, result} -> Reply.ok(result)
              {:error, reason} -> Reply.error(inspect(reason), :work_pulse_failed)
            end

          reply_traced(state.conn, reply_to, response)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end
    )

    {:noreply, state}
  end

  # Notes are appended beside an update, never by rewriting the description: four doors, two
  # subjects, one handler. `tenant_id` is filled from the configured default when a caller
  # leaves it out, so the panel and the bridge can ask with only an id.
  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.note.add", reply_to: reply_to} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    reply_to_note(state.conn, msg, "gtd.task.note.add", fn params ->
      NoteHandler.add(:task, with_default_tenant(params))
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.task.note.list", reply_to: reply_to} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    reply_to_note(state.conn, msg, "gtd.task.note.list", fn params ->
      NoteHandler.list(:task, with_default_tenant(params))
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.project.note.add", reply_to: reply_to} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    reply_to_note(state.conn, msg, "gtd.project.note.add", fn params ->
      NoteHandler.add(:project, with_default_tenant(params))
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "gtd.project.note.list", reply_to: reply_to} = msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    reply_to_note(state.conn, msg, "gtd.project.note.list", fn params ->
      NoteHandler.list(:project, with_default_tenant(params))
    end)

    {:noreply, state}
  end

  # The reply shape for a note door: the handler's `{:ok, data} | {:error, message, code}`
  # maps onto `Reply.ok/1` and `Reply.error/2` — one place, so the four doors cannot drift.
  defp reply_to_note(conn, msg, subject, fun) do
    Tracing.with_consumer_span(subject, Map.get(msg, :headers, []), fn ->
      response =
        case fun.(decode_body(msg.body)) do
          {:ok, data} -> Reply.ok(data)
          {:error, message, code} -> Reply.error(message, code)
        end

      reply_traced(conn, msg.reply_to, response)
    end)
  end

  defp with_default_tenant(params) do
    Map.put(params, "tenant_id", extract_tenant_id(params))
  end

  @impl true
  def handle_info({:msg, %{topic: "ops.deploy.complete", body: body} = msg}, state) do
    Tracing.with_consumer_span(
      "ops.deploy.complete",
      Map.get(msg, :headers, []),
      fn ->
        case Decoder.decode(body) do
          {:ok, decoded} ->
            handle_deploy_complete(decoded)

          {:error, reason} ->
            Logger.warning("Failed to decode deploy complete message: #{inspect(reason)}")
        end
      end
    )

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    topic = msg.topic
    reply_to = Map.get(msg, :reply_to)

    next_state =
      Tracing.with_consumer_span(topic, Map.get(msg, :headers, []), fn ->
        try do
          dispatch_message(msg, topic, reply_to, state)
        rescue
          e -> refuse_raised(msg, state, e)
        catch
          kind, reason -> refuse_raised(msg, state, {kind, reason})
        end
      end)

    {:noreply, next_consumer_state(next_state, state)}
  end

  # `dispatch_message/4` answers someone else's message and has no state to hand back: its
  # branches end in `reply_traced/3` (-> `Gnat.pub/4`'s `:ok`) or, through the fallback clause,
  # in a Gossip handler (`Publisher.publish/2` -> `{:ok, subject}`). Both are receipts for the
  # reply just sent, and either one used to become the GenServer state — so the NEXT request
  # died on `state.conn`. On 2026-12-17 that was the whole read-path flap: every answered
  # write poisoned the consumer with `:ok` or `{:ok, "gossip.social.reply"}`, and the read
  # that followed it crashed.
  #
  # Take the value only when a branch actually returns a state, so a future branch that does
  # get honoured, and no branch can ever silence the consumer for the messages after it.
  defp next_consumer_state(%{conn: _} = next_state, _state), do: next_state
  defp next_consumer_state(_receipt, state), do: state

  # Read by the guard below, so it must be defined above it: an attribute is expanded where the
  # `def` that mentions it is written, not where the attribute finally lands.
  @goal_request_subjects ["gtd.goal.list", "gtd.goal.status", "gtd.goal.plan", "gtd.goal.cancel"]

  defp dispatch_message(msg, "gtd.task.create", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_task_create_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.task.update", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_task_update_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.task.complete", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_task_complete_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.task.command.delete", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_task_delete_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.project.create", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_project_create_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.project.update", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_project_update_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gtd.project.list", reply_to, state)
       when is_binary(reply_to) and reply_to != "" do
    handle_project_list_request(msg, reply_to, state)
  end

  defp dispatch_message(msg, "gossip.intent.proposed", _reply_to, _state) do
    handle_gossip_message(msg, :intent_proposed)
  end

  defp dispatch_message(msg, "gossip.social.invite", _reply_to, _state) do
    handle_gossip_message(msg, :social_invite)
  end

  defp dispatch_message(msg, "gossip.poll.broadcast", _reply_to, _state) do
    handle_gossip_message(msg, :poll_broadcast)
  end

  defp dispatch_message(msg, "synapse.army_general.poll.broadcast", _reply_to, _state) do
    handle_gtd_poll_broadcast(msg)
  end

  defp dispatch_message(msg, topic, reply_to, state)
       when topic in @goal_request_subjects and is_binary(reply_to) and reply_to != "" do
    reply_traced(state.conn, reply_to, goal_request_answer(topic, msg.body))
  end

  defp dispatch_message(msg, topic, _reply_to, state) do
    Logger.debug("Received NATS message on subject: #{topic}")

    # The handler answers someone else's message and has no state of its own to return;
    # without this line its publish result would be handed back as the next state.
    handle_fallback_message(msg, topic)
    state
  end

  defp handle_fallback_message(msg, topic) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        route_message(decoded_message)

      {:error, reason} ->
        Logger.warning("Failed to decode message from #{topic}: #{inspect(reason)}")
    end
  end

  defp handle_gossip_message(msg, type) do
    case Jason.decode(msg.body) do
      {:ok, decoded} ->
        case type do
          :intent_proposed -> BotArmyGtd.Gossip.handle_intent_proposed(decoded)
          :social_invite -> BotArmyGtd.Gossip.handle_social_invite(decoded)
          :poll_broadcast -> BotArmyGtd.Gossip.handle_poll_broadcast(decoded)
        end

      {:error, reason} ->
        Logger.warning("Failed to decode gossip message from #{msg.topic}: #{inspect(reason)}")
    end
  end

  defp handle_gtd_poll_broadcast(msg) do
    case Jason.decode(msg.body) do
      {:ok, decoded} ->
        BotArmyGtd.Gossip.handle_gtd_poll_broadcast(decoded)

      {:error, reason} ->
        Logger.warning("Failed to decode GTD poll broadcast: #{inspect(reason)}")
    end
  end

  defp handle_task_create_request(msg, reply_to, state) do
    case BotArmyGtd.NATS.RequestBody.decode(msg.body) do
      {:ok, decoded_message} ->
        process_task_create(decoded_message, reply_to, state)

      {:error, reason} ->
        error_response =
          DecodeError.reply("gtd.task.create", reason,
            received: msg.body,
            door: "bridge.task.create",
            payload: ~s({"title": "…", "description": "…", "priority": "…", "context": "…"})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  defp process_task_create(decoded_message, reply_to, state) do
    case TaskHandler.handle_create(decoded_message) do
      {:ok, task} ->
        response = Reply.ok(%{"task_id" => task["id"], "task" => task})
        reply_traced(state.conn, reply_to, response)

      {:error, reason} ->
        error_response = Reply.error(inspect(reason), :create_failed)
        reply_traced(state.conn, reply_to, error_response)
    end
  end

  # A delete that answers `ok` without the store's own word is a claim, not a receipt.
  # On air 2026-12-10 this subject applied the delete and answered nothing at all: it had
  # no request handler, so it fell through to the fire-and-forget route and the caller
  # could not tell a success from a timeout.
  defp handle_task_delete_request(msg, reply_to, state) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        case TaskHandler.handle_delete(decoded_message) do
          :ok ->
            reply_traced(state.conn, reply_to, Reply.ok(DeleteReceipt.reply(decoded_message)))

          {:error, %{code: code, reasoning: reason}} ->
            reply_traced(state.conn, reply_to, Reply.error("#{code}: #{reason}", :delete_refused))

          {:error, reason} ->
            reply_traced(state.conn, reply_to, Reply.error(inspect(reason), :delete_failed))
        end

      {:error, reason} ->
        # The hint has to name a door that answers. `bridge.task.delete` was never
        # subscribed by the bridge (2026-12-12: /subsz on air listed task.create, list,
        # get, search, update, complete, checkout, checkin, active — no delete), so a
        # caller following this sentence got a 30 s timeout and concluded the house was
        # down. The bridge's delete is a status transition behind the confirm gate, and
        # the hint says so with the fields that gate needs.
        error_response =
          DecodeError.reply("gtd.task.command.delete", reason,
            received: msg.body,
            door: "bridge.task.update",
            payload: ~s({"task_id": "<uuid>", "status": "deleted", "confirmed": true})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  # An act door answers with the row it read back, or it does not answer `ok`. Both
  # write doors below share this so the two cannot drift into reporting different shapes
  # for the same guarantee.
  defp reply_write(conn, reply_to, decoded_message, fields) do
    {requested, _} = Enum.split_with(fields, fn {_field, value} -> not is_nil(value) end)
    expected = Map.new(requested)

    case WriteReceipt.artifact(decoded_message, Map.keys(fields), expected) do
      {:ok, artifact, extra} ->
        reply_traced(conn, reply_to, Reply.applied(artifact, data: extra || %{}))

      {:error, needs, reason} ->
        reply_traced(conn, reply_to, Reply.not_applied(needs, reason: reason))
    end
  end

  defp update_fields(decoded_message) do
    decoded_message
    |> Map.get("payload", %{})
    |> WriteReceipt.update_fields()
  end

  defp handle_task_update_request(msg, reply_to, state) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        case TaskHandler.handle_update(decoded_message) do
          :ok ->
            reply_write(state.conn, reply_to, decoded_message, update_fields(decoded_message))

          {:error, reason} ->
            error_response = Reply.error(inspect(reason), :update_failed)
            reply_traced(state.conn, reply_to, error_response)
        end

      {:error, reason} ->
        error_response =
          DecodeError.reply("gtd.task.update", reason,
            received: msg.body,
            door: "bridge.task.update",
            payload: ~s({"task_id": "<uuid>", "title": "…", "status": "…"})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  defp handle_task_complete_request(msg, reply_to, state) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        case TaskHandler.handle_complete(decoded_message) do
          :ok ->
            # The store's word for a completion is "completed"; reading it back is the
            # point, so the field list asks for it and asserts nothing.
            reply_write(state.conn, reply_to, decoded_message, %{"status" => nil})

          {:error, reason} ->
            error_response = Reply.error(inspect(reason), :complete_failed)
            reply_traced(state.conn, reply_to, error_response)
        end

      {:error, reason} ->
        error_response =
          DecodeError.reply("gtd.task.complete", reason,
            received: msg.body,
            door: "bridge.task.complete",
            payload: ~s({"task_id": "<uuid>"})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  defp handle_project_create_request(msg, reply_to, state) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        case ProjectHandler.handle_create(decoded_message) do
          {:ok, project} ->
            response =
              Reply.ok(%{"project_id" => project["id"], "project" => project})

            reply_traced(state.conn, reply_to, response)

          {:error, reason} ->
            error_response = Reply.error(inspect(reason), :create_failed)
            reply_traced(state.conn, reply_to, error_response)

          other ->
            Logger.warning("Unexpected return value from handle_create: #{inspect(other)}")

            error_response =
              Reply.error(
                "Internal error: unexpected handler response",
                :internal_error
              )

            reply_traced(state.conn, reply_to, error_response)
        end

      {:error, reason} ->
        error_response =
          DecodeError.reply("gtd.project.create", reason,
            received: msg.body,
            door: "bridge.project.create",
            payload: ~s({"name": "…", "description": "…", "area": "…", "labels": []})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  defp handle_project_update_request(msg, reply_to, state) do
    case Decoder.decode(msg.body) do
      {:ok, decoded_message} ->
        case ProjectHandler.handle_update(decoded_message) do
          {:ok, project} ->
            response =
              Reply.ok(%{"project_id" => project["id"], "project" => project})

            reply_traced(state.conn, reply_to, response)

          {:error, reason} ->
            error_response = Reply.error(inspect(reason), :update_failed)
            reply_traced(state.conn, reply_to, error_response)

          other ->
            Logger.warning("Unexpected return value from handle_update: #{inspect(other)}")

            error_response =
              Reply.error(
                "Internal error: unexpected handler response",
                :internal_error
              )

            reply_traced(state.conn, reply_to, error_response)
        end

      {:error, reason} ->
        error_response =
          DecodeError.reply("gtd.project.update", reason,
            received: msg.body,
            door: "bridge.project.update",
            payload: ~s({"project_id": "<uuid>", "name": "…", "status": "…"})
          )

        reply_traced(state.conn, reply_to, error_response)
    end
  end

  # What a project list request asks for, read out of the body without touching a store.
  #
  # `status` is read, because it was documented and accepted and then ignored: a caller asking
  # for the active projects got the archive too, and could not tell that from a board that had
  # more projects than it thought. An unknown status is refused rather than dropped, since a
  # filter that silently does nothing is the defect this replaced.
  @project_statuses ~w(active archived completed)

  @doc """
  Reads a `gtd.project.list` body into `{:ok, %{tenant_id:, status:}}` or `{:error, message}`.

  Public so the parsing is assertable without a broker: the defect here was a filter that
  never reached the store, and that is a fact about this function, not about NATS.
  """
  def project_list_query(body) when is_binary(body) do
    default_tenant = Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

    case Decoder.decode(body) do
      {:ok, %{} = decoded} ->
        payload = if is_map(decoded["payload"]), do: decoded["payload"], else: decoded
        tenant_id = decode_tenant(payload, decoded, default_tenant)

        case payload["status"] do
          nil ->
            {:ok, %{tenant_id: tenant_id, status: nil}}

          status when status in @project_statuses ->
            {:ok, %{tenant_id: tenant_id, status: status}}

          other ->
            {:error, unknown_project_status(other)}
        end

      _unreadable ->
        {:ok, %{tenant_id: default_tenant, status: nil}}
    end
  end

  defp decode_tenant(payload, decoded, default) do
    case payload["tenant_id"] || decoded["tenant_id"] do
      tid when is_binary(tid) and tid != "" -> tid
      _ -> default
    end
  end

  defp unknown_project_status(status) do
    "status #{inspect(status)} is not one this bot knows. Send one of " <>
      "#{Enum.join(@project_statuses, ", ")}, or omit it to list every project."
  end

  defp handle_project_list_request(msg, reply_to, state) do
    project_store = Application.get_env(:bot_army_gtd, :project_store, BotArmyGtd.ProjectStore)

    response =
      case project_list_query(msg.body) do
        {:ok, %{tenant_id: tenant_id, status: status}} ->
          filters = if status, do: %{"status" => status}, else: %{}

          case project_store.list(tenant_id, filters) do
            {:ok, projects} ->
              # The filter is echoed so a caller can tell an empty result from an ignored
              # argument: `status: "archived"` with nothing in it is an answer, and this is
              # how the reply says which question it answered.
              Reply.ok(%{"projects" => projects, "status" => status})

            {:error, _reason} ->
              Reply.error("the project list could not be read", :list_failed)
          end

        {:error, message} ->
          Reply.error(message, :unknown_status)
      end

    reply_traced(state.conn, reply_to, response)
  end

  # Deploy event integration

  defp handle_deploy_complete(message) do
    payload = message["payload"] || %{}
    bot = payload["bot"]
    status = payload["status"]
    error = payload["error"]

    if is_nil(bot) do
      Logger.warning("[DeployConsumer] ops.deploy.complete missing bot name")
      :ok
    else
      case status do
        "success" ->
          Logger.info("[DeployConsumer] Deploy succeeded for #{bot}, completing waiting task")
          complete_waiting_task(bot)
          schedule_post_deploy_verification(bot, payload["version"])

        "failure" ->
          Logger.info("[DeployConsumer] Deploy failed for #{bot}, creating incident task")
          create_incident_task(bot, error)

        _ ->
          Logger.warning("[DeployConsumer] Unknown deploy status: #{status}")
      end
    end
  end

  defp complete_task_by_id(task_id, task_store, tenant_id, bot) do
    case task_store.complete(tenant_id, task_id) do
      {:ok, _} ->
        Logger.info("[DeployConsumer] Completed waiting task #{task_id} for #{bot}")

      {:error, reason} ->
        Logger.error("[DeployConsumer] Failed to complete task #{task_id}: #{inspect(reason)}")
    end
  end

  defp complete_waiting_task(bot) do
    task_store = Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)
    tenant_id = Application.get_env(:bot_army_gtd, :default_tenant_id, "default")

    filters = %{"status" => "active"}

    case task_store.list(tenant_id, filters) do
      {:ok, tasks} ->
        match =
          Enum.find(tasks, fn t ->
            t["title"] == bot and t["context"] == "waiting"
          end)

        if match do
          complete_task_by_id(match["id"], task_store, tenant_id, bot)
        else
          Logger.debug("[DeployConsumer] No waiting task found for #{bot}")
        end

      {:error, reason} ->
        Logger.error("[DeployConsumer] Failed to list tasks: #{inspect(reason)}")
    end
  end

  defp create_incident_task(bot, error) do
    task_store = Application.get_env(:bot_army_gtd, :task_store, BotArmyGtd.TaskStore)

    description =
      if error do
        "Deploy of #{bot} failed with error:\n\n#{error}\n\nCheck Jenkins logs at http://localhost:18080/job/Ergon%20Automation%20Labs/job/ergon-#{bot}/"
      else
        "Deploy of #{bot} failed. Check Jenkins logs at http://localhost:18080/job/Ergon%20Automation%20Labs/job/ergon-#{bot}/"
      end

    payload = %{
      "title" => "[INCIDENT] #{bot} deploy failed",
      "description" => description,
      "context" => "next",
      "priority" => "high",
      "labels" => ["incident", "deploy", bot],
      "status" => "active"
    }

    case task_store.create(payload) do
      {:ok, _} ->
        Logger.info("[DeployConsumer] Created incident task for #{bot} deploy failure")

      {:error, reason} ->
        Logger.error("[DeployConsumer] Failed to create incident task: #{inspect(reason)}")
    end
  end

  defp schedule_post_deploy_verification(bot, version) when is_binary(bot) do
    # Give the bot 5 seconds to register with the registry after restart
    Process.send_after(self(), {:verify_deploy, bot, version || "unknown"}, 5_000)
  end

  defp schedule_post_deploy_verification(_, _), do: :ok

  defp parse_search_params(body) do
    case Jason.decode(body) do
      {:ok, params} ->
        tid = extract_tenant_id_or_default(params["tenant_id"])
        q = params["query"] || ""
        f = Map.get(params, "filters", %{})

        p = %{
          "limit" => min(params["limit"] || 50, 500),
          "offset" => params["offset"] || 0,
          "sort" => params["sort"],
          "order" => params["order"]
        }

        {tid, q, f, p}

      _ ->
        {Application.get_env(:bot_army_gtd, :default_tenant_id, "default"), "", %{},
         %{"limit" => 50, "offset" => 0}}
    end
  end

  defp extract_tenant_id_or_default(tenant_id) when is_binary(tenant_id) and tenant_id != "" do
    tenant_id
  end

  defp extract_tenant_id_or_default(_) do
    Application.get_env(:bot_army_gtd, :default_tenant_id, "default")
  end

  defp subscribe_all(_conn, [], _why), do: []

  defp subscribe_all(conn, subjects, why) do
    subjects
    |> Enum.map(fn subject ->
      case Gnat.sub(conn, self(), subject) do
        {:ok, sid} ->
          Logger.info("GTD consumer subscribed to #{subject} (#{why})")
          %{subject: subject, sid: sid}

        {:error, reason} ->
          Logger.error("Failed to subscribe to #{subject}: #{inspect(reason)}")
          nil
      end
    end)
    |> Enum.filter(&(not is_nil(&1)))
  end

  defp unsubscribe_all(_conn, []), do: :ok

  defp unsubscribe_all(conn, subscriptions) do
    Enum.each(subscriptions, fn %{subject: subject, sid: sid} ->
      Logger.warning("GTD consumer unsubscribed from #{subject} (no longer leader)")

      try do
        Gnat.unsub(conn, sid)
      catch
        kind, reason ->
          Logger.error(
            "Failed to unsubscribe from #{subject}: #{inspect(kind)} #{inspect(reason)}"
          )
      end
    end)
  end

  defp refuse_raised(msg, state, exception) do
    Logger.error("[NATS] Consumer raised exception on #{msg.topic}: #{inspect(exception)}")

    if msg.reply_to do
      response =
        Reply.error(
          "the door is alive, the handler was not: #{inspect(exception)}",
          :handler_raised
        )

      reply_traced(state.conn, msg.reply_to, response)
    end

    # The caller of this function keeps the return value as the consumer state, and
    # `reply_traced/3` answers with `Gnat.pub/4`'s `:ok`.
    state
  end

  # Every request this consumer answers goes out here, so this is the one place a reply
  # can be held to the size the broker will accept. Measured 2026-12-17: a door answered
  # with a frame over `max_payload`, NATS closed the whole connection with
  # `-ERR 'Maximum Payload Violation'`, and every in-flight request died with it — roughly
  # every 30 minutes. `Connection.reply/4` refuses such a frame and answers the caller
  # with `payload_too_large` instead, naming the byte count and the budget.
  defp reply_traced(conn, reply_to, body) do
    if conn do
      headers = Tracing.inject_trace_context([])
      Connection.reply(conn, reply_to, body, headers: headers)
    end
  end

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, params} -> params
      {:error, _} -> %{}
    end
  end

  defp decode_body(body) when is_map(body), do: body
  defp decode_body(_), do: %{}

  @impl true
  # Leader election promoted or demoted this node: subscribe/unsubscribe to match.
  # A standby must not be a responder for any GTD subject (see @gtd_subjects).
  def handle_info({:role_changed, role}, state) do
    is_leader? = role == :primary

    case state.conn do
      nil ->
        # Not connected yet — handle_continue(:connect, ...) reads the role itself.
        {:noreply, state}

      conn ->
        Logger.warning("[Consumer] GTD role is now #{role}; reconciling subscriptions")

        removed = subjects_to_unsubscribe(is_leader?, state.subscriptions)
        unsubscribe_all(conn, removed)

        kept = Enum.reject(state.subscriptions, &(&1 in removed))
        already = Enum.map(state.subscriptions, & &1.subject)

        added = subscribe_all(conn, subjects_to_subscribe(is_leader?, already), role)

        {:noreply, %{state | subscriptions: kept ++ added}}
    end
  end

  def handle_info({:nats, :disconnected}, state) do
    next_attempt = state.reconnect_attempt + 1
    delay = BotArmyLibraryRuntime.NATS.Connection.calculate_backoff(state.reconnect_attempt, 1000)

    Logger.warning(
      "Disconnected from NATS, will attempt to reconnect in #{delay}ms (attempt #{next_attempt})"
    )

    Process.send_after(self(), :reconnect, delay)

    # Keep `subscriptions`: those sids are what the next connect drops before it
    # re-subscribes, so a status flap cannot stack a second copy of every subject
    # on the same connection. Only `conn` is cleared (it may be gone).
    {:noreply, %{state | conn: nil, reconnect_attempt: next_attempt}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("Connected to NATS, re-subscribing")
    {:noreply, %{state | reconnect_attempt: 0}, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    Logger.info("Attempting to reconnect to NATS")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:verify_deploy, bot, version}, state) do
    Task.start(fn ->
      case BotArmyGtd.ReviewEngine.verify_deploy(bot, version) do
        {:ok, %{"healthy" => true}} ->
          Logger.info("[PostDeploy] ✅ #{bot} v#{version} verified healthy")

        {:ok, result} ->
          Logger.warning("[PostDeploy] ⚠️ #{bot} v#{version} verification: #{inspect(result)}")

        _ ->
          Logger.warning(
            "[PostDeploy] #{bot} v#{version} verification returned unexpected result"
          )
      end
    end)

    {:noreply, state}
  end

  # A request that names no task is refused by name, in the fleet's shape, not in this door's
  # own words: `code: "missing_fields"`, a `missing` list, and an `origin` for whoever asked.
  defp build_task_get_response(_task_store, _tenant_id, task_id)
       when task_id in [nil, ""] do
    refuse_missing("gtd.task.get", %{"task_id" => task_id})
  end

  defp build_task_get_response(task_store, tenant_id, task_id) do
    case task_store.get(tenant_id, task_id) do
      {:ok, task} ->
        Reply.ok(%{"task" => task})

      {:error, reason} ->
        Reply.error(inspect(reason), :not_found)
    end
  end

  # The three doors on this bot that cannot answer without a field, in one table. It grows door
  # by door; a subject with no row is answered exactly as before, so a partial table cannot
  # refuse a door it has not been taught about.
  @requires %{
    "gtd.task.get" => ["task_id"],
    "gtd.task.checkout" => ["task_id", "agent_id"],
    "gtd.task.checkin" => ["task_id", "agent_id"]
  }

  # The four `gtd.goal.*` handlers RETURN their answer (`{:ok, response}`) and expect the caller
  # to publish it — they were written for the event path, where the return value is discarded.
  # On 2026-12-14 that made two advertised request doors silent for twelve hours: the log shows
  # `Plans listed: … count=0` at the instant the request arrived, and the caller got nothing,
  # because the fallback dispatch handed the message to the handler and dropped the return. A
  # door that computes an answer and throws it away looks exactly like a door that is down.
  @doc false
  # Public so a test can ask one of these doors without a broker. Always returns the reply binary
  # the consumer publishes: a caller that asked is owed an answer even when the handler refused.
  #
  # The handlers' own refusals go out as `publish_error/5` EVENTS, which nobody who asked is
  # listening to — measured 2026-12-14: `gtd.goal.status` with an unknown plan_id ran, logged
  # `Plan not found`, published an error event, and left the caller on the line for 15 s.
  def goal_request_answer(topic, body) when is_binary(body) do
    handler =
      case topic do
        "gtd.goal.list" -> &PlanHandler.handle_goal_list/1
        "gtd.goal.status" -> &PlanHandler.handle_goal_status/1
        "gtd.goal.plan" -> &PlanHandler.handle_goal_plan/1
        "gtd.goal.cancel" -> &PlanHandler.handle_goal_cancel/1
      end

    case Decoder.decode(body) do
      {:ok, decoded} ->
        case handler.(decoded) do
          {:ok, response} -> Reply.ok(response)
          {:error, reason} -> goal_refusal(topic, reason)
        end

      {:error, reason} ->
        Reply.error(
          "#{topic} needs a message envelope before its handler can read it; missing: #{missing_envelope_fields(reason)}",
          :invalid_request
        )
    end
  end

  # The fleet's refusal shape where the reason names a field, and a sentence naming the door and
  # what it decided otherwise. Never a bare `:not_found`: a caller has to be able to act on it.
  defp goal_refusal(topic, {:missing_field, field}) do
    Reply.missing_fields(topic, [field], [field])
  end

  defp goal_refusal(topic, reason) do
    Reply.error("#{topic} could not answer: #{inspect(reason)}", :request_failed)
  end

  defp missing_envelope_fields({:missing_required_fields, fields}) when is_list(fields),
    do: Enum.join(fields, ", ")

  defp missing_envelope_fields(reason), do: inspect(reason)

  @doc false
  # Public so a test can read the refusal a converted door answers without a broker: a reply
  # built here, published by `reply_traced/3`.
  def refuse_missing(subject, params) do
    required = Requirements.required(@requires, subject)
    Requirements.refuse(subject, required, Requirements.missing(params, required))
  end

  # The `else` of a `with` cannot see what the `with` bound, so the payload is read once more.
  # A body that will not decode has no fields to name — and no field to blame either.
  defp payload_or_empty(body) do
    case Jason.decode(body) do
      {:ok, %{"payload" => params}} when is_map(params) -> params
      {:ok, params} when is_map(params) -> params
      _ -> %{}
    end
  end

  # --- Task checkout helpers ---

  alias BotArmyGtd.Repo
  alias BotArmyGtd.Schemas.TaskCheckout

  defp handle_task_checkout(body) do
    with {:ok, envelope} <- Jason.decode(body),
         params when is_map(params) <- envelope["payload"],
         task_id when is_binary(task_id) and task_id != "" <- params["task_id"],
         agent_id when is_binary(agent_id) and agent_id != "" <- params["agent_id"] do
      agent_type = Map.get(params, "agent_type", "unknown")

      metadata =
        Map.get(params, "metadata", %{"repo" => params["repo"], "branch" => params["branch"]})

      now = DateTime.utc_now()

      # Check if already checked out
      existing =
        Repo.one(
          from(c in TaskCheckout,
            where: c.task_id == ^task_id and is_nil(c.checked_in_at),
            order_by: [desc: c.checked_out_at],
            limit: 1
          )
        )

      cond do
        is_nil(existing) ->
          checkout = %TaskCheckout{
            task_id: task_id,
            agent_id: agent_id,
            agent_type: agent_type,
            checked_out_at: now,
            metadata: metadata
          }

          case Repo.insert(checkout) do
            {:ok, _record} ->
              Reply.ok(%{"status" => "checked_out", "task_id" => task_id, "agent_id" => agent_id})

            {:error, changeset} ->
              Reply.error("Checkout failed: #{inspect(changeset.errors)}", :db_error)
          end

        existing.agent_id == agent_id ->
          # Same agent — extend checkout (update timestamp)
          Repo.update!(Ecto.Changeset.change(existing, checked_out_at: now))
          Reply.ok(%{"status" => "extended", "task_id" => task_id, "agent_id" => agent_id})

        true ->
          # Different agent — conflict
          Reply.error(
            "Task #{task_id} already checked out by #{existing.agent_id} (#{existing.agent_type}) at #{existing.checked_out_at}",
            :conflict
          )
      end
    else
      _ ->
        refuse_missing("gtd.task.checkout", payload_or_empty(body))
    end
  end

  defp handle_task_checkin(body) do
    with {:ok, envelope} <- Jason.decode(body),
         params when is_map(params) <- envelope["payload"],
         task_id when is_binary(task_id) and task_id != "" <- params["task_id"],
         agent_id when is_binary(agent_id) and agent_id != "" <- params["agent_id"] do
      force = Map.get(params, "force", false)

      now = DateTime.utc_now()

      existing =
        Repo.one(
          from(c in TaskCheckout,
            where: c.task_id == ^task_id and is_nil(c.checked_in_at),
            order_by: [desc: c.checked_out_at],
            limit: 1
          )
        )

      cond do
        is_nil(existing) ->
          Reply.error("Task #{task_id} is not checked out", :not_found)

        existing.agent_id == agent_id or force == true ->
          Repo.update!(Ecto.Changeset.change(existing, checked_in_at: now))

          status = if force, do: "force_checked_in", else: "checked_in"
          Reply.ok(%{"status" => status, "task_id" => task_id, "agent_id" => agent_id})

        true ->
          Reply.error(
            "Task #{task_id} checked out by #{existing.agent_id}. Use force=true to override.",
            :conflict
          )
      end
    else
      _ ->
        refuse_missing("gtd.task.checkin", payload_or_empty(body))
    end
  end

  defp handle_task_checkout_query(body) do
    case Jason.decode(body) do
      {:ok, envelope} ->
        params = envelope["payload"] || %{}
        task_id = params["task_id"]
        agent_id = params["agent_id"]

        cond do
          is_binary(task_id) and task_id != "" ->
            checkout =
              Repo.one(
                from(c in TaskCheckout,
                  where: c.task_id == ^task_id and is_nil(c.checked_in_at),
                  order_by: [desc: c.checked_out_at],
                  limit: 1
                )
              )

            if checkout do
              Reply.ok(%{
                "checked_out" => true,
                "task_id" => checkout.task_id,
                "agent_id" => checkout.agent_id,
                "agent_type" => checkout.agent_type,
                "checked_out_at" => DateTime.to_iso8601(checkout.checked_out_at),
                "metadata" => checkout.metadata
              })
            else
              Reply.ok(%{"checked_out" => false, "task_id" => task_id})
            end

          is_binary(agent_id) and agent_id != "" ->
            checkouts =
              Repo.all(
                from(c in TaskCheckout,
                  where: c.agent_id == ^agent_id and is_nil(c.checked_in_at),
                  order_by: [desc: c.checked_out_at]
                )
              )

            Reply.ok(%{
              "agent_id" => agent_id,
              "checked_out_count" => length(checkouts),
              "checkouts" =>
                Enum.map(checkouts, fn c ->
                  %{
                    "task_id" => c.task_id,
                    "agent_type" => c.agent_type,
                    "checked_out_at" => DateTime.to_iso8601(c.checked_out_at),
                    "metadata" => c.metadata
                  }
                end)
            })

          true ->
            # No filters — return all active checkouts
            checkouts =
              Repo.all(
                from(c in TaskCheckout,
                  where: is_nil(c.checked_in_at),
                  order_by: [desc: c.checked_out_at]
                )
              )

            Reply.ok(%{
              "total_active" => length(checkouts),
              "checkouts" =>
                Enum.map(checkouts, fn c ->
                  %{
                    "task_id" => c.task_id,
                    "agent_id" => c.agent_id,
                    "agent_type" => c.agent_type,
                    "checked_out_at" => DateTime.to_iso8601(c.checked_out_at),
                    "metadata" => c.metadata
                  }
                end)
            })
        end

      _ ->
        Reply.error("Invalid JSON body", :validation_error)
    end
  end

  defp extract_tenant_id_from_params(params) do
    case params["tenant_id"] do
      t when is_binary(t) and t != "" -> t
      _ -> Application.get_env(:bot_army_gtd, :default_tenant_id, "default")
    end
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.subscriptions != [] do
      deployment_status = Application.get_env(:bot_army_gtd, :deployment_status, "deployed")
      Registry.register("gtd", @subjects, @version, deployment_status)
      BotArmyGtd.Gossip.maybe_vote_on_heartbeat()
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end
end
