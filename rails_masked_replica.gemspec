# frozen_string_literal: true

require_relative "lib/rails_masked_replica/version"

Gem::Specification.new do |spec|
  spec.name = "rails_masked_replica"
  spec.version = RailsMaskedReplica::VERSION
  spec.authors = ["Yugo Terada"]
  spec.email = ["956774+aspick@users.noreply.github.com"]

  spec.summary = "Copy a PostgreSQL database into another one, masked by tags in the column comments."
  spec.description = <<~TEXT
    Reads tags such as [replica:public], [replica:hash] and [replica:exclude] from the comments of
    PostgreSQL tables and columns, and copies the tagged tables into another database: whole tables
    at a time, streamed with COPY, with HMAC for hashed columns. Untagged columns are never copied.
  TEXT
  spec.homepage = "https://github.com/aspick/rails_masked_replica"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir["lib/**/*.{rb,rake}", "README.md", "CHANGELOG.md", "LICENSE.txt"]
  spec.require_paths = ["lib"]

  spec.add_dependency "logger"
  spec.add_dependency "pg", ">= 1.5", "< 2"
end
