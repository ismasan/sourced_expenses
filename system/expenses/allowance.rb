# frozen_string_literal: true

module Expenses
  # What's left of a category's cap (Expenses::CAPS) in a fiscal year, from
  # the filed expenses in the ledger.
  #
  #   Allowance.for(db, 'staff_entertaining', year: fiscal_year.containing(Date.today), staff: 2)
  #
  # A cap per head is multiplied by +staff+: who each expense was for isn't
  # recorded, so it's as if everyone shared in all of them.
  #
  # +total+ is the Ledger::Total spent, in the cap's currency. Expenses not
  # converted to it yet aren't in it (Total#unconverted). +staff+ is nil, and
  # +each_cents+ the whole cap, for a cap that isn't per head.
  Allowance = ::Data.define(:category, :each_cents, :staff, :total) do
    # @param year [Range<Date>] the fiscal year's days (FiscalYear#containing)
    # @param staff [Integer] how many staff there are
    # @raise [KeyError] for a category without a cap
    def self.for(db, category, year:, staff:)
      cap = CAPS.fetch(category)
      total = Ledger.total(db, cap[:currency], from: year.begin, to: year.end, categories: [category])
      new(category:, each_cents: cap[:cents], staff: (staff if cap[:per_head]), total:)
    end

    def currency = total.currency
    def cap_cents = each_cents * (staff || 1)
    def spent_cents = total.cents

    # Negative once over the cap.
    def remaining_cents = cap_cents - spent_cents

    def over? = remaining_cents.negative?
  end
end
