# frozen_string_literal: true

require "rails_helper"

RSpec.describe MultiCustomerConnections::BackfillInvoiceConnectionsService do
  subject(:result) { described_class.call(organization:, dry_run:, batch_size:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:payment_connection) { create(:stripe_customer, customer:, organization:, is_default: true) }
  let(:tax_connection) { create(:anrok_customer, customer:, organization:, is_default: true) }
  let(:accounting_connection) { create(:netsuite_customer, customer:, organization:, is_default: true) }
  let(:crm_connection) { create(:hubspot_customer, customer:, organization:, is_default: true) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:dry_run) { false }
  let(:batch_size) { 1000 }

  before do
    payment_connection
    tax_connection
    accounting_connection
    crm_connection
    invoice
  end

  def snapshot_of(invoice)
    invoice.invoice_connections.reload.map do |connection|
      [connection.category, connection.payment_provider_customer_id, connection.integration_customer_id]
    end
  end

  describe "#call" do
    it "snapshots the customer default connection of every category that has one" do
      expect(result).to be_success
      expect(result.summary).to eq({invoices_snapshotted: 1})

      expect(snapshot_of(invoice)).to contain_exactly(
        ["payment", payment_connection.id, nil],
        ["tax", nil, tax_connection.id],
        ["accounting", nil, accounting_connection.id],
        ["crm", nil, crm_connection.id]
      )
      expect(invoice.invoice_connections.pluck(:organization_id).uniq).to eq([organization.id])
    end

    context "when dry_run is true" do
      let(:dry_run) { true }

      it "counts the invoices without creating any snapshot" do
        expect(result.summary).to eq({invoices_snapshotted: 1})
        expect(InvoiceConnection.count).to eq(0)
      end
    end

    context "when the customer has several invoices" do
      let(:other_invoice) { create(:invoice, customer:, organization:) }

      before { other_invoice }

      it "snapshots every invoice" do
        expect(result.summary).to eq({invoices_snapshotted: 2})
        expect(InvoiceConnection.where(invoice: [invoice, other_invoice]).count).to eq(8) # 2 invoices x 4 categories
      end

      context "when the invoices span several batches" do
        let(:batch_size) { 1 }

        it "snapshots every invoice" do
          expect(result.summary).to eq({invoices_snapshotted: 2})
          expect(InvoiceConnection.where(invoice: [invoice, other_invoice]).count).to eq(8)
        end
      end
    end

    context "when a snapshot row is written while the backfill runs" do
      let(:concurrent_connection) do
        build(:invoice_connection, invoice:, organization:, category: "payment", payment_provider_customer: nil)
      end

      before do
        allow(InvoiceConnection).to receive(:insert_all).and_wrap_original do |original, *args, **kwargs|
          concurrent_connection.save!
          original.call(*args, **kwargs)
        end
      end

      it "keeps the existing row and inserts the others" do
        expect(result.summary).to eq({invoices_snapshotted: 1})
        expect(snapshot_of(invoice)).to contain_exactly(
          ["payment", nil, nil],
          ["tax", nil, tax_connection.id],
          ["accounting", nil, accounting_connection.id],
          ["crm", nil, crm_connection.id]
        )
      end
    end

    context "when the customers span several batches" do
      let(:other_customer) { create(:customer, organization:) }
      let(:other_invoice) { create(:invoice, customer: other_customer, organization:) }
      let(:batch_size) { 1 }

      before do
        create(:stripe_customer, customer: other_customer, organization:, is_default: true)
        other_invoice
      end

      it "snapshots the invoices of every customer" do
        expect(result.summary).to eq({invoices_snapshotted: 2})
        expect(other_invoice.invoice_connections.count).to eq(1)
      end
    end

    context "when the invoice already has a snapshot" do
      let(:existing_connection) do
        create(:invoice_connection, invoice:, organization:, category: "payment", payment_provider_customer: nil)
      end

      before { existing_connection }

      it "leaves it unchanged" do
        expect(result.summary).to eq({})
        expect(invoice.invoice_connections.reload).to eq([existing_connection])
        expect(existing_connection.reload.payment_provider_customer_id).to be_nil
      end

      context "when dry_run is true" do
        let(:dry_run) { true }

        it "does not count it" do
          expect(result.summary).to eq({})
        end
      end
    end

    context "when the customer is discarded" do
      before { customer.discard }

      it "snapshots its invoices" do
        expect(result.summary).to eq({invoices_snapshotted: 1})
        expect(invoice.invoice_connections.count).to eq(4)
      end
    end

    context "when the customer has no connection" do
      let(:payment_connection) { nil }
      let(:tax_connection) { nil }
      let(:accounting_connection) { nil }
      let(:crm_connection) { nil }

      it "skips its invoices" do
        expect(result.summary).to eq({})
        expect(invoice.invoice_connections.count).to eq(0)
      end
    end

    context "when the customer only has a discarded connection" do
      let(:tax_connection) { nil }
      let(:accounting_connection) { nil }
      let(:crm_connection) { nil }

      before { payment_connection.discard }

      it "skips its invoices" do
        expect(result.summary).to eq({})
        expect(invoice.invoice_connections.count).to eq(0)
      end
    end

    context "when the only connection of the customer is not the default yet" do
      let(:payment_connection) { create(:stripe_customer, customer:, organization:, is_default: false) }
      let(:tax_connection) { nil }
      let(:accounting_connection) { nil }
      let(:crm_connection) { nil }

      it "skips its invoices until BackfillConnectionsService marks it default" do
        expect(result.summary).to eq({})
        expect(invoice.invoice_connections.count).to eq(0)
      end
    end

    context "when the customer has a connection in a single category" do
      let(:tax_connection) { nil }
      let(:accounting_connection) { nil }
      let(:crm_connection) { nil }

      it "snapshots only that category" do
        expect(result.summary).to eq({invoices_snapshotted: 1})
        expect(snapshot_of(invoice)).to eq([["payment", payment_connection.id, nil]])
      end
    end

    context "when the customer has several connections in a category" do
      let(:accounting_connection) { create(:netsuite_customer, customer:, organization:) }
      let(:other_accounting_connection) { create(:xero_customer, customer:, organization:) }

      before { other_accounting_connection }

      it "skips its invoices when none is the default" do
        expect(result.summary).to eq({ambiguous_customers: 1})
        expect(invoice.invoice_connections.count).to eq(0)
      end

      context "when one is the default" do
        before { other_accounting_connection.update!(is_default: true) }

        it "snapshots the default one" do
          expect(result.summary).to eq({invoices_snapshotted: 1})
          expect(invoice.invoice_connections.find_by(category: "accounting").integration_customer_id)
            .to eq(other_accounting_connection.id)
        end
      end
    end

    context "when the invoice is paid" do
      let(:invoice) { create(:invoice, customer:, organization:, payment_status: :succeeded) }
      let(:old_connection) { create(:gocardless_customer, customer:, organization:, is_default: false) }
      let(:payment_row) { invoice.invoice_connections.find_by(category: "payment") }

      def pay(payable, connection, **attributes)
        create(:payment, payable:, customer:, organization:, payment_provider: nil,
          payment_provider_customer: connection, payable_payment_status: "succeeded", **attributes)
      end

      context "with a connection that is no longer the default" do
        before { pay(invoice, old_connection) }

        it "snapshots the connection it was paid through" do
          expect(result.summary).to eq({invoices_snapshotted: 1})
          expect(payment_row.payment_provider_customer_id).to eq(old_connection.id)
        end

        context "when that connection is discarded" do
          before { old_connection.discard! }

          it "still snapshots it" do
            result
            expect(payment_row.payment_provider_customer_id).to eq(old_connection.id)
          end
        end

        context "when the customer has no connection anymore" do
          let(:payment_connection) { nil }
          let(:tax_connection) { nil }
          let(:accounting_connection) { nil }
          let(:crm_connection) { nil }

          before { old_connection.discard! }

          it "snapshots the connection it was paid through" do
            expect(result.summary).to eq({invoices_snapshotted: 1})
            expect(snapshot_of(invoice)).to eq([["payment", old_connection.id, nil]])
          end

          context "when dry_run is true" do
            let(:dry_run) { true }

            it "counts the invoice without creating any snapshot" do
              expect(result.summary).to eq({invoices_snapshotted: 1})
              expect(InvoiceConnection.count).to eq(0)
            end
          end
        end
      end

      context "with several succeeded payments" do
        before do
          pay(invoice, old_connection, created_at: 1.day.ago)
          pay(invoice, payment_connection, created_at: 2.days.ago)
        end

        it "snapshots the connection of the latest one" do
          result
          expect(payment_row.payment_provider_customer_id).to eq(old_connection.id)
        end
      end

      context "with a payment made through a payment request" do
        let(:payment_request) { create(:payment_request, :succeeded, customer:, organization:, invoices: [invoice]) }

        before { pay(payment_request, old_connection) }

        it "snapshots the connection of its payment" do
          result
          expect(payment_row.payment_provider_customer_id).to eq(old_connection.id)
        end
      end

      context "with a failed payment on another connection" do
        before { pay(invoice, old_connection, payable_payment_status: "failed") }

        it "snapshots the default connection" do
          result
          expect(payment_row.payment_provider_customer_id).to eq(payment_connection.id)
        end
      end

      context "without any payment recording the connection" do
        it "snapshots the default connection" do
          result
          expect(payment_row.payment_provider_customer_id).to eq(payment_connection.id)
        end
      end
    end

    context "when an unpaid invoice was partially paid through another connection" do
      let(:old_connection) { create(:gocardless_customer, customer:, organization:, is_default: false) }

      before do
        create(:payment, payable: invoice, customer:, organization:, payment_provider: nil,
          payment_provider_customer: old_connection, payable_payment_status: "succeeded")
      end

      it "snapshots the default connection, which the next attempt uses" do
        result
        expect(invoice.invoice_connections.find_by(category: "payment").payment_provider_customer_id).to eq(payment_connection.id)
      end
    end

    context "when the invoice was synced to another integration than the default" do
      let(:old_integration) { create(:xero_integration, organization:) }
      let(:old_connection) { create(:xero_customer, customer:, organization:, integration: old_integration, is_default: false) }
      let(:accounting_row) { invoice.invoice_connections.find_by(category: "accounting") }

      before do
        old_connection
        create(:integration_resource, syncable: invoice, integration: old_integration, resource_type: :invoice)
      end

      it "snapshots the connection it was synced through, and the default of the other categories" do
        result
        expect(snapshot_of(invoice)).to contain_exactly(
          ["payment", payment_connection.id, nil],
          ["tax", nil, tax_connection.id],
          ["accounting", nil, old_connection.id],
          ["crm", nil, crm_connection.id]
        )
      end

      context "when that connection was deleted since" do
        before { old_connection.destroy! }

        it "creates a row without connection" do
          result
          expect(accounting_row).to be_present
          expect(accounting_row.integration_customer_id).to be_nil
        end

        context "when the invoice was synced to the default integration before" do
          before do
            create(:integration_resource, syncable: invoice, integration: accounting_connection.integration,
              resource_type: :invoice, created_at: 1.day.ago)
          end

          it "snapshots the connection that still exists" do
            result
            expect(accounting_row.integration_customer_id).to eq(accounting_connection.id)
          end
        end
      end
    end

    context "when the default connections were created after the invoice was issued" do
      let(:invoice) { create(:invoice, customer:, organization:, issuing_date: 1.month.ago, finalized_at: 1.month.ago, created_at: 1.month.ago) }

      it "still snapshots them" do
        result
        expect(invoice.invoice_connections.count).to eq(4)
      end
    end

    context "when an invoice belongs to another organization" do
      let(:other_invoice) { create(:invoice) }

      before do
        create(:stripe_customer, customer: other_invoice.customer, organization: other_invoice.organization, is_default: true)
      end

      it "does not snapshot it" do
        expect(result.summary).to eq({invoices_snapshotted: 1})
        expect(invoice.invoice_connections.count).to eq(4)
        expect(other_invoice.invoice_connections.count).to eq(0)
      end
    end
  end
end
