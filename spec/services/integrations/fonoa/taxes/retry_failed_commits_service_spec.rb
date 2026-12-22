# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::RetryFailedCommitsService do
  subject(:result) { described_class.call(integration:) }

  let(:organization) { create(:organization) }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:invoice) { create(:invoice, :finalized, organization:) }

  def store_calculation(invoice, integration: self.integration)
    create(:integration_resource, integration:, organization: invoice.organization, syncable: invoice, resource_type: :invoice, external_id: "calc_#{invoice.id}")
  end

  def fail_commit(invoice, code: "commit_failed")
    create(:error_detail, owner: invoice, organization: invoice.organization, error_code: :tax_error, details: {tax_error: code})
  end

  before do
    store_calculation(invoice)
    fail_commit(invoice)
  end

  it "enqueues the commit of the invoices whose commit failed" do
    expect(result).to be_success
    expect(Integrations::Fonoa::Taxes::CommitJob).to have_been_enqueued.with(invoice).once
  end

  context "with invoices that must not be committed again" do
    let(:other_error) { create(:invoice, :finalized, organization:) }
    let(:fixed_error) { create(:invoice, :finalized, organization:) }
    let(:voided) { create(:invoice, :voided, organization:) }
    let(:other_integration) { create(:invoice, :finalized, organization:) }
    let(:no_calculation) { create(:invoice, :finalized, organization:) }

    before do
      store_calculation(other_error)
      fail_commit(other_error, code: "validation")

      store_calculation(fixed_error)
      fail_commit(fixed_error).discard!

      store_calculation(voided)
      fail_commit(voided)

      store_calculation(other_integration, integration: create(:fonoa_integration, organization:, code: "fonoa_other"))
      fail_commit(other_integration)

      fail_commit(no_calculation)
    end

    it "enqueues only the commit of the failed one" do
      result

      expect(Integrations::Fonoa::Taxes::CommitJob).to have_been_enqueued.exactly(:once)
      expect(Integrations::Fonoa::Taxes::CommitJob).to have_been_enqueued.with(invoice)
    end
  end
end
