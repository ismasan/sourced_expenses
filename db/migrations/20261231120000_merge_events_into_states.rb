# frozen_string_literal: true

require 'json'

# Events that said no more than the state entered right after them are that
# state's payload now: expense_filed and filed are one event, filed. This
# merges the pairs already stored, in place.
#
# The first of each pair stays, as the state, and the second goes: every
# consumer group that has handled either is past the first's position, so
# none takes an old filing (say) for a new one, and uploads it again.
#
# An expense changed at its source once filed was filed again without
# entering filed: that expense_filed has no pair, and becomes the move from
# filed to filed it would be now.
#
# Snapshots are a cache of the history, and are read again from the events.
Sequel.migration do
  merged = {
    'expenses.expense_filed' => 'expenses.filed',
    'expenses.expense_voided' => 'expenses.voided',
    'documents.scan_requested' => 'documents.queued',
    'documents.scanning.file_prepared' => 'documents.scanning.extracting',
    'documents.scanning.extraction_recorded' => 'documents.scanning.checking_extraction',
    'freeagent_imports.sync_completed' => 'freeagent_imports.idle',
    'freeagent_imports.sync_failed' => 'freeagent_imports.failed'
  }.freeze

  up do
    messages = self[:sourced_messages]
    parse = ->(json) { json ? JSON.parse(json) : {} }

    messages.where(message_type: merged.keys).order(:position).all.each do |event|
      type = merged.fetch(event[:message_type])
      metadata = parse.(event[:metadata])
      state = messages.where(position: event[:position] + 1, message_type: type, causation_id: event[:causation_id]).first

      if state
        metadata.merge!(parse.(state[:metadata]))
        messages.where(causation_id: state[:message_id]).update(causation_id: event[:message_id])
        self[:sourced_offsets].where(next_position: state[:position]).update(next_position: event[:position])
        self[:sourced_message_key_pairs].where(message_position: state[:position]).delete
        self[:sourced_key_pairs].where(name: '__id', value: state[:message_id]).delete
        messages.where(position: state[:position]).delete
      elsif type == 'expenses.filed'
        trigger = messages.where(message_id: event[:causation_id]).get(:message_type)
        metadata['__local'] = (metadata['__local'] || {}).merge(
          'transition' => { 'trigger' => trigger, 'source' => 'filed', 'target' => 'filed',
                            'exited' => ['filed'], 'entered' => ['filed'] }
        )
      else
        raise Sequel::Error, "#{event[:message_type]} at #{event[:position]} isn't followed by its #{type}"
      end

      messages.where(position: event[:position]).update(message_type: type, metadata: JSON.dump(metadata))
    end

    # The moves another machine made on one of them (an upload, on
    # expense_filed) name it as what set them off.
    messages.where(Sequel.like(:metadata, '%"transition"%')).select(:position, :metadata).all.each do |row|
      metadata = JSON.parse(row[:metadata])
      transition = metadata.dig('__local', 'transition') or next
      type = merged[transition['trigger']] or next

      transition['trigger'] = type
      messages.where(position: row[:position]).update(metadata: JSON.dump(metadata))
    end

    self[:sourced_snapshots].delete
  end

  down do
    raise Sequel::Error, 'Merged events are not split again: restore a backup of the database'
  end
end
