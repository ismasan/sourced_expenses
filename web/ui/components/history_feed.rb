# frozen_string_literal: true

module UI
  module Components
    # Adapted from the sourced_machine demo's.
    #
    # A stream's messages in log order. Clicking one opens its trail
    # (MessageTrail): the whole workflow it's part of, across streams, with a
    # link to the page as it was once that message was in its history (where
    # its own link goes, in a new tab). The arrows step back and forth from
    # the step on screen. Commands, transitions (which move a machine) and
    # data events (which only change its domain state) are marked apart.
    class HistoryFeed < Sidereal::Components::BaseComponent
      stylesheet 'ui/components/history_feed.css', path: 'history_feed.css'

      # @param messages [Array<Sourced::Message>]
      # @param current_step [Integer] the step on screen; the last one while live
      # @param live [Boolean]
      # @param live_href [String] the live page
      # @param step_href [#call(Integer)] the page at a step
      # @param prefix [String, nil] a message type prefix to leave out
      # @param hide [Array<Symbol>] payload keys every message carries, left out
      # @param label [#call(Sourced::Message), nil] a short name for what a message is about, shown before its type
      def initialize(messages:, current_step:, live:, live_href:, step_href:, prefix: nil, hide: [], label: nil)
        @messages = messages
        @current_step = current_step
        @live = live
        @live_href = live_href
        @step_href = step_href
        @prefix = prefix
        @hide = hide
        @label = label
      end

      def view_template
        aside(id: 'history', class: 'history', aria: { label: 'History' }) do
          header(class: 'history__header') do
            h2(class: 'history__title') { 'History' }
            render_pager
          end
          p(class: 'history__status') do
            if @live
              span(class: 'history__live') { 'Live' }
              plain " · #{@messages.size} messages"
            else
              plain "Step #{@current_step} of #{@messages.size} · "
              a(href: @live_href) { 'back to live' }
            end
          end

          MessageTrail.placeholder(self)

          if @messages.empty?
            p(class: 'history__empty') { 'No messages yet.' }
          else
            ol(class: 'history__items', reversed: true) do
              @messages.each_with_index.reverse_each do |message, index|
                render_row(message, index + 1)
              end
            end
          end
        end
      end

      private

      def render_pager
        nav(class: 'history__pager', aria: { label: 'Step through history' }) do
          pager_link('←', @current_step - 1, 'Previous step')
          pager_link('→', @current_step + 1, 'Next step')
        end
      end

      def pager_link(label, step, title)
        if step.between?(1, @messages.size) && !(@live && step > @current_step)
          a(class: 'history__arrow', href: @step_href.call(step), title:, aria: { label: title }, data: travel(step)) { label }
        else
          span(class: 'history__arrow history__arrow--disabled', aria: { hidden: 'true' }) { label }
        end
      end

      def render_row(message, step)
        kind = kind_of(message)
        current = step == @current_step
        future = step > @current_step
        li(class: ['history__item', "history__item--#{kind}", ('is-current' if current), ('is-future' if future)]) do
          a(class: 'history__link', href: @step_href.call(step), aria: { current: current ? 'step' : nil },
            title: 'Show its trail', data: trail(message, step)) do
            span(class: 'history__step') { step.to_s }
            span(class: 'history__body') do
              span(class: 'history__type') do
                span(class: 'history__kind') { kind.to_s }
                if (about = @label&.call(message))
                  span(class: 'history__about') { about }
                end
                plain(@prefix ? message.type.delete_prefix(@prefix) : message.type)
              end
              summary = payload_summary(message)
              span(class: 'history__payload') { summary } unless summary.empty?
            end
            time(class: 'history__time', datetime: message.created_at.iso8601) do
              message.created_at.localtime.strftime('%H:%M:%S')
            end
          end
        end
      end

      # A step link patches the page in place (the step routes answer a Datastar
      # request with the page and push its URL) instead of loading it. The href
      # stays, for a new tab.
      def travel(step) = { 'on:click__prevent' => "@get('#{@step_href.call(step)}')" }

      # A message's link opens its trail, which links to its step.
      def trail(message, step)
        query = URI.encode_www_form(at: @step_href.call(step))
        { 'on:click__prevent' => "@get('/messages/#{message.id}/trail?#{query}')" }
      end

      def kind_of(message)
        if message in Sourced::Command then :command
        elsif transition?(message) then :checkpoint
        else :data
        end
      end

      # A machine's checkpoint events (and a child's Started) move it: they
      # record where from and where to, in their transition.
      def transition?(message)
        message.respond_to?(:transition) && !message.transition.nil?
      end

      # A message's payload without the keys every message carries or the
      # ones it left empty, each value cut short (an extraction carries a
      # dozen fields), after where a transition went from and to.
      def payload_summary(message)
        values = message.payload.to_h.except(*@hide).filter_map do |key, value|
          next if value.nil? || value == ''

          text = value.to_s
          text = "#{text[0, MAX_VALUE - 1]}…" if text.length > MAX_VALUE
          "#{key}: #{text}"
        end
        values.unshift("#{message.transition.source} → #{message.transition.target}") if transition?(message)
        values.join(' · ')
      end

      MAX_VALUE = 60
    end
  end
end
