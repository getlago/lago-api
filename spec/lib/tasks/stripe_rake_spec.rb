# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "stripe:refresh_registered_webhooks" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["stripe:refresh_registered_webhooks"] }
  let(:stripe_provider) { create(:stripe_provider) }

  before do
    Rake.application.rake_require("tasks/stripe")
    Rake::Task.define_task(:environment)
    task.reenable
    stripe_provider
    create(:stripe_provider, deleted_at: Time.current)
  end

  it "refreshes the webhook endpoints of the connected Stripe accounts only" do
    task.invoke

    expect(PaymentProviders::Stripe::RefreshWebhookJob).to have_been_enqueued.exactly(:once)
    expect(PaymentProviders::Stripe::RefreshWebhookJob).to have_been_enqueued.with(stripe_provider)
  end
end
