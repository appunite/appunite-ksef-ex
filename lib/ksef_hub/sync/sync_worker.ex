defmodule KsefHub.Sync.SyncWorker do
  @moduledoc """
  Oban worker that syncs invoices from KSeF for a specific company.
  Dispatched by SyncDispatcher for each company with an active credential.
  """

  use Oban.Worker, queue: :sync, max_attempts: 3

  # Hard cap on one sync run so a stuck job cannot hold the single-concurrency
  # sync queue. Enforced inside perform/1 (not via Oban's timeout/1) so the
  # `after` block still clears the "running" state. Must stay below the
  # Lifeline `rescue_after` window; long enough for a first 89-day import.
  @sync_timeout_ms :timer.minutes(45)

  require Logger

  alias KsefHub.Credentials
  alias KsefHub.Invoices
  alias KsefHub.KsefClient.{Authenticator, TokenManager}
  alias KsefHub.Sync.{Checkpoint, Checkpoints, InvoiceFetcher}

  @doc """
  Syncs invoices from KSeF for a single company.

  Expects `%{"company_id" => uuid}` in the job args. Loads the company's
  credential and certificate, obtains (or re-authenticates for) a KSeF access
  token, then fetches income and expense invoices.

  Returns `:ok` on success, `{:cancel, reason}` for permanent failures
  (missing credential/certificate), or `{:error, reason}` for retryable failures.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"company_id" => company_id}} = job) do
    broadcast_sync_running(company_id, true)

    try do
      run_with_timeout(job, company_id)
    after
      broadcast_sync_running(company_id, false)
    end
  end

  # Legacy: support jobs without company_id (backward compat during migration)
  def perform(%Oban.Job{}) do
    Logger.info("Sync skipped: job missing company_id arg")
    :ok
  end

  @spec run_with_timeout(Oban.Job.t(), Ecto.UUID.t()) ::
          :ok | {:cancel, term()} | {:error, term()}
  defp run_with_timeout(job, company_id) do
    task = Task.async(fn -> capture(fn -> do_perform(job, company_id) end) end)

    case Task.yield(task, @sync_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, result}} ->
        result

      {:ok, {:raised, kind, reason, stacktrace}} ->
        # Re-raise in the job process so Oban records the failure and retries,
        # after perform/1's `after` block has had the chance to clear the state.
        :erlang.raise(kind, reason, stacktrace)

      nil ->
        Logger.error("Sync timed out for company #{company_id} after #{@sync_timeout_ms}ms")
        store_meta(job, %{"error" => "sync_timeout"})
        {:error, :sync_timeout}

      {:exit, reason} ->
        {:error, {:sync_crashed, reason}}
    end
  end

  # Catches failures inside the linked task so it exits normally; an abnormal
  # exit would propagate to the job process and skip perform/1's cleanup.
  @spec capture((-> result)) :: {:ok, result} | {:raised, atom(), term(), list()}
        when result: term()
  defp capture(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  @spec do_perform(Oban.Job.t(), Ecto.UUID.t()) ::
          :ok | {:cancel, term()} | {:error, term()}
  defp do_perform(job, company_id) do
    with {:ok, credential} <- load_active_credential(company_id),
         :ok <- verify_owner_certificate(company_id),
         {:ok, access_token} <- get_access_token(company_id) do
      result =
        access_token
        |> sync_all_types(credential.nip, company_id, job)
        |> handle_sync_result(credential)

      # Terminate the KSeF session only after the entire workflow succeeds.
      # On failure, keep the session alive so Oban retries can reuse the token.
      if result == :ok, do: terminate_session_safely(access_token, company_id)

      result
    else
      {:error, :no_credential} ->
        Logger.warning(
          "Sync skipped for company #{company_id}: no active credential configured (create one in the UI)"
        )

        store_meta(job, %{"error" => "no_credential"})
        {:cancel, :no_credential}

      {:error, :no_certificate} ->
        Logger.warning(
          "Sync skipped for company #{company_id}: no owner certificate uploaded (upload one in the UI)"
        )

        store_meta(job, %{"error" => "no_certificate"})
        {:cancel, :no_certificate}

      {:error, {:reauth_failed, reason}} ->
        nip = lookup_company_nip(company_id)

        Logger.error(
          "Sync failed for company #{company_id} (NIP #{nip}): re-authentication failed: #{inspect(reason)}"
        )

        store_meta(job, %{"error" => "reauth_failed: #{inspect(reason)}"})
        {:error, {:reauth_failed, reason}}

      {:error, reason} ->
        nip = lookup_company_nip(company_id)
        Logger.error("Sync failed for company #{company_id} (NIP #{nip}): #{inspect(reason)}")
        store_meta(job, %{"error" => inspect(reason)})
        {:error, reason}
    end
  end

  @spec load_active_credential(Ecto.UUID.t()) ::
          {:ok, Credentials.Credential.t()} | {:error, :no_credential}
  defp load_active_credential(company_id) do
    case Credentials.get_active_credential(company_id) do
      nil -> {:error, :no_credential}
      cred -> {:ok, cred}
    end
  end

  @spec verify_owner_certificate(Ecto.UUID.t()) :: :ok | {:error, :no_certificate}
  defp verify_owner_certificate(company_id) do
    case Credentials.get_certificate_for_company(company_id) do
      nil -> {:error, :no_certificate}
      _cert -> :ok
    end
  end

  @spec handle_sync_result(
          {:ok, :full} | {:ok, :partial, map()} | {:error, term()},
          Credentials.Credential.t()
        ) :: :ok | {:error, term()}
  defp handle_sync_result({:ok, :full}, credential) do
    case Credentials.update_last_sync(credential) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:last_sync_update_failed, reason}}
    end
  end

  # A rate-limited type was skipped (its checkpoint did not advance): fail the
  # job so Oban retries it instead of waiting for the next dispatcher run.
  defp handle_sync_result(
         {:ok, :partial, %{failed: {_type, {:rate_limited, _} = reason}}},
         _credential
       ),
       do: {:error, reason}

  defp handle_sync_result({:ok, :partial, _details}, _credential), do: :ok
  defp handle_sync_result({:error, reason}, _credential), do: {:error, reason}

  @spec get_access_token(Ecto.UUID.t()) :: {:ok, String.t()} | {:error, term()}
  defp get_access_token(company_id) do
    case TokenManager.ensure_access_token(company_id) do
      {:ok, token} -> {:ok, token}
      {:error, :reauth_required} -> attempt_reauth(company_id)
      error -> error
    end
  end

  @permanent_reauth_errors [:no_credential, :no_certificate]

  @spec attempt_reauth(Ecto.UUID.t()) :: {:ok, String.t()} | {:error, term()}
  defp attempt_reauth(company_id) do
    Logger.info("Attempting XADES re-authentication for company #{company_id}")

    case Authenticator.authenticate_and_store(company_id) do
      {:ok, access_token} -> {:ok, access_token}
      {:error, reason} when reason in @permanent_reauth_errors -> {:error, reason}
      {:error, reason} -> {:error, {:reauth_failed, reason}}
    end
  end

  @spec sync_all_types(String.t(), String.t(), Ecto.UUID.t(), Oban.Job.t()) ::
          {:ok, :full} | {:ok, :partial, map()} | {:error, term()}
  defp sync_all_types(access_token, nip, company_id, job) do
    income_result = sync_type(access_token, :income, nip, company_id)
    expense_result = sync_type(access_token, :expense, nip, company_id)

    case {income_result, expense_result} do
      {{:ok, ic, if_}, {:ok, ec, ef}} ->
        handle_both_succeeded(company_id, job, ic, if_, ec, ef)

      {{:ok, ic, if_}, {:error, reason}} ->
        Logger.error(
          "Expense sync failed for company #{company_id}: #{inspect(reason)} (#{ic} income invoices synced)"
        )

        meta = %{
          "income_count" => ic,
          "error" => inspect(reason),
          "failed_type" => "expense"
        }

        meta = if if_ > 0, do: Map.put(meta, "income_failed", if_), else: meta
        store_meta(job, meta)

        # Already stored invoices are skipped by the fetcher, so link their
        # corrections here as well, not only when both types succeed.
        link_corrections(company_id)

        {:ok, :partial, %{succeeded: :income, failed: {:expense, reason}}}

      {{:error, reason}, {:ok, ec, ef}} ->
        Logger.error(
          "Income sync failed for company #{company_id}: #{inspect(reason)} (#{ec} expense invoices synced)"
        )

        meta = %{
          "expense_count" => ec,
          "error" => inspect(reason),
          "failed_type" => "income"
        }

        meta = if ef > 0, do: Map.put(meta, "expense_failed", ef), else: meta
        store_meta(job, meta)

        # Already stored invoices are skipped by the fetcher, so link their
        # corrections here as well, not only when both types succeed.
        link_corrections(company_id)

        {:ok, :partial, %{succeeded: :expense, failed: {:income, reason}}}

      {{:error, income_reason}, {:error, expense_reason}} ->
        Logger.error(
          "Both syncs failed for company #{company_id} — income: #{inspect(income_reason)}, expense: #{inspect(expense_reason)}"
        )

        store_meta(job, %{
          "income_error" => inspect(income_reason),
          "expense_error" => inspect(expense_reason)
        })

        {:error, {income_reason, expense_reason}}
    end
  end

  @spec handle_both_succeeded(
          Ecto.UUID.t(),
          Oban.Job.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, :full} | {:ok, :partial, map()}
  defp handle_both_succeeded(company_id, job, ic, if_, ec, ef) do
    total_failed = if_ + ef

    if total_failed > 0 do
      Logger.warning(
        "Sync complete for company #{company_id}: #{ic} income, #{ec} expense invoices (#{total_failed} failed downloads)"
      )
    else
      Logger.info("Sync complete for company #{company_id}: #{ic} income, #{ec} expense invoices")
    end

    meta = %{"income_count" => ic, "expense_count" => ec}

    meta =
      if total_failed > 0,
        do: Map.put(meta, "error", "#{total_failed} invoice downloads failed"),
        else: meta

    store_meta(job, meta)
    link_corrections(company_id)
    broadcast_sync_completed(company_id, %{income: ic, expense: ec})

    if total_failed > 0 do
      {:ok, :partial, %{failed_downloads: total_failed}}
    else
      {:ok, :full}
    end
  end

  @spec broadcast_sync_completed(Ecto.UUID.t(), map()) :: :ok
  defp broadcast_sync_completed(company_id, stats) do
    broadcast(company_id, {:sync_completed, stats})
  end

  @spec broadcast_sync_running(Ecto.UUID.t(), boolean()) :: :ok
  defp broadcast_sync_running(company_id, running?) do
    broadcast(company_id, {:sync_running_changed, running?})
  end

  @spec broadcast(Ecto.UUID.t(), term()) :: :ok
  defp broadcast(company_id, message) do
    case Phoenix.PubSub.broadcast(KsefHub.PubSub, "sync:status:#{company_id}", message) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to broadcast sync status: #{inspect(reason)}")
        :ok
    end
  end

  @spec sync_type(String.t(), Checkpoint.checkpoint_type(), String.t(), Ecto.UUID.t()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | {:error, term()}
  defp sync_type(access_token, type, nip, company_id) do
    checkpoint = Checkpoints.get_or_init(type, company_id)

    case InvoiceFetcher.fetch_all(
           access_token,
           type,
           nip,
           company_id,
           checkpoint.last_seen_timestamp
         ) do
      {:ok, count, nil, failed} ->
        {:ok, count, failed}

      {:ok, count, _max_timestamp, failed} when failed > 0 ->
        {:ok, count, failed}

      {:ok, count, max_timestamp, failed} ->
        case Checkpoints.advance(type, company_id, max_timestamp) do
          {:ok, _checkpoint} ->
            {:ok, count, failed}

          {:error, reason} ->
            {:error, {:checkpoint_advance_failed, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec terminate_session_safely(String.t(), Ecto.UUID.t()) :: :ok
  defp terminate_session_safely(access_token, company_id) do
    case ksef_client().terminate_session(access_token) do
      :ok ->
        Logger.info("KSeF session terminated for company #{company_id}")

      {:error, reason} ->
        Logger.warning(
          "Failed to terminate KSeF session for company #{company_id}: #{inspect(reason)}"
        )
    end

    :ok
  end

  @spec link_corrections(Ecto.UUID.t()) :: :ok
  defp link_corrections(company_id) do
    case Invoices.link_unlinked_corrections(company_id) do
      {0, _} -> :ok
      {n, _} -> Logger.info("Linked #{n} correction invoices for company #{company_id}")
    end

    :ok
  end

  @spec ksef_client() :: module()
  defp ksef_client, do: Application.get_env(:ksef_hub, :ksef_client, KsefHub.KsefClient.Live)

  @spec lookup_company_nip(Ecto.UUID.t()) :: String.t()
  defp lookup_company_nip(company_id) do
    case KsefHub.Companies.get_company(company_id) do
      %{nip: nip} -> nip
      _ -> "unknown"
    end
  end

  @spec store_meta(Oban.Job.t(), map()) :: :ok | {non_neg_integer(), nil}
  defp store_meta(%Oban.Job{id: id}, attrs) when is_integer(id) do
    import Ecto.Query, only: [where: 2]

    Oban.Job
    |> where(id: ^id)
    |> KsefHub.Repo.update_all(set: [meta: attrs])
  end

  defp store_meta(_job, _attrs), do: :ok
end
