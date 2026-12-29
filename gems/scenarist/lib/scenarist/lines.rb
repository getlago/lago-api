# frozen_string_literal: true

module Scenarist
  # The line numbers of a scenario file, by path: `lines.at("steps", 2)` is the
  # line of the third step, `lines.at("setup", "order")` the line of the `order`
  # resource. A mapping entry is on the line of its key, a list item on its own.
  class Lines
    Node = Struct.new(:line, :children)

    # The data of the YAML text, as YAML.safe_load reads it with aliases allowed, and its lines, built from the
    # parser events: the node tree of Psych and a walk over it cost most of a load.
    def self.load(source, file = nil)
      handler = Handler.new
      Psych::Parser.new(handler).parse(source, file)
      data, root = handler.result
      [data, new(root)]
    end

    # Builds the data and the lines from the parser events. The open collection lives in instance variables
    # and a leaf's line is a bare Integer: these callbacks run for every scalar, so allocations count.
    class Handler < Psych::Handler
      NO_KEY = Object.new.freeze
      STRING = Object.new.freeze
      # The type of a plain scalar depends only on its text, and the same words come back in every file.
      TOKENS = {}
      TOKENS_LIMIT = 50_000

      attr_reader :result

      def initialize
        super
        @class_loader = Psych::ClassLoader::Restricted.new([], [])
        @scanner = Psych::ScalarScanner.new(@class_loader)
        @stack = []
        @anchors = {}
        @line = 0
      end

      def event_location(start_line, _start_column, _end_line, _end_column)
        @line = start_line
      end

      def start_mapping(anchor, tag, _implicit, _style)
        allow(tag, "tag:yaml.org,2002:map")
        push({}, {}, anchor)
      end

      def start_sequence(anchor, tag, _implicit, _style)
        allow(tag, "tag:yaml.org,2002:seq")
        push([], [], anchor)
      end

      def end_mapping
        finish
      end

      def end_sequence
        finish
      end

      def scalar(value, anchor, tag, plain, quoted, _style)
        data = (tag || quoted || !plain) ? tagged(value, tag) : plain(value)
        add(data, nil, @line + 1, anchor, value, plain && value == "<<")
      end

      def alias(anchor)
        data, children = @anchors.fetch(anchor) { raise Psych::AnchorNotDefined, anchor }
        add(data, children, @line + 1, nil)
      end

      private

      def push(data, children, anchor)
        @stack << [@data, @children, @start, @anchor, @key, @key_raw, @key_line, @merge]
        @data = data
        @children = children
        @start = @line + 1
        @anchor = anchor
        @key = NO_KEY
      end

      def finish
        data, children, line, anchor = @data, @children, @start, @anchor
        @data, @children, @start, @anchor, @key, @key_raw, @key_line, @merge = @stack.pop
        add(data, children, line, anchor)
      end

      # A mapping value is on the line of its key, a list item on its own line, the document on line 1.
      def add(data, children, line, anchor, raw = nil, merge = false)
        @anchors[anchor] = [data, children] if anchor
        if @data.nil?
          @result ||= [data, node(1, children)]
        elsif @data.is_a?(Array)
          @data << data
          @children << node(line, children)
        elsif @key.equal?(NO_KEY)
          @key = data
          @key_raw = raw
          @key_line = line
          @merge = merge
        else
          if @merge && data.is_a?(Hash)
            @data = data.merge(@data)
            @children = children.merge(@children)
          else
            @data[@key] = data
            @children[@key.is_a?(String) ? @key : @key_raw] = node(@key_line, children)
          end
          @key = NO_KEY
        end
      end

      def node(line, children)
        children ? Node.new(line, children) : line
      end

      def tagged(value, tag)
        allow(tag, "tag:yaml.org,2002:str")
        value
      end

      # A tag asks for another class than the plain one, and a scenario file holds plain data only.
      def allow(tag, plain)
        raise Psych::DisallowedClass.new("load", tag) if tag && tag != plain
      end

      def plain(value)
        token = TOKENS[value]
        if token.nil?
          return @class_loader.symbolize(value[1..]) if value.start_with?(":") && value.size > 1

          token = @scanner.tokenize(value)
          TOKENS.clear if TOKENS.size > TOKENS_LIMIT
          token = TOKENS[value.dup.freeze] = token.is_a?(String) ? STRING : [token]
        end
        token.equal?(STRING) ? value : token.first
      end
    end

    def initialize(root)
      @root = root
    end

    # The line of the value at `path`, or nil when the file has no such value.
    def at(*path)
      found = path.reduce(@root) do |node, key|
        children = node.is_a?(Node) ? node.children : nil
        fits = (children.is_a?(Hash) && key.is_a?(String)) || (children.is_a?(Array) && key.is_a?(Integer))
        break nil unless fits

        children[key]
      end
      found.is_a?(Node) ? found.line : found
    end
  end
end
