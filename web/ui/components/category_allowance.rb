# frozen_string_literal: true

module UI
  module Components
    # A card with what's left of a category's cap this fiscal year
    # (Expenses::Allowance), linked to the expenses it counts. For any
    # category in Expenses::CAPS, on any page:
    #
    #   render UI::Components::CategoryAllowance.current('staff_entertaining')
    #
    # Its id is its category's, so a page can have one of each, and keep it
    # live by patching it when the ledger commits:
    #
    #   on Expenses::Ledger::Projected do |_evt|
    #     browser.patch_elements UI::Components::CategoryAllowance.current('staff_entertaining')
    #   end
    class CategoryAllowance < Sidereal::Components::BaseComponent
      stylesheet 'ui/components/category_allowance.css', path: 'category_allowance.css'

      # +category+'s, in the fiscal year +date+ is in.
      def self.current(category, date: Date.today)
        year = Sidereal.config['fiscal_year'].containing(date)
        new(Expenses::Allowance.for(Sidereal.config['db'], category, year:, staff: Sidereal.config['staff_count']))
      end

      # @param allowance [Expenses::Allowance]
      def initialize(allowance)
        @allowance = allowance
        @total = allowance.total
      end

      def view_template
        id = "allowance-#{@allowance.category}"
        section(id:, class: ['allowance', ('allowance--over' if @allowance.over?)], aria: { labelledby: "#{id}-title" }) do
          h2(id: "#{id}-title", class: 'allowance__title') do
            a(href: expenses_path) { Expenses.category_label(@allowance.category) }
          end
          p(class: 'allowance__amount') do
            plain money(@allowance.remaining_cents.abs)
            span(class: 'allowance__left') { @allowance.over? ? ' over' : ' left' }
          end
          # The note says the same in words.
          div(class: 'allowance__bar', aria: { hidden: 'true' }) do
            div(class: 'allowance__spent', style: "width: #{spent_percent}%")
          end
          p(class: 'allowance__note') do
            plain "#{money(@allowance.spent_cents)} of #{money(@allowance.cap_cents)} spent"
            plain ", #{@total.unconverted} not in #{@allowance.currency} yet" if @total.unconverted.positive?
          end
          p(class: 'allowance__note') { "#{money(@allowance.each_cents)} each for #{@allowance.staff} staff" } if @allowance.staff
          p(class: 'allowance__note') { "#{day(@total.from)} – #{day(@total.to)}" }
        end
      end

      private

      def expenses_path
        ExpensesPage.path_for(states: %w[filed], categories: [@allowance.category], from: @total.from, to: @total.to)
      end

      def spent_percent = (@allowance.spent_cents * 100.0 / @allowance.cap_cents).clamp(0, 100).round(1)

      def money(cents) = Money.format(cents, @allowance.currency)

      def day(date) = date.strftime('%-d %b %Y')
    end
  end
end
