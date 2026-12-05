# frozen_string_literal: true

# Tables with hashed columns are decoded into fields and encoded again. The encoder may escape
# differently from the server (a tab becomes backslash + tab instead of "\t"), so what must hold is
# that the server reads the same values: loading the re-encoded rows and copying them out again
# gives back COPY's original bytes.
RSpec.describe "COPY text decoding and encoding", :db do
  it "keeps every value the same" do
    columns = "id bigint PRIMARY KEY, t text, a text[], j jsonb, b bytea, f double precision, " \
              "ts timestamptz, p %s, n numeric, i interval"
    source.exec(format("CREATE TABLE samples (#{columns})", "ltree"))
    target.exec(format("CREATE TABLE samples (#{columns})", "text"))
    source.exec(<<~'SQL')
      INSERT INTO samples VALUES
        (1, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
        (2, E'tab\there', ARRAY['a b', NULL, 'q"uote', E'back\\slash'], '{"k": "v\n", "n": null}',
         E'\\x00ff10', 0.1, '2026-01-02 03:04:05.678901+09', 'a.b.c', 12345678901234567890.123, '1 day 02:03:04'),
        (3, E'new\nline and \r return', '{}', '[1, "two", {"3": [4]}]', '', 'NaN', 'infinity', 'x', 'NaN', '-1 mon'),
        (4, E'back\\slash \\N and \\.', ARRAY[''], '"\u00e9"', E'\\x5c4e', -1.5e-300, NULL, 'top', -0.0, '0'),
        (5, '日本語と絵文字 🎻', ARRAY['日本'], '{"名前": "値"}', NULL, 1e300, '1999-12-31 23:59:59+00', 'a', 1, NULL),
        (6, E'\\.', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    SQL

    raw = copy_out(source)
    decoder = PG::TextDecoder::CopyRow.new
    encoder = PG::TextEncoder::CopyRow.new
    target.copy_data("COPY samples FROM STDIN") do
      raw.each { |line| target.put_copy_data(encoder.encode(decoder.decode(line))) }
    end

    expect(raw.size).to eq(6)
    expect(copy_out(target).map(&:b)).to eq(raw.map(&:b))
  end

  def copy_out(connection)
    connection.exec(RailsMaskedReplica::Connections::SESSION_SETTINGS)
    lines = []
    connection.copy_data("COPY samples TO STDOUT") do
      while (line = connection.get_copy_data)
        lines << line
      end
    end
    lines
  end
end
