# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingPausable do
  include_context "with self-serve enabled"

  let(:active) { create(:customer) }
  let(:deactivated) { create(:customer, organization: create(:organization, :deactivated)) }
  let(:pending_deletion) { create(:customer, organization: create(:organization, deletion_requested_at: Time.current)) }

  before do
    active
    deactivated
    pending_deletion
  end

  describe ".without_paused_billing" do
    it "leaves out the records of the paused organizations" do
      expect(Customer.without_paused_billing).to match_array([active, pending_deletion])
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "returns every record" do
        expect(Customer.without_paused_billing).to match_array([active, deactivated, pending_deletion])
      end
    end
  end

  describe ".open_to_new_billing" do
    it "leaves out the records of the paused organizations and of those pending deletion" do
      expect(Customer.open_to_new_billing).to eq([active])
    end
  end
end
