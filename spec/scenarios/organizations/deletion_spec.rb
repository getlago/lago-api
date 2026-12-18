# frozen_string_literal: true

require "rails_helper"

describe "Organization deletion", transaction: false do
  let(:actor) { create(:user, cs_admin: true) }
  let(:organization) { create(:organization, :with_sandbox) }
  let(:sandbox) { organization.sandbox_organization }
  let(:other_organization) { create(:organization) }
  let(:connection_id) { SecureRandom.uuid }
  let(:nango_url) { "https://api.nango.dev/connection/#{connection_id}?provider_config_key=netsuite-tba" }
  let(:stripe_url) { "https://api.stripe.com/v1/webhook_endpoints/we_123" }

  let(:customers) { [organization, sandbox, other_organization].map { create(:customer, organization: it) } }
  let(:invoice) { create(:invoice, organization:, customer: customers.first, status: :generating) }

  before do
    customers
    invoice
    create(:stripe_provider, organization:, webhook_id: "we_123")
    create(:netsuite_integration, organization:, secrets: {connection_id:, client_secret: "secret"}.to_json)

    stub_request(:delete, stripe_url).to_return(status: 200, body: {id: "we_123", object: "webhook_endpoint", deleted: true}.to_json)
    stub_request(:delete, nango_url).to_return(status: 204)
  end

  it "purges the organization and its sandbox once the request is due and the billing has settled" do
    deletion_request = Admin::RequestOrganizationDeletionService.call!(
      actor:, organization:, organization_name: organization.name, reason: "The customer asked for it"
    ).deletion_request
    perform_all_enqueued_jobs

    # Due, but held by the invoice still generating.
    travel_to(deletion_request.purge_at + 1.minute) do
      clock_job { Clock::PurgeOrganizationsJob.perform_later }

      expect(deletion_request.reload).to be_pending
      expect(deletion_request.last_error).to eq("reason" => "invoice_generating")
      expect(Organization.exists?(organization.id)).to be(true)
    end

    invoice.update!(status: :finalized)

    travel_to(deletion_request.purge_at + 1.hour + 1.minute) do
      clock_job { Clock::PurgeOrganizationsJob.perform_later }

      deletion_request.reload
      expect(deletion_request).to be_purged
      expect(deletion_request).to have_attributes(attempts: 1, purged_at: Time.current, last_error: nil)
      expect(deletion_request.deleted_counts).to include("customers" => 2, "invoices" => 1)
    end

    expect(Organization.where(id: [organization.id, sandbox.id])).to be_empty
    expect(Customer.where(organization_id: [organization.id, sandbox.id])).to be_empty
    expect(PaymentProviders::BaseProvider.with_discarded.where(organization_id: organization.id)).to be_empty
    expect(Customer.where(id: customers.last.id)).to exist
    expect(a_request(:delete, stripe_url)).to have_been_made.once
    expect(a_request(:delete, nango_url)).to have_been_made.once
  end
end
