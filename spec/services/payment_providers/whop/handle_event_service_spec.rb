# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::HandleEventService do
  subject(:result) { described_class.call(payment_provider: whop_provider, event_json: event.to_json) }

  let(:whop_provider) { create(:whop_provider) }

  described_class::HANDLERS.each do |event_type, handler|
    context "with a #{event_type} event" do
      let(:event) { {"type" => event_type, "data" => {"id" => "evt"}} }

      before { allow(handler).to receive(:call!) }

      it "hands it to #{handler.name.demodulize}" do
        expect(result).to be_success
        expect(handler).to have_received(:call!).with(payment_provider: whop_provider, event:)
      end
    end
  end

  context "with an event Lago does not handle" do
    let(:event) { {"type" => "membership.activated", "data" => {}} }

    it "ignores it" do
      expect(result).to be_success
    end
  end
end
