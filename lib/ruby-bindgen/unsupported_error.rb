module RubyBindgen
  # Raised for a declaration that is valid C or C++ but that ruby-bindgen cannot
  # write bindings for. The message says which one, where it is and how to skip it.
  class UnsupportedError < StandardError
    attr_reader :reason, :cursor

    def self.named?(cursor)
      !cursor.spelling.empty? && !cursor.anonymous?
    end

    def initialize(reason, cursor = nil)
      @reason = reason
      @cursor = cursor
      super(cursor ? build_message : reason)
    end

    # Whether the error is about a declaration that symbols.skip can name
    def skippable?
      !@cursor.nil? && self.class.named?(@cursor)
    end

    private

    def build_message
      location = @cursor.file_location
      # Symbols matches against the same candidates, so skipping this name works
      name = skippable? ? SymbolCandidates.new(@cursor).first : "an unnamed declaration"
      "#{location.file}:#{location.line}: Cannot generate bindings for #{name}: #{@reason}\n\n" +
        (skippable? ? skip_symbol(name) : skip_header(location.file))
    end

    def skip_symbol(name)
      <<~MESSAGE
        To leave it out of the bindings, add it to the configuration file:

        symbols:
          skip:
            - #{name.inspect}
      MESSAGE
    end

    def skip_header(path)
      <<~MESSAGE
        It has no name to skip it by. To leave out the whole header, add it to the configuration file:

        skip:
          - #{"**/#{File.basename(path)}".inspect}
      MESSAGE
    end
  end
end
