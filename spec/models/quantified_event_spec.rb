# frozen_string_literal: true

require "rails_helper"

RSpec.describe QuantifiedEvent do
  it { expect(described_class).to be_soft_deletable }
end
