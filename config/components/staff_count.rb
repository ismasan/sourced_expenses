# frozen_string_literal: true

# How many staff the company has, directors included, for caps that are so
# much a head (Expenses::CAPS). 2 unless STAFF_COUNT says otherwise.
#
#   STAFF_COUNT=3 bin/dev
#
# Nothing stored depends on it, so changing it needs no rebuild.
Sidereal.config.tap do |c|
  c.declare('staff_count', Sidereal::Types::Integer[1..],
            description: 'How many staff the company has, for caps per head (STAFF_COUNT)')
  c.config!('staff_count') { Integer(ENV.fetch('STAFF_COUNT', '2'), 10) }
end
