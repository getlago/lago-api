# frozen_string_literal: true

require "rails_helper"

RSpec.describe LagoApi::Application do
  describe ".origin_of" do
    it "drops the path and the default port" do
      expect(described_class.origin_of("https://app.getlago.com/")).to eq("https://app.getlago.com")
      expect(described_class.origin_of("https://app.getlago.com:443/customers")).to eq("https://app.getlago.com")
    end

    it "keeps a custom port" do
      expect(described_class.origin_of("http://localhost:8080")).to eq("http://localhost:8080")
    end

    it "lowercases the host as browsers do" do
      expect(described_class.origin_of("https://App.GetLago.com")).to eq("https://app.getlago.com")
    end
  end

  describe ".origins_of" do
    subject(:origins) { described_class.origins_of(urls, name: "ALLOWED_ORIGINS") }

    context "with a list" do
      let(:urls) { "https://App.getlago.com/, http://localhost:8080," }

      it "returns the origin of each entry" do
        expect(origins).to eq(["https://app.getlago.com", "http://localhost:8080"])
      end
    end

    context "when unset" do
      let(:urls) { nil }

      it { is_expected.to eq([]) }
    end

    ["app.getlago.com", "https://", "ftp://app.getlago.com", "https://app getlago.com", "*"].each do |entry|
      context "with the entry #{entry}" do
        let(:urls) { "https://app.getlago.com,#{entry}" }

        it "raises, which stops the boot" do
          expect { origins }.to raise_error(ArgumentError, "ALLOWED_ORIGINS must list http(s) URLs with a host; got #{entry.inspect}")
        end
      end
    end
  end
end
