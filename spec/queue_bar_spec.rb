# frozen_string_literal: true

RSpec.describe UI::Components::QueueBar do
  let(:now) { Time.new(2026, 11, 30, 14, 2, 50) }

  # A status with +in_flight+ and +queued+ items, ids d1, d2... in that order.
  def status(in_flight: 0, queued: 0, **attrs)
    ids = (1..(in_flight + queued)).map { "d#{it}" }
    WorkQueue::Status.new(queue_name: 'documents.scan_queue', capacity: 3, rate: nil, throttled_until: nil,
                          queued:, in_flight:, in_flight_ids: ids.first(in_flight), queued_ids: ids.drop(in_flight),
                          enqueued_total: 0, started_total: 0, released_total: 0, dropped_total: 0, **attrs)
  end

  def html(changed: false, **counts) = described_class.new(status(**counts), title: 'Scanning', noun: 'document', changed:, now:).call
  def section(body) = body[/<section[^>]*>/]
  def slots(body, kind) = body.scan("queue-bar__slot--#{kind}").size
  def items(body, kind) = body.scan("queue-bar__item--#{kind}").size

  # Each cell's item and position in the track, in order.
  def cells(body) = body.scan(/id="queue-documents-scan_queue-item-(\w+)" class="[^"]*--(\w+)" style="--i: (\d+)"/)

  it 'is there but hidden while the queue is idle' do
    body = html

    expect(body).to include('id="queue-documents-scan_queue"', 'hidden')
    expect(slots(body, 'free')).to eq(3)
  end

  it 'places its slots, the gate, then the line of those waiting, a cell per document, in one track' do
    body = html(in_flight: 2, queued: 4)

    expect(body).not_to match(/<section[^>]*hidden/)
    expect(body).to include('class="queue-bar__track" style="--n: 14"')
    expect(slots(body, 'free')).to eq(3)
    expect(body).to include('<span class="queue-bar__gate" style="--i: 3">')
    expect(cells(body)).to eq([%w[d1 running 0], %w[d2 running 1],
                               %w[d3 waiting 4], %w[d4 waiting 5], %w[d5 waiting 6], %w[d6 waiting 7]])
    expect(body).to include('<strong class="queue-bar__title">Scanning</strong> 2 of 3 slots in use · 4 documents waiting')
  end

  it "keeps a cell's element as it moves up the line and into a slot: its id is its item's, its position --i" do
    before = cells(html(in_flight: 2, queued: 2))
    after = cells(html(in_flight: 3, queued: 1))

    expect(before.map(&:first)).to eq(after.map(&:first))
    expect(after[2]).to eq(%w[d3 running 2])
    expect(after[3]).to eq(%w[d4 waiting 4])
  end

  it 'gives the line the room it needs past MIN_POSITIONS' do
    expect(html(in_flight: 3, queued: 20)).to include('style="--n: 24"')
  end

  it 'shows the waiting past MAX_SEGMENTS as a count' do
    body = html(capacity: 8, in_flight: 8, queued: 100)

    expect(items(body, 'running')).to eq(8)
    expect(items(body, 'waiting')).to eq(described_class::MAX_SEGMENTS - 8)
    expect(body).to include('>+60<', '100 documents waiting')
  end

  it 'has a slot for each in flight past a capacity lowered under them' do
    body = html(capacity: 1, in_flight: 2, queued: 1)

    expect(slots(body, 'free')).to eq(2)
    expect(body).to include('queue-bar__gate" style="--i: 2"')
    expect(cells(body).last).to eq(%w[d3 waiting 3])
  end

  describe 'when its rate holds documents back' do
    let(:until_time) { Time.new(2026, 11, 30, 14, 3, 5) }
    let(:rate) { WorkQueue::Rate.new(count: 10, period: 60) }

    it 'closes the gate, its clock 15s from the next start of a 60s period, and holds the free slots and the front of the line' do
      body = html(in_flight: 1, queued: 4, rate:, throttled_until: until_time)

      expect(section(body)).to include('queue-bar--throttled')
      expect(body).to include('1 of 3 slots in use · 4 documents waiting · rate limit 10 per minute, next start at 14:03:05')
      expect(body).to include('queue-bar__gate queue-bar__gate--closed')
      expect(body).to include('class="queue-bar__clock" style="--period: 60s; --elapsed: -45.0s"')
      expect(slots(body, 'held')).to eq(2)
      expect(cells(body).map { it[1] }).to eq(%w[running held held waiting waiting])
    end

    it 'gives each render its own clock, so a patch restarts it from now' do
      ids = [now, now + 1].map { |at| described_class.new(status(queued: 1, rate:, throttled_until: until_time), title: 'S', noun: 'd', now: at).call[/id="([^"]+-clock-\d+)"/, 1] }

      expect(ids.uniq.size).to eq(2)
    end

    it 'holds no more of the line than there are free slots' do
      body = html(in_flight: 2, queued: 3, rate:, throttled_until: until_time)

      expect(slots(body, 'held')).to eq(1)
      expect(items(body, 'held')).to eq(1)
    end

    it 'names a period with no word in seconds' do
      body = html(queued: 1, rate: WorkQueue::Rate.new(count: 5, period: 30), throttled_until: until_time)

      expect(body).to include('rate limit 5 per 30s')
    end

    it 'names a whole period given as a Float' do
      expect(html(queued: 1, rate: WorkQueue::Rate.new(count: 5, period: 60.0), throttled_until: until_time)).to include('rate limit 5 per minute')
    end

    it 'shows nothing of it with nothing waiting, or a rate not holding anything back' do
      expect(html(in_flight: 1, rate:, throttled_until: until_time)).not_to include('rate limit', 'queue-bar--throttled', 'clock')
      expect(html(in_flight: 1, queued: 2, rate:)).not_to include('rate limit', '--held', '--closed')
    end
  end

  describe 'when the queue has just finished' do
    it 'shows all done, its slots done, to slide out (the --done class)' do
      body = html(changed: true)

      expect(section(body)).to include('queue-bar queue-bar--done')
      expect(section(body)).not_to include('hidden')
      expect(body).to include('✓ All done')
      expect(slots(body, 'done')).to eq(3)
      expect(slots(body, 'free')).to eq(0)
    end

    it 'is just hidden when idle otherwise, as on a page load' do
      expect(section(html)).to include('hidden')
      expect(section(html)).not_to include('--done')
    end

    it 'is busy as ever when the change leaves work to do' do
      body = html(changed: true, in_flight: 1, queued: 2)

      expect(section(body)).not_to include('--done', 'hidden')
      expect(body).to include('1 of 3 slots in use · 2 documents waiting')
    end
  end
