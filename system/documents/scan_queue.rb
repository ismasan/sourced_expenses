# frozen_string_literal: true

module Documents
  # The queue scans wait in (see Document's Queued), 3 documents scanning at
  # once. Each scan makes up to four model calls, one after another, so this
  # caps the model calls in flight for scanning. A document holds its slot
  # through every step of its scan.
  class ScanQueue < WorkQueue
    commands Document::StartScan

    def capacity = 3
  end
end
