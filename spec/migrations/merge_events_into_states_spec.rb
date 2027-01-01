# frozen_string_literal: true

RSpec.describe 'Migration: merge events into states' do
  let(:db) { Sequel.sqlite }
  let(:dir) { File.expand_path('../../db/migrations', __dir__) }

  before { Sequel::Migrator.run(db, dir, target: 20261216120000) }

  after { db.disconnect }

  def migrate = Sequel::Migrator.run(db, dir, target: 20261231120000)

  def add(id, type, cause: nil, payload: {}, move: nil)
    metadata = { producer: 'spec' }
    metadata[:__local] = { transition: move } if move
    db[:sourced_messages].insert(message_id: id, message_type: type, causation_id: cause, payload: JSON.dump(payload),
                                 metadata: JSON.dump(metadata), created_at: '2026-12-01T10:00:00.000000Z')
  end

  def move(trigger, from, to) = { trigger:, source: from, target: to, exited: [from], entered: [to] }

  def message(id)
    row = db[:sourced_messages].where(message_id: id).first or return
    row.merge(payload: JSON.parse(row[:payload]), move: JSON.parse(row[:metadata]).dig('__local', 'transition'))
  end

  it 'keeps the first of a pair, as the state, with its payload and the move' do
    add('save', 'expenses.save_expense')
    first = add('data', 'expenses.expense_filed', cause: 'save', payload: { expense_id: 'e1', net_price_cents: 10 })
    add('state', 'expenses.filed', cause: 'save', payload: { expense_id: 'e1' },
                                   move: move('expenses.save_expense', 'reviewed', 'filed'))
    migrate

    expect(message('state')).to be_nil
    expect(message('data')).to include(position: first, message_type: 'expenses.filed',
                                       payload: { 'expense_id' => 'e1', 'net_price_cents' => 10 })
    expect(message('data')[:move]).to include('trigger' => 'expenses.save_expense', 'source' => 'reviewed')
  end

  it 'names the event kept in what either caused' do
    add('data', 'documents.scan_requested', payload: { document_id: 'd1', reference_date: '2026-12-01' })
    add('state', 'documents.queued', move: move('documents.rescan', 'scanned', 'queued'))
    add('enqueue', 'documents.scan_queue.enqueue', cause: 'state')
    add('uploading', 'freeagent_uploads.uploading', cause: 'data',
                                                    move: move('expenses.expense_filed', 'initial', 'uploading'))
    migrate

    expect(message('enqueue')[:causation_id]).to eq('data')
    expect(message('uploading')[:move]['trigger']).to eq('expenses.filed')
  end

  it 'makes a filing that stayed in filed a move to filed again' do
    add('import', 'expenses.import_expense')
    add('data', 'expenses.expense_filed', cause: 'import', payload: { expense_id: 'e1' })
    migrate

    expect(message('data')).to include(message_type: 'expenses.filed')
    expect(message('data')[:move]).to eq('trigger' => 'expenses.import_expense', 'source' => 'filed', 'target' => 'filed',
                                         'exited' => ['filed'], 'entered' => ['filed'])
  end

  it 'refuses any other event without its state, changing nothing' do
    add('data', 'expenses.expense_voided', payload: { expense_id: 'e1', reason: 'Twice' })

    expect { migrate }.to raise_error(Sequel::Error, /expense_voided at 1 isn't followed by its expenses.voided/)
    expect(message('data')[:message_type]).to eq('expenses.expense_voided')
  end
end
