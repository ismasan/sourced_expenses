# frozen_string_literal: true

module Documents
  # A document to scan, from a file: what's accepted, and the
  # UploadDocument that stores it and starts its scan. Shared by the upload
  # form (UI::Components::UploadForm's UploadFile handler) and
  # `bin/sid expenses upload`.
  #
  #   problem = Upload.problem(content_type:, size:)  # => nil, or why not
  #   command = Upload.store(file_store, filename:, content_type:, io:, filing_country:)
  #   Sidereal.dispatch(command) unless Upload.uploaded?(command.payload.document_id)
  #
  # The document's id is the file's: the digest of its bytes, and once read,
  # its expense's too. The same file uploaded again is the same document,
  # which the machine only starts once, so dispatching it again changes
  # nothing either.
  module Upload
    # The types the scan reads, up to a size.
    ACCEPTED_TYPES = %w[application/pdf image/jpeg image/png image/webp].freeze
    MAX_BYTES = 20 * 1024 * 1024

    WRONG_TYPE = 'Upload a PDF or a photo (JPEG, PNG or WebP)'
    TOO_BIG = "That file is over #{MAX_BYTES / 1024 / 1024} MB".freeze

    def self.accepted_type?(content_type) = ACCEPTED_TYPES.include?(content_type)

    def self.accepted_size?(size) = size <= MAX_BYTES

    # Why a file can't be uploaded, as the form says it, or nil if it can.
    # @return [String, nil]
    def self.problem(content_type:, size:)
      return WRONG_TYPE unless accepted_type?(content_type)

      TOO_BIG unless accepted_size?(size)
    end

    # The name a file was uploaded with, as UTF-8. Rack gives it as binary,
    # so a name with anything beyond ASCII (an accent, or the narrow space
    # macOS screenshots have before "PM") couldn't be written to JSON or
    # shown. Bytes that aren't UTF-8 become "?".
    # @return [String]
    def self.filename(raw) = File.basename(raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub('?'))

    # Stores the file and returns the command that starts its scan, for the
    # caller to dispatch. The file's id is its bytes' digest, and the
    # document's is the file's: the same file twice is stored once, as one
    # document.
    #
    # @param io [IO, String] the file's bytes
    # @param reference_date [Date, nil] the day to read dates against, today by default
    # @return [Document::UploadDocument]
    def self.store(file_store, filename:, content_type:, io:, filing_country:, reference_date: nil)
      filename = self.filename(filename)
      file_ref = file_store.put(filename, io)
      payload = { document_id: file_ref, filename:, content_type:, file_ref:, filing_country:, reference_date: }.compact
      Document::UploadDocument.new(payload:)
    end

    # Whether the document +document_id+ has been uploaded already: an
    # UploadDocument for it is in the store, scanned yet or not.
    def self.uploaded?(document_id)
      selector = Sourced::Selector[Document::UploadDocument].by(:document_id)
      Sourced.store.read(selector.bind(document_id:)).messages.any?
    end
  end
end
