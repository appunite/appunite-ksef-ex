defmodule KsefHub.ExportsTest do
  use KsefHub.DataCase, async: true

  import KsefHub.Factory

  alias KsefHub.Exports
  alias KsefHub.Exports.{ExportBatch, InvoiceDownload}

  setup do
    user = insert(:user)
    company = insert(:company)
    insert(:membership, user: user, company: company, role: :owner)
    %{user: user, company: company}
  end

  describe "create_export/3" do
    test "creates a pending batch with valid params", %{user: user, company: company} do
      params = %{
        date_from: "2026-01-01",
        date_to: "2026-01-31",
        invoice_type: "expense",
        only_new: false
      }

      assert {:ok, batch} = Exports.create_export(user.id, company.id, params)
      assert batch.status == :pending
      assert batch.date_from == ~D[2026-01-01]
      assert batch.date_to == ~D[2026-01-31]
      assert batch.invoice_type == "expense"
      assert batch.only_new == false
      assert batch.user_id == user.id
      assert batch.company_id == company.id
    end

    test "rejects date range exceeding 31 days", %{user: user, company: company} do
      params = %{
        date_from: "2026-01-01",
        date_to: "2026-03-01",
        invoice_type: nil,
        only_new: false
      }

      assert {:error, changeset} = Exports.create_export(user.id, company.id, params)
      assert errors_on(changeset)[:date_to] != nil
    end

    test "rejects date_to before date_from", %{user: user, company: company} do
      params = %{
        date_from: "2026-02-01",
        date_to: "2026-01-01",
        invoice_type: nil,
        only_new: false
      }

      assert {:error, changeset} = Exports.create_export(user.id, company.id, params)
      assert errors_on(changeset)[:date_to] != nil
    end

    test "allows nil invoice_type (all types)", %{user: user, company: company} do
      params = %{
        date_from: "2026-01-01",
        date_to: "2026-01-31",
        invoice_type: nil,
        only_new: false
      }

      assert {:ok, batch} = Exports.create_export(user.id, company.id, params)
      assert batch.invoice_type == nil
    end

    test "stores category_id when provided", %{user: user, company: company} do
      category = insert(:category, company: company)

      params = %{
        date_from: "2026-01-01",
        date_to: "2026-01-31",
        invoice_type: "expense",
        only_new: false,
        category_id: category.id
      }

      assert {:ok, batch} = Exports.create_export(user.id, company.id, params)
      assert batch.category_id == category.id
    end
  end

  describe "count_exportable_invoices/2" do
    test "counts approved invoices in date range", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :income,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-02-05],
        type: :expense,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: false,
          user_id: user.id
        })

      assert count == 2
    end

    test "filters by invoice type", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :income,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: "expense",
          only_new: false,
          user_id: user.id
        })

      assert count == 1
    end

    test "only_new excludes previously downloaded invoices", %{user: user, company: company} do
      inv1 =
        insert(:invoice,
          company: company,
          issue_date: ~D[2026-01-15],
          type: :expense,
          expense_approval_status: :approved
        )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :expense,
        expense_approval_status: :approved
      )

      batch = insert(:export_batch, user: user, company: company)
      insert(:invoice_download, invoice: inv1, export_batch: batch, user: user)

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: true,
          user_id: user.id
        })

      assert count == 1
    end

    test "excludes pending and rejected expense invoices", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-16],
        type: :expense,
        expense_approval_status: :pending
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-17],
        type: :expense,
        expense_approval_status: :rejected
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: "expense",
          only_new: false,
          user_id: user.id
        })

      assert count == 1
    end

    test "includes income invoices regardless of status", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :income,
        expense_approval_status: :pending
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-16],
        type: :income,
        expense_approval_status: :rejected
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: "income",
          only_new: false,
          user_id: user.id
        })

      assert count == 2
    end

    test "includes invoices marked as is_excluded (excluded is for analytics only)",
         %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-16],
        type: :expense,
        expense_approval_status: :approved,
        is_excluded: true
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: false,
          user_id: user.id
        })

      assert count == 2
    end

    test "only_new is per-user", %{user: user, company: company} do
      other_user = insert(:user)

      inv =
        insert(:invoice,
          company: company,
          issue_date: ~D[2026-01-15],
          type: :expense,
          expense_approval_status: :approved
        )

      batch = insert(:export_batch, user: other_user, company: company)
      insert(:invoice_download, invoice: inv, export_batch: batch, user: other_user)

      # user should still see this invoice as "new"
      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: true,
          user_id: user.id
        })

      assert count == 1
    end

    test "filters by category_id", %{user: user, company: company} do
      cat1 = insert(:category, company: company)
      cat2 = insert(:category, company: company)

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved,
        category: cat1
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-16],
        type: :expense,
        expense_approval_status: :approved,
        category: cat2
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: false,
          user_id: user.id,
          category_id: cat1.id
        })

      assert count == 1
    end

    test "nil category_id returns all invoices", %{user: user, company: company} do
      cat = insert(:category, company: company)

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved,
        category: cat
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-16],
        type: :expense,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: false,
          user_id: user.id,
          category_id: nil
        })

      assert count == 2
    end
  end

  describe "date_field" do
    test "create_export/3 defaults the date column to issue", %{user: user, company: company} do
      {:ok, batch} =
        Exports.create_export(user.id, company.id, %{
          date_from: "2026-01-01",
          date_to: "2026-01-31"
        })

      assert batch.date_field == :issue
    end

    test "create_export/3 persists a sale-date export", %{user: user, company: company} do
      {:ok, batch} =
        Exports.create_export(user.id, company.id, %{
          date_from: "2026-01-01",
          date_to: "2026-01-31",
          date_field: "sales"
        })

      assert batch.date_field == :sales
    end

    test "counts by issue date by default", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        sales_date: ~D[2025-12-31],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2025-12-20],
        sales_date: ~D[2026-01-10],
        type: :expense,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: nil,
          only_new: false,
          user_id: user.id
        })

      assert count == 1
    end

    test "counts by sale date when date_field is :sales", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        sales_date: ~D[2025-12-31],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2025-12-20],
        sales_date: ~D[2026-01-10],
        type: :expense,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          date_field: :sales,
          invoice_type: nil,
          only_new: false,
          user_id: user.id
        })

      assert count == 1
    end

    test "sale-date range falls back to the issue date when sales_date is missing", %{
      user: user,
      company: company
    } do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        sales_date: nil,
        type: :expense,
        expense_approval_status: :approved
      )

      count =
        Exports.count_exportable_invoices(company.id, %{
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          date_field: :sales,
          invoice_type: nil,
          only_new: false,
          user_id: user.id
        })

      assert count == 1
    end

    test "list_exportable_invoices/1 honours the batch's date column", %{
      user: user,
      company: company
    } do
      sold_in_january =
        insert(:invoice,
          company: company,
          issue_date: ~D[2025-12-20],
          sales_date: ~D[2026-01-10],
          type: :expense,
          expense_approval_status: :approved
        )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        sales_date: ~D[2025-12-31],
        type: :expense,
        expense_approval_status: :approved
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          date_field: :sales
        )

      assert [invoice] = Exports.list_exportable_invoices(batch)
      assert invoice.id == sold_in_january.id
    end
  end

  describe "export_filename/1" do
    test "keeps the plain name for issue-date batches", %{user: user, company: company} do
      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-08-01],
          date_to: ~D[2026-08-31],
          date_field: :issue
        )

      assert Exports.export_filename(batch) == "invoices_2026-08-01_2026-08-31.zip"
    end

    test "marks sale-date batches so the two do not collide", %{user: user, company: company} do
      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-08-01],
          date_to: ~D[2026-08-31],
          date_field: :sales
        )

      assert Exports.export_filename(batch) == "invoices_sale_2026-08-01_2026-08-31.zip"
    end
  end

  describe "list_exportable_invoices/1" do
    test "does not load file contents", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31]
        )

      assert [invoice] = Exports.list_exportable_invoices(batch)
      refute Ecto.assoc_loaded?(invoice.xml_file)
      refute Ecto.assoc_loaded?(invoice.pdf_file)
    end
  end

  describe "export ordering" do
    test "sale-date batches are ordered by the effective sale date", %{
      user: user,
      company: company
    } do
      insert(:invoice,
        company: company,
        type: :expense,
        expense_approval_status: :approved,
        invoice_number: "issued-first",
        issue_date: ~D[2026-07-20],
        sales_date: ~D[2026-08-28]
      )

      insert(:invoice,
        company: company,
        type: :expense,
        expense_approval_status: :approved,
        invoice_number: "sold-first",
        issue_date: ~D[2026-08-05],
        sales_date: ~D[2026-08-10]
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-08-01],
          date_to: ~D[2026-08-31],
          date_field: :sales
        )

      assert ["sold-first", "issued-first"] =
               batch |> Exports.list_exportable_invoices() |> Enum.map(& &1.invoice_number)
    end

    test "issue-date batches stay ordered by issue date", %{user: user, company: company} do
      insert(:invoice,
        company: company,
        type: :expense,
        expense_approval_status: :approved,
        invoice_number: "issued-second",
        issue_date: ~D[2026-08-20],
        sales_date: ~D[2026-08-01]
      )

      insert(:invoice,
        company: company,
        type: :expense,
        expense_approval_status: :approved,
        invoice_number: "issued-first",
        issue_date: ~D[2026-08-05],
        sales_date: ~D[2026-08-31]
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-08-01],
          date_to: ~D[2026-08-31],
          date_field: :issue
        )

      assert ["issued-first", "issued-second"] =
               batch |> Exports.list_exportable_invoices() |> Enum.map(& &1.invoice_number)
    end
  end

  describe "list_batches/2" do
    test "returns batches for user in company", %{user: user, company: company} do
      insert(:export_batch, user: user, company: company)
      insert(:export_batch, user: user, company: company)
      other_user = insert(:user)
      insert(:export_batch, user: other_user, company: company)

      batches = Exports.list_batches(company.id, user.id)
      assert length(batches) == 2
    end

    test "returns batches for user in correct company", %{user: user, company: company} do
      insert(:export_batch, user: user, company: company, date_from: ~D[2026-01-01])

      other_company = insert(:company)
      insert(:export_batch, user: user, company: other_company, date_from: ~D[2026-02-01])

      batches = Exports.list_batches(company.id, user.id)
      assert length(batches) == 1
      assert hd(batches).company_id == company.id
    end
  end

  describe "get_batch_with_file!/3" do
    test "returns batch with preloaded zip_file", %{user: user, company: company} do
      file = insert(:file, content: "zip-data", content_type: "application/zip")

      batch =
        insert(:export_batch, user: user, company: company, zip_file: file, status: :completed)

      result = Exports.get_batch_with_file!(company.id, user.id, batch.id)
      assert result.id == batch.id
      assert result.zip_file.content == "zip-data"
    end

    test "raises for non-existent batch", %{user: user, company: company} do
      assert_raise Ecto.NoResultsError, fn ->
        Exports.get_batch_with_file!(company.id, user.id, Ecto.UUID.generate())
      end
    end

    test "raises for batch in different company", %{user: user, company: company} do
      other_company = insert(:company)
      batch = insert(:export_batch, user: user, company: other_company)

      assert_raise Ecto.NoResultsError, fn ->
        Exports.get_batch_with_file!(company.id, user.id, batch.id)
      end
    end

    test "raises for batch owned by different user", %{user: user, company: company} do
      other_user = insert(:user)
      batch = insert(:export_batch, user: other_user, company: company)

      assert_raise Ecto.NoResultsError, fn ->
        Exports.get_batch_with_file!(company.id, user.id, batch.id)
      end
    end
  end

  describe "resolve_pdf/1" do
    test "returns pdf_file content when available" do
      invoice =
        struct!(KsefHub.Invoices.Invoice, %{
          pdf_file: %{content: "pdf-data"},
          xml_file: nil
        })

      assert {:ok, "pdf-data"} = Exports.resolve_pdf(invoice)
    end

    test "returns error when no source content" do
      invoice =
        struct!(KsefHub.Invoices.Invoice, %{
          pdf_file: nil,
          xml_file: nil
        })

      assert {:error, :no_source_content} = Exports.resolve_pdf(invoice)
    end
  end

  describe "generate_export/1" do
    test "generates ZIP with CSV and updates batch to completed", %{
      user: user,
      company: company
    } do
      Mox.stub(KsefHub.PdfRenderer.Mock, :generate_pdf, fn _xml, _meta ->
        {:ok, "fake-pdf-binary"}
      end)

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:manual_invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :expense,
        expense_approval_status: :approved
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31],
          invoice_type: "expense"
        )

      assert :ok = Exports.generate_export(batch)

      updated = Repo.get!(ExportBatch, batch.id)
      assert updated.status == :completed
      assert updated.invoice_count == 2
      assert updated.zip_file_id != nil

      downloads = Repo.all(InvoiceDownload)
      assert length(downloads) == 2
    end

    test "packs the CSV, uploaded and rendered PDFs, and errors into the ZIP", %{
      user: user,
      company: company
    } do
      Mox.stub(KsefHub.PdfRenderer.Mock, :generate_pdf, fn
        "<ok/>", _meta -> {:ok, "rendered-pdf"}
        "<broken/>", _meta -> {:error, :render_failed}
      end)

      attrs = [company: company, type: :expense, expense_approval_status: :approved]

      insert(
        :invoice,
        attrs ++
          [
            invoice_number: "uploaded",
            ksef_number: nil,
            issue_date: ~D[2026-01-10],
            xml_file: nil,
            pdf_file: insert(:file, content: "uploaded-pdf", content_type: "application/pdf")
          ]
      )

      insert(
        :invoice,
        attrs ++
          [
            invoice_number: "rendered",
            ksef_number: nil,
            issue_date: ~D[2026-01-11],
            xml_file: insert(:file, content: "<ok/>")
          ]
      )

      insert(
        :invoice,
        attrs ++
          [
            invoice_number: "broken",
            ksef_number: nil,
            issue_date: ~D[2026-01-12],
            xml_file: insert(:file, content: "<broken/>")
          ]
      )

      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31]
        )

      assert :ok = Exports.generate_export(batch)

      %{zip_file: zip_file} = Exports.get_batch_with_file!(company.id, user.id, batch.id)
      {:ok, entries} = :zip.unzip(zip_file.content, [:memory])

      assert [
               {~c"summary.csv", csv},
               {~c"0001_uploaded.pdf", "uploaded-pdf"},
               {~c"0002_rendered.pdf", "rendered-pdf"},
               {~c"_errors.txt", "broken: :render_failed\n"}
             ] = entries

      assert csv =~ "uploaded"
      assert csv =~ "broken"
    end

    test "completes successfully with zero invoices", %{user: user, company: company} do
      batch =
        insert(:export_batch,
          user: user,
          company: company,
          date_from: ~D[2026-01-01],
          date_to: ~D[2026-01-31]
        )

      assert :ok = Exports.generate_export(batch)

      updated = Repo.get!(ExportBatch, batch.id)
      assert updated.status == :completed
      assert updated.invoice_count == 0
    end
  end

  describe "list_training_invoices/3" do
    test "returns approved invoices in date range", %{company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :income
      )

      # Outside range
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-02-15],
        type: :expense,
        expense_approval_status: :approved
      )

      invoices = Exports.list_training_invoices(company.id, ~D[2026-01-01], ~D[2026-01-31])
      assert length(invoices) == 2
    end

    test "includes all invoice types", %{company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved
      )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-20],
        type: :income
      )

      invoices = Exports.list_training_invoices(company.id, ~D[2026-01-01], ~D[2026-01-31])
      types = Enum.map(invoices, & &1.type)
      assert :expense in types
      assert :income in types
    end

    test "excludes duplicates", %{company: company} do
      original =
        insert(:invoice,
          company: company,
          issue_date: ~D[2026-01-15],
          type: :expense,
          expense_approval_status: :approved
        )

      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved,
        duplicate_of: original
      )

      invoices = Exports.list_training_invoices(company.id, ~D[2026-01-01], ~D[2026-01-31])
      assert length(invoices) == 1
    end

    test "preloads payment_requests and category", %{company: company} do
      category = insert(:category, company: company)

      inv =
        insert(:invoice,
          company: company,
          issue_date: ~D[2026-01-15],
          type: :expense,
          expense_approval_status: :approved,
          category: category
        )

      insert(:payment_request, invoice: inv, company: company)

      [invoice] = Exports.list_training_invoices(company.id, ~D[2026-01-01], ~D[2026-01-31])
      assert Ecto.assoc_loaded?(invoice.payment_requests)
      assert Ecto.assoc_loaded?(invoice.category)
      assert length(invoice.payment_requests) == 1
      assert invoice.category.id == category.id
    end

    test "includes excluded invoices", %{company: company} do
      insert(:invoice,
        company: company,
        issue_date: ~D[2026-01-15],
        type: :expense,
        expense_approval_status: :approved,
        is_excluded: true
      )

      invoices = Exports.list_training_invoices(company.id, ~D[2026-01-01], ~D[2026-01-31])
      assert length(invoices) == 1
    end
  end
end
