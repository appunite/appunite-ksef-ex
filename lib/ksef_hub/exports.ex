defmodule KsefHub.Exports do
  @moduledoc """
  The Exports context. Manages bulk invoice export batches, including ZIP generation
  with PDF files and CSV summary.
  """

  import Ecto.Query

  require Logger

  alias KsefHub.ActivityLog.Events
  alias KsefHub.Exports.{CsvBuilder, ExportBatch, ExportWorker, InvoiceDownload, ZipBuilder}
  alias KsefHub.Files
  alias KsefHub.Invoices.Invoice
  alias KsefHub.Repo

  # --- Public API ---

  @doc """
  Creates an export batch and enqueues the worker to generate the ZIP.

  ## Parameters
    * `user_id` - the requesting user's ID
    * `company_id` - the company to export invoices for
    * `params` - map with :date_from, :date_to, optional :date_field, :invoice_type, :only_new
  """
  @spec create_export(Ecto.UUID.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, ExportBatch.t()} | {:error, Ecto.Changeset.t()}
  def create_export(user_id, company_id, params, opts \\ []) do
    changeset =
      %ExportBatch{}
      |> Ecto.Changeset.change(%{user_id: user_id, company_id: company_id})
      |> ExportBatch.changeset(params)

    Ecto.Multi.new()
    |> Ecto.Multi.insert(:batch, changeset)
    |> Ecto.Multi.run(:job, fn _repo, %{batch: batch} -> enqueue_worker(batch) end)
    |> Repo.transaction()
    |> case do
      {:ok, %{batch: batch}} ->
        Events.export_created(batch, Keyword.put(opts, :user_id, user_id))
        {:ok, batch}

      {:error, :batch, changeset, _} ->
        {:error, changeset}

      {:error, :job, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  Generates the export: loads invoices, builds PDFs, creates CSV + ZIP, stores file,
  records downloads, and updates the batch.

  Called by ExportWorker.
  """
  @spec generate_export(ExportBatch.t()) :: :ok | {:error, term()}
  def generate_export(%ExportBatch{} = batch) do
    batch = Repo.preload(batch, [:user])

    with {:ok, batch} <- mark_processing(batch),
         invoices <- list_exportable_invoices(batch),
         zip_binary <- build_zip(invoices),
         {:ok, file} <- store_zip_file(batch, zip_binary),
         {:ok, _batch} <- finalize_batch(batch, file.id, invoices) do
      broadcast_status(batch.company_id, batch.id, :completed)
      :ok
    else
      {:error, :already_processing} ->
        {:error, :already_processing}

      {:error, reason} ->
        fail_batch(batch, inspect(reason, limit: 500))
        broadcast_status(batch.company_id, batch.id, :failed)
        {:error, reason}
    end
  end

  @doc """
  Returns a list of invoices matching the export batch filters.

  Includes all approved invoices (including ones marked as excluded —
  the excluded flag is for analytics only, not for export filtering).

  File contents are deliberately not preloaded: `generate_export/1` loads them one
  invoice at a time, because holding a whole month of them exhausts the container's
  memory.
  """
  @spec list_exportable_invoices(ExportBatch.t()) :: [Invoice.t()]
  def list_exportable_invoices(%ExportBatch{} = batch) do
    batch
    |> exportable_invoices_query()
    |> order_by_date_field(batch.date_field)
    |> preload([:category, :created_by, :inbound_email])
    |> Repo.all()
  end

  @doc "Builds an extended training CSV binary from a list of invoices."
  @spec build_training_csv([Invoice.t()], keyword()) :: binary()
  defdelegate build_training_csv(invoices, opts \\ []), to: CsvBuilder, as: :build

  @doc """
  Lists invoices for training CSV export with extended preloads.

  Unlike `list_exportable_invoices/1`, this takes a company_id and date range
  directly — no ExportBatch required, no download tracking. Includes all invoice
  types with no date range cap (CSV generation is fast, unlike PDF rendering).
  """
  @spec list_training_invoices(Ecto.UUID.t(), Date.t(), Date.t()) :: [Invoice.t()]
  def list_training_invoices(company_id, date_from, date_to) do
    %{
      company_id: company_id,
      date_from: date_from,
      date_to: date_to,
      date_field: :issue,
      invoice_type: nil,
      only_new: false,
      user_id: nil,
      category_id: nil
    }
    |> exportable_invoices_query()
    |> order_by([i], asc: i.issue_date, asc: i.invoice_number)
    |> preload([:category, :payment_requests, :created_by, :inbound_email])
    |> Repo.all()
  end

  @doc """
  Builds the download filename for an export batch.

  Sale-date batches carry a marker, because the date range alone no longer
  identifies the contents — the same range exported by issue date and by sale
  date yields different invoices. Issue-date batches keep their original name.
  """
  @spec export_filename(ExportBatch.t()) :: String.t()
  def export_filename(%ExportBatch{date_field: :sales} = batch),
    do: "invoices_sale_#{batch.date_from}_#{batch.date_to}.zip"

  def export_filename(%ExportBatch{} = batch),
    do: "invoices_#{batch.date_from}_#{batch.date_to}.zip"

  @doc "Counts invoices matching the given export filters without loading them."
  @spec count_exportable_invoices(Ecto.UUID.t(), map()) :: non_neg_integer()
  def count_exportable_invoices(company_id, filters) do
    filters
    |> to_filter_struct(company_id)
    |> exportable_invoices_query()
    |> Repo.aggregate(:count)
  end

  @doc "Lists recent export batches for a user within a company."
  @spec list_batches(Ecto.UUID.t(), Ecto.UUID.t()) :: [ExportBatch.t()]
  def list_batches(company_id, user_id) do
    ExportBatch
    |> where([b], b.company_id == ^company_id and b.user_id == ^user_id)
    |> order_by([b], desc: b.inserted_at)
    |> limit(20)
    |> preload([:category])
    |> Repo.all()
  end

  @doc "Fetches a batch with its zip file preloaded, scoped to a company and user."
  @spec get_batch_with_file!(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: ExportBatch.t()
  def get_batch_with_file!(company_id, user_id, batch_id) do
    ExportBatch
    |> where([b], b.company_id == ^company_id and b.user_id == ^user_id and b.id == ^batch_id)
    |> preload([:zip_file])
    |> Repo.one!()
  end

  # --- Private ---

  @spec enqueue_worker(ExportBatch.t()) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  defp enqueue_worker(batch) do
    %{export_batch_id: batch.id}
    |> ExportWorker.new()
    |> Oban.insert()
  end

  @spec mark_processing(ExportBatch.t()) :: {:ok, ExportBatch.t()} | {:error, term()}
  defp mark_processing(batch) do
    {count, _} =
      ExportBatch
      |> where([b], b.id == ^batch.id and b.status == :pending)
      |> Repo.update_all(set: [status: :processing, updated_at: DateTime.utc_now()])

    if count == 1 do
      {:ok, %{batch | status: :processing}}
    else
      {:error, :already_processing}
    end
  end

  @spec finalize_batch(ExportBatch.t(), Ecto.UUID.t(), [Invoice.t()]) ::
          {:ok, ExportBatch.t()} | {:error, term()}
  defp finalize_batch(batch, zip_file_id, invoices) do
    Repo.transaction(fn ->
      changeset =
        ExportBatch.status_changeset(batch, %{
          status: :completed,
          zip_file_id: zip_file_id,
          invoice_count: length(invoices)
        })

      case Repo.update(changeset) do
        {:ok, updated_batch} ->
          do_record_downloads(batch, invoices)
          updated_batch

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  @spec fail_batch(ExportBatch.t(), String.t()) ::
          {:ok, ExportBatch.t()} | {:error, Ecto.Changeset.t()}
  defp fail_batch(batch, error_message) do
    batch
    |> ExportBatch.status_changeset(%{status: :failed, error_message: error_message})
    |> Repo.update()
  end

  # Adds one invoice at a time so only a single invoice's files are held
  # uncompressed at any moment.
  @spec build_zip([Invoice.t()]) :: binary()
  defp build_zip(invoices) do
    zip = ZipBuilder.add(ZipBuilder.new(), "summary.csv", CsvBuilder.build(invoices))

    {zip, errors} =
      invoices
      |> Enum.with_index(1)
      |> Enum.reduce({zip, []}, &add_invoice_pdf/2)

    zip |> add_errors(Enum.reverse(errors)) |> ZipBuilder.finish()
  end

  @spec add_invoice_pdf({Invoice.t(), pos_integer()}, {ZipBuilder.t(), [String.t()]}) ::
          {ZipBuilder.t(), [String.t()]}
  defp add_invoice_pdf({invoice, idx}, {zip, errors}) do
    case invoice |> Repo.preload([:xml_file, :pdf_file]) |> resolve_pdf() do
      {:ok, pdf_binary} ->
        {ZipBuilder.add(zip, build_pdf_filename(invoice, idx), pdf_binary), errors}

      {:error, reason} ->
        {zip, ["#{invoice.invoice_number || invoice.id}: #{inspect(reason)}" | errors]}
    end
  end

  @spec add_errors(ZipBuilder.t(), [String.t()]) :: ZipBuilder.t()
  defp add_errors(zip, []), do: zip

  defp add_errors(zip, errors),
    do: ZipBuilder.add(zip, "_errors.txt", Enum.join(errors, "\n") <> "\n")

  @doc "Resolves PDF binary from an invoice's pdf_file or by rendering from xml_file."
  @spec resolve_pdf(Invoice.t()) :: {:ok, binary()} | {:error, term()}
  def resolve_pdf(%Invoice{pdf_file: %{content: content}}) when is_binary(content) do
    {:ok, content}
  end

  def resolve_pdf(%Invoice{xml_file: %{content: xml_content}, ksef_number: ksef_number})
      when is_binary(xml_content) do
    pdf_renderer().generate_pdf(xml_content, %{ksef_number: ksef_number})
  end

  def resolve_pdf(_invoice) do
    {:error, :no_source_content}
  end

  @spec build_pdf_filename(Invoice.t(), pos_integer()) :: String.t()
  defp build_pdf_filename(invoice, idx) do
    number =
      (invoice.invoice_number || "invoice")
      |> String.replace(~r/[^\w\.\-]/u, "_")
      |> String.slice(0, 100)

    prefix = String.pad_leading(to_string(idx), 4, "0")

    case invoice.ksef_number do
      nil ->
        "#{prefix}_#{number}.pdf"

      ksef ->
        ksef_sanitized =
          ksef
          |> String.replace(~r/[^\w\.\-]/u, "_")
          |> String.slice(0, 100)

        "#{prefix}_#{number}_#{ksef_sanitized}.pdf"
    end
  end

  @spec store_zip_file(ExportBatch.t(), binary()) ::
          {:ok, Files.File.t()} | {:error, Ecto.Changeset.t()}
  defp store_zip_file(batch, zip_binary) do
    filename = export_filename(batch)

    Files.create_export_file(%{
      content: zip_binary,
      content_type: "application/zip",
      filename: filename
    })
  end

  @spec do_record_downloads(ExportBatch.t(), [Invoice.t()]) :: :ok
  defp do_record_downloads(batch, invoices) do
    now = DateTime.utc_now()

    entries =
      Enum.map(invoices, fn invoice ->
        %{
          id: Ecto.UUID.generate(),
          invoice_id: invoice.id,
          export_batch_id: batch.id,
          user_id: batch.user_id,
          downloaded_at: now
        }
      end)

    {inserted, _} = Repo.insert_all(InvoiceDownload, entries, on_conflict: :nothing)

    if inserted != length(invoices) do
      Logger.warning(
        "Export batch #{batch.id}: recorded #{inserted}/#{length(invoices)} downloads (#{length(invoices) - inserted} duplicates skipped)"
      )
    end

    :ok
  end

  @spec exportable_invoices_query(map()) :: Ecto.Query.t()
  defp exportable_invoices_query(%{
         company_id: company_id,
         date_from: date_from,
         date_to: date_to,
         date_field: date_field,
         invoice_type: invoice_type,
         only_new: only_new,
         user_id: user_id,
         category_id: category_id
       }) do
    Invoice
    |> where([i], i.company_id == ^company_id)
    |> where([i], i.type == :income or i.expense_approval_status == :approved)
    |> where([i], is_nil(i.duplicate_of_id))
    |> filter_date_range(date_from, date_to, date_field)
    |> maybe_filter_type(invoice_type)
    |> maybe_filter_category(invoice_type, category_id)
    |> maybe_filter_only_new(only_new, user_id)
  end

  # Ranges over the issue date by default, or the sale date when the batch asks
  # for it. The sale date is coalesced to the issue date so invoices that arrive
  # without one still land in the period they were issued in, rather than
  # dropping out of the export entirely.
  @spec filter_date_range(Ecto.Queryable.t(), Date.t(), Date.t(), atom() | nil) :: Ecto.Query.t()
  defp filter_date_range(query, date_from, date_to, :sales) do
    where(
      query,
      [i],
      coalesce(i.sales_date, i.issue_date) >= ^date_from and
        coalesce(i.sales_date, i.issue_date) <= ^date_to
    )
  end

  defp filter_date_range(query, date_from, date_to, _date_field) do
    where(query, [i], i.issue_date >= ^date_from and i.issue_date <= ^date_to)
  end

  # Sorts by the column that defined the exported period, so a sale-date export
  # does not come back ordered by dates outside its own range.
  @spec order_by_date_field(Ecto.Queryable.t(), atom() | nil) :: Ecto.Query.t()
  defp order_by_date_field(query, :sales) do
    order_by(query, [i], asc: coalesce(i.sales_date, i.issue_date), asc: i.invoice_number)
  end

  defp order_by_date_field(query, _date_field) do
    order_by(query, [i], asc: i.issue_date, asc: i.invoice_number)
  end

  @spec to_filter_struct(map(), Ecto.UUID.t()) :: map()
  defp to_filter_struct(filters, company_id) do
    %{
      company_id: company_id,
      date_from: filters[:date_from],
      date_to: filters[:date_to],
      date_field: filters[:date_field],
      invoice_type: filters[:invoice_type],
      only_new: filters[:only_new],
      user_id: filters[:user_id],
      category_id: filters[:category_id]
    }
  end

  @spec maybe_filter_type(Ecto.Queryable.t(), String.t() | nil) :: Ecto.Query.t()
  defp maybe_filter_type(query, nil), do: query
  defp maybe_filter_type(query, ""), do: query

  defp maybe_filter_type(query, "expense"),
    do: where(query, [i], i.type == :expense)

  defp maybe_filter_type(query, "income"),
    do: where(query, [i], i.type == :income)

  defp maybe_filter_type(query, _), do: query

  # category_id here is an expense Category UUID — it maps to export_batches.category_id (stored
  # on the batch) and filters invoices via i.expense_category_id (the invoice FK column).
  @spec maybe_filter_category(Ecto.Queryable.t(), String.t() | nil, Ecto.UUID.t() | nil) ::
          Ecto.Query.t()
  defp maybe_filter_category(query, invoice_type, category_id)
       when not is_nil(category_id) and invoice_type != "income",
       do: where(query, [i], i.expense_category_id == ^category_id)

  defp maybe_filter_category(query, _invoice_type, _category_id), do: query

  @spec maybe_filter_only_new(Ecto.Queryable.t(), boolean() | nil, Ecto.UUID.t() | nil) ::
          Ecto.Query.t()
  defp maybe_filter_only_new(query, true, user_id) when is_binary(user_id) do
    where(
      query,
      [i],
      fragment(
        "NOT EXISTS (SELECT 1 FROM invoice_downloads d WHERE d.invoice_id = ? AND d.user_id = ?)",
        i.id,
        type(^user_id, :binary_id)
      )
    )
  end

  defp maybe_filter_only_new(query, _, _), do: query

  @spec pdf_renderer() :: module()
  defp pdf_renderer do
    Application.get_env(:ksef_hub, :pdf_renderer, KsefHub.PdfRenderer)
  end

  @spec broadcast_status(Ecto.UUID.t(), Ecto.UUID.t(), atom()) :: :ok
  defp broadcast_status(company_id, batch_id, status) do
    Phoenix.PubSub.broadcast(
      KsefHub.PubSub,
      "exports:#{company_id}",
      {:export_status, batch_id, status}
    )
  end
end
