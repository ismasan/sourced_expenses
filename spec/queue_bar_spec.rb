# frozen_string_literal: true

RSpec.describe UI::Components::QueueBar do
  def status(**counts)
    WorkQueue::Status.new(queue_name: 'documents.scan_queue', capacity: 3, rate: nil, throttled_until: nil, queued: 0, in_flight: 0,
                          enqueued_total: 0, started_total: 0, released_total: 0, dropped_total: 0, **counts)
  end

  def html(changed: false, **counts) = described_class.new(status(**counts), title: 'Scanning', noun: 'document', changed:).call
  def section(body) = body[/<section[^>]*>/]
  def segments(body, kind) = body.scan("queue-bar__segment--#{kind}").size

  it 'is there but hidden while the queue is idle' do
    body = html

    expect(body).to include('id="queue-documents-scan_queue"', 'hidden')
    expect(segments(body, 'free')).to eq(3)
  end

  it 'shows a segment per document: the slots, striped while in use, then those waiting past a rule' do
    body = html(in_flight: 2, queued: 4)

    expect(body).not_to match(/<section[^>]*hidden/)
    expect(segments(body, 'running')).to eq(2)
    expect(segments(body, 'free')).to eq(1)
    expect(segments(body, 'waiting')).to eq(4)
    expect(body.index('queue-bar__slots')).to be < body.index('queue-bar__waiting')
    expect(body).to include('<strong class="queue-bar__title">Scanning</strong> 2 of 3 slots in use · 4 documents waiting')
  end

  it 'leaves the waiting out with none waiting' do
    body = html(in_flight: 1)

    expect(body).to include('1 of 3 slots in use<')
    expect(body).not_to include('queue-bar__waiting')
  end

  it 'shows the waiting past MAX_SEGMENTS as a count' do
    body = html(capacity: 8, in_flight: 8, queued: 100)

    expect(segments(body, 'running')).to eq(8)
    expect(segments(body, 'waiting')).to eq(described_class::MAX_SEGMENTS - 8)
    expect(body).to include('>+60<', '100 documents waiting')
  end

  describe 'when its rate holds documents back' do
    let(:until_time) { Time.new(2026, 11, 30, 14, 3, 5) }
    let(:rate) { WorkQueue::Rate.new(count: 10, period: 60) }

    it 'says until when, its free slots held' do
      body = html(in_flight: 1, queued: 4, rate:, throttled_until: until_time)

      expect(section(body)).to include('queue-bar--throttled')
      expect(body).to include('1 of 3 slots in use · 4 documents waiting · rate limit 10 per minute, next start at 14:03:05')
      expect(segments(body, 'held')).to eq(2)
      expect(segments(body, 'free')).to eq(0)
    end

    it 'names a period with no word in seconds' do
      body = html(queued: 1, rate: WorkQueue::Rate.new(count: 5, period: 30), throttled_until: until_time)

      expect(body).to include('rate limit 5 per 30s')
    end

    it 'names a whole period given as a Float' do
      expect(html(queued: 1, rate: WorkQueue::Rate.new(count: 5, period: 60.0), throttled_until: until_time)).to include('rate limit 5 per minute')
    end

    it 'shows nothing of it with nothing waiting, or a rate not holding anything back' do
      expect(html(in_flight: 1, rate:, throttled_until: until_time)).not_to include('rate limit', 'queue-bar--throttled')
      expect(html(in_flight: 1, queued: 2, rate:)).not_to include('rate limit', '--held')
    end
  end

  describe 'when the queue has just finished' do
    it 'shows all done, its slots done, to slide out (the --done class)' do
      body = html(changed: true)

      expect(section(body)).to include('queue-bar queue-bar--done')
      expect(section(body)).not_to include('hidden')
      expect(body).to include('✓ All done')
      expect(segments(body, 'done')).to eq(3)
      expect(segments(body, 'free') + segments(body, 'running')).to eq(0)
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
