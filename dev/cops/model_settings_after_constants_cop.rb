# frozen_string_literal: true

require "rubocop"

module Cops
  # Layout/ClassStructure skips `self.x =` settings, so this cop places them:
  # after the includes and the constants, before any other macro or method.
  class ModelSettingsAfterConstantsCop < ::RuboCop::Cop::Base
    MSG = "Put class settings such as `self.table_name =` right after the includes and the constants."

    HEAD_METHODS = %i[include prepend extend].freeze

    def_node_matcher :setting?, <<~PATTERN
      {
        (send (self) _ _)
        ({op_asgn or_asgn and_asgn} (send (self) _) ...)
      }
    PATTERN

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/ModelSettingsAfterConstants") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    def on_class(node)
      statements = body_statements(node)
      statements.each_with_index do |statement, index|
        next unless class_setting?(statement)

        add_offense(statement) if misplaced?(statements, index)
      end
    end

    private

    def misplaced?(statements, index)
      ignored = private_constants(statements)
      before = statements[0...index].reject { |other| ignored?(other, ignored) }
      after = statements[(index + 1)..].reject { |other| ignored?(other, ignored) }
      before.any? { |other| !head?(other) && !class_setting?(other) } || after.any? { |other| head?(other) }
    end

    def body_statements(node)
      return [] unless node.body

      node.body.begin_type? ? node.body.children : [node.body]
    end

    def class_setting?(node)
      return false unless setting?(node)
      return true unless node.send_type?

      node.setter_method?
    end

    # Layout/ClassStructure does not place private constants, so this cop does not either.
    def private_constants(statements)
      statements.select { |node| private_constant_call?(node) }
        .flat_map { |node| node.arguments.select(&:sym_type?).map(&:value) }
    end

    def ignored?(node, private_constants)
      private_constant_call?(node) || (node.casgn_type? && private_constants.include?(node.name))
    end

    def private_constant_call?(node)
      node.send_type? && node.receiver.nil? && node.method?(:private_constant)
    end

    def head?(node)
      return true if node.casgn_type? || node.class_type? || node.module_type?

      node.send_type? && node.receiver.nil? && HEAD_METHODS.include?(node.method_name)
    end
  end
end
