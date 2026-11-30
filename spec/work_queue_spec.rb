# frozen_string_literal: true

# Queues of the spec's own, beside the scan queue.
module WorkQueueSpec
  # Declares no capacity.
  class OtherQueue < WorkQueue
    commands Documents::Document::StartScan
  end

  class UnionQueue < WorkQueue
    group_id 'work_queue_spec.unions'
    commands Documents::Document::StartScan | Documents::Document::Rescan
  end

  class EmptyQueue < WorkQueue; end

  # Its capacity a component's: any Integer one does.
  class InjectedQueue < WorkQueue
    dep 'sourced.workers.count' => 'capacity'
    commands Documents::Document::StartScan
  end

  Q = Documents::ScanQueue
  Other = OtherQueue
end

# The scan queue and the Document machine together, through a store and
# router of their own (a fresh database: the shared one holds other specs'
# messages). Documents scan 2 at once.
module WorkQueueSpec
  RSpec.describe WorkQueue do
    let(:db) { Sequel.sqlite.tap { Sequel::Migrator.run(it, File.expand_path('../db/migrations', __dir__)) } }
    let(:store) { Sourced::Store.new(db).tap { it.message_codec.compile! } }
    let(:reactors) { [Documents::Document, Q, Other] }
    let(:router) { Sourced::Router.new(store:, reactors:).tap(&:setup!) }
    let(:ids) { Array.new(3) { SecureRandom.hex(16) } }

    before do
      allow_any_instance_of(Q).to receive(:capacity).and_return(2)
      router
    end

    def drain
      loop { break unless reactors.map { router.handle_next_for(it) }.any? }
    end

    def upload(id)
      store.append(Documents::Document::UploadDocument.new(payload: { document_id: id, filename: "#{id}.pdf", content_type: 'application/pdf',
                                                          file_ref: "f/#{id}", filing_country: 'NL' }))
    end

    def send_command(klass, id, **payload) = store.append(klass.new(payload: { document_id: id, **payload }))
    def job(id) = Q.item_id(Documents::Document::StartScan, document_id: id)
    def start(id) = { type: Documents::Document::StartScan.type, payload: { document_id: id } }

    def enqueue(id, capacity: nil, queue: Q)
      enqueuing = queue.enqueue(Documents::Document::StartScan, document_id: id)
      store.append((capacity ? enqueuing.with_capacity(capacity) : enqueuing).to_message)
    end

    # The documents whose scan got a slot, in order.
    def started = store.read(Sourced::Selector[Documents::Document::StartScan]).messages.map { it.payload.document_id }
    def stats(queue = Q) = queue.status(store:).to_h
    def history(queue = Q) = store.read(queue.history_selector.bind(queue_name: queue.queue_name)).messages

    # A queue's state, from its whole history.
    def state(queue = Q) = queue.fold(history(queue))
    def queued_ids = state[:queued].map { it[:id] }

    # Each document's Enqueue, and its StartScan, by document id.
    def enqueue_of(id) = store.read(Sourced::Selector[Q::Enqueue]).messages.find { it.payload.item_id == job(id) }
    def start_scan_of(id) = store.read(Sourced::Selector[Documents::Document::StartScan]).messages.find { it.payload.document_id == id }

    def correlated_with?(message, source)
      message.causation_id == source.id && message.correlation_id == source.correlation_id &&
        message.correlation_type == source.correlation_type
    end

    def paths(id)
      document_history = store.read(Documents::Document.history_selector.bind(document_id: id)).messages
      Documents::Document.new(document_id: id).tap { it.evolve(document_history) }.machine.paths
    end

    it 'starts as many scans as it has room for, and queues the rest, oldest first' do
      ids.each { upload(it) }
      drain

      expect(started).to eq(ids[0..1])
      expect(ids.map { paths(it).first }).to eq(%w[scanning scanning queued])
      expect(queued_ids).to eq([job(ids[2])])
      expect(state[:in_flight]).to eq(ids[0..1].map { job(it) })
      expect(stats).to include(capacity: 2, queued: 1, in_flight: 2, enqueued_total: 3, started_total: 2, released_total: 0,
                               dropped_total: 0)
    end

    it "records what it decides as events, appending each item's start message with its Started" do
      upload(ids[0])
      drain

      decided = store.read(Sourced::Selector[Q::Started, Documents::Document::StartScan]).messages
      expect(decided.map(&:class)).to eq([Q::Started, Documents::Document::StartScan])
      expect(decided.map(&:position)).to eq([decided[0].position, decided[0].position + 1])
      expect(decided[1].payload.to_h).to eq(document_id: ids[0])
      expect(history.map(&:class)).to eq([Q::Enqueued, Q::Started])
    end

    it 'runs its sync and after_sync blocks with the queue, the command, its events and the start messages, as stored' do
      seen = { sync: [], after_sync: [] }
      hooks = { sync: proc { |**kw| seen[:sync] << kw }, after_sync: proc { |**kw| seen[:after_sync] << kw } }
      Q.sync_blocks << hooks[:sync]
      Q.after_sync_blocks << hooks[:after_sync]
      upload(ids[0])
      drain

      seen.each_value do |calls|
        expect(calls.size).to eq(1)
        call = calls.first
        expect(call[:messages].map(&:class)).to eq([Q::Enqueue])
        expect(call[:events].map(&:class)).to eq([Q::Enqueued, Q::Started])
        expect(call[:events].map(&:id)).to eq(history.map(&:id))
        expect(call[:started].map(&:class)).to eq([Documents::Document::StartScan])
        expect(call[:started].first.causation_id).to eq(enqueue_of(ids[0]).id)
        expect(call[:context]).to include(in_flight: [job(ids[0])])
      end
    ensure
      Q.sync_blocks.delete(hooks[:sync])
      Q.after_sync_blocks.delete(hooks[:after_sync])
    end

    describe 'correlation' do
      it 'correlates a start message with the Enqueue that carried it, on its caller’s causal chain' do
        upload(ids[0])
        drain
        enqueue = enqueue_of(ids[0])
        upload_command = store.read(Sourced::Selector[Documents::Document::UploadDocument]).messages.first

        expect(correlated_with?(start_scan_of(ids[0]), enqueue)).to be(true)
        expect(start_scan_of(ids[0]).correlation_id).to eq(upload_command.correlation_id)
        expect(start_scan_of(ids[0]).correlation_type).to eq(Documents::Document::UploadDocument.type)
      end

      it 'keeps to it when another command frees the slot, and the queue’s own events to the command that decided them' do
        ids.each { upload(it) }
        drain
        send_command(Documents::Document::TimeOutScan, ids[0])
        drain
        release = store.read(Sourced::Selector[Q::Release]).messages.first
        started = history.select { it.is_a?(Q::Started) }.last

        expect(correlated_with?(start_scan_of(ids[2]), enqueue_of(ids[2]))).to be(true)
        expect(start_scan_of(ids[2]).causation_id).not_to eq(release.id)
        expect(started.payload.item_id).to eq(job(ids[2]))
        expect(correlated_with?(started, release)).to be(true)
      end

      it 'shows the queue as the producer of what it appends, and its caller as the Enqueue’s' do
        ids.each { upload(it) }
        drain
        send_command(Documents::Document::TimeOutScan, ids[0])
        drain

        expect(enqueue_of(ids[0]).metadata[:producer]).to eq(Documents::Document.group_id)
        expect(store.read(Sourced::Selector[Q::Release]).messages.map { it.metadata[:producer] }).to all(eq(Documents::Document.group_id))
        expect(history.map { it.metadata[:producer] }.uniq).to eq([Q.group_id])
        expect(ids.map { start_scan_of(it).metadata[:producer] }).to all(eq(Q.group_id))
      end
    end

    it 'starts the next one when a scan ends' do
      ids.each { upload(it) }
      drain
      send_command(Documents::Document::TimeOutScan, ids[0])
      drain

      expect(started).to eq(ids)
      expect(paths(ids[0])).to include('scan_failed')
      expect(paths(ids[2]).first).to eq('scanning')
      expect(stats).to include(queued: 0, in_flight: 2, started_total: 3, released_total: 1)
    end

    it 'drops one discarded before its turn, starting nothing in its place' do
      ids.each { upload(it) }
      drain
      send_command(Documents::Document::DiscardDocument, ids[2])
      drain

      expect(started).to eq(ids[0..1])
      expect(history.last).to be_a(Q::Dropped)
      expect(stats).to include(queued: 0, in_flight: 2, dropped_total: 1, released_total: 0)
    end

    it 'queues a rescan again, once its scan has ended' do
      upload(ids[0])
      drain
      send_command(Documents::Document::TimeOutScan, ids[0])
      send_command(Documents::Document::Rescan, ids[0])
      drain

      expect(started).to eq([ids[0], ids[0]])
      expect(stats).to include(in_flight: 1, enqueued_total: 2, started_total: 2, released_total: 1)
    end

    it 'ignores an Enqueue for one already queued or in flight, and a Release for one it never had' do
      upload(ids[0])
      drain
      enqueue(ids[0], capacity: 5)
      store.append(Q::Release.new(payload: { item_id: 'unknown' }))
      drain

      expect(started).to eq([ids[0]])
      expect(history.size).to eq(2)
      expect(stats).to include(capacity: 2, in_flight: 1, enqueued_total: 1, released_total: 0, dropped_total: 0)
    end

    describe 'its commands, as its callers build them' do
      let(:id) { ids[0] }

      it 'builds an Enqueue of the start message, keeping the queue’s capacity, its id the message’s type and payload' do
        enqueue = Q.enqueue(Documents::Document::StartScan, document_id: id).to_message

        expect(enqueue).to be_a(Q::Enqueue)
        expect(enqueue.payload.to_h).to eq(queue_name: 'documents.scan_queue', capacity: nil,
                                           item_id: %(documents.start_scan:{"document_id":"#{id}"}), start: start(id))
      end

      it 'takes another capacity, at runtime' do
        enqueue = Q.enqueue(Documents::Document::StartScan, document_id: id).with_capacity(5).to_message

        expect(enqueue.payload.capacity).to eq(5)
      end

      it 'ids an item by its whole payload as built, unambiguously, whatever the order of its keys' do
        start = Sourced::Command.define('work_queue_spec.start') do
          attribute :name, String
          attribute :tag, String
          attribute :on, Date
          attribute :extra, Types::Hash.default({}.freeze)
        end
        id = ->(**payload) { WorkQueue.item_id(start, payload) }

        on = Date.new(2026, 8, 9)

        expect(id.(name: 'x', tag: 'y', on:)).to eq(id.(on:, tag: 'y', name: 'x'))
        expect(id.(name: 'x', tag: 'y', on:)).to eq(id.(name: 'x', tag: 'y', on:, extra: {}))
        expect(id.(name: 'x,tag=y', tag: 'z', on:)).not_to eq(id.(name: 'x', tag: 'y,tag=z', on:))
        expect(id.(name: 'x', tag: 'y', on:, extra: { b: 1, a: [{ d: 2, c: 3 }] }))
          .to eq(id.(name: 'x', tag: 'y', on:, extra: { a: [{ c: 3, d: 2 }], b: 1 }))
        expect(id.(name: 'x', tag: 'y', on:)).to eq('work_queue_spec.start:{"extra":{},"name":"x","on":"2026-08-09","tag":"y"}')
      end

      it 'refuses a start message that won’t build, where the caller builds its command' do
        expect { Q.enqueue(Documents::Document::StartScan, document_id: 'not an id').to_message }.to raise_error(ArgumentError, /document_id/)
        expect { Q.release(Documents::Document::StartScan, document_id: 'not an id') }.to raise_error(ArgumentError, /document_id/)
      end

      it 'refuses a command it doesn’t declare' do
        expect { Q.enqueue(Documents::Document::Rescan, document_id: id) }.to raise_error(ArgumentError, /doesn't start/)
        expect { Q.release(Documents::Document::Rescan, document_id: id) }.to raise_error(ArgumentError, /doesn't start/)
      end

      it 'builds a Release of the same item' do
        release = Q.release(Documents::Document::StartScan, document_id: id)

        expect(release).to be_a(Q::Release)
        expect(release.payload.to_h).to eq(queue_name: 'documents.scan_queue', item_id: job(id))
      end
    end

    describe 'its capacity: its #capacity, until an Enqueue gives another' do
      it 'is its #capacity until an Enqueue gives another, whatever that was before' do
        ids.each { upload(it) }
        drain
        expect(stats).to include(capacity: 2, queued: 1, in_flight: 2)

        allow_any_instance_of(Q).to receive(:capacity).and_return(3)
        upload(SecureRandom.hex(16))
        drain

        expect(stats).to include(capacity: 3, queued: 1, in_flight: 3)
      end

      it 'keeps one given at runtime until another is given, through Enqueues without one' do
        ids.each { upload(it) }
        drain
        extra = SecureRandom.hex(16)
        enqueue(extra, capacity: 4)
        drain
        more = Array.new(2) { SecureRandom.hex(16) }
        more.each { upload(it) }
        drain

        expect(Q.enqueue(Documents::Document::StartScan, document_id: more[0]).to_message.payload.capacity).to be_nil
        expect(stats).to include(capacity: 4, queued: 2, in_flight: 4)

        enqueue(SecureRandom.hex(16), capacity: 1)
        drain
        expect(stats).to include(capacity: 1, queued: 3, in_flight: 4)
      end

      it 'is DEFAULT_CAPACITY for a queue that declares none' do
        enqueue(ids[0], queue: Other)
        enqueue(ids[1], queue: Other)
        drain

        expect(Other.new).not_to respond_to(:capacity)
        expect(Other.status(store:)).to have_attributes(capacity: WorkQueue::DEFAULT_CAPACITY, in_flight: 1, queued: 1)
      end

      it 'can be a component, injected as #capacity' do
        expect(InjectedQueue.new.default_capacity).to eq(Sidereal.config['sourced.workers.count'])
        expect(InjectedQueue.new(capacity: 4).default_capacity).to eq(4)
        expect(InjectedQueue.status(store:).capacity).to eq(Sidereal.config['sourced.workers.count'])
      end

      it 'starts waiting items at once when raised' do
        ids.each { upload(it) }
        drain
        extra = SecureRandom.hex(16)
        enqueue(extra, capacity: 4)
        drain

        expect(started).to eq([*ids[0..1], ids[2], extra])
        expect(stats).to include(capacity: 4, queued: 0, in_flight: 4)
      end

      it 'stops nothing running when lowered, only what starts next' do
        ids.each { upload(it) }
        drain
        extra = SecureRandom.hex(16)
        store.append(Q::Enqueue.new(payload: { capacity: 1, item_id: job(extra), start: start(extra) }))
        drain
        expect(stats).to include(capacity: 1, queued: 2, in_flight: 2)

        send_command(Documents::Document::TimeOutScan, ids[0])
        drain

        expect(started).to eq(ids[0..1])
        expect(stats).to include(capacity: 1, queued: 2, in_flight: 1)
      end
    end

    it 'keeps queues apart: each has its own capacity, items and counts' do
      ids.each { upload(it) }
      drain
      other = SecureRandom.hex(16)
      enqueue(other, capacity: 1, queue: Other)
      drain

      expect(started).to eq([*ids[0..1], other])
      expect(stats(Other)).to include(capacity: 1, in_flight: 1, queued: 0, enqueued_total: 1)
      expect(stats).to include(capacity: 2, in_flight: 2, queued: 1, enqueued_total: 3)
    end

    describe 'its other queues, by name' do
      let(:tenant) { Q.named('scans-tenant-1') }
      let(:others) { Array.new(3) { SecureRandom.hex(16) } }

      def stats_of(queue) = queue.status(store:).to_h

      it 'builds their commands under their name' do
        enqueue = tenant.enqueue(Documents::Document::StartScan, document_id: others[0]).with_capacity(4).to_message
        release = tenant.release(Documents::Document::StartScan, document_id: others[0])

        expect(enqueue).to be_a(Q::Enqueue)
        expect(enqueue.payload.to_h).to include(queue_name: 'scans-tenant-1', capacity: 4, item_id: job(others[0]))
        expect(release.payload.to_h).to eq(queue_name: 'scans-tenant-1', item_id: job(others[0]))
        expect(Q.named(Q.queue_name).enqueue(Documents::Document::StartScan, document_id: others[0]).to_message.payload.to_h)
          .to eq(Q.enqueue(Documents::Document::StartScan, document_id: others[0]).to_message.payload.to_h)
      end

      it 'keeps each apart from the class’s own: its items, counts and capacity, starting with the class’s' do
        ids.each { upload(it) }
        drain
        others.each { enqueue(it, queue: tenant) }
        drain

        expect(stats_of(tenant)).to include(queue_name: 'scans-tenant-1', capacity: 2, in_flight: 2, queued: 1, enqueued_total: 3)
        expect(stats).to include(queue_name: Q.queue_name, capacity: 2, in_flight: 2, queued: 1, enqueued_total: 3)

        enqueue(SecureRandom.hex(16), capacity: 4, queue: tenant)
        drain

        expect(stats_of(tenant)).to include(capacity: 4, in_flight: 4, queued: 0)
        expect(stats).to include(capacity: 2, in_flight: 2, queued: 1)
      end

      it 'releases to the queue it names, and nothing in another' do
        others.each { enqueue(it, queue: tenant) }
        drain
        store.append(Q.release(Documents::Document::StartScan, document_id: others[0]))
        drain
        expect(stats_of(tenant)).to include(in_flight: 2, released_total: 0)

        store.append(tenant.release(Documents::Document::StartScan, document_id: others[0]))
        drain
        expect(stats_of(tenant)).to include(in_flight: 2, queued: 0, released_total: 1, started_total: 3)
      end

      it 'runs them in the class’s group, its events carrying their name' do
        enqueue(others[0], queue: tenant)
        drain

        events = store.read(Q.history_selector.bind(queue_name: 'scans-tenant-1')).messages
        expect(events.map(&:class)).to eq([Q::Enqueued, Q::Started])
        expect(events.map { it.metadata[:producer] }.uniq).to eq([Q.group_id])
        expect(db[:sourced_offsets].where(partition_key: 'queue_name:scans-tenant-1').count).to eq(1)
      end

      it 'needs a name' do
        expect { Q.named('') }.to raise_error(ArgumentError, /non-empty String/)
        expect { Q.named(nil) }.to raise_error(ArgumentError, /non-empty String/)
      end
    end

    describe 'an Enqueue it can’t start' do
      def decide(start)
        Q.new.decide(Q.empty, Q::Enqueue.new(payload: { capacity: 1, item_id: 'job', start: }))
      end

      it 'raises for a message type it doesn’t declare' do
        expect { decide(type: Documents::Document::Rescan.type, payload: { document_id: ids[0] }) }
          .to raise_error(ArgumentError, /"documents.rescan" isn't one of the commands it starts/)
      end

      it 'raises for a payload its message won’t take' do
        expect { decide(type: Documents::Document::StartScan.type, payload: { document_id: 'not an id' }) }
          .to raise_error(ArgumentError, /document_id/)
      end

      it "stops the queue's group, recording nothing" do
        upload(ids[0])
        drain
        store.append(Q::Enqueue.new(payload: { capacity: 2, item_id: 'job', start: { type: 'expenses.nothing', payload: {} } }))
        router.handle_next_for(Q)

        expect(history.size).to eq(2)
        expect(db[:sourced_consumer_groups].where(group_id: Q.group_id).get(:status)).to eq('failed')
      end
    end

    describe 'snapshots' do
      let(:router) do
        allow(Q).to receive(:snapshot_config)
          .and_return(Sourced::Snapshots::Config.parse(every: 2, version: 1, type: Sourced::Types::JSONData))
        Sourced::Router.new(store:, reactors:).tap(&:setup!)
      end
      let(:ids) { Array.new(4) { SecureRandom.hex(16) } }

      def snapshot = db[:sourced_snapshots].first
      def snapshot_state = JSON.parse(snapshot[:state], symbolize_names: true)

      it 'stores a queue’s state every so often, waiting items, their start messages and the capacity it was given too, and starts them from it' do
        ids[0..2].each { upload(it) }
        drain
        enqueue(ids[3], capacity: 2) # its document's own Enqueue, next, changes nothing
        upload(ids[3])
        drain
        send_command(Documents::Document::TimeOutScan, ids[0])
        drain
        expect(snapshot_state[:capacity]).to eq(2)
        expect(snapshot_state[:queued].map { it.slice(:id, :type, :payload) }).to eq(ids[2..3].map { { id: job(it), **start(it) } })
        expect(snapshot_state[:queued].map { it[:enqueue][:id] }).to eq(ids[2..3].map { enqueue_of(it).id })

        reads = []
        allow(store).to receive(:read).and_wrap_original do |original, selector, **kw|
          reads << kw[:after_position] if selector.types.include?(Q::Enqueued)
          original.call(selector, **kw)
        end
        position = snapshot[:position]
        send_command(Documents::Document::TimeOutScan, ids[1])
        drain

        expect(reads.first).to eq(position)
        expect(started).to eq(ids)
        expect(ids[2..3].map { correlated_with?(start_scan_of(it), enqueue_of(it)) }).to eq([true, true])
        expect(state).to include(queued: [], in_flight: ids[2..3].map { job(it) })
      end
    end

    describe 'its status' do
      it 'is an empty queue before its first message, with its capacity, or the one it’s told' do
        expect(Q.status(store:)).to have_attributes(queue_name: 'documents.scan_queue', capacity: 2, queued: 0,
                                                    in_flight: 0, free: 2, idle?: true)
        expect(Q.status(capacity: 3, store:).capacity).to eq(3)
      end

      it 'reads the queue as a claim does: its snapshot, and the history after it' do
        allow(Q).to receive(:snapshot_config)
          .and_return(Sourced::Snapshots::Config.parse(every: 3, version: 1, type: Sourced::Types::JSONData))
        ids.each { upload(it) }
        drain
        position = db[:sourced_snapshots].get(:position)
        reads = []
        allow(store).to receive(:read).and_wrap_original do |original, selector, **kw|
          reads << kw[:after_position]
          original.call(selector, **kw)
        end

        expect(Q.status(store:)).to have_attributes(capacity: 2, queued: 1, in_flight: 2,
                                                                 enqueued_total: 3, started_total: 2,
                                                                 free: 0, idle?: false)
        expect(reads).to eq([position])
      end

      it "reads the whole history where the store hasn't registered its snapshots" do
        ids.each { upload(it) }
        drain

        expect(Q.status(store: Sourced::Store.new(db))).to have_attributes(queued: 1, in_flight: 2)
      end

      it "publishes its events once they're committed, on the queue's system channel" do
        published = []
        allow(Sidereal::Integrations::Sourced).to receive(:publish_messages) { |msgs| published.concat(msgs) }
        upload(ids[0])
        drain

        events = published.select { Q.sidereal_events.include?(it.class) }
        expect(events.map(&:class)).to eq([Q::Enqueued, Q::Started])
        expect(events.map { Sidereal.channels.for(it) }.uniq).to eq(['system.documents.scan_queue'])
      end
    end

    describe 'as a reactor' do
      it 'registers each queue on boot, not WorkQueue itself, claiming its own commands in one partition' do
        expect(Sourced.registry.reactors).to include(Q)
        expect(Sourced.registry.reactors).not_to include(WorkQueue)
        expect(Q.claim_selector).to eq(Sourced::Selector[Q::Enqueue, Q::Release].by(:queue_name))
        expect(Q.group_id).to eq('documents.scan_queue')
        expect(Q.partition_keys).to eq(%i[queue_name])
      end

      it 'has messages of its own, typed after its class name' do
        expect([Q::Enqueue, Q::Release, *Q.events].map(&:type)).to eq(
          %w[documents.scan_queue.enqueue documents.scan_queue.release documents.scan_queue.enqueued
             documents.scan_queue.started documents.scan_queue.released documents.scan_queue.dropped]
        )
        expect(Other::Enqueue).not_to eq(Q::Enqueue)
      end

      it 'shows in the topology between whoever enqueues and the commands it starts' do
        nodes = Sourced::Topology.build([Q, Documents::Document]).to_h { [it.id, it] }

        expect(nodes['documents.scan_queue.enqueue'].produces).to eq(%w[documents.scan_queue.enqueued documents.scan_queue.started])
        expect(nodes['documents.scan_queue.started-documents.scan_queue-aut'])
          .to have_attributes(consumes: ['documents.scan_queue.started'], produces: ['documents.start_scan'])
        expect(nodes['documents.start_scan'].type).to eq('command')
      end

      it 'takes a group id, and a union of commands' do
        expect(UnionQueue.group_id).to eq('work_queue_spec.unions')
        expect(UnionQueue.commands).to eq([Documents::Document::StartScan, Documents::Document::Rescan])
        expect(UnionQueue.reaction_outputs.values.first.messages).to eq(UnionQueue.commands)
      end

      it 'refuses to register one that declares no commands' do
        expect { Sourced::Registry.new.register(EmptyQueue) }.to raise_error(Sourced::DefinitionError, /declares no commands/)
      end

      it 'needs a named subclass, to type its messages' do
        expect { Class.new(WorkQueue) }.to raise_error(ArgumentError, /named subclass/)
      end
    end
  end
end
