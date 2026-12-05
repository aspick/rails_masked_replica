# frozen_string_literal: true

RSpec.describe RailsMaskedReplica::Identifiers do
  it "appends the suffix to short names" do
    expect(described_class.working_table("users")).to eq("users_new")
    expect(described_class.primary_key("users")).to eq("users_pkey")
  end

  it "keeps long names within 63 bytes and apart from the original name" do
    name = "a" * 61
    working = described_class.working_table(name)

    expect(working.bytesize).to be <= 63
    expect(working).to end_with("_new")
    expect(working).not_to eq(name)
    expect(working[0, 63]).not_to eq(name[0, 63])
    expect(described_class.working_table(name)).to eq(working)
    expect(described_class.working_table("#{"a" * 60}b")).not_to eq(working)
  end

  it "does not cut a multibyte character in half" do
    name = "表" * 21 # 63 bytes
    working = described_class.working_table(name)

    expect(working.bytesize).to be <= 63
    expect(working).to be_valid_encoding
  end
end
