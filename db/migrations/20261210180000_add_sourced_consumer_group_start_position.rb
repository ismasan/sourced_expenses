# frozen_string_literal: true

# Sourced's consumer group start position (Consumer.start_from): offsets start
# at start_position, and the new types a group starts claiming are compared
# with claim_types. Existing groups start at 0, the beginning, as before.
# Fresh installs get both from Sourced's own migration.
Sequel.migration do
  up do
    columns = self[:sourced_consumer_groups].columns
    alter_table(:sourced_consumer_groups) do
      add_column :start_position, Integer, null: false, default: 0 unless columns.include?(:start_position)
      add_column :claim_types, String unless columns.include?(:claim_types)
    end
  end

  down do
    alter_table(:sourced_consumer_groups) do
      drop_column :claim_types
      drop_column :start_position
    end
  end
end
