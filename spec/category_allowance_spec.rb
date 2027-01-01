# frozen_string_literal: true

require 'rack/test'

RSpec.describe Expenses::FiscalYear do
  subject(:year) { described_class.new('04-06') }

  it 'runs from its start day to the day before the next' do
    this_year = Date.new(2026, 4, 6)..Date.new(2027, 4, 5)

    expect(year.containing(Date.new(2026, 4, 5))).to eq(Date.new(2025, 4, 6)..Date.new(2026, 4, 5))
    expect([Date.new(2026, 4, 6), Date.new(2027, 1, 1), Date.new(2027, 4, 5)].map { year.containing(it) }).to all(eq(this_year))
  end

  it 'can be the calendar year' do
    expect(described_class.new('01-01').containing(Date.new(2026, 12, 31))).to eq(Date.new(2026, 1, 1)..Date.new(2026, 12, 31))
  end

  it 'refuses a start that is not a day of every year' do
    ['02-29', '13-01', 'april', ''].each { |start| expect { described_class.new(start) }.to raise_error(ArgumentError, /MM-DD/) }
  end
end

RSpec.describe UI::Components::CategoryAllowance do
  include Rack::Test::Methods

  def app = App

  let(:db) { Sidereal.config['db'] }
  let(:date) { Date.new(2027, 1, 1) }

  # Each example on an empty ledger, rolled back after.
  around do |example|
    db.transaction(rollback: :always, auto_savepoint: true) do
      db[:ledger].delete
      example.run
    end
  end

  def filed(cents, on: date, category: 'staff_entertaining', currency: 'GBP', **row)
    db[:ledger].insert(expense_id: SecureRandom.hex(16), incurred_on: on, currency:, amount_cents: cents, category:,
                       updated_at: Time.now, **row)
  end

  def card = described_class.current('staff_entertaining', date:).call.gsub(/<[^>]+>/, '|').squeeze('|')

  it 'has the whole cap left with nothing filed' do
    expect(card).to include('Staff Entertaining', '300.00 GBP| left', '0.00 GBP of 300.00 GBP spent', '150.00 GBP each for 2 staff', '6 Apr 2026 – 5 Apr 2027')
  end

  it "takes off the category's filed expenses in the fiscal year, converted ones too" do
    filed(50_00, on: Date.new(2026, 4, 6))
    filed(30_00, on: Date.new(2027, 4, 5), currency: 'EUR', reporting_currency: 'GBP', reporting_cents: 25_00)
    filed(10_00, on: Date.new(2026, 4, 5))
    filed(10_00, on: Date.new(2027, 4, 6))
    filed(10_00, category: 'travel')

    expect(card).to include('225.00 GBP| left', '75.00 GBP of 300.00 GBP spent')
  end

  it 'says how far over the cap it is' do
    filed(310_50)

    expect(card).to include('10.50 GBP| over', '310.50 GBP of 300.00 GBP spent')
    expect(described_class.current('staff_entertaining', date:).call).to include('allowance--over', 'width: 100')
  end

  it 'says what is not converted yet' do
    filed(30_00, currency: 'EUR')

    expect(card).to include('300.00 GBP| left', '1 not in GBP yet')
  end

  it 'leaves a cap that is not per head as it is, however many staff' do
    stub_const('Expenses::CAPS', { 'travel' => { cents: 100_00, currency: 'GBP' } })
    html = described_class.current('travel', date:).call

    expect(html).to include('100.00 GBP')
    expect(html).not_to include('staff')
  end

  it 'refuses a category without a cap' do
    expect { described_class.current('travel') }.to raise_error(KeyError)
  end

  it "is on the home page, with its stylesheet, linked to the expenses it counts" do
    filed(10_00, on: Date.today)
    get '/'

    body = last_response.body
    expect(body).to include('id="allowance-staff_entertaining"', '290.00 GBP', 'category_allowance')
    get CGI.unescapeHTML(body[%r{href="(/expenses\?[^"]*category\[\]=staff_entertaining[^"]*)"}, 1])
    expect(last_response.status).to eq(200)
  end
end
