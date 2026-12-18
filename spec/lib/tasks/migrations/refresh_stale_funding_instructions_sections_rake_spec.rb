# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "migrations:refresh_stale_funding_instructions_sections" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:refresh_stale_funding_instructions_sections"] }

  let(:organization) { create(:organization) }
  let(:payment_provider) { create(:stripe_provider, organization:) }
  let(:customer_currency) { "USD" }
  let(:customer_country) { nil }
  let(:customer) do
    create(
      :customer,
      organization:,
      currency: customer_currency,
      country: customer_country,
      payment_provider: "stripe",
      payment_provider_code: payment_provider.code
    )
  end
  let(:section_type) { :system_generated }
  let(:section_created_at) { 2.days.ago }
  let(:section) do
    create(
      :invoice_custom_section,
      organization:,
      section_type:,
      code: PaymentProviderCustomers::Stripe::SyncFundingInstructionsService.section_code(customer),
      details: "old bank details",
      created_at: section_created_at
    )
  end
  let(:attached) { true }
  let(:provider_payment_methods) { %w[customer_balance] }
  let(:provider_customer_id) { "cus_new_account" }
  let(:stripe_customer) do
    create(
      :stripe_customer,
      customer:,
      payment_provider:,
      provider_customer_id:,
      provider_payment_methods:,
      created_at: 1.day.ago
    )
  end

  let(:dry_run) { nil }
  let(:organization_id) { nil }

  around do |example|
    ENV["DRY_RUN"] = dry_run
    ENV["ORGANIZATION_ID"] = organization_id
    example.run
  ensure
    ENV["DRY_RUN"] = nil
    ENV["ORGANIZATION_ID"] = nil
  end

  before do
    Rake.application.rake_require("tasks/migrations/refresh_stale_funding_instructions_sections")
    Rake::Task.define_task(:environment)
    task.reenable

    section
    create(:customer_applied_invoice_custom_section, organization:, customer:, billing_entity: customer.billing_entity, invoice_custom_section: section) if attached
    stripe_customer
  end

  def attached_section_ids
    Customer::AppliedInvoiceCustomSection.where(customer_id: customer.id).pluck(:invoice_custom_section_id)
  end

  def line_for(section, connection, status)
    "organization=#{section.organization_id} organization_name=#{section.organization.name.inspect} " \
      "customer=#{connection.customer_id} section=#{section.id} " \
      "connection=#{connection.id} #{status}"
  end

  shared_examples "a section left as it is" do
    it "does not list it" do
      expect { task.invoke }.not_to output(a_string_including(section.id)).to_stdout
    end

    it "does not discard, detach or resync it" do
      expect { task.invoke }.to output(a_string_including("Sections listed: 0")).to_stdout
      expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
      expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
    end
  end

  shared_examples "a stale section skipped with" do |reason|
    it "lists it with the reason and changes nothing" do
      expect { task.invoke }
        .to output(a_string_including(line_for(section, stripe_customer, "skipped (#{reason})"), "skipped=1")).to_stdout
      expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
      expect(attached_section_ids).to eq([section.id])
      expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
    end
  end

  context "without DRY_RUN" do
    it "lists the stale section and changes nothing" do
      expect { task.invoke }.to output(
        a_string_including(
          "[DRY RUN]",
          line_for(section, stripe_customer, "would discard and resync"),
          "Sections listed: 1",
          "Totals by status: would_refresh=1"
        )
      ).to_stdout
      expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
      expect(attached_section_ids).to eq([section.id])
      expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
    end

    context "when the section is not attached and the connection does not pay by customer_balance" do
      let(:attached) { false }
      let(:provider_payment_methods) { %w[card] }

      it "lists it as to discard without a sync and changes nothing" do
        expect { task.invoke }.to output(
          a_string_including(line_for(section, stripe_customer, "would discard, no sync"), "would_discard=1")
        ).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end

    context "when the customer currency has no Stripe bank transfer" do
      let(:customer_currency) { "CHF" }

      it "does not list the section as to refresh" do
        expect { task.invoke }.not_to output(a_string_including("would discard and resync")).to_stdout
      end

      it "lists the section as skipped with the reason and changes nothing" do
        expect { task.invoke }.to output(
          a_string_including(
            "[DRY RUN]",
            line_for(section, stripe_customer, "skipped (unsupported_currency)"),
            "Totals by status: skipped=1"
          )
        ).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
        expect(attached_section_ids).to eq([section.id])
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end
  end

  context "when DRY_RUN is false" do
    let(:dry_run) { "false" }

    it "discards and detaches the section, then enqueues the sync for the connection" do
      expect { task.invoke }.to output(
        a_string_including(
          "[LIVE]",
          line_for(section, stripe_customer, "discarded, sync enqueued"),
          "Totals by status: refreshed=1"
        )
      ).to_stdout
      expect(InvoiceCustomSection.find_by(id: section.id)).to be_nil
      expect(InvoiceCustomSection.with_discarded.find(section.id)).to be_discarded
      expect(Customer::AppliedInvoiceCustomSection.where(invoice_custom_section_id: section.id)).to be_empty
      expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(stripe_customer).once
    end

    context "when the sync job runs afterwards" do
      let(:funding_instructions) do
        instance_double("FundingInstructions", bank_transfer: instance_double("BankTransfer", to_hash: {iban: "new"}))
      end

      before do
        allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
        allow(InvoiceCustomSections::FundingInstructionsFormatterService).to receive(:call)
          .and_return(instance_double("FormatterResult", details: "new bank details"))
      end

      it "attaches a new section with the same code and the new details" do
        expect { task.invoke }.to output.to_stdout
        PaymentProviderCustomers::StripeSyncFundingInstructionsJob.perform_now(stripe_customer)

        new_section = Customer.find(customer.id).system_generated_invoice_custom_sections.sole
        expect(new_section).to have_attributes(code: section.code, details: "new bank details")
        expect(new_section.id).not_to eq(section.id)
        expect(::Stripe::Customer).to have_received(:create_funding_instructions)
          .with(provider_customer_id, hash_including(currency: "usd"), {api_key: payment_provider.secret_key})
      end
    end

    context "when the task runs a second time" do
      let(:funding_instructions) do
        instance_double("FundingInstructions", bank_transfer: instance_double("BankTransfer", to_hash: {iban: "new"}))
      end

      before do
        allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
        allow(InvoiceCustomSections::FundingInstructionsFormatterService).to receive(:call)
          .and_return(instance_double("FormatterResult", details: "new bank details"))
      end

      it "finds nothing more to refresh" do
        expect { task.invoke }.to output.to_stdout
        PaymentProviderCustomers::StripeSyncFundingInstructionsJob.perform_now(stripe_customer)
        new_section = Customer.find(customer.id).system_generated_invoice_custom_sections.sole
        task.reenable

        expect { task.invoke }.not_to output(a_string_including(new_section.id)).to_stdout
        task.reenable
        expect { task.invoke }.to output(a_string_including("Sections listed: 0")).to_stdout
        expect(InvoiceCustomSection.find_by(id: new_section.id)).to be_present
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.once
      end
    end

    context "when the section was created after the connection" do
      let(:section_created_at) { Time.current }

      it_behaves_like "a section left as it is"
    end

    context "when the connection does not pay by customer_balance" do
      let(:provider_payment_methods) { %w[card] }

      it_behaves_like "a section left as it is"
    end

    context "when the connection has no Stripe customer id" do
      let(:provider_customer_id) { nil }

      it_behaves_like "a section left as it is"
    end

    context "when the only connection newer than the section is discarded" do
      let(:stripe_customer) do
        create(:stripe_customer, customer:, payment_provider:, provider_customer_id:, provider_payment_methods:,
          created_at: 1.day.ago, deleted_at: 1.hour.ago)
      end

      before do
        create(:stripe_customer, customer:, payment_provider:, provider_customer_id: "cus_old_account",
          provider_payment_methods:, created_at: 3.days.ago)
      end

      it_behaves_like "a section left as it is"
    end

    context "when the section is not attached to the customer" do
      let(:attached) { false }

      it "discards it and enqueues the sync for the connection" do
        expect { task.invoke }.to output(
          a_string_including(line_for(section, stripe_customer, "discarded, sync enqueued"), "refreshed=1")
        ).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_nil
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(stripe_customer).once
      end

      context "when the connection does not pay by customer_balance" do
        let(:provider_payment_methods) { %w[card] }

        it "discards it without enqueuing the sync" do
          expect { task.invoke }.to output(
            a_string_including(line_for(section, stripe_customer, "discarded, no sync"), "discarded=1")
          ).to_stdout
          expect(InvoiceCustomSection.find_by(id: section.id)).to be_nil
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
        end
      end

      context "when the sync would fail" do
        let(:customer_currency) { "CHF" }

        it "discards it without enqueuing the sync, with the reason" do
          expect { task.invoke }.to output(
            a_string_including(line_for(section, stripe_customer, "discarded, no sync (unsupported_currency)"))
          ).to_stdout
          expect(InvoiceCustomSection.find_by(id: section.id)).to be_nil
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
        end
      end

      context "when the customer skips invoice custom sections" do
        let(:customer) do
          create(:customer, organization:, currency: customer_currency, payment_provider: "stripe",
            payment_provider_code: payment_provider.code, skip_invoice_custom_sections: true)
        end

        it "discards it without enqueuing the sync, and keeps the customer setting" do
          expect { task.invoke }.to output(
            a_string_including(line_for(section, stripe_customer, "discarded, no sync (skips_invoice_custom_sections)"), "discarded=1")
          ).to_stdout
          expect(InvoiceCustomSection.find_by(id: section.id)).to be_nil
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
          expect(customer.reload.skip_invoice_custom_sections).to be(true)
        end
      end

      context "when the section was created after the connection" do
        let(:section_created_at) { Time.current }

        it_behaves_like "a section left as it is"
      end
    end

    context "when the customer no longer pays through Stripe" do
      let(:customer) do
        create(:customer, organization:, currency: customer_currency, payment_provider: "gocardless",
          payment_provider_code: payment_provider.code)
      end

      it_behaves_like "a stale section skipped with", "not_paying_through_stripe"
    end

    context "when the section is a manual section with the same code" do
      let(:section_type) { :manual }

      it_behaves_like "a section left as it is"
    end

    context "when the section code names another customer" do
      let(:section) do
        create(:invoice_custom_section, :system_generated, organization:, details: "old bank details",
          code: "funding_instructions_#{SecureRandom.uuid}", created_at: section_created_at)
      end

      it_behaves_like "a section left as it is"
    end

    context "when the customer is discarded" do
      before { customer.discard! }

      it_behaves_like "a section left as it is"
    end

    context "when the connection has no payment provider" do
      let(:stripe_customer) do
        create(:stripe_customer, customer:, payment_provider: nil, provider_customer_id:, provider_payment_methods:,
          created_at: 1.day.ago)
      end

      it_behaves_like "a stale section skipped with", "no_payment_provider"
    end

    context "when the payment provider of the connection is discarded" do
      before { payment_provider.discard! }

      it_behaves_like "a stale section skipped with", "no_payment_provider"
    end

    context "when the connection provider is not the customer's provider" do
      let(:customer) do
        create(:customer, organization:, currency: customer_currency, payment_provider: "stripe",
          payment_provider_code: "other_stripe_account")
      end

      it_behaves_like "a stale section skipped with", "payment_provider_mismatch"
    end

    context "when the customer currency has no Stripe bank transfer" do
      let(:customer_currency) { "CHF" }

      it_behaves_like "a stale section skipped with", "unsupported_currency"
    end

    context "when the customer has no currency and the organization currency has no Stripe bank transfer" do
      let(:customer_currency) { nil }

      before { organization.default_billing_entity.update!(default_currency: "CHF") }

      it_behaves_like "a stale section skipped with", "unsupported_currency"
    end

    context "when a eur customer is in a supported EU country" do
      let(:customer_currency) { "EUR" }
      let(:customer_country) { "fr" }

      it "refreshes the section" do
        expect { task.invoke }
          .to output(a_string_including(line_for(section, stripe_customer, "discarded, sync enqueued"))).to_stdout
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(stripe_customer)
      end
    end

    context "when a eur customer is outside the EU countries but its billing entity is in one" do
      let(:customer_currency) { "EUR" }
      let(:customer_country) { "US" }

      before { customer.billing_entity.update!(country: "IE") }

      it "refreshes the section" do
        expect { task.invoke }
          .to output(a_string_including(line_for(section, stripe_customer, "discarded, sync enqueued"))).to_stdout
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(stripe_customer)
      end
    end

    context "when neither a eur customer nor its billing entity is in a supported EU country" do
      let(:customer_currency) { "EUR" }
      let(:customer_country) { "US" }

      before { customer.billing_entity.update!(country: "US") }

      it_behaves_like "a stale section skipped with", "unsupported_country"
    end

    context "when the section is discarded while the task waits for the lock" do
      before do
        allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **kwargs, &block|
          InvoiceCustomSection.where(id: section.id).update_all(deleted_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          original.call(**kwargs, &block)
        end
      end

      it "skips it without enqueuing the sync" do
        expect { task.invoke }
          .to output(a_string_including(line_for(section, stripe_customer, "skipped (no_longer_stale)"))).to_stdout
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end

    context "when the payment provider is discarded while the task waits for the lock" do
      before do
        allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **kwargs, &block|
          PaymentProviders::BaseProvider.where(id: payment_provider.id).update_all(deleted_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          original.call(**kwargs, &block)
        end
      end

      it "skips it with the reason found under the lock" do
        expect { task.invoke }
          .to output(a_string_including(line_for(section, stripe_customer, "skipped (no_payment_provider)"))).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end

    context "when the lock cannot be acquired" do
      before do
        allow(Customers::LockService).to receive(:call!)
          .and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock")
      end

      it "lists the section as failed and goes on" do
        expect { task.invoke }.to output(
          a_string_including(line_for(section, stripe_customer, "failed (Failed to acquire lock)"), "failed=1")
        ).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end

    context "when the discard fails" do
      before do
        allow(InvoiceCustomSections::DestroyService).to receive(:call!).and_wrap_original do |original, **|
          original.call(invoice_custom_section: nil)
        end
      end

      it "lists the section as failed and enqueues nothing" do
        expect { task.invoke }
          .to output(a_string_including(line_for(section, stripe_customer, "failed (invoice_custom_section_not_found)"))).to_stdout
        expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
        expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).not_to have_been_enqueued
      end
    end

    context "with a stale section in another organization" do
      let(:other_organization) { create(:organization) }
      let(:other_provider) { create(:stripe_provider, organization: other_organization) }
      let(:other_customer) do
        create(:customer, organization: other_organization, currency: "USD", payment_provider: "stripe",
          payment_provider_code: other_provider.code)
      end
      let(:other_section) do
        create(:invoice_custom_section, :system_generated, organization: other_organization, created_at: 2.days.ago,
          code: PaymentProviderCustomers::Stripe::SyncFundingInstructionsService.section_code(other_customer))
      end
      let(:other_stripe_customer) do
        create(:stripe_customer, customer: other_customer, payment_provider: other_provider,
          provider_payment_methods: %w[customer_balance], created_at: 1.day.ago)
      end

      before do
        create(:customer_applied_invoice_custom_section, organization: other_organization, customer: other_customer,
          billing_entity: other_customer.billing_entity, invoice_custom_section: other_section)
        other_stripe_customer
      end

      context "when ORGANIZATION_ID is the other organization" do
        let(:organization_id) { other_organization.id }

        it "does not list the section of the first organization" do
          expect { task.invoke }.not_to output(a_string_including(section.id)).to_stdout
        end

        it "refreshes only the section of that organization" do
          expect { task.invoke }
            .to output(a_string_including(line_for(other_section, other_stripe_customer, "discarded, sync enqueued"))).to_stdout
          expect(InvoiceCustomSection.find_by(id: other_section.id)).to be_nil
          expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
          expect(attached_section_ids).to eq([section.id])
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(other_stripe_customer).once
        end
      end

      context "when the lock of the first customer cannot be acquired" do
        before do
          allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **kwargs, &block|
            if kwargs[:customer] == customer
              raise BaseLockService::FailedToAcquireLock, "Failed to acquire lock"
            end

            original.call(**kwargs, &block)
          end
        end

        it "lists that section as failed and refreshes the other one" do
          # Sections are processed by id, and the totals follow that order
          totals = [[section, "failed=1"], [other_section, "refreshed=1"]].sort_by { |s, _| s.id }.map(&:last).join(" ")
          expect { task.invoke }.to output(
            a_string_including(
              line_for(section, stripe_customer, "failed (Failed to acquire lock)"),
              line_for(other_section, other_stripe_customer, "discarded, sync enqueued"),
              "Totals by status: #{totals}"
            )
          ).to_stdout
          expect(InvoiceCustomSection.find_by(id: section.id)).to be_present
          expect(InvoiceCustomSection.find_by(id: other_section.id)).to be_nil
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.with(other_stripe_customer).once
        end
      end

      context "when ORGANIZATION_ID is not set" do
        it "refreshes the sections of every organization" do
          expect { task.invoke }.to output(
            a_string_including(
              line_for(section, stripe_customer, "discarded, sync enqueued"),
              line_for(other_section, other_stripe_customer, "discarded, sync enqueued")
            )
          ).to_stdout
          expect(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).to have_been_enqueued.twice
        end
      end
    end
  end
end
