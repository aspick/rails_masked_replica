# frozen_string_literal: true

require "digest"

module RailsMaskedReplica
  # Builds identifiers that stay within PostgreSQL's 63-byte limit.
  #
  # PostgreSQL silently truncates longer identifiers, so "a_very_long_table_name..._new" could
  # collapse into the name of the live table. Long names are shortened and given a digest instead.
  module Identifiers
    MAX_BYTES = 63
    DIGEST_LENGTH = 8

    module_function

    def with_suffix(name, suffix)
      candidate = "#{name}#{suffix}"
      return candidate if candidate.bytesize <= MAX_BYTES

      room = MAX_BYTES - suffix.bytesize - DIGEST_LENGTH - 1
      shortened = name.byteslice(0, room).scrub("")
      "#{shortened}_#{Digest::SHA256.hexdigest(name)[0, DIGEST_LENGTH]}#{suffix}"
    end

    def working_table(table_name)
      with_suffix(table_name, "_new")
    end

    def primary_key(table_name)
      with_suffix(table_name, "_pkey")
    end

    def quote(name)
      PG::Connection.quote_ident(name)
    end

    def qualified(schema, name)
      "#{quote(schema)}.#{quote(name)}"
    end
  end
end
