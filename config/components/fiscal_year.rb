# frozen_string_literal: true

# The day each fiscal year starts on, as MM-DD, for what's counted by
# fiscal year, such as a category's allowance (Expenses::Allowance). 6 April,
# the UK tax year's, unless FISCAL_YEAR_START says otherwise.
#
#   FISCAL_YEAR_START=01-01 bin/dev
#
# Nothing stored depends on it, so changing it needs no rebuild. A day that
# isn't in every year fails the build.
Sidereal.config.tap do |c|
  c.declare('fiscal_year', Sidereal::Types::Interface[:containing],
            description: 'The fiscal year, by the day it starts on (FISCAL_YEAR_START, MM-DD)')
  c.config!('fiscal_year') { Expenses::FiscalYear.new(ENV.fetch('FISCAL_YEAR_START', '04-06')) }
end
