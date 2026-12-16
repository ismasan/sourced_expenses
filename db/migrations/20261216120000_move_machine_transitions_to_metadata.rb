# frozen_string_literal: true

require 'json'

# Sourced's machine states are domain events now: a state's type is
# <prefix>.<name> (it was <prefix>.runtime.<name>), its payload is the
# partition keys and whatever the state declares, and where the machine went
# (trigger, source, target, exited, entered) is in the event's local metadata,
# metadata.__local.transition. This rewrites the state events already stored
# to match, in place: same positions and ids, so consumer groups' offsets,
# causation and correlation stay as they are.
#
# The store used to index every payload attribute as a key pair: those of the
# transition go with it. Snapshots are a cache of the history, read again
# from the events: they're dropped, to be stored again as claims go.
Sequel.migration do
  transition = %w[trigger source target exited entered].freeze

  up do
    messages = self[:sourced_messages]
    moved = []

    messages.where(Sequel.like(:message_type, '%.runtime.%')).select(:position, :message_type, :payload, :metadata)
            .all.each do |row|
      payload = JSON.parse(row[:payload])
      metadata = row[:metadata] ? JSON.parse(row[:metadata]) : {}
      # A child's Started, Finished and Stop are <prefix>.machine.<name> now.
      type = row[:message_type].sub('.runtime.child.', '.machine.').sub('.runtime.', '.')

      if transition.all? { payload.key?(it) }
        metadata['__local'] = (metadata['__local'] || {}).merge('transition' => payload.slice(*transition))
        payload = payload.except(*transition)
        moved << row[:position]
      end

      messages.where(position: row[:position])
              .update(message_type: type, payload: JSON.dump(payload), metadata: JSON.dump(metadata))
    end

    stale = self[:sourced_key_pairs].where(name: transition).select(:id)
    moved.each_slice(500) do |positions|
      self[:sourced_message_key_pairs].where(message_position: positions, key_pair_id: stale).delete
    end
    self[:sourced_key_pairs].where(name: transition)
                            .exclude(id: self[:sourced_message_key_pairs].select(:key_pair_id))
                            .exclude(id: self[:sourced_offset_key_pairs].select(:key_pair_id))
                            .delete

    self[:sourced_snapshots].delete
  end

  # Back to the old shape, for the Sourced before state payloads: a state
  # event is one with a transition in its metadata, under a one-segment
  # prefix (every machine's here), its payload its partition keys. The key
  # pairs dropped aren't put back: nothing reads them.
  down do
    messages = self[:sourced_messages]

    messages.where(Sequel.like(:metadata, '%"transition"%')).select(:position, :message_type, :payload, :metadata)
            .all.each do |row|
      metadata = JSON.parse(row[:metadata])
      moved = metadata['__local']&.delete('transition') or next
      metadata.delete('__local') if metadata['__local'].empty?
      prefix, name = row[:message_type].split('.', 2)
      name = name.sub(/\Amachine\./, 'child.')

      messages.where(position: row[:position]).update(
        message_type: "#{prefix}.runtime.#{name}",
        payload: JSON.dump(JSON.parse(row[:payload]).merge(moved)),
        metadata: metadata.empty? ? nil : JSON.dump(metadata)
      )
    end

    self[:sourced_snapshots].delete
  end
end
