# Load the app (Zeitwerk, Sidereal's configuration) before every spec,
# and build its components, so classes can read the ones they inject.
# Building starts nothing: no pubsub, no workers.
require_relative '../boot'
require 'tmpdir'

# Specs get a database of their own, migrated afresh, rather than the app's:
# projectors with `dep :db` load and sync their records there.
TEST_DB_DIR = Dir.mktmpdir('sourced-expenses-specs')
at_exit { FileUtils.remove_entry(TEST_DB_DIR) }
Sidereal.config.config!('db.filepath') { File.join(TEST_DB_DIR, 'test.db') }
Sidereal.config.config!('file_store.root') { File.join(TEST_DB_DIR, 'uploads') }
Sidereal.config.config!('thumbnails.root') { File.join(TEST_DB_DIR, 'thumbnails') }
# A fixed master secret, so specs don't create storage/secret.txt.
Sidereal.config.config!('sidereal.secret_key_base') { 's' * 64 }

# The model, faked: no spec reaches OpenAI, even with OPENAI_API_KEY in .env.
# Answers are set per schema; anything else raises. Categories are
# +category+ (a Hash, or an LLM::Error to raise), asked about in
# +categorized+.
class FakeLLM
  attr_reader :calls, :categorized, :choices
  attr_accessor :answers, :category

  def initialize = reset!

  def reset!
    @calls = []
    @answers = {}
    @categorized = []
    @category = { category: 'sundries', probability: 0.5 }
  end

  # +categories+, the choices it was given, are in +choices+.
  def categorize(categories:, **expense)
    @choices = categories
    @categorized << expense
    raise category if category.is_a?(Exception)

    category
  end

  def ask(instructions:, schema:, message:, file: nil)
    @calls << { instructions:, schema:, message:, file: }
    answer = answers.fetch(schema) { raise "FakeLLM has no answer for #{schema[:required].inspect}" }
    raise answer if answer.is_a?(Exception)

    answer
  end
end
FAKE_LLM = FakeLLM.new
Sidereal.config.config!('llm') { FAKE_LLM }

# Exchange rates without the network: +rates+ maps a currency to the rate
# (or the ExchangeRates::Error) every date gets.
class FakeExchangeRates
  attr_reader :calls
  attr_accessor :rates

  def initialize = reset!

  def reset!
    @calls = []
    @rates = {}
  end

  def rate(from:, to:, on:)
    @calls << { from:, to:, on: }
    rate = rates.fetch(from) { raise ExchangeRates::Error, "No exchange rate from #{from} to #{to}" }
    raise rate if rate.is_a?(Exception)

    ExchangeRates::Rate.new(rate:, date: on)
  end
end
FAKE_RATES = FakeExchangeRates.new
Sidereal.config.config!('exchange_rates') { FAKE_RATES }
# FreeAgent without the network: +pages+ are its expenses' pages (arrays of
# FreeAgent's JSON objects, page 1 first), or an FreeAgent::Error to raise;
# +categories+, by url. +calls+ are the pages asked for.
# Not +configured+ (no OAuth identifier) or not +connected+ as set;
# +connects+ are the codes #connect was given, which raises +connect_error+
# if set.
class FakeFreeAgent
  attr_reader :calls, :connects, :writes
  attr_accessor :pages, :categories, :connected, :configured, :connect_error, :write_error, :company_currency

  def initialize = reset!

  def reset!
    @calls = []
    @pages = []
    @categories = {}
    @connected = true
    @configured = true
    @connects = []
    @connect_error = nil
    @writes = []
    @write_error = nil
    @company_currency = 'GBP'
    @next_id = 900
  end

  def configured? = configured
  def connected? = connected
  def sandbox? = false

  def authorize_url(redirect_uri:, state:)
    "https://api.freeagent.test/v2/approve_app?#{URI.encode_www_form(redirect_uri:, state:)}"
  end

  def connect(code:, redirect_uri:)
    raise connect_error if connect_error

    @connects << { code:, redirect_uri: }
    @connected = true
  end

  def web_url = 'https://example.freeagent.com'

  def disconnect = @connected = false

  def current_user_url = 'https://api.freeagent.test/v2/users/1'

  # Writes, recorded as [:create | :update | :delete, url, attributes];
  # +write_error+ raised instead, when set.
  def create_expense(attributes)
    raise write_error if write_error

    url = "https://api.freeagent.test/v2/expenses/#{@next_id += 1}"
    @writes << [:create, url, attributes]
    url
  end

  def update_expense(url, attributes)
    raise write_error if write_error

    @writes << [:update, url, attributes]
    nil
  end

  def delete_expense(url)
    raise write_error if write_error

    @writes << [:delete, url, nil]
    nil
  end

  def expenses(updated_since: nil, page: 1)
    @calls << { updated_since:, page: }
    raise pages if pages.is_a?(Exception)

    FreeAgent::Client::Page.new(expenses: pages.fetch(page - 1, []), next_page: page < pages.size ? page + 1 : nil)
  end
