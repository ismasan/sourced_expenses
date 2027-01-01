# frozen_string_literal: true

module Expenses
  # Fiscal years that start on the same day every year, +start+ (MM-DD).
  #
  #   FiscalYear.new('04-06').containing(Date.new(2027, 1, 1)) # 6 Apr 2026..5 Apr 2027
  class FiscalYear
    def initialize(start)
      # A year that isn't a leap one, so 29 February is refused.
      date = Date.strptime("2001-#{start}", '%Y-%m-%d')
      @month = date.month
      @day = date.day
    rescue Date::Error
      raise ArgumentError, "a fiscal year starts on a day of every year, as MM-DD, not #{start.inspect}"
    end

    # The first to the last day of the fiscal year +date+ is in.
    # @return [Range<Date>]
    def containing(date)
      first = Date.new(date.year, @month, @day)
      first = first.prev_year if date < first
      first..(first.next_year - 1)
    end
  end
end
