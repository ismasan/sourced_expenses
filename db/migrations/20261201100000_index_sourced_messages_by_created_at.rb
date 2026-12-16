# frozen_string_literal: true

# Sourced's search (Store#search) filters and orders messages by when they
# were created, through this index on the instant: created_at is stored with
# its writer's UTC offset, so the strings don't sort across offsets. Fresh
# installs get it from Sourced's own migration.
Sequel.migration do
  up do
    run "CREATE INDEX IF NOT EXISTS idx_sourced_ccc_created_at ON sourced_messages (unixepoch(created_at, 'subsec'))"
  end

  down do
    run 'DROP INDEX IF EXISTS idx_sourced_ccc_created_at'
  end
end
