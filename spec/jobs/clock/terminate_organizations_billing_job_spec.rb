# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::TerminateOrganizationsBillingJob, job: true do
  subject(:perform_job) { described_class.perform_now }

  let(:closed_organization) { create(:organization, deletion_requested_at: Time.current) }
  let(:closed_customer) { create(:customer, organization: closed_organization) }
  let(:open_organization) { create(:organization) }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }

    before { described_class.unlock! }
    after { described_class.unlock! }
  end

  context "with a live subscription" do
    before do
      create(:subscription, customer: closed_customer)
      create(:subscription, customer: create(:customer, organization: open_organization))
    end

    it "terminates the billing of the organizations pending deletion only" do
      expect { perform_job }.to have_enqueued_job(Organizations::TerminateBillingJob).with(closed_organization).once
      expect(Organizations::TerminateBillingJob).not_to have_been_enqueued.with(open_organization)
    end
  end

  context "with a live contract" do
    before { create(:contract, customer: closed_customer) }

    it "terminates the billing of its organization" do
      expect { perform_job }.to have_enqueued_job(Organizations::TerminateBillingJob).with(closed_organization).once
    end
  end

  context "with an active wallet" do
    before { create(:wallet, customer: closed_customer) }

    it "terminates the billing of its organization" do
      expect { perform_job }.to have_enqueued_job(Organizations::TerminateBillingJob).with(closed_organization).once
    end
  end

  context "when everything is terminated" do
    before do
      create(:subscription, :terminated, customer: closed_customer)
      create(:contract, :terminated, customer: closed_customer)
      create(:wallet, :terminated, customer: closed_customer)
    end

    it "enqueues nothing" do
      expect { perform_job }.not_to have_enqueued_job(Organizations::TerminateBillingJob)
    end
  end
end
