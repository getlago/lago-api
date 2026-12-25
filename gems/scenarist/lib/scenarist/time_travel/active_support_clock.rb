# frozen_string_literal: true

require "active_support"
require "active_support/testing/time_helpers"

module Scenarist
  class TimeTravel
    # Moves `Time.now`, `Date.today` and `DateTime.now` with the stubs of the ActiveSupport time helpers,
    # and lets the clock run from the time it moved to, unlike `travel_to`. It uses the time helpers of
    # the running example when it has them, so that the example and the scenario share one clock.
    class ActiveSupportClock
      class Helpers
        include ActiveSupport::Testing::TimeHelpers
      end

      def travel(context, time)
        helpers = helpers(context)
        offset = time.to_f - Process.clock_gettime(Process::CLOCK_REALTIME, :float_second)
        helpers.travel_back
        stubs = helpers.__send__(:simple_stubs)
        stubs.stub_object(Time, :now) { at(Process.clock_gettime(Process::CLOCK_REALTIME, :float_second) + offset) }
        stubs.stub_object(Date, :today) { Time.now.getlocal.to_date }
        stubs.stub_object(DateTime, :now) { Time.now.getlocal.to_datetime }
      end

      def now(_context)
        Time.now
      end

      def reset(context)
        helpers(context).travel_back
      end

      private

      def helpers(context)
        return context.host if context.host.respond_to?(:travel_back)

        context.state(self)[:helpers] ||= Helpers.new
      end
    end
  end
end
