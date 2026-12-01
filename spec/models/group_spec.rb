# frozen_string_literal: true

require "rails_helper"

RSpec.describe Group do
  subject(:group) { described_class.new }

  describe "validations" do
    it do
      expect(group).to validate_presence_of(:key)
      expect(group).to validate_presence_of(:value)
    end
  end
end
