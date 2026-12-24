# frozen_string_literal: true

require "rails_helper"

RSpec.describe LagoMcpClient::RunContext do
  subject(:run_context) { described_class.new(client:) }

  let(:client) { instance_double("LagoMcpClient::Client") }
  let(:tool_sum) { instance_double("LagoMcpClient::Tool", name: "sum", description: "Adds numbers", input_schema: {"a" => "int", "b" => "int"}) }
  let(:tool_echo) { instance_double("LagoMcpClient::Tool", name: "echo", description: "Echoes text", input_schema: {"msg" => "string"}) }

  describe "#setup!" do
    it "loads tools from the client and returns self" do
      allow(client).to receive(:list_tools).and_return([tool_sum, tool_echo])

      result = run_context.setup!

      expect(result).to eq(run_context)
      expect(run_context.to_model_tools.map { |t| t[:function][:name] }).to contain_exactly("sum", "echo")
    end
  end

  describe "#to_model_tools" do
    before do
      allow(client).to receive(:list_tools).and_return([tool_sum])
      run_context.setup!
    end

    it "returns formatted model tool definitions" do
      expect(run_context.to_model_tools).to eq([
        {
          type: "function",
          function: {
            name: "sum",
            description: "Adds numbers",
            parameters: {"a" => "int", "b" => "int"}
          }
        }
      ])
    end
  end

  describe "#process_tool_calls" do
    before do
      allow(client).to receive(:list_tools).and_return([tool_sum])
      run_context.setup!
      allow(client).to receive(:call_tool).with("sum", {"a" => 1, "b" => 2}).and_return({"result" => 3})
    end

    let(:tool_call) do
      {
        "id" => "123",
        "function" => {
          "name" => "sum",
          "arguments" => '{"a":1,"b":2}'
        }
      }
    end

    it "executes a valid tool call and returns JSON-formatted results" do
      result = run_context.process_tool_calls([tool_call])

      expect(result).to eq([
        {
          tool_call_id: "123",
          role: "tool",
          content: JSON.generate({"result" => 3})
        }
      ])
    end

    it "returns an error result when the tool does not exist, and keeps the other results" do
      missing_call = {
        "id" => "456",
        "function" => {"name" => "missing", "arguments" => "{}"}
      }

      result = run_context.process_tool_calls([missing_call, tool_call])

      expect(result).to eq([
        {tool_call_id: "456", role: "tool", content: JSON.generate({"error" => "Tool 'missing' not found"})},
        {tool_call_id: "123", role: "tool", content: JSON.generate({"result" => 3})}
      ])
    end

    it "calls the tool with no arguments when the streamed arguments are empty" do
      allow(client).to receive(:call_tool).with("sum", {}).and_return({"result" => 0})

      result = run_context.process_tool_calls([{"id" => "321", "function" => {"name" => "sum", "arguments" => ""}}])

      expect(result).to eq([{tool_call_id: "321", role: "tool", content: JSON.generate({"result" => 0})}])
    end

    it "returns an error result when the arguments are not valid JSON" do
      bad_call = {
        "id" => "789",
        "function" => {"name" => "sum", "arguments" => '{"a":1,'}
      }

      result = run_context.process_tool_calls([bad_call])

      expect(result.sole).to include(tool_call_id: "789", role: "tool")
      expect(JSON.parse(result.sole[:content])["error"]).to be_present
      expect(client).not_to have_received(:call_tool)
    end
  end
end
