# frozen_string_literal: true

require "rails_helper"

RSpec.describe Lago::Integrations do
  after { described_class.unregister(:ledgerly) }

  describe ".register" do
    subject(:definition) do
      described_class.register(:ledgerly) do
        model "Integrations::LedgerlyIntegration"
        category :accounting
        transport :nango, provider_config_key: "ledgerly"

        on :invoice_finalized, handler: "Integrations::Ledgerly::Invoices::CreateService"
      end
    end

    it "stores what the integration declares" do
      expect(definition).to have_attributes(
        name: "ledgerly",
        model: "Integrations::LedgerlyIntegration",
        category: :accounting,
        transport: :nango,
        transport_options: {provider_config_key: "ledgerly"}
      )
      expect(definition.subscription(:invoice_finalized)).to have_attributes(
        handler: "Integrations::Ledgerly::Invoices::CreateService",
        legacy_job: nil
      )
      expect(described_class.fetch(:ledgerly)).to eq(definition)
    end

    it "refuses a definition without a model" do
      expect { described_class.register(:ledgerly) { category :accounting } }
        .to raise_error(ArgumentError, "ledgerly: model is missing")
    end

    it "refuses an unknown category" do
      expect do
        described_class.register(:ledgerly) do
          model "Integrations::LedgerlyIntegration"
          category :banking
        end
      end.to raise_error(ArgumentError, /category must be one of/)
    end

    it "refuses an unknown event" do
      expect do
        described_class.register(:ledgerly) do
          model "Integrations::LedgerlyIntegration"
          category :accounting
          on :invoice_archived, handler: "Integrations::Ledgerly::Invoices::CreateService"
        end
      end.to raise_error(ArgumentError, "ledgerly: unknown event invoice_archived")
    end

    it "refuses an event with both a handler and a legacy job" do
      expect do
        described_class.register(:ledgerly) do
          model "Integrations::LedgerlyIntegration"
          category :accounting
          on :invoice_finalized, handler: "A", legacy_job: "B"
        end
      end.to raise_error(ArgumentError, "ledgerly: invoice_finalized needs a handler or a legacy job")
    end
  end

  describe ".fetch" do
    it "raises for a name nobody registered" do
      expect { described_class.fetch(:ledgerly) }.to raise_error(described_class::UnknownIntegration)
    end
  end

  describe ".find_for" do
    it "finds the definition of an integration record" do
      expect(described_class.find_for(build(:xero_integration))).to eq(described_class.fetch(:xero))
      expect(described_class.find_for(build(:hubspot_integration))).to eq(described_class.fetch(:hubspot))
    end

    it "returns nil for an integration that is not registered" do
      expect(described_class.find_for(build(:okta_integration))).to be_nil
      expect(described_class.find_for(nil)).to be_nil
    end
  end

  describe "registered integrations" do
    it "resolves every class a definition names" do
      described_class.registered.each do |definition|
        expect(definition.model.constantize).to be < Integrations::BaseIntegration

        Lago::Integrations::Definition::EVENTS.filter_map { definition.subscription(it) }.each do |subscription|
          expect(subscription.handler_class || subscription.legacy_job_class).to be_a(Class)
        end
      end
    end

    # An integration that moved to its own gem is no longer named by the core.
    it "keeps the handlers of the integration gems out of the core" do
      handlers = described_class.registered.filter_map { it.subscription(:invoice_finalized)&.handler }
      core_files = Dir[Rails.root.join("{app,lib,config}/**/*.rb")]

      handlers.each do |handler|
        expect(core_files.select { File.read(it).include?(handler) }).to eq([])
      end
    end
  end
end
