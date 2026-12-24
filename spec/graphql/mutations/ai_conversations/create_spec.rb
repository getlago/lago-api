# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::AiConversations::Create do
  let_it_be(:organization) { create_default(:organization) }
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query:,
      variables: {input: {message: message}}
    )
  end

  let(:query) do
    <<-GQL
      mutation($input: CreateAiConversationInput!) {
        createAiConversation(input: $input) { id name }
      }
    GQL
  end
  let(:message) { Faker::Lorem.word }

  let(:required_permission) { "ai_conversations:create" }

  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "ai_conversations:create"

  context "without premium feature" do
    it "returns an error" do
      expect_graphql_error(result:, message: "unauthorized")
    end
  end

  context "without mistral configuration", :premium do
    before do
      ENV["MISTRAL_API_KEY"] = nil
      ENV["MISTRAL_AGENT_ID"] = nil
    end

    it "returns an error" do
      expect_graphql_error(result:, message: "feature_unavailable")
    end
  end

  context "with premium feature", :premium do
    before do
      ENV["MISTRAL_API_KEY"] = "test_api_key"
      ENV["MISTRAL_AGENT_ID"] = "test_agent_id"
    end

    it "creates a new AI conversation" do
      expect { result }.to change(AiConversation, :count).by(1)
      expect(result["data"]["createAiConversation"]["name"]).to eq(message)
    end

    it "triggers streaming" do
      expect { result }.to have_enqueued_job(AiConversations::StreamJob).with(
        ai_conversation: kind_of(AiConversation),
        message:
      ).on_queue("default")
    end

    context "with a conversation id" do
      subject(:result) do
        execute_graphql(
          current_user: membership.user,
          current_organization: membership.organization,
          permissions: required_permission,
          query:,
          variables: {input: {message:, conversationId: ai_conversation.id}}
        )
      end

      context "when the conversation belongs to the current member" do
        let(:ai_conversation) { create(:ai_conversation, organization: membership.organization, membership:) }

        it "appends the message to the conversation" do
          expect { result }.to have_enqueued_job(AiConversations::StreamJob).with(ai_conversation:, message:)
          expect(result["data"]["createAiConversation"]["id"]).to eq(ai_conversation.id)
        end

        context "when an answer is already in progress" do
          before do
            busy_lock = instance_double(ActiveJob::Uniqueness::LockManager, lock: false)
            allow(ActiveJob::Uniqueness).to receive(:lock_manager).and_return(busy_lock)
          end

          it "returns an error" do
            expect { result }.not_to have_enqueued_job(AiConversations::StreamJob)
            expect_graphql_error(result:, message: "Unprocessable Entity")
            expect(result["errors"].first["extensions"]).to include(
              "status" => 422,
              "code" => "unprocessable_entity",
              "details" => {"base" => ["answer_in_progress"]}
            )
          end
        end
      end

      context "when the conversation belongs to another member of the organization" do
        let(:other_membership) { create(:membership, organization: membership.organization) }
        let(:ai_conversation) { create(:ai_conversation, organization: membership.organization, membership: other_membership) }

        it "returns a not found error" do
          expect { result }.not_to have_enqueued_job(AiConversations::StreamJob)
          expect_graphql_error(result:, message: "Resource not found")
        end
      end
    end
  end
end
