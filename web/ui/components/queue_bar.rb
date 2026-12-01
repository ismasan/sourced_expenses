# frozen_string_literal: true

module UI
  module Components
    # A work queue (a WorkQueue) as a bar along the bottom of every page,
    # hidden while the queue is idle: its slots, then a gate (its rate), then
    # the line of items waiting their turn. Each item in flight or waiting is
    # a cell, in the order the queue has them: those in flight in the slots,
    # oldest first, then those queued, past the gate. The layout renders it,
    # and UI::Page keeps it live over the page's stream (the queue's events
    # are on system.<queue name>).
    #
    # A cell keeps its element across the stream's patches (its id is its
    # item's), and is placed by its position (--i) in the track's --n, so a
    # patch moves it rather than redrawing it: an item that starts slides up
    # the line and through the gate into a slot, and the line moves up
    # behind it. A new item fades in at the back of the line. One that's
    # released just leaves, and those in flight after it close up.
    #
    # Rendered because the queue changed (+changed+, the stream's patches on
    # its events), an idle queue has just finished: the bar shows it's all
    # done, then slides down and fades out after a few seconds (CSS, on the
    # --done class). An idle queue otherwise (a page load, a reconnect) is
    # just hidden. Patches morph the bar, so new work mid-fade brings it back.
    #
    # While the queue's rate holds items back (its status is throttled?),
    # the gate closes, with a clock winding down to the next start, and the
    # summary says when that is. The free slots, and the items at the front
    # of the line that would take them, show held (dashed).
    #
    #   render QueueBar.scans
    class QueueBar < Sidereal::Components::BaseComponent
      stylesheet 'ui/components/queue_bar.css', path: 'queue_bar.css'

      # More cells than this, and the waiting ones past it show as "+N".
      MAX_SEGMENTS = 48

      # The fewest positions the track is divided into, so a short line
      # doesn't make its cells wide.
      MIN_POSITIONS = 14

      # A rate's period, in words.
      PERIODS = { 1 => 'second', 60 => 'minute', 3600 => 'hour', 86_400 => 'day' }.freeze

      # The expenses' scan queue.
      # @param changed [Boolean] rendered because the queue just changed
      def self.scans(changed: false)
        new(Documents::ScanQueue.status, title: 'Scanning', noun: 'document', changed:)
      end

      # @param status [WorkQueue::Status]
      # @param title [String] what the queue does
      # @param noun [String] one item of its work, for the counts
      # @param changed [Boolean] rendered because the queue just changed: idle,
      #   it has just finished
      # @param now [Time] for the gate's clock
      def initialize(status, title:, noun:, changed: false, now: Time.now)
        @status = status
        @title = title
        @noun = noun
        @done = changed && status.idle?
        @now = now
      end

      def id = "queue-#{@status.queue_name.tr('.', '-')}"

      def view_template
        section(id:, class: ['queue-bar', ('queue-bar--done' if @done), ('queue-bar--throttled' if throttled?)],
                hidden: @status.idle? && !@done,
                aria: { label: "#{@title} queue" }) do
          div(class: 'queue-bar__inner') do
            p(class: 'queue-bar__summary', role: 'status') do
              strong(class: 'queue-bar__title') { @title }
              @done ? span(class: 'queue-bar__done') { ' ✓ All done' } : plain(" #{summary}")
            end
            render_track
          end
        end
      end

      private

      # The slots' frames, the gate and the cells, all positioned in one
      # track and in an order a start doesn't change (in flight, then
      # queued), so a patch never moves an element, only its --i.
      def render_track
        slots = [[@status.capacity, @status.in_flight].max, MAX_SEGMENTS].min
        in_flight = @status.in_flight_ids.first(slots)
        waiting = @status.queued_ids.first([MAX_SEGMENTS - slots, 0].max)
        hidden = @status.queued - waiting.size
        gate = slots
        line = gate + 1
        positions = [line + waiting.size + (hidden.positive? ? 2 : 0), MIN_POSITIONS].max
        held = throttled? ? [@status.free, waiting.size].min : 0

        div(class: 'queue-bar__track', style: "--n: #{positions}", aria: { hidden: true }) do
          free_held = held
          slots.times do |i|
            kind = if @done then 'done'
                   elsif i < in_flight.size || free_held.zero? then 'free'
                   else
                     free_held -= 1
                     'held'
                   end
            span(class: ['queue-bar__slot', "queue-bar__slot--#{kind}"], style: "--i: #{i}")
          end
          render_gate(gate)
          in_flight.each_with_index do |item, i|
            cell(item, 'running', i, "#{@title}: a #{@noun} in a slot")
          end
          waiting.each_with_index do |item, i|
            if i < held
              cell(item, 'held', line + i, "A #{@noun} the queue's rate holds back until #{next_start}")
            else
              cell(item, 'waiting', line + i, "A #{@noun} waiting for a slot")
            end
          end
          if hidden.positive?
            span(class: 'queue-bar__more', style: "--i: #{positions - 2}") { "+#{hidden}" }
          end
        end
      end

      # The gate between the slots and the line: closed while the rate holds
      # items back, its clock winding down to the next start. The clock's id
      # is this render's, so a patch replaces it, restarting its animation
      # from now rather than shifting the one running.
      def render_gate(position)
        span(class: ['queue-bar__gate', ('queue-bar__gate--closed' if throttled?)], style: "--i: #{position}") do
          if throttled?
            period = @status.rate.period
            left = (@status.throttled_until - @now).clamp(0, period)
            span(id: "#{id}-clock-#{(@now.to_f * 1000).to_i}", class: 'queue-bar__clock',
                 style: "--period: #{period}s; --elapsed: #{(left - period).round(3)}s")
          end
        end
      end

      def cell(item, kind, position, title)
        span(id: "#{id}-item-#{item.to_s.gsub(/[^\w-]/, '-')}", class: ['queue-bar__item', "queue-bar__item--#{kind}"],
             style: "--i: #{position}", title:)
      end

      def summary
        running = "#{@status.in_flight} of #{@status.capacity} slots in use"
        running = "#{running} · #{count(@status.queued)} waiting" unless @status.queued.zero?
        throttled? ? "#{running} · rate limit #{per(@status.rate)}, next start at #{next_start}" : running
      end

      # Held back by its rate, with items waiting (not just finished).
      def throttled? = !@done && @status.throttled? && @status.queued.positive?

      def next_start = @status.throttled_until.strftime('%H:%M:%S')

      # ex. "10 per minute", "5 per 30s"
      def per(rate)
        period = PERIODS[rate.period]
        "#{rate.count} per #{period || "#{rate.period}s"}"
      end

      def count(n) = n == 1 ? "1 #{@noun}" : "#{n} #{@noun}s"
    end
  end
end
