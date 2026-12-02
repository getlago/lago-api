# frozen_string_literal: true

class BaseService
  include AfterCommitEverywhere

  # rubocop:disable ThreadSafety/ClassAndModuleAttributes
  class_attribute :middlewares, instance_writer: false, default: []
  # rubocop:enable ThreadSafety/ClassAndModuleAttributes

  class FailedResult < StandardError
    attr_reader :result, :original_error

    def initialize(result, message, original_error: nil)
      @result = result
      @original_error = original_error

      super(message)
    end
  end

  class ThrottlingError < StandardError
    attr_reader :provider_name

    def initialize(provider_name: nil)
      @provider_name = provider_name

      super(message)
    end

    def message
      "Service #{provider_name} is not available. Try again later."
    end
  end

  # Raised when a provider's rate limit is reached and the job should simply wait for the next window.
  # It deliberately does not inherit from ThrottlingError, so existing `retry_on` and `rescue` are unaffected.
  class NextWindowThrottlingError < StandardError
    DEFAULT_RETRY_AFTER = 60.seconds

    attr_reader :provider_name, :retry_after

    def initialize(provider_name: nil, retry_after: DEFAULT_RETRY_AFTER)
      @provider_name = provider_name
      @retry_after = retry_after

      super(message)
    end

    def message
      "Service #{provider_name} is rate limited. Retrying at the next window."
    end
  end

  class NotFoundFailure < FailedResult
    attr_reader :resource

    def initialize(result, resource:)
      @resource = resource

      super(result, error_code)
    end

    def error_code
      "#{resource}_not_found"
    end
  end

  class MethodNotAllowedFailure < FailedResult
    attr_reader :code

    def initialize(result, code:)
      @code = code

      super(result, code)
    end
  end

  class GoneFailure < FailedResult
    attr_reader :code

    def initialize(result, code:)
      @code = code

      super(result, code)
    end
  end

  class ConflictFailure < FailedResult
    attr_reader :code

    def initialize(result, code:)
      @code = code

      super(result, code)
    end
  end

  class ValidationFailure < FailedResult
    # The meta keys of the inclusive Integer bounds that the numericality and length validators give
    # as their count, so that a model states each bound once.
    VALUE_BOUNDS = {greater_than_or_equal_to: :min, less_than_or_equal_to: :max}.freeze
    LENGTH_BOUNDS = {too_short: :min_length, too_long: :max_length}.freeze

    # messages: {field => [code]}, or one of the String, indexed and nested shapes a few services
    # build, which v1 and GraphQL render as they are. meta: {field => facts} (see ValidationMeta::KEYS).
    # codes: {field => [code]} that native v2 renders in place of messages that are sentences, which
    # v1 and GraphQL clients keep reading; meta is then keyed by its fields. The messages otherwise.
    attr_reader :messages, :meta, :codes

    # The errors of a record, read now: valid? clears them in place.
    def self.from_errors(result, errors)
      meta = errors.group_by_attribute.transform_values { |field_errors| field_errors.filter_map { bound_of(it) }.to_h }

      new(result, messages: errors.messages, meta: meta.compact_blank)
    end

    # The length validator also counts the elements of a list, which min_length and max_length do not mean.
    def self.bound_of(error)
      key = VALUE_BOUNDS[error.type]
      key ||= LENGTH_BOUNDS[error.type] if LENGTH_BOUNDS.key?(error.type) && text?(error)
      count = error.options[:count]

      [key, count] if key && count.is_a?(Integer)
    end

    def self.text?(error)
      value = error.base.read_attribute_for_validation(error.attribute) if error.base.respond_to?(error.attribute)
      value.nil? || value.is_a?(String)
    end
    private_class_method :bound_of, :text?

    # The field of the n-th element of a list in the request, such as rates[1].code, or rates[1] for an
    # error on the element as a whole.
    def self.item_field(list, index, field)
      (field.to_sym == :base) ? :"#{list}[#{index}]" : :"#{list}[#{index}].#{field}"
    end

    def initialize(result, messages:, meta: {}, codes: nil)
      @messages = messages
      @meta = meta
      @codes = codes || messages

      super(result, format_messages)
    end

    # The same codes and meta under the fields the block gives, on the result of the caller. A plain
    # ValidationFailure: a subclass reads its facts from its own state.
    def remap(result, &)
      ValidationFailure.new(result, messages: messages.transform_keys(&), meta: meta.transform_keys(&), codes: codes.transform_keys(&))
    end

    private

    def format_messages
      "Validation errors: #{messages.to_json}"
    end
  end

  class ServiceFailure < FailedResult
    attr_reader :code, :error_message

    def initialize(result, code:, error_message:, original_error: nil)
      @code = code
      @error_message = error_message

      super(result, "#{code}: #{error_message}", original_error:)
    end
  end

  class NonRetryableFailure < ServiceFailure; end

  class LockAcquisitionFailure < ServiceFailure; end

  class UnknownTaxFailure < FailedResult
    attr_reader :code, :error_message

    def initialize(result, code:, error_message:)
      @code = code
      @error_message = error_message

      super(result, "#{code}: #{error_message}")
    end
  end

  class ForbiddenFailure < FailedResult
    attr_reader :code

    def initialize(result, code:)
      @code = code

      super(result, code)
    end
  end

  class UnauthorizedFailure < FailedResult
    def initialize(result, message:)
      super(result, message)
    end
  end

  # A provider refusing the organization's own credentials, which the caller cannot fix with its key.
  class ProviderUnauthorizedFailure < UnauthorizedFailure
    attr_reader :provider

    def initialize(result, provider:, message:)
      @provider = provider
      super(result, message:)
    end
  end

  class ProviderFailure < FailedResult
    attr_reader :provider

    def initialize(result, provider:, error:)
      @provider = provider
      super(result, nil, original_error: error)
    end
  end

  class ThirdPartyFailure < FailedResult
    attr_reader :third_party, :error_code, :error_message

    def initialize(result, third_party:, error_code:, error_message:)
      @third_party = third_party
      @error_message = error_message
      @error_code = error_code

      super(result, "#{third_party}: #{error_code} - #{error_message}")
    end
  end

  class TooManyProviderRequestsFailure < FailedResult
    attr_reader :provider_name, :error

    def initialize(result, provider_name:, error:)
      @provider_name = provider_name
      @error = error

      super(result, error.message, original_error: error)
    end
  end

  Result = BaseResult

  # Produces the `action` activity log of `record` around #call. `record` and `condition` run on the
  # service instance. When `condition` runs depends on the action:
  #   - `*.updated`: before the service, because the log wraps it to diff the record. The condition
  #     sees the inputs only.
  #   - any other action: after the service, so the condition can read what it built
  #     (`result.invoice&.finalized?`), and any state the service changed.
  def self.activity_loggable(action:, record:, condition: -> { true }, after_commit: true)
    use(Middlewares::ActivityLogMiddleware, action:, record:, condition:, after_commit:)
  end

  # Register a new middleware
  def self.use(middleware_class, *args, on_conflict: :raise, **kwargs)
    existing_middleware = middlewares.map(&:first)

    if !existing_middleware.include?(middleware_class) || on_conflict == :append
      return self.middlewares += [[middleware_class, args, kwargs]]
    end

    # Middleware already exists
    case on_conflict
    when :raise
      raise Middlewares::AlreadyAddedError.new(middleware_class, self)
    when :replace
      self.middlewares[existing_middleware.index(middleware_class)] = [middleware_class, args, kwargs]
    when :ignore
      # Do nothing
    end
  end

  use(Middlewares::LogTracerMiddleware)
  use(Middlewares::DatadogMiddleware) if ENV["DD_AGENT_HOST"].present?

  def self.call(*, **, &)
    new(*, **).call_with_middlewares(&)
  end

  def self.call_async(*, **, &)
    LagoTracer.in_span("#{name}#call_async") do
      new(*, **).call_async(&)
    end
  end

  def self.call!(*, **, &)
    call(*, **, &).raise_if_error!
  end

  def initialize(args = nil)
    @result = self.class::Result.new
    @source = CurrentContext&.source
  end

  def call(**args, &block)
    raise NotImplementedError
  end

  def call!(*, &)
    call(*, &).raise_if_error!
  end

  def call_async(**args, &block)
    raise NotImplementedError
  end

  def call_with_middlewares(&block)
    with_middlewares { call(&block) }
  end

  protected

  attr_writer :result

  # Runs an arbitrary block through the service middleware chain.
  # Used by `call_with_middlewares` and by the TypedResults bridge to wrap
  # legacy named methods with the same instrumentation as a regular `call`.
  def with_middlewares(&block)
    init_middlewares.call(&block)
  end

  private

  attr_reader :result, :source

  def api_context?
    source&.to_sym == :api
  end

  def graphql_context?
    source&.to_sym == :graphql
  end

  # The unique index that refused a write. A validation checks before writing, so a concurrent
  # request can pass it with the same value and reach the index. Nil for any other error.
  def violated_unique_index(error)
    error.cause.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) if error.cause.is_a?(PG::UniqueViolation)
  end

  # Answers such a write as its uniqueness validation would, on the field of the index
  # (`{index_name => field}`). Raises any other violation.
  def unique_index_failure!(error, fields)
    field = fields[violated_unique_index(error)]
    raise error unless field

    result.single_validation_failure!(field:, error_code: "value_already_exist")
  end

  def at_time_zone(customer: "customers", billing_entity: "billing_entities")
    Utils::Timezone.at_time_zone_sql(customer:, billing_entity:)
  end

  def init_middlewares
    stack = lambda { |&block| block.call }

    # Initialize middlewares in reverse order (Rake like approach)
    self.class.middlewares.reverse_each do |middleware_klass, args, kwargs|
      current_stack = stack

      stack = lambda do |&block|
        middleware = middleware_klass.new(self, current_stack, *args, **kwargs)
        middleware.call(&block)
      end
    end

    stack
  end
end
