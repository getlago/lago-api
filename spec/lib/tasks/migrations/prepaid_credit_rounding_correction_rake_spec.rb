# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "migrations:prepaid_credit_rounding_correction" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:prepaid_credit_rounding_correction"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) do
    create(
      :wallet,
      customer:,
      organization:,
      balance_cents: 500,
      credits_balance: 5.0,
      ongoing_balance_cents: 500,
      credits_ongoing_balance: 5.0,
      consumed_amount_cents: 20,
      consumed_credits: 0.2
    )
  end
  let(:invoice) do
    create(
      :invoice,
      customer:,
      organization:,
      status: :finalized,
      payment_status: :succeeded,
      sub_total_including_taxes_amount_cents: 21,
      credit_notes_amount_cents: 0,
      prepaid_credit_amount_cents: 20,
      prepaid_granted_credit_amount_cents: 20,
      prepaid_purchased_credit_amount_cents: nil,
      total_amount_cents: 0,
      total_paid_amount_cents: 0
    )
  end
  let(:inbound) do
    create(
      :wallet_transaction,
      wallet:,
      organization:,
      transaction_type: :inbound,
      transaction_status: :granted,
      amount: 5.2,
      credit_amount: 5.2,
      remaining_amount_cents: 500
    )
  end
  let(:outbound) do
    create(
      :wallet_transaction,
      wallet:,
      organization:,
      invoice:,
      transaction_type: :outbound,
      transaction_status: :invoiced,
      amount: 0.2,
      credit_amount: 0.2
    )
  end

  before do
    create(
      :wallet_transaction_consumption,
      wallet:,
      organization:,
      inbound_wallet_transaction: inbound,
      outbound_wallet_transaction: outbound,
      consumed_amount_cents: 20
    )

    allow(Invoices::GeneratePdfService).to receive(:call)
    allow(Invoices::GenerateXmlService).to receive(:call)

    Rake.application.rake_require("tasks/migrations/prepaid_credit_rounding_correction")
    Rake::Task.define_task(:environment)
    task.reenable
  end

  around do |example|
    ENV["ORGANIZATION_ID"] = organization.id
    ENV["ISSUED_AFTER"] = "2000-01-01"
    ENV["ISSUED_BEFORE"] = "2100-01-01"
    ENV["DRY_RUN"] = "false"
    example.run
  ensure
    ENV["ORGANIZATION_ID"] = nil
    ENV["ISSUED_AFTER"] = nil
    ENV["ISSUED_BEFORE"] = nil
    ENV["DRY_RUN"] = nil
  end

  context "when the wallet has unconsumed credit" do
    before { freeze_time }

    it "adds the missing cent from the existing credit" do
      expect { task.invoke }.to output(/#{invoice.id}/).to_stdout

      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction).to have_attributes(
        wallet_id: wallet.id,
        amount: 0.01,
        credit_amount: 0.01,
        status: "settled",
        settled_at: Time.current,
        transaction_status: "invoiced",
        name: "Rounding correction #{invoice.number}"
      )
      expect(correction.fundings.pluck(:inbound_wallet_transaction_id, :consumed_amount_cents))
        .to eq([[inbound.id, 1]])
      expect(inbound.reload.remaining_amount_cents).to eq(499) # 500 - 1 cent

      expect(wallet.reload).to have_attributes(
        balance_cents: 499,
        credits_balance: 4.99,
        ongoing_balance_cents: 499,
        credits_ongoing_balance: 4.99,
        consumed_amount_cents: 21,
        consumed_credits: 0.21,
        last_balance_sync_at: Time.current,
        last_consumed_credit_at: Time.current
      )

      expect(invoice.reload).to have_attributes(
        prepaid_credit_amount_cents: 21,
        prepaid_granted_credit_amount_cents: 21,
        prepaid_purchased_credit_amount_cents: nil,
        total_amount_cents: 0,
        payment_status: "succeeded",
        total_paid_amount_cents: 0
      )

      expect(Invoices::GeneratePdfService).not_to have_received(:call)
      expect(Invoices::GenerateXmlService).not_to have_received(:call)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when DRY_RUN is not set" do
    before { ENV["DRY_RUN"] = nil }

    it "lists the invoice with its path and writes nothing" do
      expect { task.invoke }
        .to output(/#{invoice.id} #{invoice.number} existing_credit\n.*Summary: existing_credit=1/m).to_stdout
        .and not_change(WalletTransaction, :count)
        .and not_change { wallet.reload.attributes }
        .and not_change { invoice.reload.attributes }

      expect(Invoices::GeneratePdfService).not_to have_received(:call)
    end
  end

  context "when DRY_RUN is true" do
    before { ENV["DRY_RUN"] = "true" }

    it "writes nothing" do
      expect { task.invoke }
        .to output(/#{invoice.id} #{invoice.number} existing_credit/).to_stdout
        .and not_change(WalletTransaction, :count)
        .and not_change { invoice.reload.prepaid_credit_amount_cents }
    end
  end

  context "when the wallet has no unconsumed credit" do
    let(:wallet) do
      create(
        :wallet,
        customer:,
        organization:,
        balance_cents: 0,
        credits_balance: 0,
        ongoing_balance_cents: 0,
        credits_ongoing_balance: 0,
        consumed_amount_cents: 20,
        consumed_credits: 0.2
      )
    end
    let(:inbound) do
      create(
        :wallet_transaction,
        wallet:,
        organization:,
        transaction_type: :inbound,
        transaction_status: :granted,
        amount: 0.2,
        credit_amount: 0.2,
        remaining_amount_cents: 0
      )
    end

    before { freeze_time }

    it "grants the missing cent and consumes it on the invoice" do
      expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} grant\n.*Summary: grant=1/m).to_stdout

      grant = wallet.wallet_transactions.inbound.where.not(id: inbound.id).sole
      expect(grant.reload).to have_attributes(
        amount: 0.01,
        credit_amount: 0.01,
        status: "settled",
        settled_at: Time.current,
        transaction_status: "granted",
        invoice_id: nil,
        remaining_amount_cents: 0, # 1 granted cent - 1 consumed cent
        name: "Rounding correction #{invoice.number}"
      )

      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction).to have_attributes(
        amount: 0.01,
        credit_amount: 0.01,
        transaction_status: "invoiced",
        settled_at: Time.current
      )
      expect(correction.fundings.pluck(:inbound_wallet_transaction_id, :consumed_amount_cents))
        .to eq([[grant.id, 1]])
      expect(inbound.reload.remaining_amount_cents).to eq(0)

      expect(wallet.reload).to have_attributes(
        balance_cents: 0, # +1 granted - 1 consumed
        credits_balance: 0,
        ongoing_balance_cents: 0,
        credits_ongoing_balance: 0,
        consumed_amount_cents: 21, # 20 + 1
        consumed_credits: 0.21,
        last_balance_sync_at: Time.current,
        last_consumed_credit_at: Time.current
      )

      expect(invoice.reload).to have_attributes(
        prepaid_credit_amount_cents: 21,
        prepaid_granted_credit_amount_cents: 21,
        prepaid_purchased_credit_amount_cents: nil,
        total_amount_cents: 0,
        payment_status: "succeeded",
        total_paid_amount_cents: 0
      )
      expect(Invoices::GeneratePdfService).not_to have_received(:call)
      expect(Invoices::GenerateXmlService).not_to have_received(:call)
    end

    context "when the wallet is terminated" do
      before { wallet.mark_as_terminated! }

      it "grants the missing cent" do
        expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} grant/).to_stdout

        expect(wallet.wallet_transactions.inbound.where(name: "Rounding correction #{invoice.number}").count).to eq(1)
        expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 0, consumed_amount_cents: 21)
        expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end
  end

  context "when the wallet has a balance but no available inbound" do
    let(:inbound) do
      create(
        :wallet_transaction,
        wallet:,
        organization:,
        transaction_type: :inbound,
        transaction_status: :granted,
        amount: 0.2,
        credit_amount: 0.2,
        remaining_amount_cents: 0
      )
    end

    it "grants the missing cent" do
      expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} grant/).to_stdout

      expect(wallet.reload).to have_attributes(balance_cents: 500, consumed_amount_cents: 21)
    end
  end

  context "when the wallet balance is 0 but an inbound has remaining credit" do
    let(:wallet) do
      create(
        :wallet,
        customer:,
        organization:,
        balance_cents: 0,
        credits_balance: 0,
        ongoing_balance_cents: 0,
        credits_ongoing_balance: 0,
        consumed_amount_cents: 20,
        consumed_credits: 0.2
      )
    end

    it "grants the missing cent without consuming the inbound" do
      expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} grant/).to_stdout

      grant = wallet.wallet_transactions.inbound.where.not(id: inbound.id).sole
      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction.fundings.pluck(:inbound_wallet_transaction_id, :consumed_amount_cents))
        .to eq([[grant.id, 1]])
      expect(inbound.reload.remaining_amount_cents).to eq(500)
      expect(wallet.reload).to have_attributes(balance_cents: 0, consumed_amount_cents: 21) # 20 + 1
    end
  end

  context "when the wallet is terminated with credit left" do
    before { wallet.mark_as_terminated! }

    it "pays the missing cent from the leftover credit" do
      expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} existing_credit/).to_stdout

      expect(wallet.wallet_transactions.inbound.where.not(id: inbound.id)).to be_empty
      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction.fundings.pluck(:inbound_wallet_transaction_id, :consumed_amount_cents))
        .to eq([[inbound.id, 1]])
      expect(inbound.reload.remaining_amount_cents).to eq(499) # 500 - 1 cent
      expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 499, consumed_amount_cents: 21)
      expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
    end
  end

  context "when two invoices of the same wallet are corrected" do
    let(:wallet) do
      create(
        :wallet,
        customer:,
        organization:,
        balance_cents: 1,
        credits_balance: 0.01,
        ongoing_balance_cents: 1,
        credits_ongoing_balance: 0.01,
        consumed_amount_cents: 20,
        consumed_credits: 0.2
      )
    end
    let(:inbound) do
      create(
        :wallet_transaction,
        wallet:,
        organization:,
        transaction_type: :inbound,
        transaction_status: :granted,
        amount: 0.41,
        credit_amount: 0.41,
        remaining_amount_cents: 1
      )
    end
    let(:second_invoice) do
      create(
        :invoice,
        customer:,
        organization:,
        status: :finalized,
        sub_total_including_taxes_amount_cents: 21,
        credit_notes_amount_cents: 0,
        prepaid_credit_amount_cents: 20,
        prepaid_granted_credit_amount_cents: 20,
        total_amount_cents: 0
      )
    end

    before do
      second_outbound = create(
        :wallet_transaction,
        wallet:,
        organization:,
        invoice: second_invoice,
        transaction_type: :outbound,
        transaction_status: :invoiced,
        amount: 0.2,
        credit_amount: 0.2
      )
      create(
        :wallet_transaction_consumption,
        wallet:,
        organization:,
        inbound_wallet_transaction: inbound,
        outbound_wallet_transaction: second_outbound,
        consumed_amount_cents: 20
      )
    end

    it "takes the existing cent for the first invoice and grants the second" do
      expect { task.invoke }.to output(/Summary: .*existing_credit=1.*grant=1|Summary: .*grant=1.*existing_credit=1/).to_stdout

      expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
      expect(second_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      expect(inbound.reload.remaining_amount_cents).to eq(0)
      expect(wallet.reload).to have_attributes(balance_cents: 0, consumed_amount_cents: 22) # 20 + 1 + 1
    end
  end

  context "when the invoice was synced to an accounting integration" do
    let(:integration) { create(:netsuite_integration, organization:) }
    let(:resource_type) { :invoice }
    let(:resource_organization) { organization }

    before do
      create(:integration_resource, syncable: invoice, integration:, organization: resource_organization, resource_type:)
    end

    it "flags the corrected invoice" do
      expect { task.invoke }
        .to output(
          /#{invoice.id} #{invoice.number} existing_credit synced_to_accounting\n.*Summary: existing_credit=1, synced_to_accounting=1/m
        ).to_stdout

      expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
    end

    context "when the integration is not an accounting one" do
      let(:integration) { create(:anrok_integration, organization:) }

      it "does not flag the invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} existing_credit\n.*Summary: existing_credit=1\n/m).to_stdout
      end
    end

    context "when the synced resource is not an invoice" do
      let(:resource_type) { :payment }

      it "does not flag the invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} existing_credit\n.*Summary: existing_credit=1\n/m).to_stdout
      end
    end

    context "when the synced resource belongs to another organization" do
      let(:resource_organization) { create(:organization) }

      it "does not flag the invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} existing_credit\n.*Summary: existing_credit=1\n/m).to_stdout
      end
    end

    context "when the invoice is skipped" do
      before { invoice.update!(sub_total_including_taxes_amount_cents: 22) }

      it "does not flag the invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} skipped: other_gap\n.*Summary: skipped: other_gap=1\n/m).to_stdout
          .and not_change(WalletTransaction, :count)
      end
    end

    context "when DRY_RUN is not set" do
      before { ENV["DRY_RUN"] = nil }

      it "flags the invoice and writes nothing" do
        expect { task.invoke }
          .to output(
            /#{invoice.id} #{invoice.number} existing_credit synced_to_accounting\n.*Summary: existing_credit=1, synced_to_accounting=1/m
          ).to_stdout
          .and not_change(WalletTransaction, :count)

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
      end
    end

    context "when the wallet has no unconsumed credit" do
      let(:inbound) do
        create(
          :wallet_transaction,
          wallet:,
          organization:,
          transaction_type: :inbound,
          transaction_status: :granted,
          amount: 0.2,
          credit_amount: 0.2,
          remaining_amount_cents: 0
        )
      end

      it "flags the granted invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} grant synced_to_accounting\n.*Summary: grant=1, synced_to_accounting=1/m)
          .to_stdout

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end
  end

  context "when the customer syncs invoices to an accounting integration but the invoice was not synced" do
    before do
      integration = create(:netsuite_integration, organization:)
      integration.update!(sync_invoices: true)
      create(:netsuite_customer, customer:, integration:, organization:)
    end

    it "does not flag the invoice" do
      expect { task.invoke }
        .to output(/#{invoice.id} #{invoice.number} existing_credit\n.*Summary: existing_credit=1\n/m).to_stdout
    end
  end

  context "when the consumed inbound is purchased" do
    let(:inbound) do
      create(
        :wallet_transaction,
        wallet:,
        organization:,
        transaction_type: :inbound,
        transaction_status: :purchased,
        amount: 5.2,
        credit_amount: 5.2,
        remaining_amount_cents: 500
      )
    end

    it "adds the cent to the purchased breakdown" do
      expect { task.invoke }.to output(/existing_credit/).to_stdout

      expect(invoice.reload).to have_attributes(
        prepaid_credit_amount_cents: 21,
        prepaid_granted_credit_amount_cents: 20,
        prepaid_purchased_credit_amount_cents: 1 # nil counts as 0
      )
    end
  end

  context "when the invoice has a credit note" do
    before do
      invoice.update!(sub_total_including_taxes_amount_cents: 31, credit_notes_amount_cents: credit_notes_amount_cents)
    end

    context "when the credit note leaves a 1-cent gap" do
      let(:credit_notes_amount_cents) { 10 }

      it "corrects the invoice" do
        expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} existing_credit/).to_stdout # 31 - 10 - 20 = 1

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end

    context "when the credit note amount is 0" do
      let(:credit_notes_amount_cents) { 0 }

      it "skips the invoice" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} skipped: other_gap/).to_stdout # 31 - 0 - 20 = 11
          .and not_change(WalletTransaction, :count)
      end
    end
  end

  context "when the invoice has no breakdown" do
    before { invoice.update!(prepaid_granted_credit_amount_cents: nil) }

    it "keeps the breakdown empty" do
      expect { task.invoke }.to output(/existing_credit/).to_stdout

      expect(invoice.reload).to have_attributes(
        prepaid_credit_amount_cents: 21,
        prepaid_granted_credit_amount_cents: nil,
        prepaid_purchased_credit_amount_cents: nil
      )
    end
  end

  context "when the wallet rate is not 1" do
    let(:wallet) do
      create(
        :wallet,
        customer:,
        organization:,
        rate_amount: 2,
        balance_cents: 500,
        credits_balance: 2.5,
        ongoing_balance_cents: 500,
        credits_ongoing_balance: 2.5,
        consumed_amount_cents: 20,
        consumed_credits: 0.1
      )
    end

    it "converts the cent to credits" do
      expect { task.invoke }.to output(/existing_credit/).to_stdout

      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction).to have_attributes(amount: 0.01, credit_amount: 0.005) # 0.01 / rate 2

      expect(wallet.reload).to have_attributes(
        balance_cents: 499,
        credits_balance: 2.495, # 2.5 - 0.005
        ongoing_balance_cents: 499,
        credits_ongoing_balance: 2.495,
        consumed_amount_cents: 21,
        consumed_credits: 0.105 # 0.1 + 0.005
      )
    end
  end

  context "when ORGANIZATION_ID is missing" do
    before { ENV["ORGANIZATION_ID"] = nil }

    it "aborts without writing" do
      expect do
        expect { task.invoke }.to raise_error(SystemExit)
      end.to output(/Missing ORGANIZATION_ID/).to_stderr
        .and not_change(WalletTransaction, :count)

      expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
    end
  end

  context "when the invoice belongs to another organization" do
    before { ENV["ORGANIZATION_ID"] = create(:organization).id }

    it "leaves the invoice untouched" do
      expect { task.invoke }
        .to output(/Summary: nothing to correct/).to_stdout
        .and not_change(WalletTransaction, :count)

      expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
    end
  end

  context "with ISSUED_BEFORE" do
    context "when it is missing" do
      before { ENV["ISSUED_BEFORE"] = nil }

      it "aborts without writing" do
        expect do
          expect { task.invoke }.to raise_error(SystemExit)
        end.to output(/Missing ISSUED_BEFORE/).to_stderr
          .and not_change(WalletTransaction, :count)

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
      end
    end

    context "when the invoice is issued on the bound" do
      before { ENV["ISSUED_BEFORE"] = invoice.issuing_date.iso8601 }

      it "excludes the invoice" do
        expect { task.invoke }.to output(/nothing to correct/).to_stdout.and not_change(WalletTransaction, :count)
      end
    end

    context "when the invoice is issued before the bound" do
      before { ENV["ISSUED_BEFORE"] = (invoice.issuing_date + 1.day).iso8601 }

      it "corrects the invoice" do
        expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} existing_credit/).to_stdout
      end
    end

    context "when the date is invalid" do
      before { ENV["ISSUED_BEFORE"] = "2026-13-45" }

      it "aborts without writing" do
        expect do
          expect { task.invoke }.to raise_error(SystemExit)
        end.to output(/Invalid ISSUED_BEFORE/).to_stderr
          .and not_change(WalletTransaction, :count)
      end
    end

    context "when it is not after ISSUED_AFTER" do
      before { ENV["ISSUED_BEFORE"] = "2000-01-01" }

      it "aborts without writing" do
        expect do
          expect { task.invoke }.to raise_error(SystemExit)
        end.to output(/ISSUED_AFTER \(2000-01-01\) must be before ISSUED_BEFORE \(2000-01-01\)/).to_stderr
          .and not_change(WalletTransaction, :count)
      end
    end

    context "when the two dates are swapped" do
      before do
        ENV["ISSUED_AFTER"] = "2100-01-01"
        ENV["ISSUED_BEFORE"] = "2000-01-01"
      end

      it "aborts without writing" do
        expect do
          expect { task.invoke }.to raise_error(SystemExit)
        end.to output(/ISSUED_AFTER \(2100-01-01\) must be before ISSUED_BEFORE \(2000-01-01\)/).to_stderr
          .and not_change(WalletTransaction, :count)
      end
    end
  end

  context "with ISSUED_AFTER" do
    context "when it is missing" do
      before { ENV["ISSUED_AFTER"] = nil }

      it "aborts without writing" do
        expect do
          expect { task.invoke }.to raise_error(SystemExit)
        end.to output(/Missing ISSUED_AFTER/).to_stderr
          .and not_change(WalletTransaction, :count)

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
      end
    end

    context "when the invoice is issued before the bound" do
      before { ENV["ISSUED_AFTER"] = (invoice.issuing_date + 1.day).iso8601 }

      it "excludes the invoice" do
        expect { task.invoke }.to output(/nothing to correct/).to_stdout.and not_change(WalletTransaction, :count)
      end
    end

    context "when the invoice is issued on the bound" do
      before { ENV["ISSUED_AFTER"] = invoice.issuing_date.iso8601 }

      it "corrects the invoice" do
        expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} existing_credit/).to_stdout
      end
    end
  end

  context "when the invoice does not match the search" do
    [
      ["a total above 0", {total_amount_cents: 1}],
      ["a draft status", {status: :draft}],
      ["no prepaid credit", {prepaid_credit_amount_cents: 0, sub_total_including_taxes_amount_cents: 1}],
      ["no gap", {prepaid_credit_amount_cents: 21}]
    ].each do |description, attributes|
      context "with #{description}" do
        before { invoice.update_columns(attributes) } # rubocop:disable Rails/SkipsModelValidations

        it "leaves the invoice untouched" do
          expect { task.invoke }.to output(/nothing to correct/).to_stdout.and not_change(WalletTransaction, :count)
        end
      end
    end
  end

  context "when the invoice cannot be corrected" do
    shared_examples "a skipped invoice" do |reason|
      it "lists the invoice as skipped and leaves it untouched" do
        expect { task.invoke }
          .to output(/#{invoice.id} #{invoice.number} skipped: #{reason}\n.*Summary: skipped: #{reason}=1/m).to_stdout
          .and not_change(WalletTransaction, :count)
          .and not_change { invoice.reload.attributes }

        expect(Invoices::GeneratePdfService).not_to have_received(:call)
      end
    end

    context "when the gap is not 1 cent" do
      before { invoice.update!(sub_total_including_taxes_amount_cents: 22) }

      it_behaves_like "a skipped invoice", "other_gap"
    end

    context "when the invoice is voided" do
      before { invoice.update!(status: :voided) }

      it_behaves_like "a skipped invoice", "voided"
    end

    context "when the invoice has no outbound wallet transaction" do
      let(:outbound) do
        create(:wallet_transaction, wallet:, organization:, transaction_type: :outbound, amount: 0.2, credit_amount: 0.2)
      end

      it_behaves_like "a skipped invoice", "no_outbound"
    end

    context "when the invoice was paid from several wallets" do
      before do
        other_wallet = create(:wallet, customer:, organization:)
        create(:wallet_transaction, wallet: other_wallet, organization:, invoice:, transaction_type: :outbound)
      end

      it_behaves_like "a skipped invoice", "several_wallets"
    end

    context "when the wallet is not traceable" do
      before { wallet.update!(traceable: false) }

      it_behaves_like "a skipped invoice", "not_traceable"
    end

    context "when the wallet is in another currency" do
      before { wallet.update!(currency: "USD", balance_currency: "USD") }

      it_behaves_like "a skipped invoice", "currency_mismatch"
    end
  end

  context "when the task runs twice" do
    it "corrects the invoice once" do
      expect { task.invoke }.to output(/existing_credit/).to_stdout
      task.reenable

      expect { task.invoke }
        .to output(/nothing to correct/).to_stdout
        .and not_change(WalletTransaction, :count)

      expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
    end
  end

  context "when the invoice is corrected" do
    before do
      allow(UsageMonitoring::DispatchWalletAlertsService).to receive(:call)
      allow(Customers::LockService).to receive(:call).and_call_original
    end

    it "sends no webhook, activity log or wallet alert, under the prepaid credit lock" do
      expect { task.invoke }.to output(/existing_credit/).to_stdout

      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Customers::RefreshWalletJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_received(:produce)
      expect(UsageMonitoring::DispatchWalletAlertsService).not_to have_received(:call)
      expect(Customers::LockService).to have_received(:call).with(customer: invoice.customer, scope: :prepaid_credit)
    end
  end

  context "when the wallet is spent before the lock is taken" do
    before do
      allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **kwargs, &block|
        wallet.update!(balance_cents: 0, credits_balance: 0)
        inbound.update!(remaining_amount_cents: 0)
        original.call(**kwargs, &block)
      end
    end

    it "takes the grant path" do
      expect { task.invoke }.to output(/#{invoice.id} #{invoice.number} grant/).to_stdout

      expect(wallet.reload).to have_attributes(balance_cents: 0, consumed_amount_cents: 21)
      expect(invoice.reload.prepaid_credit_amount_cents).to eq(21)
    end
  end

  context "when the invoice is corrected before the lock is taken" do
    before do
      allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **kwargs, &block|
        invoice.update!(prepaid_credit_amount_cents: 21)
        original.call(**kwargs, &block)
      end
    end

    it "skips the invoice" do
      expect { task.invoke }
        .to output(/#{invoice.id} #{invoice.number} skipped: other_gap/).to_stdout
        .and not_change(WalletTransaction, :count)

      expect(wallet.reload.balance_cents).to eq(500)
      expect(Invoices::GeneratePdfService).not_to have_received(:call)
    end
  end

  context "when the correction of one invoice fails" do
    let(:other_customer) { create(:customer, organization:) }
    let(:other_wallet) do
      create(:wallet, customer: other_customer, organization:, balance_cents: 100, credits_balance: 1.0)
    end
    let(:other_invoice) do
      create(
        :invoice,
        customer: other_customer,
        organization:,
        status: :finalized,
        sub_total_including_taxes_amount_cents: 21,
        prepaid_credit_amount_cents: 20,
        total_amount_cents: 0
      )
    end

    before do
      other_inbound = create(
        :wallet_transaction,
        wallet: other_wallet,
        organization:,
        transaction_type: :inbound,
        remaining_amount_cents: 100
      )
      other_outbound = create(
        :wallet_transaction,
        wallet: other_wallet,
        organization:,
        invoice: other_invoice,
        transaction_type: :outbound,
        amount: 0.2,
        credit_amount: 0.2
      )
      create(
        :wallet_transaction_consumption,
        organization:,
        inbound_wallet_transaction: other_inbound,
        outbound_wallet_transaction: other_outbound,
        consumed_amount_cents: 20
      )

      allow(Wallet).to receive(:find_by!).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).tap do |found|
          allow(found).to receive(:update!).and_raise(ActiveRecord::StaleObjectError) if found.id == wallet.id
        end
      end
    end

    it "rolls back that invoice only and goes on" do
      expect { task.invoke }
        .to output(
          a_string_including(
            "#{invoice.id} #{invoice.number} error: ActiveRecord::StaleObjectError",
            "#{other_invoice.id} #{other_invoice.number} existing_credit"
          ).and(match(/Summary: .*error=1/))
        ).to_stdout

      expect(invoice.wallet_transactions.count).to eq(1)
      expect(wallet.wallet_transactions.count).to eq(2)
      expect(wallet.reload.balance_cents).to eq(500)
      expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)

      expect(other_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      expect(other_wallet.reload.balance_cents).to eq(99)
    end

    context "when the first classification raises" do
      before do
        allow(Wallet).to receive(:find_by!).and_wrap_original do |original, **kwargs|
          raise ActiveRecord::RecordNotFound if kwargs[:id] == wallet.id

          original.call(**kwargs)
        end
      end

      it "lists that invoice and goes on" do
        expect { task.invoke }
          .to output(
            a_string_including(
              "#{invoice.id} #{invoice.number} error: ActiveRecord::RecordNotFound",
              "#{other_invoice.id} #{other_invoice.number} existing_credit"
            ).and(match(/Summary: .*error=1/))
          ).to_stdout

        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
        expect(other_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end

    context "when a service fails" do
      before do
        allow(Wallet).to receive(:find_by!).and_call_original
        allow(WalletTransactions::CreateService).to receive(:call!).and_wrap_original do |original, **kwargs|
          raise BaseService::FailedResult.new(BaseService::Result.new, "x") if kwargs[:wallet].id == wallet.id

          original.call(**kwargs)
        end
      end

      it "lists that invoice and goes on" do
        expect { task.invoke }
          .to output(
            a_string_including(
              "#{invoice.id} #{invoice.number} error: BaseService::FailedResult: x",
              "#{other_invoice.id} #{other_invoice.number} existing_credit"
            ).and(match(/Summary: .*error=1/))
          ).to_stdout

        expect(invoice.wallet_transactions.count).to eq(1)
        expect(wallet.reload.balance_cents).to eq(500)
        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
        expect(other_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end

    context "when the customer lock cannot be acquired" do
      before do
        allow(Wallet).to receive(:find_by!).and_call_original
        allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **kwargs, &block|
          raise BaseLockService::FailedToAcquireLock, "Failed to acquire lock" if kwargs[:customer].id == customer.id

          original.call(**kwargs, &block)
        end
      end

      it "lists that invoice and goes on" do
        expect { task.invoke }
          .to output(
            a_string_including(
              "#{invoice.id} #{invoice.number} error: BaseLockService::FailedToAcquireLock",
              "#{other_invoice.id} #{other_invoice.number} existing_credit"
            ).and(match(/Summary: .*error=1/))
          ).to_stdout

        expect(invoice.wallet_transactions.count).to eq(1)
        expect(wallet.reload.balance_cents).to eq(500)
        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
        expect(other_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end

    context "when the accounting sync check fails" do
      before do
        allow(Wallet).to receive(:find_by!).and_call_original
        allow(PrepaidCreditRoundingCorrection).to receive(:new).and_wrap_original do |original, **kwargs|
          original.call(**kwargs).tap do |correction|
            allow(correction).to receive(:synced_to_accounting?).and_call_original
            allow(correction).to receive(:synced_to_accounting?)
              .with(having_attributes(id: invoice.id))
              .and_raise(ActiveRecord::StatementInvalid, "statement timeout")
          end
        end
      end

      it "lists that invoice without correcting it and goes on" do
        expect { task.invoke }
          .to output(
            a_string_including(
              "#{invoice.id} #{invoice.number} error: ActiveRecord::StatementInvalid",
              "#{other_invoice.id} #{other_invoice.number} existing_credit"
            ).and(match(/Summary: .*error=1/))
          ).to_stdout

        expect(invoice.wallet_transactions.count).to eq(1)
        expect(wallet.reload.balance_cents).to eq(500)
        expect(invoice.reload.prepaid_credit_amount_cents).to eq(20)
        expect(other_invoice.reload.prepaid_credit_amount_cents).to eq(21)
      end
    end

    context "when an unexpected error is raised" do
      before do
        allow(Wallet).to receive(:find_by!).and_raise(NoMethodError)
      end

      it "stops the run" do
        expect { task.invoke }.to raise_error(NoMethodError).and output.to_stdout
      end
    end
  end

  context "when the invoice has documents" do
    before do
      invoice.file.attach(io: File.open(Rails.root.join("spec/fixtures/blank.pdf")), filename: "invoice.pdf")
      invoice.xml_file.attach(io: File.open(Rails.root.join("spec/fixtures/blank.xml")), filename: "invoice.xml")
    end

    it "keeps the issued files" do
      expect { task.invoke }
        .to output(/#{invoice.id} #{invoice.number} existing_credit\n/).to_stdout
        .and not_change { invoice.reload.file.blob.id }
        .and not_change { invoice.reload.xml_file.blob.id }

      expect(invoice.prepaid_credit_amount_cents).to eq(21) # 20 + 1 cent
      expect(Invoices::GeneratePdfService).not_to have_received(:call)
      expect(Invoices::GenerateXmlService).not_to have_received(:call)
    end
  end
end
