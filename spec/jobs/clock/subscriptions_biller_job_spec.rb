# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::SubscriptionsBillerJob do
  subject { described_class }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end

  describe ".perform" do
    let(:organization1) { create(:organization, api_keys: []) }
    let(:organization2) { create(:organization, api_keys: []) }

    before do
      organization1
      organization2
    end

    it "enqueues Subscriptions::OrganizationBillingJob for each organization" do
      expect do
        described_class.perform_now
      end.to have_enqueued_job(Subscriptions::OrganizationBillingJob).exactly(2).times
    end

    context "with a deactivated organization" do
      include_context "with self-serve enabled"

      let(:deactivated_organization) { create(:organization, :deactivated, api_keys: []) }
      let(:locked_sandbox) do
        create(:organization, :sandbox, production_organization: create(:organization, :deactivated, deactivation_reason: "fraud"), api_keys: [])
      end

      before do
        deactivated_organization
        locked_sandbox
      end

      it "enqueues the billing of the other organizations only" do
        described_class.perform_now

        expect(Subscriptions::OrganizationBillingJob).to have_been_enqueued.with(organization: organization1)
        expect(Subscriptions::OrganizationBillingJob).to have_been_enqueued.with(organization: organization2)
        expect(Subscriptions::OrganizationBillingJob).not_to have_been_enqueued.with(organization: deactivated_organization)
        expect(Subscriptions::OrganizationBillingJob).not_to have_been_enqueued.with(organization: locked_sandbox)
      end
    end
  end
end
