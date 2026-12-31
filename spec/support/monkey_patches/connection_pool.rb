# frozen_string_literal: true

# Rails returns the connection of a thread to its pool at the end of every performed job and request.
# An example runs in a transaction that DatabaseCleaner opens on that connection without pinning it, so
# the next query could get the connection another thread had just returned, or one the pool reaper took
# back from a thread that ended, and stop seeing the rows of the example.
module KeepConnectionWithOpenTransaction
  def release_connection(existing_lease = nil)
    if connection_lease.connection&.transaction_open?
      false
    else
      super
    end
  end
end

ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(KeepConnectionWithOpenTransaction)
