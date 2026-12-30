defmodule KsefHub.PaymentRequests do
  @moduledoc """
  The PaymentRequests context. Manages payment requests (wire transfer instructions)
  for invoices and standalone payments.
  """

  import Ecto.Query
  require Logger

  alias KsefHub.ActivityLog.TrackedRepo
  alias KsefHub.Invoices.Invoice
  alias KsefHub.PaymentRequests.{CsvBuilder, CsvDownload, PaymentRequest}
  alias KsefHub.Repo

  @max_per_page 100
  @default_per_page 25

  # --- List & Paginate ---

  @doc """
  Returns a paginated list of payment requests for a company.

  ## Filters
    * `:status` - `:pending`, `:paid`, or `:voided`
    * `:date_from` - earliest inserted_at date (inclusive)
    * `:date_to` - latest inserted_at date (inclusive)
    * `:query` - search across recipient_name, title, iban
    * `:page` - page number (1-based, default 1)
    * `:per_page` - results per page (default 25, max 100)
  """
  @spec list_payment_requests(Ecto.UUID.t(), map()) :: [PaymentRequest.t()]
  def list_payment_requests(company_id, filters \\ %{}) do
    {page, per_page} = extract_pagination(filters)

    PaymentRequest
    |> where([p], p.company_id == ^company_id)
    |> apply_filters(filters)
    |> order_by([p], desc: p.inserted_at)
    |> offset(^((page - 1) * per_page))
    |> limit(^per_page)
    |> preload(:invoice)
    |> Repo.all()
  end

  @doc "Returns a paginated result map with entries and metadata."
  @spec list_payment_requests_paginated(Ecto.UUID.t(), map()) :: %{
          entries: [PaymentRequest.t()],
          page: pos_integer(),
          per_page: pos_integer(),
          total_count: non_neg_integer(),
          total_pages: non_neg_integer()
        }
  def list_payment_requests_paginated(company_id, filters \\ %{}) do
    {page, per_page} = extract_pagination(filters)
    entries = list_payment_requests(company_id, filters)
    total_count = count_payment_requests(company_id, filters)
    total_pages = max(ceil(total_count / per_page), 1)

    %{
      entries: entries,
      page: page,
      per_page: per_page,
      total_count: total_count,
      total_pages: total_pages
    }
  end

  @spec count_payment_requests(Ecto.UUID.t(), map()) :: non_neg_integer()
  defp count_payment_requests(company_id, filters) do
    PaymentRequest
    |> where([p], p.company_id == ^company_id)
    |> apply_filters(filters)
    |> Repo.aggregate(:count)
  end

  # --- Get ---

  @doc "Fetches a single payment request scoped to a company."
  @spec get_payment_request!(Ecto.UUID.t(), Ecto.UUID.t()) :: PaymentRequest.t()
  def get_payment_request!(company_id, id) do
    PaymentRequest
    |> where([p], p.company_id == ^company_id and p.id == ^id)
    |> preload(:invoice)
    |> Repo.one!()
  end

  @doc "Fetches a single payment request, returns nil if not found."
  @spec get_payment_request(Ecto.UUID.t(), Ecto.UUID.t()) :: PaymentRequest.t() | nil
  def get_payment_request(company_id, id) do
    PaymentRequest
    |> where([p], p.company_id == ^company_id and p.id == ^id)
    |> preload(:invoice)
    |> Repo.one()
  end

  # --- Create ---

  @doc "Creates a new payment request."
  @spec create_payment_request(Ecto.UUID.t(), Ecto.UUID.t(), map()) ::
          {:ok, PaymentRequest.t()} | {:error, Ecto.Changeset.t()}
  def create_payment_request(company_id, user_id, attrs, opts \\ []) do
    %PaymentRequest{}
    |> PaymentRequest.changeset(
      attrs
      |> Map.put(:company_id, company_id)
      |> Map.put(:created_by_id, user_id)
    )
    |> TrackedRepo.insert(Keyword.put_new(opts, :user_id, user_id))
  end

  @doc """
  Updates an existing payment request.

  Only pending requests can be edited. Returns `{:error, :not_editable}` for
  paid or voided requests.
  """
  @spec update_payment_request(PaymentRequest.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, PaymentRequest.t()} | {:error, :not_editable} | {:error, Ecto.Changeset.t()}
  def update_payment_request(pr, user_id, attrs, opts \\ [])

  def update_payment_request(%PaymentRequest{status: :pending} = pr, user_id, attrs, opts) do
    pr
    |> PaymentRequest.changeset(Map.put(attrs, :updated_by_id, user_id))
    |> TrackedRepo.update(Keyword.put_new(opts, :user_id, user_id))
  end

  def update_payment_request(%PaymentRequest{}, _user_id, _attrs, _opts),
    do: {:error, :not_editable}

  # --- Pre-fill from invoice ---

  @doc """
  Returns attribute map pre-filled from an invoice.

  For expense invoices the recipient is the seller; for income the recipient is the buyer.

  The title is the KSeF number followed by the invoice number, or just the invoice
  number when the invoice has no KSeF number.
  """
  @spec prefill_attrs_from_invoice(Invoice.t()) :: map()
  def prefill_attrs_from_invoice(%Invoice{type: :expense} = invoice) do
    %{
      recipient_name: invoice.seller_name || "",
      recipient_nip: invoice.seller_nip,
      recipient_address: invoice.seller_address,
      amount: invoice.gross_amount,
      currency: invoice.currency || "PLN",
      title: build_transfer_title(invoice),
      iban: invoice.iban || "",
      note: build_bank_note(invoice),
      invoice_id: invoice.id
    }
  end

  def prefill_attrs_from_invoice(%Invoice{type: :income} = invoice) do
    %{
      recipient_name: invoice.buyer_name || "",
      recipient_nip: invoice.buyer_nip,
      recipient_address: invoice.buyer_address,
      amount: invoice.gross_amount,
      currency: invoice.currency || "PLN",
      title: build_transfer_title(invoice),
      iban: "",
      note: "",
      invoice_id: invoice.id
    }
  end

  def prefill_attrs_from_invoice(%Invoice{type: type}) do
    Logger.warning(
      "prefill_attrs_from_invoice called with unsupported invoice type: #{inspect(type)}"
    )

    %{}
  end

  # Matches the title limit in PaymentRequest.changeset/2.
  @max_title_length 256

  # Art. 108g of the VAT Act requires the KSeF number in transfer titles from 2027-01-01.
  # It goes first so that a bank truncating a long title cuts the invoice number instead.
  @spec build_transfer_title(Invoice.t()) :: String.t() | nil
  defp build_transfer_title(%Invoice{ksef_number: ksef_number, invoice_number: invoice_number}) do
    case String.trim(ksef_number || "") do
      "" ->
        invoice_number

      number ->
        "#{number} #{invoice_number}" |> String.slice(0, @max_title_length) |> String.trim()
    end
  end

  @bank_note_fields [
    {"SWIFT/BIC", :swift_bic},
    {"Bank", :bank_name},
    {"Bank address", :bank_address},
    {"Routing number", :routing_number},
    {"Account number", :account_number}
  ]

  @spec build_bank_note(Invoice.t()) :: String.t()
  defp build_bank_note(invoice) do
    labeled =
      Enum.flat_map(@bank_note_fields, fn {label, field} ->
        case Map.get(invoice, field) do
          val when is_binary(val) and val != "" -> ["#{label}: #{val}"]
          _ -> []
        end
      end)

    instructions =
      case invoice.payment_instructions do
        val when is_binary(val) and val != "" -> [val]
        _ -> []
      end

    Enum.join(labeled ++ instructions, "\n")
  end

  # --- Mark as paid ---

  @doc "Marks a single payment request as paid."
  @spec mark_as_paid(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, PaymentRequest.t()} | {:error, :not_found | :already_paid}
  def mark_as_paid(company_id, id, opts \\ []) do
    case get_payment_request(company_id, id) do
      nil ->
        {:error, :not_found}

      %{status: :paid} = pr ->
        {:ok, pr}

      pr ->
        pr
        |> PaymentRequest.mark_paid_changeset()
        |> TrackedRepo.update(opts)
    end
  end

  @doc "Marks multiple payment requests as paid. Returns the number of updated records."
  @spec mark_many_as_paid(Ecto.UUID.t(), [Ecto.UUID.t()], keyword()) ::
          {non_neg_integer(), term()}
  def mark_many_as_paid(company_id, ids, opts \\ []) when is_list(ids) do
    Repo.transaction(fn ->
      pending =
        PaymentRequest
        |> where([p], p.company_id == ^company_id and p.id in ^ids and p.status == :pending)
        |> lock("FOR UPDATE")
        |> Repo.all()

      Enum.count(pending, &do_mark_paid(&1, opts))
    end)
    |> case do
      {:ok, count} -> {count, nil}
      {:error, reason} -> {0, reason}
    end
  end

  @spec do_mark_paid(PaymentRequest.t(), keyword()) :: boolean()
  defp do_mark_paid(pr, opts) do
    case pr |> PaymentRequest.mark_paid_changeset() |> TrackedRepo.update(opts) do
      {:ok, _} ->
        true

      {:error, changeset} ->
        Logger.error(
          "Failed to mark payment request #{pr.id} as paid: #{inspect(changeset.errors)}"
        )

        false
    end
  end

  # --- Void ---

  @doc "Voids a pending payment request. Only pending requests can be voided."
  @spec void_payment_request(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, PaymentRequest.t()} | {:error, :not_found | :already_voided | :already_paid}
  def void_payment_request(company_id, id, opts \\ []) do
    case get_payment_request(company_id, id) do
      nil ->
        {:error, :not_found}

      %{status: :voided} ->
        {:error, :already_voided}

      %{status: :paid} ->
        {:error, :already_paid}

      pr ->
        pr
        |> PaymentRequest.void_changeset()
        |> TrackedRepo.update(opts)
    end
  end

  # --- CSV ---

  @doc "Builds CSV binary from a list of payment requests. Delegates to CsvBuilder."
  @spec build_csv([PaymentRequest.t()], String.t()) :: binary()
  def build_csv(payment_requests, orderer_iban) do
    CsvBuilder.build(payment_requests, orderer_iban)
  end

  @doc "Records a CSV download event."
  @spec record_csv_download(Ecto.UUID.t(), Ecto.UUID.t(), [Ecto.UUID.t()]) ::
          {:ok, CsvDownload.t()} | {:error, Ecto.Changeset.t()}
  def record_csv_download(company_id, user_id, pr_ids) do
    %CsvDownload{
      payment_request_ids: pr_ids,
      downloaded_at: DateTime.utc_now(),
      user_id: user_id,
      company_id: company_id
    }
    |> Repo.insert()
  end

  # --- List for invoice ---

  @doc "Returns all payment requests linked to a given invoice."
  @spec list_for_invoice(Ecto.UUID.t()) :: [PaymentRequest.t()]
  def list_for_invoice(invoice_id) do
    PaymentRequest
    |> where([p], p.invoice_id == ^invoice_id)
    |> order_by([p], desc: p.inserted_at)
    |> Repo.all()
  end

  # --- Payment status for invoices ---

  @doc """
  Returns the payment status for a single invoice.

  Returns `:paid` if any linked payment request is paid, `:pending` if all are pending,
  or `nil` if there are no payment requests. Voided payment requests are excluded.
  """
  @spec payment_status_for_invoice(Ecto.UUID.t()) :: :paid | :pending | nil
  def payment_status_for_invoice(invoice_id) do
    statuses =
      PaymentRequest
      |> where([p], p.invoice_id == ^invoice_id and p.status != :voided)
      |> select([p], p.status)
      |> Repo.all()

    cond do
      statuses == [] -> nil
      :paid in statuses -> :paid
      true -> :pending
    end
  end

  @doc """
  Returns a map of invoice_id => payment status for a list of invoice IDs.

  Status is `:paid` if any linked PR is paid, `:pending` otherwise.
  Voided payment requests are excluded.
  """
  @spec payment_statuses_for_invoices([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => :paid | :pending}
  def payment_statuses_for_invoices([]), do: %{}

  def payment_statuses_for_invoices(invoice_ids) do
    PaymentRequest
    |> where([p], p.invoice_id in ^invoice_ids and p.status != :voided)
    |> group_by([p], p.invoice_id)
    |> select([p], {p.invoice_id, fragment("bool_or(? = 'paid')", p.status)})
    |> Repo.all()
    |> Map.new(fn {id, has_paid} ->
      {id, if(has_paid, do: :paid, else: :pending)}
    end)
  end

  # --- Fetch by IDs (for CSV download) ---

  @doc "Fetches payment requests by IDs, scoped to a company."
  @spec get_payment_requests_by_ids(Ecto.UUID.t(), [Ecto.UUID.t()]) :: [PaymentRequest.t()]
  def get_payment_requests_by_ids(company_id, ids) when is_list(ids) do
    PaymentRequest
    |> where([p], p.company_id == ^company_id and p.id in ^ids)
    |> Repo.all()
  end

  @doc "Returns summary stats: pending count, pending PLN outflow, and PLN sent this month."
  @spec payment_request_stats(Ecto.UUID.t()) :: %{
          pending_count: non_neg_integer(),
          pending_pln: Decimal.t(),
          sent_this_month_pln: Decimal.t()
        }
  def payment_request_stats(company_id) do
    base = from(p in PaymentRequest, where: p.company_id == ^company_id)
    now = DateTime.utc_now()
    today = DateTime.to_date(now)

    month_start =
      today
      |> Date.beginning_of_month()
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    next_month_start =
      today
      |> Date.beginning_of_month()
      |> Date.shift(month: 1)
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")

    pending_count = base |> where([p], p.status == :pending) |> Repo.aggregate(:count)

    pending_pln =
      base
      |> where([p], p.status == :pending and p.currency == "PLN")
      |> select([p], sum(p.amount))
      |> Repo.one()
      |> then(&(&1 || Decimal.new(0)))

    sent_this_month_pln =
      base
      |> where(
        [p],
        p.status == :paid and p.currency == "PLN" and
          p.paid_at >= ^month_start and p.paid_at < ^next_month_start
      )
      |> select([p], sum(p.amount))
      |> Repo.one()
      |> then(&(&1 || Decimal.new(0)))

    %{
      pending_count: pending_count,
      pending_pln: pending_pln,
      sent_this_month_pln: sent_this_month_pln
    }
  end

  @doc "Returns count of payment requests grouped by status plus a total :all key."
  @spec count_payment_requests_by_status(Ecto.UUID.t()) :: %{
          all: non_neg_integer(),
          pending: non_neg_integer(),
          paid: non_neg_integer(),
          voided: non_neg_integer()
        }
  def count_payment_requests_by_status(company_id) do
    rows =
      PaymentRequest
      |> where([p], p.company_id == ^company_id)
      |> group_by([p], p.status)
      |> select([p], {p.status, count(p.id)})
      |> Repo.all()

    counts = Map.new(rows)
    total = counts |> Map.values() |> Enum.sum()

    %{
      all: total,
      pending: Map.get(counts, :pending, 0),
      paid: Map.get(counts, :paid, 0),
      voided: Map.get(counts, :voided, 0)
    }
  end

  # --- Private ---

  @spec extract_pagination(map()) :: {pos_integer(), pos_integer()}
  defp extract_pagination(filters) do
    page = max((filters[:page] || 1) |> to_integer(), 1)

    per_page =
      min(max((filters[:per_page] || @default_per_page) |> to_integer(), 1), @max_per_page)

    {page, per_page}
  end

  @spec to_integer(term()) :: integer()
  defp to_integer(v) when is_integer(v), do: v
  defp to_integer(v) when is_binary(v), do: String.to_integer(v)
  defp to_integer(_), do: 1

  @spec apply_filters(Ecto.Queryable.t(), map()) :: Ecto.Queryable.t()
  defp apply_filters(query, filters) do
    query
    |> filter_by_status(filters[:status])
    |> filter_by_statuses(filters[:statuses])
    |> filter_by_date_from(filters[:date_from])
    |> filter_by_date_to(filters[:date_to])
    |> filter_by_query(filters[:query])
  end

  @spec filter_by_status(Ecto.Queryable.t(), atom() | nil) :: Ecto.Queryable.t()
  defp filter_by_status(query, nil), do: query
  defp filter_by_status(query, status), do: where(query, [p], p.status == ^status)

  @spec filter_by_statuses(Ecto.Queryable.t(), [atom()] | nil) :: Ecto.Queryable.t()
  defp filter_by_statuses(query, nil), do: query
  defp filter_by_statuses(query, []), do: query
  defp filter_by_statuses(query, statuses), do: where(query, [p], p.status in ^statuses)

  @spec filter_by_date_from(Ecto.Queryable.t(), Date.t() | nil) :: Ecto.Queryable.t()
  defp filter_by_date_from(query, nil), do: query

  defp filter_by_date_from(query, date) do
    datetime = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    where(query, [p], p.inserted_at >= ^datetime)
  end

  @spec filter_by_date_to(Ecto.Queryable.t(), Date.t() | nil) :: Ecto.Queryable.t()
  defp filter_by_date_to(query, nil), do: query

  defp filter_by_date_to(query, date) do
    datetime = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
    where(query, [p], p.inserted_at < ^datetime)
  end

  @spec filter_by_query(Ecto.Queryable.t(), String.t() | nil) :: Ecto.Queryable.t()
  defp filter_by_query(query, nil), do: query
  defp filter_by_query(query, ""), do: query

  defp filter_by_query(query, term) do
    like_term = "%#{term}%"

    where(
      query,
      [p],
      ilike(p.recipient_name, ^like_term) or ilike(p.title, ^like_term) or
        ilike(p.iban, ^like_term)
    )
  end
end