end

RSpec.describe UI::Page do
  let(:patched) { [] }
  let(:sse) { double('sse', signals: {}).tap { |s| allow(s).to receive(:patch_elements) { |el| patched << el } } }

  def react(page_class, evt) = Sidereal::Page::PageContext.new(sse, nil, page_class, params: {}).react(evt)
  def started(queue) = queue::Started.new(payload: { item_id: 'x' })

  it "is every page's, each following the scan queue's events" do
    [UI::WelcomePage, UI::ExpensesPage, UI::NewExpensePage, UI::ExpensePage, UI::ExpenseDiagramPage, UI::DocumentPage,
     UI::DocumentDiagramPage].each do |page_class|
      expect(page_class.ancestors).to include(described_class)
      expect(page_class.reactions.keys).to include(*Documents::ScanQueue.events)
    end
  end

  it "re-renders the scan queue's bar, as changed, on one of its events" do
    react(UI::ExpensesPage, started(Documents::ScanQueue))

    expect(patched.map(&:class)).to eq([UI::Components::QueueBar])
    expect(patched.first.call).to include('queue-bar--done') # an idle queue, just changed
  end

  it "leaves the bar be for another of ScanQueue's queues" do
    react(UI::ExpensesPage, Documents::ScanQueue::Started.new(payload: { queue_name: 'scans-tenant-1', item_id: 'x' }))

    expect(patched).to be_empty
  end

  it 'patches the bar as it is when the stream connects, then streams the page as Sidereal does' do
    allow(Sidereal::Page).to receive(:stream)

    UI::ExpensesPage.stream(:channel, sse, {}, :ctx, live: true)

    expect(patched.map(&:class)).to eq([UI::Components::QueueBar])
    expect(Sidereal::Page).to have_received(:stream).with(:channel, sse, {}, :ctx, live: true)
  end
end
