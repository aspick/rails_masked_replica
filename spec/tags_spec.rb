# frozen_string_literal: true

RSpec.describe RailsMaskedReplica::Tags do
  def parse(comment, prefix: "replica")
    described_class.parse(comment, prefix: prefix)
  end

  it "reads nothing from a missing comment" do
    parsed = parse(nil)

    expect(parsed.tags).to be_empty
    expect(parsed).not_to be_tagged
    expect(parsed.description).to be_nil
  end

  it "reads a tag and keeps the rest of the comment as the description" do
    parsed = parse("Email address [replica:hash]")

    expect(parsed.tags.map(&:name)).to eq(["hash"])
    expect(parsed.tags.first.args).to be_nil
    expect(parsed.description).to eq("Email address")
    expect(parsed).not_to be_malformed
  end

  it "reads the arguments of keys" do
    parsed = parse("[replica:keys(input_tokens, output_tokens)] token counts")

    expect(parsed.tags.first.name).to eq("keys")
    expect(parsed.tags.first.args).to eq(%w[input_tokens output_tokens])
    expect(parsed.description).to eq("token counts")
  end

  it "keeps empty arguments so that they can be rejected" do
    expect(parse("[replica:keys(a,,b)]").tags.first.args).to eq(["a", "", "b"])
    expect(parse("[replica:keys()]").tags.first.args).to eq([])
  end

  it "counts tag-like text that does not parse as malformed and leaves it out of the description" do
    broken = ["[replica: public]", "[Replica:public]", "[replica:keys(a,b]", "[ replica:public]", "[replica:public"]
    broken.each do |text|
      parsed = parse("Name #{text}")

      expect(parsed).to be_malformed, text
      expect(parsed).to be_tagged
      expect(parsed.description).to eq("Name"), text
    end
  end

  it "ignores tags of other prefixes" do
    parsed = parse("Name [other:public] [replica:exclude]")

    expect(parsed.tags.map(&:name)).to eq(["exclude"])
    expect(parsed.description).to eq("Name [other:public]")
  end

  it "reads every tag of the prefix" do
    expect(parse("[replica:public] [replica:hash]").tags.map(&:name)).to eq(%w[public hash])
  end

  it "uses the configured prefix" do
    parsed = parse("Name [analytics:public] [replica:hash]", prefix: "analytics")

    expect(parsed.tags.map(&:name)).to eq(["public"])
    expect(parsed.description).to eq("Name [replica:hash]")
  end
end
