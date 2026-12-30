# frozen_string_literal: true

require "rails_helper"

describe Invoices::CreateCreditPurchaseService do
  subject(:result) { described_class.call(wallet_transaction:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, :with_stripe_payment_provider, organization:, timezone: "America/New_York") }
  let(:contract) { create(:contract, organization:, customer:, purchase_order_number: "PO-1") }
  let(:tax_application) { "tax_on_purchase" }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application:, balance_cents: 5_000) }
  let(:invoice_requires_successful_payment) { true }
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      invoice_requires_successful_payment:,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end
  let(:tax) { create(:tax, organization:, rate: 20) }

  context "when the organization subscribes to wallet transactions" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

    it "reports the entry once when linking its invoice" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
        .with("contract_wallet_transaction.created", wallet_transaction, anything)

      expect { described_class.call(wallet_transaction:) }.not_to have_enqueued_job(SendWebhookJob)
    end
  end

  shared_examples "an untaxed hidden purchase" do
    it "builds the invoice open with no tax" do
      expect { result }.not_to have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)

      expect(result).to be_success
      expect(result.invoice).to have_attributes(
        status: "open",
        tax_status: nil,
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        sub_total_excluding_taxes_amount_cents: 8_000,
        sub_total_including_taxes_amount_cents: 8_000,
        total_amount_cents: 8_000
      )
      expect(result.invoice.applied_taxes).to be_empty
      expect(result.fee.applied_taxes).to be_empty
      expect(result.fee.taxes_amount_cents).to eq(0)
    end
  end

  shared_examples "a purchase waiting for provider taxes" do
    it "builds the invoice open, untaxed, with its taxes pending" do
      expect(result).to be_success
      expect(result.invoice.reload).to have_attributes(
        status: "open",
        tax_status: "pending",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        sub_total_excluding_taxes_amount_cents: 8_000,
        sub_total_including_taxes_amount_cents: 0,
        total_amount_cents: 0 # unknown until the provider answers
      )
      expect(result.invoice.applied_taxes).to be_empty
      expect(result.fee.applied_taxes).to be_empty
      expect(result.fee.taxes_amount_cents).to eq(0)
    end

    it "enqueues one tax job after commit" do
      expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).exactly(:once)

      expect(Invoices::ProviderTaxes::PullTaxesAndApplyJob).to have_been_enqueued.with(invoice: result.invoice)
    end
  end

  shared_examples "a purchase waiting for the VIES check" do
    it "builds the invoice open, untaxed, with its taxes pending" do
      expect { result }.not_to have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)

      expect(result).to be_success
      expect(result.invoice.reload).to have_attributes(
        status: "open",
        tax_status: "pending",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        sub_total_excluding_taxes_amount_cents: 8_000,
        sub_total_including_taxes_amount_cents: 0,
        total_amount_cents: 0 # unknown until the check ends
      )
      expect(result.invoice.applied_taxes).to be_empty
      expect(result.fee.applied_taxes).to be_empty
      expect(result.fee.taxes_amount_cents).to eq(0)
    end
  end

  shared_examples "a purchase paid at build" do
    it "requests one payment with no wait" do
      expect { result }.to have_enqueued_job(Invoices::Payments::CreateJob).exactly(:once).at(:no_wait)

      expect(Invoices::Payments::CreateJob)
        .to have_been_enqueued.with(invoice: result.invoice, payment_provider: :stripe, payment_method_params: {})
    end
  end

  shared_examples "an unpaid purchase" do
    it "requests no payment" do
      expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)

      expect(result).to be_success
    end
  end

  shared_examples "a purchase taxed without the provider" do
    it "calls no tax provider" do
      expect(result).to be_success
      expect(a_request(:any, //)).not_to have_been_made
    end
  end

  shared_examples "a purchase finalized in a job" do |total_amount_cents|
    it "leaves the invoice open with its entry pending" do
      expect(result).to be_success
      expect(result.invoice.reload).to have_attributes(status: "open", total_amount_cents:)
      expect(wallet_transaction.reload).to be_pending
      expect(wallet.reload.balance_cents).to eq(5_000)
    end

    it "finalizes the invoice in one job once the transaction commits" do
      expect { result }.to have_enqueued_job_after_commit(Invoices::FinalizeCreditPurchaseJob).exactly(:once)

      expect(Invoices::FinalizeCreditPurchaseJob).to have_been_enqueued.with(result.invoice)
    end

    it "requests no payment and sends no webhook" do
      expect { result }
        .to not_have_enqueued_job(Invoices::Payments::CreateJob)
        .and not_have_enqueued_job(SendWebhookJob)

      expect(result).to be_success
    end
  end

  shared_examples "a hidden purchase with its entry pending" do
    it "neither finalizes the invoice nor settles the entry" do
      expect { result }
        .to not_change { wallet.reload.balance_cents }
        .and not_have_enqueued_job(SendWebhookJob)
        .and not_have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)

      expect(result).to be_success
      expect(result.invoice.reload.status).to eq("open")
      expect(wallet_transaction.reload.status).to eq("pending")
    end
  end

  shared_examples "a refused entry" do |code|
    before { wallet_transaction }

    it "writes nothing" do
      expect { result }
        .to not_change(Invoice, :count)
        .and not_change(Fee, :count)
        .and not_change { wallet_transaction.reload.invoice_id }

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq(code)
    end
  end

  it "builds a hidden purchase invoice on the customer's billing entity" do
    # 02:00 UTC on 16 March is 22:00 on 15 March in New York
    travel_to(Time.utc(2026, 3, 16, 2)) do
      expect { result }.to change(Invoice, :count).by(1).and change(Fee, :count).by(1)

      expect(result).to be_success
      expect(result.invoice).to have_attributes(
        invoice_type: "credit_purchase",
        status: "open",
        customer:,
        currency: wallet.currency,
        billing_entity: customer.billing_entity,
        purchase_order_number: "PO-1",
        issuing_date: Date.new(2026, 3, 15),
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        total_amount_cents: 8_000
      )
      expect(result.fee).to have_attributes(
        invoice: result.invoice,
        fee_type: "credit_purchase",
        amount_cents: 8_000,
        invoiceable: wallet_transaction,
        contract_id: nil,
        contract_rate_card_id: nil
      )
    end
  end

  it "links the entry and leaves it pending with its wallet untouched" do
    expect(result).to be_success
    expect(wallet_transaction.reload).to have_attributes(
      invoice: result.invoice,
      status: "pending",
      remaining_credit_amount_cents: 10_000
    )
    expect(wallet.reload.balance_cents).to eq(5_000)
  end

  it "sends no webhook, tax job, finalization job or payment yet" do
    expect { result }
      .to not_have_enqueued_job(SendWebhookJob)
      .and not_have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
      .and not_have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
      .and not_change(Payment, :count)
  end

  it_behaves_like "a purchase paid at build"

  context "when the customer has no payment provider" do
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }

    it_behaves_like "an unpaid purchase"
  end

  context "when the caller already holds a transaction" do
    subject(:result) { ActiveRecord::Base.transaction { described_class.call(wallet_transaction:) } }

    it "requests the payment once the caller commits" do
      expect { result }.to have_enqueued_job(Invoices::Payments::CreateJob).exactly(:once).at(:no_wait)

      expect(result).to be_success
    end

    it "requests no payment before the outer commit" do
      expect { result }.to have_enqueued_job_after_commit(Invoices::Payments::CreateJob).exactly(:once)
    end

    context "when the caller rolls back" do
      subject(:result) do
        ActiveRecord::Base.transaction do
          described_class.call(wallet_transaction:)
          raise ActiveRecord::Rollback
        end
      end

      it "requests no payment" do
        expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
      end
    end
  end

  context "when the wallet has a tax" do
    before { create(:catalog_wallet_applied_tax, catalog_wallet: wallet, tax:, organization:) }

    it "taxes the fee then totals the invoice" do
      expect(result).to be_success
      expect(result.fee).to have_attributes(taxes_amount_cents: 1_600, taxes_rate: 20) # 8_000 * 20 / 100
      expect(result.fee.applied_taxes.map(&:tax_id)).to eq([tax.id])
      expect(result.invoice.reload).to have_attributes(
        status: "open",
        fees_amount_cents: 8_000,
        sub_total_excluding_taxes_amount_cents: 8_000,
        taxes_amount_cents: 1_600, # 8_000 * 20 / 100
        sub_total_including_taxes_amount_cents: 9_600, # 8_000 + 1_600
        total_amount_cents: 9_600 # 8_000 + 1_600
      )
      expect(result.invoice.applied_taxes.map(&:tax_id)).to eq([tax.id])
    end

    it_behaves_like "a purchase paid at build"

    context "when the organization has used a checkout URL" do
      before { create(:payment_intent, invoice: create(:invoice, customer:, organization:)) }

      it_behaves_like "a purchase paid at build"

      context "when the organization skips the credit invoice auto-payment delay" do
        before { organization.enable_feature_flag!(:skip_credit_invoice_auto_payment_delay) }

        it_behaves_like "a purchase paid at build"
      end
    end

    context "when the customer's VIES check is running" do
      let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
      let(:customer) do
        create(:customer, :with_stripe_payment_provider, organization:, billing_entity:, timezone: "America/New_York")
      end

      before { create(:pending_vies_check, customer:) }

      it_behaves_like "a purchase waiting for the VIES check"
      it_behaves_like "a purchase taxed without the provider"
      it_behaves_like "an unpaid purchase"
    end
  end

  context "when the customer is linked to a tax provider" do
    let(:customer) do
      create(:customer, :with_tax_integration, :with_stripe_payment_provider, organization:, timezone: "America/New_York")
    end

    it_behaves_like "a purchase waiting for provider taxes"
    it_behaves_like "a purchase taxed without the provider"
    it_behaves_like "an unpaid purchase"

    context "when the caller already holds a transaction" do
      subject(:result) { ActiveRecord::Base.transaction { described_class.call(wallet_transaction:) } }

      it "enqueues the tax job once the caller commits" do
        expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).exactly(:once)
      end
    end

    context "when the wallet has a tax" do
      before { create(:catalog_wallet_applied_tax, catalog_wallet: wallet, tax:, organization:) }

      it_behaves_like "a purchase waiting for provider taxes"
      it_behaves_like "an unpaid purchase"
    end

    context "when the customer's VIES check is running" do
      let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
      let(:customer) do
        create(
          :customer,
          :with_tax_integration,
          :with_stripe_payment_provider,
          organization:,
          billing_entity:,
          timezone: "America/New_York"
        )
      end

      before { create(:pending_vies_check, customer:) }

      it_behaves_like "a purchase waiting for provider taxes"
      it_behaves_like "an unpaid purchase"
    end

    context "when the provider is Avalara" do
      let(:customer) { create(:customer, :with_stripe_payment_provider, organization:, timezone: "America/New_York") }
      let(:integration) { create(:avalara_integration, organization:) }

      before { create(:avalara_customer, integration:, customer:) }

      it_behaves_like "a purchase waiting for provider taxes"
      it_behaves_like "an unpaid purchase"
    end
  end

  context "when the wallet has no tax" do
    context "when the customer has a tax" do
      before { create(:customer_applied_tax, customer:, tax:, organization:) }

      it "taxes the fee with the customer's tax then totals the invoice" do
        expect(result).to be_success
        expect(result.fee.taxes_amount_cents).to eq(1_600) # 8_000 * 20 / 100
        expect(result.invoice.total_amount_cents).to eq(9_600) # 8_000 + 1_600
        expect(result.invoice.applied_taxes.map(&:tax_id)).to eq([tax.id])
      end

      it_behaves_like "a purchase paid at build"
    end
  end

  context "when the wallet is taxed on consumption" do
    let(:tax_application) { "tax_on_consumption" }

    before do
      create(:customer_applied_tax, customer:, tax:, organization:)
      create(:billing_entity_applied_tax, billing_entity: customer.billing_entity, tax:, organization:)
    end

    # Lago chain: the wallet's taxes and the customer's are skipped, so tax 0 and total 8_000, the price
    it_behaves_like "an untaxed hidden purchase"
    it_behaves_like "a purchase paid at build"

    context "when the customer is linked to a tax provider" do
      let(:customer) do
        create(:customer, :with_tax_integration, :with_stripe_payment_provider, organization:, timezone: "America/New_York")
      end

      it_behaves_like "an untaxed hidden purchase"
      it_behaves_like "a purchase taxed without the provider"
      it_behaves_like "a purchase paid at build"

      context "when the payment job runs" do
        include_context "with Stripe configured for customer"

        let(:customer) { create(:customer, :with_tax_integration, organization:, timezone: "America/New_York") }
        let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }

        before do
          stub_request(:post, payment_intents_url).and_return(
            status: 200,
            body: {id: "pi_purchase", object: "payment_intent", status: "succeeded", amount: 8_000, currency: "eur"}.to_json
          )
        end

        it "charges the price, untaxed, against the invoice id" do
          perform_enqueued_jobs(only: Invoices::Payments::CreateJob) { result }

          invoice = result.invoice.reload
          expect(invoice).to have_attributes(
            status: "open",
            currency: "EUR",
            taxes_amount_cents: 0,
            total_amount_cents: 8_000, # the price: the Lago chain skips every tax of a tax_on_consumption purchase
            payment_status: "succeeded",
            total_paid_amount_cents: 8_000
          )
          expect(
            a_request(:post, payment_intents_url).with(
              body: hash_including(
                "amount" => "8000", # 8_000 cents, Stripe reads EUR in cents
                "currency" => "eur",
                "description" => "#{customer.billing_entity.name} - Invoice #{invoice.id}"
              )
            )
          ).to have_been_made.once
          expect(invoice.payments.sole).to have_attributes(
            provider_payment_id: "pi_purchase",
            amount_cents: 8_000,
            amount_currency: "EUR",
            payable_payment_status: "succeeded"
          )
        end
      end
    end

    context "when the customer's VIES check is running" do
      let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
      let(:customer) do
        create(:customer, :with_stripe_payment_provider, organization:, billing_entity:, timezone: "America/New_York")
      end

      before { create(:pending_vies_check, customer:) }

      it_behaves_like "an untaxed hidden purchase"
      it_behaves_like "a purchase taxed without the provider"
      it_behaves_like "a purchase paid at build"
    end
  end

  context "when the entry leaves the payment requirement unset" do
    let(:invoice_requires_successful_payment) { nil }

    it_behaves_like "a hidden purchase with its entry pending"
    it_behaves_like "a purchase paid at build"
  end

  context "when the invoice is finalized before its payment" do
    let(:invoice_requires_successful_payment) { false }

    it_behaves_like "a purchase finalized in a job", 8_000

    context "when the entry already has its open invoice" do
      let(:first_result) { described_class.call(wallet_transaction: CatalogWalletTransaction.find(wallet_transaction.id)) }

      before { first_result }

      it "returns the same invoice without a second finalization" do
        expect { result }
          .to not_have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
          .and not_have_enqueued_job(Invoices::Payments::CreateJob)

        expect(result).to be_success
        expect(result.invoice).to eq(first_result.invoice)
        expect(result.invoice.reload.status).to eq("open")
      end
    end

    context "when the caller already holds a transaction" do
      subject(:result) { ActiveRecord::Base.transaction { described_class.call(wallet_transaction:) } }

      it "enqueues the finalization once the caller commits" do
        expect { result }.to have_enqueued_job_after_commit(Invoices::FinalizeCreditPurchaseJob).exactly(:once)
      end

      context "when the caller rolls back" do
        subject(:result) do
          ActiveRecord::Base.transaction do
            described_class.call(wallet_transaction:)
            raise ActiveRecord::Rollback
          end
        end

        before { wallet_transaction }

        it "enqueues nothing" do
          expect { result }
            .to not_have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)
            .and not_have_enqueued_job(SendWebhookJob)
            .and not_have_enqueued_job(Invoices::Payments::CreateJob)

          expect(wallet_transaction.reload).to have_attributes(status: "pending", invoice_id: nil)
        end
      end
    end

    context "when the wallet has a tax" do
      before { create(:catalog_wallet_applied_tax, catalog_wallet: wallet, tax:, organization:) }

      it_behaves_like "a purchase finalized in a job", 9_600 # 8_000 + 8_000 * 20%
    end

    context "when the customer is linked to a tax provider" do
      let(:customer) do
        create(:customer, :with_tax_integration, :with_stripe_payment_provider, organization:, timezone: "America/New_York")
      end

      it_behaves_like "a purchase waiting for provider taxes"
      it_behaves_like "a hidden purchase with its entry pending"
      it_behaves_like "an unpaid purchase"

      context "when the wallet is taxed on consumption" do
        let(:tax_application) { "tax_on_consumption" }

        it_behaves_like "a purchase finalized in a job", 8_000

        it "asks the provider for nothing" do
          expect { result }
            .to not_have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
            .and not_have_enqueued_job(Integrations::Aggregator::Taxes::Invoices::CreateJob)

          expect(result.invoice.reload.tax_status).to be_nil
        end
      end
    end

    context "when the customer's VIES check is running" do
      let(:billing_entity) { create(:billing_entity, organization:, eu_tax_management: true) }
      let(:customer) do
        create(:customer, :with_stripe_payment_provider, organization:, billing_entity:, timezone: "America/New_York")
      end

      before { create(:pending_vies_check, customer:) }

      it_behaves_like "a purchase waiting for the VIES check"
      it_behaves_like "a hidden purchase with its entry pending"
      it_behaves_like "an unpaid purchase"
    end

    context "when another invoice holds the numbering lock" do
      let(:billing_entity) { create(:billing_entity, organization:, document_numbering: "per_billing_entity") }
      let(:customer) do
        create(:customer, :with_stripe_payment_provider, organization:, billing_entity:, timezone: "America/New_York")
      end

      around do |test|
        with_advisory_lock("billing_entity_sequential_id_#{billing_entity.id}", lock_released_after: 15.seconds) do
          test.run
        end
      end

      it "builds the purchase and leaves the numbering to the job" do
        expect { result }.to have_enqueued_job(Invoices::FinalizeCreditPurchaseJob).exactly(:once)

        expect(result).to be_success
        expect(result.invoice.reload).to have_attributes(status: "open", billing_entity_sequential_id: nil)
        expect(wallet_transaction.reload).to be_pending
      end
    end
  end

  context "when the contract has its own billing entity" do
    let(:contract) { create(:contract, organization:, customer:, billing_entity: contract_billing_entity) }
    let(:contract_billing_entity) { create(:billing_entity, organization:) }
    let(:contract_entity_tax) { create(:tax, organization:, rate: 10) }

    before do
      create(:billing_entity_applied_tax, billing_entity: customer.billing_entity, tax:, organization:)
      create(:billing_entity_applied_tax, billing_entity: contract_billing_entity, tax: contract_entity_tax, organization:)
    end

    it "issues the invoice from the customer's billing entity with its default taxes" do
      expect(result).to be_success
      expect(result.invoice.billing_entity).to eq(customer.billing_entity)
      expect(result.fee.billing_entity_id).to eq(customer.billing_entity_id)
      expect(result.fee.taxes_amount_cents).to eq(1_600) # 8_000 * 20 / 100, not the contract entity's 10%
      expect(result.invoice.taxes_amount_cents).to eq(1_600)
    end
  end

  context "with connections" do
    let(:gocardless) { create(:gocardless_customer, customer:, organization:, is_default: true) }
    let(:xero) { create(:xero_customer, customer:, organization:, is_default: true) }

    before do
      gocardless
      xero
    end

    context "when the multi_connection flag is enabled" do
      before { organization.enable_feature_flag!(:multi_connection) }

      it "snapshots the customer default connections on the invoice" do
        expect(result.invoice.invoice_connections).to match_array([
          have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
          have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id)
        ])
      end

      context "when the contract overrides the customer default connections" do
        let(:moneyhash) { create(:moneyhash_customer, customer:, organization:) }

        before do
          create(:billing_object_connection, owner: contract, organization:, category: :payment,
            behavior: :specific, payment_provider_customer: moneyhash)
          create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
        end

        it "snapshots the pinned connection and leaves out the skipped category" do
          expect(result.invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: moneyhash.id, integration_customer_id: nil)
          ])
        end
      end
    end

    context "when the multi_connection flag is disabled" do
      it "snapshots no connection" do
        expect(result.invoice.invoice_connections).to be_empty
      end

      context "when the contract overrides the customer default connections" do
        before do
          create(:billing_object_connection, owner: contract, organization:, category: :payment,
            behavior: :specific, payment_provider_customer: create(:moneyhash_customer, customer:, organization:))
          create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
        end

        it "snapshots no connection" do
          expect(result).to be_success
          expect(result.invoice.invoice_connections).to be_empty
        end
      end
    end
  end

  context "when the contract has no purchase order number" do
    let(:contract) { create(:contract, organization:, customer:, purchase_order_number: nil) }

    it "leaves the invoice without one" do
      expect(result).to be_success
      expect(result.invoice.purchase_order_number).to be_nil
    end
  end

  context "when the contract selects an invoice custom section" do
    let(:section) { create(:invoice_custom_section, organization:) }

    before { create(:contract_applied_invoice_custom_section, organization:, contract:, invoice_custom_section: section) }

    it "copies the selection onto the invoice" do
      expect(result.invoice.applied_invoice_custom_sections.pluck(:code)).to eq([section.code])
    end
  end

  context "when the contract skips invoice custom sections" do
    let(:contract) { create(:contract, organization:, customer:, skip_invoice_custom_sections: true) }

    before { create(:customer_applied_invoice_custom_section, organization:, customer:) }

    it "applies no section, not the customer's" do
      expect(result).to be_success
      expect(result.invoice.applied_invoice_custom_sections).to be_empty
    end
  end

  context "when the entry already has its invoice" do
    let(:first_result) { described_class.call(wallet_transaction: CatalogWalletTransaction.find(wallet_transaction.id)) }

    before { first_result }

    it "returns the same invoice and fee" do
      expect { result }.to not_change(Invoice, :count).and not_change(Fee, :count)

      expect(result).to be_success
      expect(result.invoice).to eq(first_result.invoice)
      expect(result.fee).to eq(first_result.fee)
    end

    it "requests no second payment" do
      expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
    end

    context "when the customer is linked to a tax provider" do
      let(:customer) do
        create(:customer, :with_tax_integration, :with_stripe_payment_provider, organization:, timezone: "America/New_York")
      end

      it "enqueues no second tax job" do
        expect(Invoices::ProviderTaxes::PullTaxesAndApplyJob).to have_been_enqueued.exactly(:once)

        expect { result }
          .to not_have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)
          .and not_have_enqueued_job(Invoices::Payments::CreateJob)

        expect(result).to be_success
        expect(result.invoice).to eq(first_result.invoice)
        expect(result.invoice.reload.tax_status).to eq("pending")
      end
    end
  end

  context "when a settled entry already has its invoice" do
    let(:built_invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }
    let(:built_fee) { create(:credit_purchase_fee, invoice: built_invoice, wallet_transaction:, amount_cents: 8_000) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, invoice: built_invoice)
    end

    before { built_fee }

    it "returns its invoice and fee" do
      expect { result }.to not_change(Invoice, :count).and not_change(Fee, :count)

      expect(result).to be_success
      expect(result.invoice).to eq(built_invoice)
      expect(result.fee).to eq(built_fee)
    end
  end

  context "when a record written with the invoice is invalid" do
    before do
      wallet_transaction
      allow(wallet_transaction).to receive(:update!).and_raise(ActiveRecord::RecordInvalid.new(wallet_transaction))
    end

    it "fails with nothing written" do
      expect { result }.to not_change(Invoice, :count).and not_change(Fee, :count)

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(wallet_transaction.reload.invoice_id).to be_nil
    end

    it "requests no payment" do
      expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
    end

    context "when the caller already holds a transaction" do
      subject(:result) { ActiveRecord::Base.transaction { described_class.call(wallet_transaction:) } }

      it "fails with nothing written" do
        expect { result }.to not_change(Invoice, :count).and not_change(Fee, :count)

        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ValidationFailure)
      end
    end
  end

  context "when the customer is a partner account without revenue share" do
    let(:customer) { create(:customer, organization:, account_type: "partner", timezone: "America/New_York") }

    it_behaves_like "a refused entry", "feature_unavailable"
  end

  context "when the entry is outbound" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet)
    end

    it_behaves_like "a refused entry", "wallet_transaction_not_inbound"
  end

  context "when the entry is free" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 0)
    end

    it_behaves_like "a refused entry", "wallet_transaction_not_paid"
  end

  context "when the paid entry is settled" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000)
    end

    it_behaves_like "a refused entry", "wallet_transaction_not_pending"
  end

  context "when the paid entry failed" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000)
    end

    it_behaves_like "a refused entry", "wallet_transaction_not_pending"
  end

  context "with a premium license", :premium do
    context "when the customer has an invoice grace period" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York", invoice_grace_period: 3) }

      it "keeps the invoice hidden" do
        expect(result.invoice.status).to eq("open")
      end
    end
  end

  context "with two builds of one entry at the same time", transaction: false do
    subject(:outcomes) do
      entry_id = wallet_transaction.id

      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 1.second) do
        Array.new(2) do
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              described_class.call(wallet_transaction: CatalogWalletTransaction.find(entry_id))
            end
          rescue => e
            e
          end
        end.map(&:value)
      end
    end

    it "builds one invoice and one fee" do
      expect(outcomes.map(&:success?)).to eq([true, true])
      expect(outcomes.map { it.invoice.id }.uniq.size).to eq(1)
      expect(Invoice.where(customer:).count).to eq(1)
      expect(Fee.where(invoiceable: wallet_transaction).count).to eq(1)
      expect(wallet_transaction.reload.invoice_id).to eq(outcomes.first.invoice.id)
    end
  end
end
