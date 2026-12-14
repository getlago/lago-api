# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::PurgeService do
  subject(:result) { described_class.call(deletion_request:, time_budget:) }

  let(:organization) { create(:organization, deletion_requested_at: 91.days.ago) }
  let(:deletion_request) do
    create(:organization_deletion_request, organization_id: organization.id, purge_at:, status:, last_error:, deleted_counts:)
  end
  let(:purge_at) { 1.minute.ago }
  let(:status) { :pending }
  let(:last_error) { nil }
  let(:deleted_counts) { {} }
  let(:time_budget) { 1.minute }
  let(:customer) { create(:customer, organization:) }

  before do
    customer
    allow(OrganizationDeletionRequests::DisconnectService).to receive(:call!).and_call_original
  end

  context "when the request is not due yet" do
    let(:purge_at) { 1.minute.from_now }

    it "leaves it pending and deletes nothing" do
      expect(result.resume).to be(false)
      expect(deletion_request.reload).to be_pending
      expect(Customer.exists?(customer.id)).to be(true)
      expect(OrganizationDeletionRequests::DisconnectService).not_to have_received(:call!)
    end
  end

  context "when an invoice of the sandbox is still generating" do
    let(:organization) { create(:organization, :with_sandbox, deletion_requested_at: 91.days.ago) }

    before { create(:invoice, organization: organization.sandbox_organization, status: :generating) }

    it "holds the request with the reason and alerts once" do
      expect(result.resume).to be(false)
      expect(deletion_request.reload).to be_pending
      expect(deletion_request.last_error).to eq("reason" => "invoice_generating")
      expect(deletion_request.attempts).to eq(0)
      expect(Customer.exists?(customer.id)).to be(true)
      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued.with(deletion_request.id, "held")

      expect { described_class.call(deletion_request:, time_budget:) }
        .not_to have_enqueued_job(OrganizationDeletionRequests::NotifyJob)
    end
  end

  context "when a payment of the organization is pending" do
    before { create(:payment, organization:, payable_payment_status: "processing") }

    it "holds the request with the reason" do
      expect(result.resume).to be(false)
      expect(deletion_request.reload).to be_pending
      expect(deletion_request.last_error).to eq("reason" => "payment_pending")
    end
  end

  context "when the request is due" do
    let(:last_error) { {"reason" => "payment_pending"} }

    it "starts it, disconnects the organization, purges it and marks the request purged", :aggregate_failures do
      freeze_time do
        expect(result.resume).to be(false)

        deletion_request.reload
        expect(deletion_request).to be_purged
        expect(deletion_request.started_at).to eq(Time.current)
        expect(deletion_request.purged_at).to eq(Time.current)
        expect(deletion_request.attempts).to eq(1)
        expect(deletion_request.last_error).to be_nil
        expect(deletion_request.deleted_counts).to include("customers" => 1)
      end

      expect(Organization.exists?(organization.id)).to be(false)
      expect(OrganizationDeletionRequests::DisconnectService).to have_received(:call!).with(organizations: [organization])
      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued.with(deletion_request.id, "purging")
      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued.with(deletion_request.id, "purged")
    end

    context "when the time budget is spent" do
      let(:time_budget) { 0 }

      it "keeps the request purging and asks for another run" do
        travel_to(2.hours.from_now) do
          expect(result.resume).to be(true)

          deletion_request.reload
          expect(deletion_request).to be_purging
          expect(deletion_request.updated_at).to eq(Time.current)
        end

        expect(Organization.exists?(organization.id)).to be(true)
      end
    end

    context "when the request cannot be marked purged" do
      before do
        allow(deletion_request).to receive(:update!).and_call_original
        allow(deletion_request).to receive(:update!).with(hash_including(status: :purged)).and_raise(ActiveRecord::RecordInvalid)
      end

      it "keeps the organization row, as the mark commits with its delete" do
        expect { result }.to raise_error(ActiveRecord::RecordInvalid)

        expect(Organization.exists?(organization.id)).to be(true)
        expect(deletion_request.reload).to be_failed
      end
    end
  end

  context "when another run is purging the organization", transaction: false do
    let(:status) { :purging }

    it "leaves the request purging to that run, and deletes nothing" do
      held = Queue.new
      release = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Organization.with_advisory_lock("organization_purge_#{organization.id}") do
            held << true
            release.pop
          end
        end
      end
      held.pop

      expect(result).to be_success
      expect(result.resume).to be(false)
      expect(deletion_request.reload).to be_purging
      expect(deletion_request.last_error).to be_nil
      expect(Customer.exists?(customer.id)).to be(true)
      expect(OrganizationDeletionRequests::NotifyJob).not_to have_been_enqueued
    ensure
      release << true
      holder.join
    end
  end

  context "with a sandbox" do
    let(:organization) { create(:organization, :with_sandbox, deletion_requested_at: 91.days.ago) }
    let(:sandbox) { organization.sandbox_organization }
    let(:sandbox_customer) { create(:customer, organization: sandbox) }

    before { sandbox_customer }

    it "disconnects both, purges the sandbox, then the production on the next run" do
      expect(result.resume).to be(true)
      expect(OrganizationDeletionRequests::DisconnectService).to have_received(:call!).with(organizations: [sandbox, organization])
      expect(Organization.exists?(sandbox.id)).to be(false)
      expect(Organization.exists?(organization.id)).to be(true)
      expect(deletion_request.reload).to be_purging
      expect(deletion_request.deleted_counts).to include("customers" => 1)

      second = described_class.call(deletion_request: deletion_request.reload, time_budget:)

      expect(second.resume).to be(false)
      expect(Organization.exists?(organization.id)).to be(false)
      expect(deletion_request.reload).to be_purged
      # One customer in the sandbox, then one in the production.
      expect(deletion_request.deleted_counts["customers"]).to eq(2)
      expect(OrganizationDeletionRequests::DisconnectService).to have_received(:call!).once
    end
  end

  context "when the request is purging" do
    let(:status) { :purging }
    let(:deleted_counts) { {"customers" => 3} }

    it "resumes the purge without starting it again nor disconnecting" do
      expect(result.resume).to be(false)

      deletion_request.reload
      expect(deletion_request).to be_purged
      expect(deletion_request.attempts).to eq(0)
      expect(deletion_request.deleted_counts).to include("customers" => 4)
      expect(OrganizationDeletionRequests::DisconnectService).not_to have_received(:call!)
    end
  end

  context "when the request is failed" do
    let(:status) { :failed }

    it "leaves it for CS to retry" do
      expect(result.resume).to be(false)
      expect(deletion_request.reload).to be_failed
      expect(Customer.exists?(customer.id)).to be(true)
    end
  end

  context "when the purge raises a database error" do
    # A real violation, whose detail quotes the external id of the row.
    let(:database_error) do
      customer.dup.save!(validate: false)
    rescue ActiveRecord::RecordNotUnique => e
      e
    end

    before do
      error = database_error
      allow(Organizations::PurgeService).to receive(:call!).and_raise(error)
    end

    it "marks the request failed with the error, without the values of the row, and raises" do
      freeze_time do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique)

        deletion_request.reload
        expect(deletion_request).to be_failed
        expect(deletion_request.failed_at).to eq(Time.current)
        expect(deletion_request.attempts).to eq(1)
        expect(deletion_request.last_error).to eq(
          "class" => "ActiveRecord::RecordNotUnique",
          "message" => database_error.cause.result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY),
          "table" => "customers",
          "constraint" => database_error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
        )
        expect(deletion_request.last_error.to_json).not_to include(customer.external_id)
      end

      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued.with(deletion_request.id, "failed")
    end
  end

  context "when a disconnection raises" do
    before do
      allow(OrganizationDeletionRequests::DisconnectService).to receive(:call!)
        .and_raise(::Stripe::APIConnectionError.new("Could not reach Stripe for #{customer.email}"))
    end

    it "marks the request failed with the error class only, before deleting anything" do
      expect { result }.to raise_error(::Stripe::APIConnectionError)

      expect(deletion_request.reload).to be_failed
      expect(deletion_request.last_error).to eq("class" => "Stripe::APIConnectionError")
      expect(Customer.exists?(customer.id)).to be(true)
    end
  end
end