end
FAKE_FREEAGENT = FakeFreeAgent.new
Sidereal.config.config!('freeagent') { FAKE_FREEAGENT }
# Specs total in GBP, whatever REPORTING_CURRENCY (or .env) says.
Sidereal.config.config!('reporting_currency') { 'GBP' }
# And file in the Netherlands, as their (Dutch) receipts are, whatever
# FILING_COUNTRY says.
Sidereal.config.config!('expenses.filing_country') { 'NL' }
# Fiscal years start on 6 April, whatever FISCAL_YEAR_START says.
Sidereal.config.config!('fiscal_year') { Expenses::FiscalYear.new('04-06') }
# Two staff, whatever STAFF_COUNT says.
Sidereal.config.config!('staff_count') { 2 }
Sidereal.config.build!

Sequel.extension :migration
Sequel::Migrator.run(Sidereal.config['db'], File.expand_path('../db/migrations', __dir__))

module MachineHelpers
  # The state event +machine+ appends moving to +to+ (a path), as a
  # decision would build it: the target's own class, a part's included.
  def moved(machine, trigger, from:, to:, exited: [], entered: [to], **payload)
    machine.tree.node_at(to).key.new(
      payload:,
      metadata: Sourced::Machine::Transitional.metadata(trigger:, source: from, target: to, exited:, entered:)
    )
  end

  # +given+ plus the events +machine+ appends deciding +commands+ one after
  # another: a history to give a spec.
  def decided(machine, keys, *commands, given: [])
    commands.reduce(given) do |history, command|
      instance = machine.new(keys)
      instance.evolve(history)
      raise ArgumentError, "#{machine} doesn't take #{command.class} here" unless instance.handles_command?(command)

      read = Sourced::ReadResult.new(messages: history, guard: Sourced::ConsistencyGuard.new(selector: Sourced::Selector::NONE, last_position: 0))
      appended = machine.handle_batch(keys, [command], history: read, replaying: false).flat_map do |actions, _|
        Array(actions).select { Sourced::Actions::Append === it }.flat_map(&:messages)
      end
      history + appended
    end
  end

  # What +reactor+ appends reacting to +trigger+ (already in the store),
  # handed what the router would hand it: the trigger as stored, and the
  # partition's history as it is now, later events included.
  def reacted(reactor, trigger, **keys)
    store = Sidereal.config['sourced.store']
    claimed = store.read(Sourced::Selector[trigger.class].by(**keys)).messages.find { it.id == trigger.id }
    raise ArgumentError, "#{trigger.class} #{trigger.id} isn't in the store" unless claimed

    history = store.read(reactor.history_selector.bind(**keys)).excluding([claimed])
    reactor.handle_batch(keys, [claimed], history:, replaying: false).flat_map do |actions, _|
      Array(actions).select { Sourced::Actions::Append === it }.flat_map(&:messages)
    end
  end
end

