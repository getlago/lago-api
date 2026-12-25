# frozen_string_literal: true

module Scenarist
  module Adapters
    # The adapter of a run without a test framework: a failed check raises Scenarist::Failure at the end
    # of its step. A test framework adapter has the same five methods.
    class Plain
      def failure_class
        Failure
      end

      # Runs a step, and raises once at its end when checks failed in it.
      def aggregate(_host, _label)
        stack = (Thread.current[:scenarist_failures] ||= [])
        stack.push(failures = [])
        begin
          yield
        ensure
          stack.pop
        end
        raise Failure, failures.join("\n\n") if failures.any?
      end

      def fail(_host, message, expected: nil, actual: nil)
        failures = Thread.current[:scenarist_failures]&.last
        raise Failure, message unless failures

        failures << message
      end

      def abort(message)
        raise Failure, message
      end

      def relative_path(file)
        File.expand_path(file).delete_prefix("#{Dir.pwd}/")
      end
    end
  end
end
