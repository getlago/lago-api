# frozen_string_literal: true

require "rails_helper"

RSpec.describe Agents::FreeCreditGrant do
  describe ".table_name" do
    it { expect(described_class.table_name).to eq("agent_free_credit_grants") }
  end
end
