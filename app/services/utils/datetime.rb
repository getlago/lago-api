# frozen_string_literal: true

module Utils
  class Datetime
    def self.datetime_like?(value)
      value.respond_to?(:strftime)
    end

    def self.parse_iso8601(datetime)
      return datetime if datetime_like?(datetime)
      return unless datetime.is_a?(String)

      DateTime.iso8601(datetime)
    # Date::Error inherits from ArgumentError so it is caught here too.
    # A bare ArgumentError is raised e.g. for strings longer than 128 chars
    # ("string length exceeds the limit 128").
    rescue ArgumentError
      nil
    end

    def self.parse_iso8601_date(date)
      return date.to_date if datetime_like?(date)
      return unless date.is_a?(String)

      Date.iso8601(date)
    # Date::Error inherits from ArgumentError so it is caught here too.
    # A bare ArgumentError is raised e.g. for strings longer than 128 chars
    # ("string length exceeds the limit 128").
    rescue ArgumentError
      nil
    end

    def self.valid_format?(datetime, format: :iso8601)
      return true if datetime_like?(datetime)
      return false unless datetime.is_a?(String)

      case format
      when :any
        Time.zone.parse(datetime).present?
      else
        Time.zone.iso8601(datetime).present?
      end
    rescue ArgumentError
      false
    end

    def self.future_date?(datetime)
      return true if datetime.is_a?(ActiveSupport::TimeWithZone) && datetime.future?
      return false unless valid_format?(datetime, format: :any)

      parsed_date = Time.zone.parse(datetime.to_s)
      parsed_date&.future? || false
    end

    # A TimeWithZone is kept; any other valid value is parsed in the given zone. Invalid input gives nil.
    def self.parse_any(datetime, timezone: Time.zone.name)
      return datetime if datetime.is_a?(ActiveSupport::TimeWithZone)
      return unless valid_format?(datetime, format: :any)

      zone = Time.find_zone(timezone) || Time.zone
      zone.parse(datetime.to_s)
    end

    def self.before_today?(datetime, timezone: Time.zone.name)
      zone = Time.find_zone(timezone) || Time.zone
      parsed = parse_any(datetime, timezone:)

      parsed.present? && parsed < zone.now.beginning_of_day
    end

    def self.date_diff_with_timezone(from_datetime, to_datetime, timezone)
      from = from_datetime
      from = Time.zone.parse(from.to_s) unless from.is_a?(ActiveSupport::TimeWithZone)

      to = to_datetime
      to = Time.zone.parse(to.to_s) unless to.is_a?(ActiveSupport::TimeWithZone)
      to_in_time = to.in_time_zone(timezone)
      to += 1.second if to_in_time == to_in_time.beginning_of_day # To make sure we do not miss a day

      from_offset = from.in_time_zone(timezone).utc_offset
      to_offset = to.in_time_zone(timezone).utc_offset
      offset = from_offset - to_offset

      (to - from - offset).fdiv(1.day).ceil
    end

    # Counts calendar days, both ends included: a change in the last second of a day still bills that day.
    def self.calendar_days_in_timezone(from_datetime, to_datetime, timezone)
      (to_datetime.in_time_zone(timezone).to_date - from_datetime.in_time_zone(timezone).to_date).to_i + 1
    end
  end
end
