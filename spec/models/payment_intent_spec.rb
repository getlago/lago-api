# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentIntent do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }

  it { is_expected.to define_enum_for(:status).with_values(described_class::STATUSES) }

  it { is_expected.to belong_to(:invoice) }
  it { is_expected.to belong_to(:organization) }

  it { is_expected.to validate_presence_of(:status) }
  it { is_expected.to validate_presence_of(:expires_at) }

  describe "attributes" do
    describe "expires_at" do
      it "defaults to 24 hours from now" do
        freeze_time do
          expect(described_class.new.expires_at).to eq(24.hours.from_now)
        end
      end
    end
  end

  describe "validations" do
    describe "of status uniqueness" do
      subject { payment_intent.valid? }

      let(:payment_intent) { build(:payment_intent, invoice:, status:) }
      let(:invoice) { create(:invoice) }
      let(:error) { payment_intent.errors.where(:status, :taken) }

      context "when status is active" do
        let(:status) { :active }

        before { create(:payment_intent, status:) }

        context "when a record with the same status and invoice exists" do
          before do
            create(:payment_intent, status:, invoice:)
            subject
          end

          it "adds an error" do
            expect(error).to be_present
          end
        end

        context "when no record with the same status and invoice exists" do
          before do
            create(:payment_intent, :expired, invoice:)
            subject
          end

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end
      end

      context "when status is expired" do
        let(:status) { :expired }

        before { create(:payment_intent, status:) }

        context "when a record with the same status and invoice exists" do
          before do
            create(:payment_intent, status:, invoice:)
            subject
          end

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when no record with the same status and invoice exists" do
          before do
            create(:payment_intent, invoice:)
            subject
          end

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end
      end
    end
  end

  describe ".non_expired" do
    subject { described_class.non_expired }

    let!(:scoped) { create(:payment_intent) }

    before { create(:payment_intent, :expired) }

    it "returns intents with future expire date" do
      expect(subject).to contain_exactly scoped
    end
  end

  describe ".awaiting_expiration" do
    subject { described_class.awaiting_expiration }

    let!(:scoped) { create(:payment_intent, expires_at: generate(:past_date)) }

    before do
      create(:payment_intent)
      create(:payment_intent, :expired)
    end

    it "returns intents with past expire date and active status" do
      expect(subject).to contain_exactly scoped
    end
  end

  describe ".maybe_open_at_provider" do
    subject { described_class.maybe_open_at_provider }

    let(:invoice) { create(:invoice) }
    let!(:active) { create(:payment_intent, invoice:, created_at: 25.hours.ago) }
    let!(:recently_created) { create(:payment_intent, :expired, invoice:, created_at: 23.hours.ago) }

    before { create(:payment_intent, :expired, invoice:, created_at: 25.hours.ago) }

    it "returns active intents and the expired ones created in the last 24 hours" do
      expect(subject).to contain_exactly(active, recently_created)
    end
  end

  describe "#expire_now!" do
    let(:payment_intent) { create(:payment_intent) }

    it "expires the intent and takes it out of the reuse window" do
      freeze_time do
        payment_intent.expire_now!

        expect(payment_intent.reload).to have_attributes(status: "expired", expires_at: Time.current)
        expect(described_class.non_expired).not_to include(payment_intent)
      end
    end
  end
end
