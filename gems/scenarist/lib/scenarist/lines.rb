# frozen_string_literal: true

module Scenarist
  # The line numbers of a scenario file, by path: `lines.at("steps", 2)` is the
  # line of the third step, `lines.at("setup", "order")` the line of the `order`
  # resource. A mapping entry is on the line of its key, a list item on its own.
  class Lines
    Node = Struct.new(:line, :children)

    def self.parse(file)
      new(build(Psych.parse_file(file).root, 1))
    end

    def self.build(node, line)
      children = case node
      when Psych::Nodes::Mapping
        node.children.each_slice(2).to_h { |key, value| [key.value, build(value, key.start_line + 1)] }
      when Psych::Nodes::Sequence
        node.children.map { |item| build(item, item.start_line + 1) }
      end
      Node.new(line, children)
    end
    private_class_method :build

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
