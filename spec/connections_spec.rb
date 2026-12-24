# frozen_string_literal: true

require "socket"

RSpec.describe RailsMaskedReplica::Connections, :db do
  # A server that accepts connections and never answers the first ones; later ones reach the target database.
  # silent: how many connections get no answer (nil: all of them).
  def stalled_server(silent: nil)
    server = TCPServer.new("127.0.0.1", 0)
    sockets = []
    accepted = 0
    thread = Thread.new do
      loop do
        sockets << (client = server.accept)
        accepted += 1
        next if silent.nil? || accepted <= silent

        sockets << (upstream = open_target_socket)
        [[client, upstream], [upstream, client]].each { |from, to| Thread.new { forward(from, to) } }
      end
    end
    yield server.addr[1], -> { accepted }
  ensure
    thread&.kill&.join
    [server, *sockets].compact.each(&:close)
  end

  def open_target_socket
    host = target.host
    host.start_with?("/") ? UNIXSocket.new("#{host}/.s.PGSQL.#{target.port}") : TCPSocket.new(host, target.port)
  end

  def forward(from, to)
    IO.copy_stream(from, to)
    to.close_write
  rescue IOError, SystemCallError
    nil # The other side closed the connection.
  end

  def target_through(port, host: "127.0.0.1", dbname: target.db)
    { host: host, port: port, dbname: dbname, user: target.user, password: target.pass }
  end

  let(:config) { RailsMaskedReplica.config }

  before do
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY);
      COMMENT ON TABLE notes IS '[replica:sync]';
      COMMENT ON COLUMN notes.id IS '[replica:public]';
    SQL
    config.connect_timeout = 1
    allow(described_class).to receive(:sleep)
  end

  it "tries again when the server gives no answer, and logs the attempt that worked" do
    report = stalled_server(silent: 1) do |port|
      config.target_url = target_through(port)
      RailsMaskedReplica.sync
    end

    expect(report).to be_success
    expect(described_class).to have_received(:sleep).once.with(5)
    expect(log.string).to match(%r{no answer from the target database, trying again in 5s: attempt=1/3 elapsed_ms=\d+$})
    expect(log.string).to match(%r{connected to the target database after a retry: attempt=2/3 elapsed_ms=\d+$})
  end

  it "fails after the last wait, says that it timed out and keeps connection details out of the logs" do
    attempts = nil
    report = stalled_server do |port, accepted|
      config.target_url = "postgres://someone:hunter2@127.0.0.1:#{port}/nowhere"
      RailsMaskedReplica.sync.tap { attempts = accepted.call }
    end

    expect(report.error).to eq("could not connect to the target database (PG::ConnectionBad, timeout)")
    expect(attempts).to eq(3)
    expect(described_class).to have_received(:sleep).with(5).ordered
    expect(described_class).to have_received(:sleep).with(15).ordered
    expect(log.string).not_to match(/someone|hunter2|127\.0\.0\.1|nowhere|connected to/)
  end

  it "tries again when one address gives no answer and the next one refuses the connection" do
    config.connect_retry_waits = [5]
    report = stalled_server do |port|
      config.target_url = target_through("#{port},1", host: "127.0.0.1,127.0.0.1")
      RailsMaskedReplica.sync
    end

    expect(report.error).to eq("could not connect to the target database (PG::ConnectionBad, timeout)")
    expect(described_class).to have_received(:sleep).once.with(5)
  end

  it "tries only once without waits" do
    config.connect_retry_waits = []
    result = stalled_server do |port|
      config.target_url = target_through(port)
      RailsMaskedReplica.freshness(max_age: 3600)
    end

    expect(result.error).to eq("could not connect to the target database (PG::ConnectionBad, timeout)")
    expect(described_class).not_to have_received(:sleep)
  end

  it "does not try again when the connection is refused" do
    config.target_url = "postgres://someone:hunter2@127.0.0.1:1/nowhere"

    expect(RailsMaskedReplica.sync.error).to eq("could not connect to the target database (PG::ConnectionBad)")
    expect(described_class).not_to have_received(:sleep)
  end

  it "does not try again when the server rejects the connection, even if a name looks like a timeout" do
    config.target_url = target_through(target.port, host: target.host, dbname: "timeout expired")

    expect(RailsMaskedReplica.sync.error).to match(/\Acould not connect to the target database \(PG::\w+\)\z/)
    expect(described_class).not_to have_received(:sleep)
  end

  it "connects without a retry log when the server answers" do
    expect(RailsMaskedReplica.sync).to be_success
    expect(log.string).not_to match(/trying again|after a retry/)
  end
end
