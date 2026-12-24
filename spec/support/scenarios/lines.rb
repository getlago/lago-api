# frozen_string_literal: true

module Scenarios
  # The line numbers of a scenario file, by path: `lines.at("steps", 2)` is the
  # line of the third step, `lines.at("setup", "plan")` the line of the `plan`
  # resource. A mapping entry is on the line of its key, a list item on its own.
  class Lines
    Node = Struct.new(:line, :children)

    # The data of a Psych.parse tree, as YAML.safe_load reads it with aliases allowed, and its lines, in one walk:
    # Psych::Visitors::ToRuby and a second walk for the lines cost most of a load.
    def self.load(tree)
      class_loader = Psych::ClassLoader::Restricted.new([], [])
      walk = Walk.new(Psych::ScalarScanner.new(class_loader), class_loader, {})
      data, root = walk.call(tree.root, 1)
      [data, new(root)]
    end

    Walk = Struct.new(:scanner, :class_loader, :anchors) do
      def call(node, line)
        data, children = case node
        when Psych::Nodes::Mapping then mapping(node)
        when Psych::Nodes::Sequence
          node.children.map { |item| call(item, item.start_line + 1) }.transpose.then { |pair| pair.empty? ? [[], []] : pair }
        when Psych::Nodes::Scalar then [scalar(node), nil]
        when Psych::Nodes::Alias
          anchors.fetch(node.anchor) { raise Psych::AnchorNotDefined, node.anchor }
        end
        anchors[node.anchor] = [data, children] if node.respond_to?(:anchor) && node.anchor
        [data, Node.new(line, children)]
      end

      private

      def mapping(node)
        data = {}
        children = {}
        node.children.each_slice(2) do |key, value|
          value_data, value_node = call(value, key.start_line + 1)
          if key.is_a?(Psych::Nodes::Scalar) && key.plain && key.value == "<<" && value_data.is_a?(Hash)
            data = value_data.merge(data)
            children = value_node.children.merge(children)
          else
            name = call(key, key.start_line + 1).first
            data[name] = value_data
            children[name.is_a?(String) ? name : key.value] = value_node
          end
        end
        [data, children]
      end

      def scalar(node)
        raise Psych::DisallowedClass.new("load", node.tag) if node.tag && node.tag != "tag:yaml.org,2002:str"
        return node.value if node.quoted || node.tag || !node.plain
        return class_loader.symbolize(node.value[1..]) if node.value.match?(/\A:./)

        scanner.tokenize(node.value)
      end
    end
    private_constant :Walk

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
