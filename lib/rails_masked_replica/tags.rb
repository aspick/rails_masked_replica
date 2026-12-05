# frozen_string_literal: true

module RailsMaskedReplica
  # Reads tags such as "[replica:public]" or "[replica:keys(a,b)]" out of a comment.
  #
  # Anything that starts like a tag of this prefix but does not parse ("[replica: public]",
  # "[Replica:public]", "[replica:keys(a,b]") is counted as malformed, so that a typo is reported
  # instead of being read as "no tag".
  module Tags
    Tag = Struct.new(:name, :args)

    Parsed = Struct.new(:tags, :malformed, :description) do
      alias_method :malformed?, :malformed

      def tagged?
        !tags.empty? || malformed
      end
    end

    module_function

    def parse(comment, prefix:)
      return Parsed.new([], false, nil) if comment.nil?

      escaped = Regexp.escape(prefix)
      well_formed = /\[#{escaped}:([a-z_]+)(?:\(([^()\[\]]*)\))?\]/
      opening = /\[\s*#{escaped}\s*:/i
      anything_tag_like = /\[\s*#{escaped}\s*:[^\]]*\]?/i

      tags = comment.scan(well_formed).map { |name, args| Tag.new(name, args&.split(",", -1)&.map(&:strip)) }
      malformed = comment.scan(opening).size > tags.size
      description = comment.gsub(well_formed, " ").gsub(anything_tag_like, " ").gsub(/[ \t]+/, " ").strip

      Parsed.new(tags, malformed, description.empty? ? nil : description)
    end

    def format(prefix, name, args = nil)
      args ? "[#{prefix}:#{name}(#{args.join(",")})]" : "[#{prefix}:#{name}]"
    end

    # "[replica:...]", for messages about any tag of the prefix.
    def hint(prefix)
      format(prefix, "...")
    end
  end
end
