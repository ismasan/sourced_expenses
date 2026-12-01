# frozen_string_literal: true

require 'json'
require 'fugit'

# Capped work queues: in each queue, at most its capacity of items in flight,
# the rest waiting their turn, oldest first. Whoever has work enqueues it, as
# the command to append when the item gets a slot (one that starts it), and
# releases it once the work is done or abandoned.
#
# WorkQueue is a base class, not a reactor: each subclass is one queue, and a
# Sourced reactor of its own, registered on boot like any other in system/.
# It declares the commands it may start (a union of them too), and may name
# its consumer group and define its capacity, an instance method:
#
#   # system/documents/scan_queue.rb
#   class Documents::ScanQueue < WorkQueue
#     group_id 'documents.scan_queue' # the class name's, by default
#     commands Document::StartScan     # or Document::StartScan | Files::Scan
#
#     def capacity = 3                 # DEFAULT_CAPACITY, without one
#   end
#
# So its capacity can be a component, from configuration (Sidereal::Deps;
# the reader's name is the value):
#
#   dep 'documents.scan_capacity' => 'capacity'
#
# WorkQueue itself defines no #capacity, so that a queue can inject one.
#
# It may define a rate too, the most items it starts in any period, an
# instance method likewise (no rate without one; see Rate::Type):
#
#   def rate = '10/m'                # or '100/h', '5/30s', [10, 60]
#   dep 'documents.scan_rate' => 'rate'
#
# Each queue has messages of its own, typed after its class name (so they
# keep their types whatever its group_id): ScanQueue::Enqueue,
# ScanQueue::Release and ScanQueue::Wake, its commands, and
# ScanQueue::Enqueued, Started, Released, Dropped and Throttled, its events. A caller builds its commands with
# .enqueue and .release, and dispatches them (a reaction's +dispatch+ takes
# anything answering +to_message+). What it declares it dispatches is the
# commands' classes:
#
#   entry ScanQueue::Enqueue do |_doc, entered|
#     dispatch ScanQueue.enqueue(StartScan, document_id: entered.payload.document_id)
#   end
#
#   # ...and once the scan is over:
#   exit ScanQueue::Release do |_doc, left_by|
#     dispatch ScanQueue.release(StartScan, document_id: left_by.payload.document_id)
#   end
#
# As a reactor, a queue answers what Sourced's topology reads: each of its
# commands with the events it decides (.command_outputs), and its Started
# reacting with the commands it declared (.reaction_outputs), so the queue
# shows between whoever enqueues and whoever its slots start.
#
# An item is its start message: its id is the message's type and its whole
# payload (.item_id), so releasing the same message, every attribute alike,
# releases the same item, and enqueueing it again while it's queued or in
# flight changes nothing.
#
# Each queue is one partition, by queue_name, with a state of its own. A
# class's own is named after it (.queue_name, the prefix of its message
# types), and .enqueue, .release and .status are its. An app can make more of
# them as it goes, under names of its own, ex. one per tenant: each has its
# own items, counts and capacity given at runtime, and starts with the
# class's #capacity, all in the class's consumer group (.named):
#
#   queue = ScanQueue.named("scans-#{tenant.id}")
#   dispatch queue.enqueue(StartScan, document_id:)
#   dispatch queue.release(StartScan, document_id:)
#   queue.status
#
# Release to the queue the item was enqueued in: releasing an item a queue
# doesn't hold changes nothing. Its events carry its name, so a page
# following the class's (`on ScanQueue`) hears every one of its queues.
#
# Its capacity is its #capacity until a caller gives it another at runtime,
# with #with_capacity, for a queue that adapts to its load:
#
#   dispatch ScanQueue.enqueue(StartScan, document_id:).with_capacity(5)
#
# The capacity an Enqueue gives (recorded in Enqueued) is the queue's from
# then on, until another Enqueue gives another: an Enqueue without one keeps
# it. Raising it starts waiting items at once; lowering it stops nothing
# that's running, only what starts next. An Enqueue of an item already
# queued or in flight records nothing, its capacity included.
#
# Its rate holds items back rather than refusing them: a queue starts an
# item only while it has a free slot and fewer than the rate's count of
# items started in the last period (a sliding window: the times of the last
# starts are its state). One it holds back waits for a Wake: the queue
# records Throttled, and appends a Wake for itself, dated the whole second
# the oldest of those starts leaves the period, which the store schedules
# and appends when due (its scheduled-messages poller, every few seconds).
# The Wake starts what it then can, and throttles again if it must. It waits
# for one Wake at a time; a Wake it isn't waiting for starts only what it
# could anyway. As with capacity, #with_rate gives a queue another rate at
# runtime, kept until another is given:
#
#   dispatch ScanQueue.enqueue(StartScan, document_id:).with_rate(10, per: 60)
#
# A rate counts the starts of one queue: each named queue has its own.
#
# An item's start message is one of the commands the queue declares, for any
# partition: the queue appends it as it is. Each item is one slot however
# long its work takes.
#
# What a queue decides is recorded as its events: Enqueued (with the item's
# capacity, if it gave one, and start message), Started (the item got a slot, appended with
# its start message in the same commit), Released (its work ended) and
# Dropped (released before it started), and Throttled (its rate held one
# back, until a Wake). Each event is correlated with the
# command that decided it, but a start message with the Enqueue that carried
# it, whichever command freed its slot: it carries on the caller's causal
# chain. Its state is those events folded (.fold), so replaying it, or
# reading it (.status), gives the same queue.
#
# It's a plain reactor, not a decider: a decider may only append messages in
# its own partition, and a start message is for someone else's.
#
# A queue every item passes through has a history with no end: the reactor
# snapshots its state every SNAPSHOT_EVERY history messages, and a claim
# reads only the history after the last snapshot (Sourced::Snapshots). Bump
# SNAPSHOT_VERSION whenever the state's shape or .fold changes. .status reads
# a queue the same way, so there's no read model to keep: a page follows the
# queue's events, which an after_sync block publishes once committed.
#
#   on ScanQueue do |_evt| ... ScanQueue.status ... end
#
# It takes +sync+ and +after_sync+ blocks (Sourced::Sync), run for each
# command that appended anything, with +context:+ (the queue's state after
# it), +messages:+ (the command), +events:+ (the queue's events it appended,
# as stored) and +started:+ (the start messages it appended, as stored).
#
# An Enqueue whose start message the queue doesn't declare, or doesn't
# build, is a bug in whoever sent it: .enqueue raises where it's built, and a
# queue claiming one raises before anything is recorded, which stops its
# group. A start message can reach work that has moved on (ex. discarded
# while its slot was being given): it's for the receiver to refuse it, and
# the Release that follows frees the slot.
class WorkQueue
  include Sourced::Sync
  extend Sidereal::Deps

  SNAPSHOT_EVERY = 100
  SNAPSHOT_VERSION = 6

  # The capacity of a queue that doesn't declare one.
  DEFAULT_CAPACITY = 1

  # How many start times a queue keeps at least, rate or not (more for a
  # rate that counts more): so a rate given later, or one counting over a
  # longer period, counts the starts before it too.
  STARTS_KEPT = 100

  TOTALS = %i[enqueued_total started_total released_total dropped_total].freeze

  # The message an item's slot appends: its type, and its payload.
  Start = Types::Hash[type: Types::String.present, payload: Types::Hash]

  # A queue's capacity, from its #capacity (defined, or injected: a
  # component declared with this type is one from boot), or "3" from ENV.
  Capacity = Types::Lax::Integer[1..]

  # How many items a queue may start in any period, in seconds: its #rate,
  # or one an Enqueue gives (#with_rate). A Plumb struct, so it's a type
  # too, taking { count:, period: } (Rate::Type takes more). Like any, one
  # built from values that aren't is invalid (#valid?, #errors) rather than
  # raising: .parse raises.
  class Rate < Types::Data
    # A count, and a period in seconds (60.0 is 60) or written as a duration
    # (ex. 'm', '30s', '1.5h': any Fugit duration).
    Count = Types::Lax::Integer[1..]
    Period = Types::Lax::Numeric.check('must be positive', &:positive?).transform(::Numeric) { it == it.to_i ? it.to_i : it }
    # Parsed once: Fugit raises on what isn't a duration, which :rescue
    # turns into an invalid result (not a duration "1fortnight").
    Duration = Types::String
               .transform(::String) { it.match?(/\A\d/) ? it : "1#{it}" }
               .build(Fugit::Duration, :do_parse).policy(:rescue, ArgumentError)
               .transform(::Numeric, &:to_sec) >> Period

    attribute :count, Count
    attribute :period, Period

    # What a rate may be given as: a Rate, { count: 10, period: 60 },
    # '10/m' (count/duration) or [10, 60] (count, seconds). Declare a rate's
    # component with it, for one from ENV ('10/m') or anywhere else checked
    # on boot.
    #   Rate::Type.parse('10/m') # => Rate count=10, period=60
    Written = Types::String[%r{\A[^/]+/[^/]+\z}].transform(::Array) { it.split('/', 2) } / Types::Tuple[Count, Duration]
    Pair = Types::Tuple[Count, Period]
    Type = self | (Written | Pair).transform(self) { |(count, period)| new(count:, period:) }

    # When the next item may start, given the times of the last ones: nil if
    # it may now, or else the whole second (epoch) the oldest of the last
    # +count+ leaves the period. Rounded up, as the store schedules messages
    # by the second, so the wake-up for it never comes early.
    # @param starts [Array<Float>] start times (epoch seconds), oldest first
    # @param now [Time]
    # @return [Integer, nil]
    def wake_at(starts, now)
      return if starts.size < count

      at = (starts[-count] + period).ceil
      at if at > now.to_f
    end

    def to_s = "#{count}/#{period}s"
  end

  # A queue at a glance: what .status returns. Its +rate+ is nil without
  # one, and +throttled_until+ (the second of the Wake it waits for) nil
  # unless its rate holds items back. +queued+ and +in_flight+ count what
  # +queued_ids+ and +in_flight_ids+ list, oldest first.
  Status = Data.define(:queue_name, :capacity, :rate, :throttled_until, :queued, :in_flight, :queued_ids, :in_flight_ids,
                       *TOTALS) do
    # @return [Integer] slots free now
    def free = [capacity - in_flight, 0].max

    # @return [Boolean] whether nothing is queued or in flight
    def idle? = queued.zero? && in_flight.zero?

    # @return [Boolean] whether its rate holds items back now
    def throttled? = !throttled_until.nil?
  end

  # One of a class's queues, by name (.named): what its callers build its
  # commands with, and read it with.
  Named = Data.define(:queue, :name) do
    def initialize(queue:, name:)
      raise ArgumentError, "#{queue}: a queue's name is a non-empty String, got #{name.inspect}" unless String === name && !name.empty?

      super
    end

    # Enqueue an item: the command to append when it gets a slot.
    # @param start_class [Class<Sourced::Command>] one of the class's .commands
    # @param payload [Hash] its payload
    # @return [Enqueuing] answers +to_message+, #with_capacity and #with_rate
    # @raise [ArgumentError] for a command the class doesn't declare
    def enqueue(start_class, **payload)
      queue.check_command!(start_class)
      Enqueuing.new(queue:, queue_name: name, start_class:, payload:, capacity: nil, rate: nil)
    end

    # Release the item that +start_class+ and +payload+ started.
    # @return [Sourced::Command] its Release
    def release(start_class, **payload)
      queue.check_command!(start_class)
      queue::Release.new(payload: { queue_name: name, item_id: queue.item_id(start_class, payload) })
    end

    # @see WorkQueue.status
    def status(**) = queue.status(queue_name: name, **)
  end

  # An Enqueue being built (Named#enqueue).
  Enqueuing = Data.define(:queue, :queue_name, :start_class, :payload, :capacity, :rate) do
    # The queue's capacity from now on, until another Enqueue gives another.
    # @param capacity [Integer]
    def with_capacity(capacity) = with(capacity:)

    # The queue's rate from now on, until another Enqueue gives another.
    #   with_rate(10, per: 60)
    #   with_rate('10/m')
    # @raise [Plumb::ParseError] for one Rate::Type doesn't take
    def with_rate(rate, per: nil) = with(rate: Rate::Type.parse(per ? [rate, per] : rate))

    # @return [Sourced::Command] the queue's Enqueue
    def to_message
      queue::Enqueue.new(payload: { queue_name:, capacity:, rate:, item_id: queue.item_id(start_class, payload),
                                    start: { type: start_class.type, payload: } })
    end
  end

  class << self
    # A queue's messages, typed after its class name: Enqueue, Release and
    # Wake, its commands, and Enqueued, Started, Released, Dropped and
    # Throttled, its events.
    def inherited(queue)
      super
      raise ArgumentError, "#{self} needs a named subclass: its messages are typed after its name" unless queue.name

      prefix = Sourced::Types::ModuleToMessageType.parse(queue.name).freeze
      named = proc { reference :queue_name, Types::String.present.default(prefix) }
      item = proc do
        instance_exec(&named)
        attribute :item_id, Types::String.present
      end
      enqueue = proc do
        instance_exec(&item)
        attribute :capacity, Types::Integer[1..].nullable.default(nil) # nil keeps the queue's
        attribute :rate, Rate.nullable.default(nil) # likewise
        attribute :start, Start
      end
      wake = proc do
        instance_exec(&named)
        attribute :wake_at, Types::Time
      end

      queue.const_set(:Enqueue, Sourced::Command.define("#{prefix}.enqueue", &enqueue))
      queue.const_set(:Release, Sourced::Command.define("#{prefix}.release", &item))
      queue.const_set(:Wake, Sourced::Command.define("#{prefix}.wake", &wake))
      queue.const_set(:Enqueued, Sourced::Event.define("#{prefix}.enqueued", &enqueue))
      queue.const_set(:Started, Sourced::Event.define("#{prefix}.started", &item))
      queue.const_set(:Released, Sourced::Event.define("#{prefix}.released", &item))
      queue.const_set(:Dropped, Sourced::Event.define("#{prefix}.dropped", &item))
      queue.const_set(:Throttled, Sourced::Event.define("#{prefix}.throttled", &wake))
    end

    # ---- Its definition ----

    # Declare, or read, the commands it may start: its items' start messages.
    # @param declared [Class<Sourced::Command>, Plumb::Or] one, or a union (A | B)
    # @return [Array<Class<Sourced::Command>>]
    def commands(*declared)
      return @commands || [] if declared.empty?

      @commands = declared.flat_map { Sourced::Outputs.parse(it).messages }.uniq.freeze
    end

    # Declare, or read, its consumer group: the class name's by default
    # (Documents::ScanQueue => documents.scan_queue).
    # @param id [String, nil]
    # @return [String]
    def group_id(id = nil)
      return @group_id = Sourced::Types::GroupId.parse(id) if id

      @group_id ||= name && Sourced::Types::GroupId.parse(name)
    end

    # The name it's shown under.
    def group_label = name

    # Its own queue's name, and the prefix of its messages' types.
    # @return [String] ex. 'documents.scan_queue'
    def queue_name = Sourced::Types::ModuleToMessageType.parse(name)

    # One of its queues, by name: its own (.queue_name) or any other.
    # @param queue_name [String] ex. "scans-#{tenant.id}"
    # @return [Named]
    def named(queue_name) = Named.new(queue: self, name: queue_name)

    # Raised at registration for a queue that can start nothing, or whose
    # #capacity or #rate is no capacity or rate. One injected (Sidereal's
    # dep) isn't built yet then: its component's type checks it on boot, and
    # the queue as it reads it.
    # @raise [Sourced::DefinitionError]
    def validate!
      raise Sourced::DefinitionError, "#{self} declares no commands to start (`commands SomeCommand`)" if commands.empty?

      queue = new
      queue.default_capacity
      queue.default_rate
    rescue Sourced::Component::NotBuiltError
      nil
    end

    # ---- What callers build ----

    # Enqueue an item in its own queue (see Named#enqueue).
    def enqueue(...) = named(queue_name).enqueue(...)

    # Release an item from its own queue (see Named#release).
    def release(...) = named(queue_name).release(...)

    # @raise [ArgumentError] for a command it doesn't declare
    def check_command!(start_class)
      return if commands.include?(start_class)

      raise ArgumentError, "#{self} doesn't start #{start_class.inspect}: it declares #{commands.inspect}"
    end

    # An item's id: its start message's type and its payload as canonical
    # JSON (keys sorted, at every depth). The payload is the message's, as
    # built: attributes left out are there with their defaults.
    #
    # @param start_class [Class<Sourced::Message>]
    # @param payload [Hash]
    # @return [String] ex. 'documents.start_scan:{"document_id":"3a1b…"}'
    # @raise [ArgumentError] for a payload the message won't take: a bug in
    #   the caller, raised where it builds its Enqueue or Release
    def item_id(start_class, payload)
      message = start_class.new(payload:)
      raise ArgumentError, "#{start_class.type} #{message.errors[:payload].inspect}" unless message.valid?

      "#{start_class.type}:#{JSON.generate(canonical(message.payload.to_h))}"
    end

    # ---- Sourced's reactor protocol ----

    # None for WorkQueue itself, which isn't a reactor (Sidereal skips it).
    # @return [Array<Class>]
    def handled_messages = equal?(WorkQueue) ? [] : [self::Enqueue, self::Release, self::Wake]

    # Its commands, one partition.
    def claim_selector = Sourced::Selector[*handled_messages].by(*partition_keys)

    # What its partition is by (the Sourced dashboard asks).
    # @return [Array<Symbol>]
    def partition_keys = %i[queue_name]

    # Its own events, read as history.
    def history_selector = Sourced::Selector[*events].by(:queue_name)

    # For the topology: each command and the events it may decide.
    # @return [Hash{Class => Sourced::Outputs}]
    def command_outputs
      {
        self::Enqueue => Sourced::Outputs.new(messages: [self::Enqueued, self::Started, self::Throttled], optional: true),
        self::Release => Sourced::Outputs.new(messages: [self::Released, self::Dropped, self::Started, self::Throttled], optional: true),
        self::Wake => Sourced::Outputs.new(messages: [self::Started, self::Throttled], optional: true)
      }
    end

    # For the topology: a Started appends its item's start message, one of
    # its commands, and a Throttled schedules the Wake it waits for.
    def handled_messages_for_react = [self::Started, self::Throttled]

    # @return [Hash{Class => Sourced::Outputs}]
    def reaction_outputs
      {
        self::Started => Sourced::Outputs.new(messages: commands, optional: false),
        self::Throttled => Sourced::Outputs.new(messages: [self::Wake], optional: false)
      }
    end

    # Sourced::Snapshots.
    def snapshot_config
      @snapshot_config ||= Sourced::Snapshots::Config.parse(
        every: SNAPSHOT_EVERY,
        version: SNAPSHOT_VERSION,
        type: Sourced::Types::JSONData
      )
    end

    def handle_claim(claim, history:, snapshot: nil) = new.handle(claim, history:, snapshot:)

    # ---- Its state ----

    # Its events: what its state is folded from, and what a page showing it
    # follows (Sidereal's Page.on).
    # @return [Array<Class<Sourced::Event>>]
    def events = [self::Enqueued, self::Started, self::Released, self::Dropped, self::Throttled]
    alias sidereal_events events

    # Its state before any event: no capacity or rate given yet.
    # @return [Hash]
    def empty = { capacity: nil, rate: nil, queued: [], in_flight: [], starts: [], throttled_until: nil, **TOTALS.to_h { [it, 0] } }

    # +state+ (an empty queue by default) with +messages+ applied, in order.
    # Queued items are { id:, type:, payload:, enqueue: } (+enqueue+: the
    # Enqueue that carried it, as .cause_of has it) and in-flight ones their
    # ids, oldest first: JSON-native with Symbol keys, so what a snapshot
    # stores comes back as it was. Other messages are skipped.
    #
    # +starts+ holds the times (epoch seconds) of its last starts, oldest
    # first: STARTS_KEPT of them, or its rate's count if more (one an Enqueue
    # gave, or its #rate). +throttled_until+ is the second (epoch) of the
    # Wake it waits for, if its rate held an item back since the last start.
    #
    # @param messages [Array<Sourced::Message>]
    # @param state [Hash] updated in place
    # @return [Hash] +state+
    def fold(messages, state = empty)
      default_count = nil
      messages.each do |msg|
        msg = msg.to_message
        id = msg.payload.item_id if msg.payload.respond_to?(:item_id)
        case msg
        when self::Enqueued
          state[:capacity] = msg.payload.capacity if msg.payload.capacity
          state[:rate] = msg.payload.rate.to_h if msg.payload.rate
          item = { id:, **start_of(msg.payload.start), enqueue: cause_of(msg) }
          state[:queued] += [item] unless state[:queued].any? { it[:id] == id }
          state[:enqueued_total] += 1
        when self::Started
          state[:queued] = state[:queued].reject { it[:id] == id }
          state[:in_flight] |= [id]
          state[:started_total] += 1
          state[:throttled_until] = nil
          default_count ||= [new.default_rate&.count]
          kept = [STARTS_KEPT, state[:rate]&.[](:count), *default_count].compact.max
          state[:starts] = (state[:starts] + [msg.created_at.to_f]).last(kept)
        when self::Released
          state[:in_flight] -= [id]
          state[:released_total] += 1
        when self::Dropped
          state[:queued] = state[:queued].reject { it[:id] == id }
          state[:dropped_total] += 1
        when self::Throttled
          state[:throttled_until] = msg.payload.wake_at.to_i
        end
      end
      state
    end

    # The Enqueue an Enqueued was correlated with: its id, correlation id and
    # metadata (correlation_type included), what correlating with it copies.
    # @param enqueued [Sourced::Event] an Enqueued
    # @return [Hash] { id:, correlation_id:, metadata: }
    def cause_of(enqueued)
      { id: enqueued.causation_id, correlation_id: enqueued.correlation_id, metadata: enqueued.metadata.to_h }
    end

    # A start message's type and payload, with Symbol keys.
    # @return [Hash] { type:, payload: }
    def start_of(start)
      { type: start[:type] || start['type'], payload: (start[:payload] || start['payload']).to_h.transform_keys(&:to_sym) }
    end

    # A queue now: its last snapshot and the history after it, as a claim
    # reads them. An empty queue before its first message.
    #
    # @param queue_name [String] which of its queues: its own by default
    # @param capacity [Integer, nil] the capacity to show while no Enqueue has
    #   given it one (its #default_capacity by default)
    # @return [Status]
    def status(queue_name: self.queue_name, capacity: nil, store: Sourced.store)
      snapshot = stored_snapshot(store, queue_name)
      history = store.read(history_selector.bind(queue_name:), after_position: snapshot&.position)
      state = fold(history.messages, snapshot ? snapshot.state : empty)
      defaults = new
      capacity = state[:capacity] || capacity || defaults.default_capacity
      # Held back by its rate: items waiting with slots free, which only its
      # rate stops it starting, and the Wake it waits for. From its state, not
      # the clock: past that Wake's second, until the store appends it, it's
      # still waiting for it. One it no longer waits for (ex. a Wake that came
      # with nothing waiting) doesn't count.
      rate = state[:rate] ? Rate.parse(state[:rate]) : defaults.default_rate
      held = rate && state[:throttled_until] && state[:queued].any? && state[:in_flight].size < capacity
      Status.new(queue_name:, capacity:, rate:,
                 throttled_until: (Time.at(state[:throttled_until]) if held),
                 queued: state[:queued].size, in_flight: state[:in_flight].size,
                 queued_ids: state[:queued].map { it[:id] }, in_flight_ids: state[:in_flight], **state.slice(*TOTALS))
    end

    private

    # +value+ with every Hash's keys as sorted Strings.
    def canonical(value)
      case value
      when Hash then value.to_h { |key, item| [key.to_s, canonical(item)] }.sort.to_h
      when Array then value.map { canonical(it) }
      else value
      end
    end

    # Its snapshot, if it has one: none when the store hasn't registered its
    # group (no worker started it in this process), which only means reading
    # its whole history.
    def stored_snapshot(store, queue_name)
      offset = store.read_offsets(group_id:).to_enum.find { it[:partition_key] == "queue_name:#{queue_name}" }
      offset && store.read_snapshot(group_id, offset_id: offset[:id])
    rescue Sourced::Store::SnapshotsNotRegisteredError
      nil
    end
  end

  # Its capacity while no Enqueue has given it one: its #capacity, defined
  # or injected, or else DEFAULT_CAPACITY.
  # @return [Integer]
  # @raise [Sourced::DefinitionError] for one Capacity doesn't take
  def default_capacity
    Capacity.parse(respond_to?(:capacity) ? capacity : DEFAULT_CAPACITY)
  rescue Plumb::ParseError => e
    raise Sourced::DefinitionError, "#{self.class}#capacity: #{e.message}"
  end

  # Its rate while no Enqueue has given it one: its #rate, defined or
  # injected, if any (see Rate::Type for what it may be).
  # @return [Rate, nil]
  # @raise [Sourced::DefinitionError] for one Rate::Type doesn't take
  def default_rate
    Rate::Type.nullable.parse(rate) if respond_to?(:rate)
  rescue Plumb::ParseError => e
    raise Sourced::DefinitionError, "#{self.class}#rate: #{e.message}"
  end

  # Decide each claimed command on the queue's state (+snapshot+'s, and
  # +history+ after it), appending its events and the start messages of the
  # items that get a slot, guarded by +history+: a claim that read before
  # another committed fails, to be retried. Once due, it stores a snapshot of
  # the history before the claim (Sourced::Snapshots).
  #
  # @param claim [Sourced::ClaimResult]
  # @param history [Sourced::ReadResult] its events after +snapshot+
  # @param snapshot [Sourced::Snapshot, nil]
  # @return [Array<Array(Array<Object>, Sourced::PositionedMessage)>] action/source pairs
  def handle(claim, history:, snapshot:)
    queue = self.class
    state = queue.fold(history.messages, snapshot ? snapshot.state : queue.empty)
    pairs = claim.messages.map do |msg|
      decided = decide(state, msg.to_message)
      next [Sourced::Actions::OK, msg] if decided.empty?

      # In order, each run of messages appended with what it's correlated
      # with: the claimed command, or a start message's Enqueue.
      # Each produced by this queue, not by whoever its source's producer was
      # (correlating copies metadata; a message's own wins).
      appends = decided.chunk_while { |a, b| a.last.equal?(b.last) }.flat_map do |run|
        messages = run.map { |message, _| message.with_metadata(producer: queue.group_id) }
        Sourced::Actions.build_for(messages, guard: history.guard, source: run.first.last || msg)
      end
      hooks = collect_actions(context: state, messages: [msg]) do |appended|
        { events: appended.select { queue.events.include?(it.class) },
          started: appended.select { queue.commands.include?(it.class) } }
      end
      [[*appends, *hooks], msg]
    end
    with_snapshot(pairs, snapshot_signal(claim, history, snapshot))
  end

  # The messages +command+ appends, folding the queue's own into +state+,
  # each with what it's correlated with: nil for +command+ itself, or the
  # Enqueue that carried a start message.
  # @param state [Hash] updated in place
  # @param command [Sourced::Message] its Enqueue, Release or Wake
  # @param now [Time] when it's decided: what its rate is counted against
  # @return [Array<Array(Sourced::Message, Sourced::Message, nil)>]
  def decide(state, command, now: Time.now)
    queue = self.class
    queue_name = command.payload.queue_name
    id = command.payload.item_id if command.payload.respond_to?(:item_id)
    queued = state[:queued].any? { it[:id] == id }
    appended = []

    case command
    when queue::Enqueue
      unless queued || state[:in_flight].include?(id)
        start_message(command.payload.start) # raises for a start it can't append
        # Correlated now, so the item it folds into knows its Enqueue.
        appended << command.correlate(queue::Enqueued.new(payload: command.payload.to_h))
      end
    when queue::Release
      if state[:in_flight].include?(id)
        appended << queue::Released.new(payload: { queue_name:, item_id: id })
      elsif queued
        appended << queue::Dropped.new(payload: { queue_name:, item_id: id })
      end
    when queue::Wake
      # The Wake it waits for, here: if its rate still holds items back
      # (ex. one come early), it waits for another.
      state[:throttled_until] = nil if state[:throttled_until] == command.payload.wake_at.to_i
    end
    queue.fold(appended, state)
    appended.map { [it, nil] } + fill(state, queue_name, now)
  end

  private

  # Start the oldest queued items while there's room, and its rate allows:
  # Started, and each item's start message, correlated with its Enqueue.
  # One its rate holds back waits for a Wake (#throttle).
  def fill(state, queue_name, now)
    queue = self.class
    appended = []
    capacity = state[:capacity] || default_capacity
    rate = state[:rate] ? Rate.parse(state[:rate]) : default_rate
    while state[:in_flight].size < capacity && (item = state[:queued].first)
      if rate && (wake_at = rate.wake_at(state[:starts], now))
        appended.concat(throttle(state, queue_name, wake_at, now))
        break
      end

      started = queue::Started.new(created_at: now, payload: { queue_name:, item_id: item[:id] })
      queue.fold([started], state)
      appended << [started, nil] << [start_message(item), enqueue_of(item, queue_name)]
    end
    appended
  end

  # Throttled, and a Wake for +wake_at+, scheduled in the store, unless it
  # waits for that one already: one Wake at a time.
  # @param wake_at [Integer] epoch seconds
  def throttle(state, queue_name, wake_at, now)
    return [] if state[:throttled_until] == wake_at

    queue = self.class
    at = Time.at(wake_at)
    throttled = queue::Throttled.new(created_at: now, payload: { queue_name:, wake_at: at })
    queue.fold([throttled], state)
    [[throttled, nil], [queue::Wake.new(created_at: now, payload: { queue_name:, wake_at: at }).at(at), nil]]
  end

  # The Enqueue that carried +item+, as far as correlating with it goes.
  def enqueue_of(item, queue_name)
    cause = item[:enqueue]
    self.class::Enqueue.new(id: cause[:id], correlation_id: cause[:correlation_id], metadata: cause[:metadata],
                            payload: { queue_name:, item_id: item[:id], start: item.slice(:type, :payload) })
  end

  # The message +start+ describes: one of the queue's commands.
  # @raise [ArgumentError] when it isn't, or it doesn't build
  def start_message(start)
    start = self.class.start_of(start)
    klass = self.class.commands.find { it.type == start[:type] }
    raise ArgumentError, "#{self.class}: #{start[:type].inspect} isn't one of the commands it starts" unless klass

    message = klass.new(payload: start[:payload])
    raise ArgumentError, "#{self.class}: #{start[:type]} #{message.errors[:payload].inspect}" unless message.valid?

    message
  end

  # Due once the history before the claim has +every+ messages since
  # +snapshot+ (.snapshot_config): its state over that part of the history,
  # from a fold of its own (deciding changed the claim's). Below the claim's
  # first message, as Sourced requires.
  def snapshot_signal(claim, history, snapshot)
    queue = self.class
    prior = history.messages.select { it.position < claim.messages.first.position }
    return if prior.size < queue.snapshot_config.every

    state = queue.fold(prior, snapshot ? snapshot.state : queue.empty)
    Sourced::Actions::Snapshot.new(state:, position: prior.last.position)
  end

  # +pairs+ with +signal+ added to the first pair's actions, so it's stored
  # when any of the claim is acked.
  def with_snapshot(pairs, signal)
    return pairs unless signal

    (actions, msg), *rest = pairs
    [[[signal, *Array(actions)], msg], *rest]
  end

  # The queue's own events, for pages showing it, once committed.
  after_sync do |events: [], **|
    Sidereal::Integrations::Sourced.publish_messages(events) if events.any?
  end
end
