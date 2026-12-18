# frozen_string_literal: true

RSpec.shared_examples "a standalone advance fee write" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:regroup_paid_fees) { :invoice }
  let(:rate_card) do
    create(:rate_card, :advance, :with_rate, organization:, display_on_invoice: false, regroup_paid_fees:)
  end
  let(:card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
  let(:initial_status) { :succeeded }
  let(:fee) do
    create(:product_fee, organization:, billing_entity: customer.billing_entity, contract:, contract_rate_card: card,
      rate_card_rate: rate_card.rates.sole, subscription: nil, invoice: nil, pay_in_advance: true,
      payment_status: initial_status, succeeded_at: (Time.current if initial_status == :succeeded))
  end

  context "when billing attaches the fee while the write waits", transaction: false do
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :advance_charges) }
    let(:events) { Queue.new }

    before do
      fee
      invoice
      allow(Customer).to receive(:with_advisory_lock!).and_wrap_original do |original, key, **options, &block|
        events << :lock_requested if key == "customer-#{customer.id}-billing_schedule" && options[:transaction]
        original.call(key, **options, &block)
      end
    end

    it "refuses to modify the newly invoiced fee" do
      writer = nil
      Customers::LockService.call!(customer:, scope: :billing_schedule, transaction: false) do
        writer = Thread.new do
          ApplicationRecord.connection_pool.with_connection { result }
        ensure
          events << :returned
        end

        expect(Timeout.timeout(3) { events.pop }).to eq(:lock_requested)
        organization.fees.find(fee.id).update!(invoice:)
      end

      expect(Timeout.timeout(10) { writer.value }).to have_attributes(error: have_attributes(code: "invoiced_fee"))
      expect(fee.reload).to have_attributes(invoice_id: invoice.id, payment_status: "succeeded", discarded?: false)
    ensure
      Timeout.timeout(10) { writer&.join }
    end
  end

  context "when the billing lock times out" do
    before do
      fee
      allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock)
    end

    it "returns a concurrency failure without changing the fee" do
      expect { result }.not_to change { fee.reload.attributes }
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
    end

    context "with a non-regrouping card" do
      let(:regroup_paid_fees) { nil }

      it "writes the fee without waiting for billing" do
        expect { result }.to change { [fee.reload.payment_status, fee.discarded?] }
        expect(result).to be_success
      end
    end
  end

  context "when the fee was discarded after it was loaded" do
    before { organization.fees.find(fee.id).discard! }

    it "returns a missing fee without changing its payment status" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(fee.reload).to have_attributes(discarded?: true, payment_status: "succeeded")
    end
  end
end
