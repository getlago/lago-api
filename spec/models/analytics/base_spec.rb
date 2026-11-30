# frozen_string_literal: true

require "rails_helper"

RSpec.describe Analytics::Base do
  describe ".abstract_class?" do
    it { expect(described_class).to be_abstract_class }
  end
end
