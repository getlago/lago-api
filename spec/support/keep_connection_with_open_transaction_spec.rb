# frozen_string_literal: true

require "rails_helper"

RSpec.describe KeepConnectionWithOpenTransaction do
  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:other_connection) { pool.checkout }

  it "keeps the connection of the example when another one is returned to the pool" do
    connection = pool.lease_connection
    other_connection

    # What Rails does at the end of a job or a request
    ActiveRecord::ConnectionAdapters::ConnectionPool::ExecutorHooks.complete(nil)
    pool.checkin(other_connection)

    expect(pool.lease_connection).to be(connection)
  end
end
