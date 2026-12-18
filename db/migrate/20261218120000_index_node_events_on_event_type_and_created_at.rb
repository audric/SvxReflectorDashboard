class IndexNodeEventsOnEventTypeAndCreatedAt < ActiveRecord::Migration[8.1]
  # Statistics and event queries filter on event_type plus a created_at range.
  # With only single-column indexes SQLite chose the event_type one and read
  # every row of that type ever recorded. The composite index also covers
  # lookups on event_type alone, so the old index is dropped.
  def change
    add_index :node_events, [:event_type, :created_at]
    remove_index :node_events, :event_type
  end
end