# This file was generated by the `rspec --init` command. Conventionally, all
# specs live under a `spec` directory, which RSpec adds to the `$LOAD_PATH`.
# The generated `.rspec` file contains `--require spec_helper` which will cause
# this file to always be loaded, without a need to explicitly require it in any
# files.
#
# Given that it is always loaded, you are encouraged to keep this file as
# light-weight as possible. Requiring heavyweight dependencies from this file
# will add to the boot time of your test suite on EVERY test run, even for an
# individual file that may not need all of that loaded. Instead, consider making
# a separate helper file that requires the additional dependencies and performs
# the additional setup, and require it from the spec files that actually need
# it.
#
# See https://rubydoc.info/gems/rspec-core/RSpec/Core/Configuration
# The channels a rendered page's live updates stream subscribes to, from the
# token the layout signed into its URL (in the _stream_url signal); nil for a
# page with no stream.
module StreamHelpers
  def stream_channels(body)
    token = body[%r{/_updates/([\w.-]+)}, 1] or return
    Sidereal.signer.verify(token, purpose: Sidereal::Page::STREAM_PURPOSE)['channels']
  end
end

RSpec.configure do |config|
  config.include MachineHelpers
  config.include StreamHelpers
  config.before { FAKE_LLM.reset! }
  config.before { FAKE_RATES.reset! }
  config.before { FAKE_FREEAGENT.reset! }

  # rspec-expectations config goes here. You can use an alternate
  # assertion/expectation library such as wrong or the stdlib/minitest
  # assertions if you prefer.
  config.expect_with :rspec do |expectations|
    # This option will default to `true` in RSpec 4. It makes the `description`
    # and `failure_message` of custom matchers include text for helper methods
    # defined using `chain`, e.g.:
    #     be_bigger_than(2).and_smaller_than(4).description
    #     # => "be bigger than 2 and smaller than 4"
    # ...rather than:
    #     # => "be bigger than 2"
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  # rspec-mocks config goes here. You can use an alternate test double
  # library (such as bogus or mocha) by changing the `mock_with` option here.
  config.mock_with :rspec do |mocks|
    # Prevents you from mocking or stubbing a method that does not exist on
    # a real object. This is generally recommended, and will default to
    # `true` in RSpec 4.
    mocks.verify_partial_doubles = true
  end

  # This option will default to `:apply_to_host_groups` in RSpec 4 (and will
  # have no way to turn it off -- the option exists only for backwards
  # compatibility in RSpec 3). It causes shared context metadata to be
  # inherited by the metadata hash of host groups and examples, rather than
  # triggering implicit auto-inclusion in groups with matching metadata.
  config.shared_context_metadata_behavior = :apply_to_host_groups

# The settings below are suggested to provide a good initial experience
# with RSpec, but feel free to customize to your heart's content.
=begin
  # This allows you to limit a spec run to individual examples or groups
  # you care about by tagging them with `:focus` metadata. When nothing
  # is tagged with `:focus`, all examples get run. RSpec also provides
  # aliases for `it`, `describe`, and `context` that include `:focus`
  # metadata: `fit`, `fdescribe` and `fcontext`, respectively.
  config.filter_run_when_matching :focus

  # Allows RSpec to persist some state between runs in order to support
  # the `--only-failures` and `--next-failure` CLI options. We recommend
  # you configure your source control system to ignore this file.
  config.example_status_persistence_file_path = "spec/examples.txt"

  # Limits the available syntax to the non-monkey patched syntax that is
  # recommended. For more details, see:
  # https://rspec.info/features/3-12/rspec-core/configuration/zero-monkey-patching-mode/
  config.disable_monkey_patching!

  # This setting enables warnings. It's recommended, but in some cases may
  # be too noisy due to issues in dependencies.
  config.warnings = true

  # Many RSpec users commonly either run the entire suite or an individual
  # file, and it's useful to allow more verbose output when running an
  # individual spec file.
  if config.files_to_run.one?
    # Use the documentation formatter for detailed output,
    # unless a formatter has already been configured
    # (e.g. via a command-line flag).
    config.default_formatter = "doc"
  end

  # Print the 10 slowest examples and example groups at the
  # end of the spec run, to help surface which specs are running
  # particularly slow.
  config.profile_examples = 10

  # Run specs in random order to surface order dependencies. If you find an
  # order dependency and want to debug it, you can fix the order by providing
  # the seed, which is printed after each run.
  #     --seed 1234
  config.order = :random

  # Seed global randomization in this process using the `--seed` CLI option.
  # Setting this allows you to use `--seed` to deterministically reproduce
  # test failures related to randomization by passing the same `--seed` value
  # as the one that triggered the failure.
  Kernel.srand config.seed
=end
end
