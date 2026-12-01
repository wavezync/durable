defmodule Durable.RunWritesTest do
  @moduledoc """
  How often a run writes its own row (issue #55). Every UPDATE copies the whole
  row, with its input, context and engine state, so a step's start and its
  result go in one write, and an ack that would change nothing isn't made.
  """
  use Durable.DataCase, async: false

  alias Durable.Config
  alias Durable.Executor
  alias Durable.Queue.Adapters.Postgres
  alias Durable.Storage.Schemas.WorkflowExecution

  defmodule OneStep do
    @moduledoc false
    use Durable

    workflow "one_step" do
      step :work, fn data ->
        run = Durable.TestRepo.get!(WorkflowExecution, Durable.Context.workflow_id())
        send(:run_writes_test, {:started_at, run.started_at})
        {:ok, data}
      end
    end
  end

  defmodule ThreeSteps do
    @moduledoc false
    use Durable
    use Durable.Helpers

    workflow "three_steps" do
      step :a, fn data ->
        send(:run_writes_test, {:ran, :a})
        {:ok, assign(data, :a, 1)}
      end

      step :b, fn data ->
        send(:run_writes_test, {:ran, :b})
        {:ok, assign(data, :b, get(data, :a) + 1)}
      end

      step :c, fn data ->
        send(:run_writes_test, {:ran, :c})
        {:ok, assign(data, :c, get(data, :b) + 1)}
      end
    end
  end

  setup do
    Process.register(self(), :run_writes_test)
    {:ok, config: Config.get(Durable)}
  end

  # Runs a claimed run as a worker does: claim, run, ack. Returns the rows of
  # the run's table that `fun` updated, from this process.
  defp run_row_updates(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:durable, :test_repo, :query],
      fn _event, _measure, meta, _ ->
        with true <- self() == me,
             true <-
               IO.iodata_to_binary(meta.query) =~ ~r/UPDATE "?durable"?\."?workflow_executions"?/,
             {:ok, %{num_rows: n}} <- meta.result do
          send(me, {:updated, n})
        end
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    count_updates(0)
  end

  defp count_updates(total) do
    receive do
      {:updated, n} -> count_updates(total + n)
    after
      0 -> total
    end
  end

  defp work!(config, id) do
    [job] = Postgres.fetch_jobs(config, "default", 1, "node-a")
    assert job.id == id
    Executor.execute_workflow(id, config, job.lock_token)
    :ok = Postgres.ack(config, id, job.lock_token)
  end

  test "a one-step run writes its row three times: claim, start, finish", %{config: config} do
    {:ok, id} = Durable.start(OneStep, %{"item" => 1})

    assert run_row_updates(fn -> work!(config, id) end) == 3

    # The start time is on the row before the step's body runs.
    assert_received {:started_at, %DateTime{}}
    run = Durable.TestRepo.get!(WorkflowExecution, id)
    assert run.status == :completed
    assert run.context == %{"item" => 1}
    assert run.started_at && run.completed_at && is_nil(run.locked_by)
  end

  test "each step after the first adds one write", %{config: config} do
    {:ok, id} = Durable.start(ThreeSteps, %{})

    assert run_row_updates(fn -> work!(config, id) end) == 5

    run = Durable.TestRepo.get!(WorkflowExecution, id)
    assert run.status == :completed
    assert run.context == %{"a" => 1, "b" => 2, "c" => 3}
  end

  test "an ack for a run that ended with its lock cleared writes nothing", %{config: config} do
    {:ok, id} = Durable.start(OneStep, %{})
    [job] = Postgres.fetch_jobs(config, "default", 1, "node-a")
    Executor.execute_workflow(id, config, job.lock_token)

    assert run_row_updates(fn -> :ok = Postgres.ack(config, id, job.lock_token) end) == 0
  end

  # A step's result waits for the run's next write. A worker that dies first
  # loses it from the run's row, but not from the step's: the run comes back
  # past the step without running it again.
  test "a worker lost after a step finishes doesn't run it again", %{config: config} do
    {:ok, id} = Durable.start(ThreeSteps, %{})
    [job] = Postgres.fetch_jobs(config, "default", 1, "node-a")

    worker =
      spawn(fn ->
        receive do
          :go -> Executor.execute_workflow(id, config, job.lock_token)
        end
      end)

    kill_when_step_completes(worker)
    send(worker, :go)
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 5_000
    assert_received {:ran, :a}

    lost = Durable.TestRepo.get!(WorkflowExecution, id)
    assert lost.status == :running and lost.current_step == "a"
    assert lost.context == %{}

    {1, _} =
      Durable.TestRepo.update_all(
        from(w in WorkflowExecution, where: w.id == ^id),
        set: [locked_at: DateTime.add(DateTime.utc_now(), -3_600, :second)]
      )

    {:ok, 1} = Postgres.recover_stale_locks(config, 300)
    [again] = Postgres.fetch_jobs(config, "default", 1, "node-b")
    Executor.execute_workflow(id, config, again.lock_token)

    refute_received {:ran, :a}
    assert_received {:ran, :b}
    assert_received {:ran, :c}

    run = Durable.TestRepo.get!(WorkflowExecution, id)
    assert run.status == :completed
    assert run.context == %{"a" => 1, "b" => 2, "c" => 3}
  end

  # Killed just after it writes a step row's end.
  defp kill_when_step_completes(worker) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:durable, :test_repo, :query],
      fn _event, _measure, meta, _ ->
        if self() == worker and
             IO.iodata_to_binary(meta.query) =~ ~r/^UPDATE "durable"\."step_executions"/ and
             "completed" in meta.params do
          Process.exit(self(), :kill)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end
end
