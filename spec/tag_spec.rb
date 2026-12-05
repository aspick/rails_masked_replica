# frozen_string_literal: true

RSpec.describe "RailsMaskedReplica.tag" do
  after { RailsMaskedReplica.reset_config! }

  def tag(...) = RailsMaskedReplica.tag(...)

  it "writes tags with the configured prefix" do
    expect(tag(:sync)).to eq("[replica:sync]")
    expect(tag("hash")).to eq("[replica:hash]")
    expect(tag(:keys, :calls, "total")).to eq("[replica:keys(calls,total)]")
    expect(tag(:keys, %w[calls total])).to eq("[replica:keys(calls,total)]")

    RailsMaskedReplica.config.tag_prefix = "analytics"
    expect(tag(:public)).to eq("[analytics:public]")
  end

  it "writes tags that read back as given" do
    [[:sync], [:public], [:hash], [:exclude], [:keys, "a", "b c", "d.e"]].each do |name, *keys|
      parsed = only(RailsMaskedReplica::Tags.parse(tag(name, *keys), prefix: "replica").tags)

      expect([parsed.name, parsed.args]).to eq([name.to_s, keys.empty? ? nil : keys])
    end
  end

  it "refuses what the sync would not read as given" do
    expect { tag(:pubilc) }.to raise_error(ArgumentError, "tag(:pubilc): has an unknown tag [replica:pubilc]")
    expect { tag(:public, :a) }.to raise_error(ArgumentError, /\Atag\(:public, "a"\): .*takes no arguments/)
    expect { tag(:sync, :a) }.to raise_error(ArgumentError, /takes no arguments/)
    expect { tag(:keys) }.to raise_error(ArgumentError, /needs a comma-separated list of keys/)
    rule = "keys cannot be empty, start or end with spaces, or contain ( ) [ ] or a comma"
    ["a,b", "a)", "[a]", " a", "a ", ""].each do |key|
      expect { tag(:keys, key) }.to raise_error(ArgumentError, "tag(:keys, #{key.inspect}): #{rule}")
    end
    expect { tag(:keys, "a", "") }.to raise_error(ArgumentError, /needs a comma-separated list of keys/)
    expect { tag(:keys, :a, :a) }.to raise_error(ArgumentError, 'tag(:keys, "a", "a"): keys are listed more than once')
    ["public] extra", "keys(a)", "public extra", "Public"].each do |name|
      expect { tag(name) }.to raise_error(ArgumentError, /: #{Regexp.escape(name.inspect)} is not a tag name\z/)
    end
  end
end
