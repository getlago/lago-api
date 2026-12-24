# frozen_string_literal: true

module Scenarios
  # The line numbers of a scenario file, by path: `lines.at("steps", 2)` is the
  # line of the third step, `lines.at("setup", "plan")` the line of the `plan`
  # resource. A mapping entry is on the line of its key, a list item on its own.
  class Lines
    Node = Struct.new(:line, :children)

    # The data of the YAML text, as YAML.safe_load reads it with aliases allowed, and its lines, built from the
    # parser events: Psych's node tree and a walk over it cost most of a load.
    def self.load(source, file = nil)
      handler = Handler.new
      Psych::Parser.new(handler).parse(source, file)
      data, root = handler.result
      [data, new(root)]
    end

    class Handler < Psych::Handler
      UNSET = Object.new.freeze
      Frame = Struct.new(:data, :children, :line, :anchor, :key, :key_raw, :key_line, :merge)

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

      def start_mapping(anchor, _tag, _implicit, _style)
        @stack << Frame.new({}, {}, @line + 1, anchor, UNSET)
      end

      def start_sequence(anchor, _tag, _implicit, _style)
        @stack << Frame.new([], [], @line + 1, anchor)
      end

      def end_mapping
        finish
      end

      def end_sequence
        finish
      end

      def scalar(value, anchor, tag, plain, quoted, _style)
        add(cast(value, tag, plain, quoted), nil, @line + 1, anchor, value, plain && value == "<<")
      end

      def alias(anchor)
        data, children = @anchors.fetch(anchor) { raise Psych::AnchorNotDefined, anchor }
        add(data, children, @line + 1, nil)
      end

      private

      def finish
        frame = @stack.pop
        add(frame.data, frame.children, frame.line, frame.anchor)
      end

      # A mapping value is on the line of its key, a list item on its own line, the document on line 1.
      def add(data, children, line, anchor, raw = nil, merge = false)
        @anchors[anchor] = [data, children] if anchor
        parent = @stack.last
        if parent.nil?
          @result ||= [data, Node.new(1, children)]
        elsif parent.data.is_a?(Array)
          parent.data << data
          parent.children << Node.new(line, children)
        elsif parent.key.equal?(UNSET)
          parent.key, parent.key_raw, parent.key_line, parent.merge = data, raw, line, merge
        else
          if parent.merge && data.is_a?(Hash)
            parent.data = data.merge(parent.data)
            parent.children = children.merge(parent.children)
          else
            parent.data[parent.key] = data
            parent.children[parent.key.is_a?(String) ? parent.key : parent.key_raw] = Node.new(parent.key_line, children)
          end
          parent.key = UNSET
        end
      end

      def cast(value, tag, plain, quoted)
        raise Psych::DisallowedClass.new("load", tag) if tag && tag != "tag:yaml.org,2002:str"
        return value if quoted || tag || !plain
        return @class_loader.symbolize(value[1..]) if value.start_with?(":") && value.size > 1

        @scanner.tokenize(value)
      end
    end
    private_constant :Handler

    def initialize(root)
      @root = root
    end

    # The line of the value at `path`, or nil when the file has no such value.
    def at(*path)
      path.reduce(@root) do |node, key|
        children = node&.children
        fits = (children.is_a?(Hash) && key.is_a?(String)) || (children.is_a?(Array) && key.is_a?(Integer))
        break nil unless fits

        children[key]
      end&.line
    end
  end
end
