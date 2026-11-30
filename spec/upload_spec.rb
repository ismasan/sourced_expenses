# frozen_string_literal: true

require 'rack/test'

RSpec.describe 'Uploading a document' do
  include Rack::Test::Methods

  def app = App

  let(:store) { Sidereal.config['sourced.store'] }
  let(:file_store) { Sidereal.config['file_store'] }
  let(:pdf) { "%PDF-1.4 receipt #{SecureRandom.hex}" }

  def upload(content, filename: 'receipt.pdf', type: 'application/pdf')
    tmp = Tempfile.new(['upload', File.extname(filename)])
    tmp.binmode
    tmp.write(content)
    tmp.rewind
    post '/commands', {
      command: {
        type: 'web.upload_file', _cid: 'web_upload_file-cmd',
        payload: { file: Rack::Test::UploadedFile.new(tmp.path, type, original_filename: filename) }
      }
    }, 'HTTP_DATASTAR_REQUEST' => 'true', 'HTTP_ACCEPT' => 'text/event-stream'
  end

  def uploaded_documents
    store.read_all(limit: 1000).to_a.select { it.is_a?(Documents::Document::UploadDocument) }
  end

  it 'stores the file and dispatches UploadDocument with its id' do
    expect { upload(pdf) }.to change { uploaded_documents.size }.by(1)

    expect(last_response.status).to eq(200)
    command = uploaded_documents.last
    file_id = Digest::MD5.hexdigest(pdf)
    expect(command.payload.to_h).to include(document_id: file_id, filename: 'receipt.pdf', content_type: 'application/pdf',
                                            file_ref: file_id, filing_country: 'NL')
    expect(File.binread(file_store.read(file_id).path)).to eq(pdf)
  end

  it 'keeps a name beyond ASCII, as UTF-8' do
    name = "Recibo café 3.08.20\u202FPM.pdf"
    upload(pdf, filename: name)

    expect(last_response.status).to eq(200)
    expect(uploaded_documents.last.payload.filename).to eq(name)
    expect(file_store.read(Digest::MD5.hexdigest(pdf)).filename).to eq(name)
    expect(last_response.body.force_encoding(Encoding::UTF_8)).to include("<strong>#{name}</strong> uploaded")
  end

  it 'stays on the page, adding a line for the file to the upload report' do
    upload(pdf)

    body = last_response.body.force_encoding(Encoding::UTF_8)
    expect(body).to include('selector #upload-report', 'mode append', 'upload-report__item--uploaded',
                            '<strong>receipt.pdf</strong> uploaded, being read')
    expect(body).not_to include('window.location')
  end

  it 'reports a file uploaded before, linking to its document, dispatching nothing' do
    upload(pdf)
    document_id = uploaded_documents.last.payload.document_id

    expect { upload(pdf, filename: 'again.pdf') }.not_to(change { uploaded_documents.size })
    expect(last_response.body.force_encoding(Encoding::UTF_8)).to include(
      '<strong>again.pdf</strong> was uploaded before: ', "href=\"/documents/#{document_id}\""
    )
  end

  it 'offers a form taking many files, sent one at a time as the command’s one file' do
    get '/'

    expect(last_response.body).to include('type="file"', 'name="command[payload][file]"', 'multiple',
                                          'data-on:submit__prevent="uploadFiles(el, {', 'id="upload-report"')
    expect(last_response.body).not_to include("data-on:submit=\"@post")
  end

  it "links the upload's script, which declares only the function the form calls" do
    get '/'
    src = last_response.body[%r{<script type="module" src="(/_assets/ui/components/upload_form-1-\w+\.js)"}, 1]
    expect(src).not_to be_nil

    get src
    expect(last_response.status).to eq(200)
    # Nothing else at the top level: in production, every script shares one module.
    expect(last_response.body.lines.grep(/\A\S/).map(&:strip)).to eq(['window.uploadFiles = async function (form, signals) {', '};'])
  end

  it 'refuses a file type it cannot scan' do
    expect { upload('hi', filename: 'notes.txt', type: 'text/plain') }.not_to(change { uploaded_documents.size })

    expect(last_response.body).to include('web_upload_file-cmd-file-errors', 'Upload a PDF or a photo')
  end

  it 'refuses a file over the size limit' do
    expect { upload('x' * (Documents::Upload::MAX_BYTES + 1)) }.not_to(change { uploaded_documents.size })

    expect(last_response.body).to include('web_upload_file-cmd-file-errors', 'That file is over 20 MB')
  end

  it 'refuses a post with no file' do
    expect do
      post '/commands', { command: { type: 'web.upload_file', _cid: 'web_upload_file-cmd', payload: { file: { x: 'y' } } } },
           'HTTP_DATASTAR_REQUEST' => 'true', 'HTTP_ACCEPT' => 'text/event-stream'
    end.not_to(change { uploaded_documents.size })

    # The form can't send this, so no message of its own: the type's, on the file field.
    expect(last_response.body).to include('web_upload_file-cmd-file-errors', 'Must be a Tempfile')
  end
end
