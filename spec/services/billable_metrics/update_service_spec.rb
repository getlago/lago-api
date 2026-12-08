# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillableMetrics::UpdateService do
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }

  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:params) do
    {
      name: "New Metric",
      code: "new_metric",
      description: "New metric description",
      aggregation_type: "sum_agg",
      field_name: "field_value",
      expression: "1 + 3",
      rounding_function: "ceil",
      rounding_precision: 2
    }.tap do |p|
      p[:filters] = filters unless filters.nil?
    end
  end
  let(:filters) { nil }

  describe ".call" do
    it "updates the billable metric" do
      result = described_class.call(billable_metric:, params:)
      expect(result).to be_success

      metric = result.billable_metric
      expect(metric).to have_attributes(
        id: billable_metric.id,
        name: "New Metric",
        code: "new_metric",
        aggregation_type: "sum_agg",
        rounding_function: "ceil",
        rounding_precision: 2,
        expression: "1 + 3"
      )
    end

    it "produces an activity log" do
      described_class.call(billable_metric:, params:)

      expect(Utils::ActivityLog).to have_produced("billable_metric.updated").after_commit.with(billable_metric)
    end

    it "enqueues a billable_metric.updated webhook" do
      expect { described_class.call(billable_metric:, params:) }.to have_enqueued_job_after_commit(SendWebhookJob)
        .with("billable_metric.updated", billable_metric)
    end

    it "uses with_lock to prevent race conditions" do
      allow(billable_metric).to receive(:with_lock).and_call_original
      described_class.call(billable_metric:, params:)

      expect(billable_metric).to have_received(:with_lock)
    end

    context "with filters arguments" do
      let(:filters) do
        [
          {
            key: "cloud",
            values: %w[aws google]
          }
        ]
      end

      it "updates billable metric's filters" do
        expect { described_class.call(billable_metric:, params:) }.to change { billable_metric.filters.reload.count }.from(0).to(1)
      end
    end

    context "when a concurrent update took the code" do
      let(:constraint) { "index_billable_metrics_on_organization_id_and_code" }
      let(:database_result) { instance_double(PG::Result, error_field: constraint) }
      let(:database_error) { PG::UniqueViolation.new("duplicate value") }
      let(:write_error) { ActiveRecord::RecordNotUnique.new("duplicate value") }

      before do
        allow(database_error).to receive(:result).and_return(database_result)
        allow(billable_metric).to receive(:save!) { raise write_error, cause: database_error }
      end

      it "returns value_already_exist on code" do
        result = described_class.call(billable_metric:, params:)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(code: ["value_already_exist"])
      end

      context "with another constraint" do
        let(:constraint) { "billable_metrics_pkey" }

        it "raises the database error" do
          expect { described_class.call(billable_metric:, params:) }.to raise_error(ActiveRecord::RecordNotUnique)
        end
      end
    end

    context "when a stored filter value has surrounding whitespace" do
      let(:params) do
        {
          name: "Updated metric",
          filters: [{key: "region", values: ["  space  "]}]
        }
      end

      before do
        create(:billable_metric_filter, billable_metric:, key: "region", values: ["  space  "])
      end

      it "updates the metric when the existing filter value is resubmitted" do
        result = described_class.call(billable_metric:, params:)

        expect(result).to be_success
        expect(billable_metric.reload.name).to eq("Updated metric")
        expect(billable_metric.filters.find_by(key: "region").values).to eq(["  space  "])
      end
    end

    context "with validation errors" do
      let(:params) do
        {
          name: nil,
          code: "new_metric",
          description: "New metric description",
          aggregation_type: "count_agg"
        }
      end

      it "returns an error" do
        result = described_class.call(billable_metric:, params:)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:name]).to eq(["value_is_mandatory"])
      end
    end

    context "when the filters change but a metric attribute is invalid" do
      let(:existing_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[US EU]) }
      let(:params) { {name: nil, filters: [{key: "region", values: %w[US]}]} }

      before { existing_filter }

      it "rolls back the filter changes" do
        result = described_class.call(billable_metric:, params:)

        expect(result).not_to be_success
        expect(existing_filter.reload.values).to eq(%w[US EU])
      end

      it "does not enqueue the refresh draft invoices job" do
        described_class.call(billable_metric:, params:)

        expect(BillableMetricFilters::RefreshDraftInvoicesJob).not_to have_been_enqueued
      end
    end

    context "when billable metric is not found" do
      let(:billable_metric) { nil }

      it "returns an error" do
        result = described_class.call(billable_metric:, params:)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("billable_metric_not_found")
      end
    end

    context "with custom aggregation" do
      let(:params) { {aggregation_type: "custom_agg"} }

      it "returns a forbidden failure" do
        result = described_class.call(billable_metric:, params:)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
      end
    end

    context "when billable metric is linked to plan" do
      let(:plan) { create(:plan, organization:) }
      let(:charge) { create(:standard_charge, billable_metric:, plan:) }

      before { charge }

      it "updates only name and description" do
        result = described_class.call(billable_metric:, params:)

        expect(result).to be_success

        expect(result.billable_metric).to have_attributes(
          name: "New Metric",
          description: "New metric description"
        )

        expect(result.billable_metric).not_to have_attributes(
          code: "new_metric",
          aggregation_type: "sum_agg",
          field_name: "field_value",
          rounding_function: "ceil",
          rounding_precision: 2
        )
      end

      context "when locked changes are rejected" do
        subject(:result) { described_class.call(billable_metric:, params:, reject_locked_changes: true) }

        it "refuses each changed locked field without updating the metric" do
          expect { result }.not_to change { billable_metric.reload.attributes }

          expect(result.error.messages).to eq(
            code: ["attached_to_plan"],
            aggregation_type: ["attached_to_plan"],
            field_name: ["attached_to_plan"],
            rounding_function: ["attached_to_plan"],
            rounding_precision: ["attached_to_plan"],
            expression: ["attached_to_plan"]
          )
        end

        context "when the locked fields are sent back unchanged" do
          let(:params) do
            {
              name: "New Metric",
              code: billable_metric.code,
              aggregation_type: billable_metric.aggregation_type.to_sym,
              recurring: billable_metric.recurring.to_s,
              rounding_precision: billable_metric.rounding_precision,
              expression: billable_metric.expression
            }
          end

          it "updates the editable fields" do
            expect(result).to be_success
            expect(billable_metric.reload.name).to eq("New Metric")
          end
        end
      end
    end

    context "when billable metric is attached to a product" do
      let(:billable_metric) { create(:weighted_sum_billable_metric, organization:) }
      let(:product) { create(:product, organization:, billable_metric:) }
      let(:locked_params) do
        {
          code: "new_code",
          aggregation_type: "sum_agg",
          weighted_interval: nil,
          field_name: "amount",
          recurring: true,
          rounding_function: "ceil",
          rounding_precision: 2,
          expression: "event.properties.amount * 2"
        }
      end
      let(:params) { {name: "New Metric", description: "New description"}.merge(locked_params) }

      before { product }

      context "when locked changes are rejected" do
        subject(:result) { described_class.call(billable_metric:, params:, reject_locked_changes: true) }

        let(:all_locked_errors) { described_class::LOCKED_FIELDS.index_with { ["attached_to_product"] } }

        it "refuses each changed locked field without updating the metric" do
          expect { result }.not_to change { billable_metric.reload.attributes }

          expect(result).not_to be_success
          expect(result.error.messages).to eq(all_locked_errors)
        end

        described_class::LOCKED_FIELDS.each do |field|
          context "when only #{field} changes" do
            let(:params) { {name: "New Metric"}.merge(field => locked_params[field]) }

            it "refuses it without updating the metric" do
              expect { result }.not_to change { billable_metric.reload.attributes }

              expect(result.error.messages).to eq(field => ["attached_to_product"])
            end
          end
        end

        context "when filters are sent with a locked change" do
          let(:existing_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[US EU]) }
          let(:params) { {name: "New Metric", code: "new_code", filters: [{key: "cloud", values: %w[aws]}]} }

          before { existing_filter }

          it "persists nothing" do
            expect { result }.not_to change { billable_metric.reload.attributes }

            expect(result.error.messages).to eq(code: ["attached_to_product"])
            expect(billable_metric.filters.map { [it.key, it.values] }).to eq([["region", %w[US EU]]])
          end
        end

        context "when the locked fields are sent back unchanged" do
          let(:locked_params) do
            {
              code: billable_metric.code,
              aggregation_type: "weighted_sum_agg",
              weighted_interval: "seconds",
              field_name: "value",
              recurring: "false",
              rounding_function: nil,
              rounding_precision: nil,
              expression: ""
            }
          end

          it "updates the editable fields" do
            expect(result).to be_success
            expect(billable_metric.reload).to have_attributes(
              name: "New Metric",
              description: "New description",
              aggregation_type: "weighted_sum_agg"
            )
          end
        end

        context "when the only product is discarded" do
          before { product.discard! }

          it "still refuses each changed locked field" do
            expect { result }.not_to change { billable_metric.reload.attributes }

            expect(result.error.messages).to eq(all_locked_errors)
          end
        end

        context "when the product is used by a plan and a contract" do
          let(:rate_card) { create(:rate_card, organization:, product:) }

          before do
            create(:plan_rate_card, organization:, rate_card:)
            create(:contract_rate_card, organization:, rate_card:)
          end

          it "refuses each changed locked field" do
            expect { result }.not_to change { billable_metric.reload.attributes }

            expect(result.error.messages).to eq(all_locked_errors)
          end
        end

        context "when the metric is also attached to a plan" do
          before { create(:standard_charge, organization:, billable_metric:, plan: create(:plan, organization:)) }

          it "refuses each changed locked field as attached to the plan" do
            expect { result }.not_to change { billable_metric.reload.attributes }

            expect(result.error.messages).to eq(described_class::LOCKED_FIELDS.index_with { ["attached_to_plan"] })
          end
        end
      end

      context "when locked changes are ignored" do
        subject(:result) { described_class.call(billable_metric:, params:) }

        let(:stored_locked_attributes) do
          {
            code: billable_metric.code,
            aggregation_type: "weighted_sum_agg",
            weighted_interval: "seconds",
            field_name: "value",
            recurring: false,
            rounding_function: nil,
            rounding_precision: nil,
            expression: ""
          }
        end

        before { allow(BillableMetrics::ExpressionCacheService).to receive(:expire_cache) }

        it "keeps every locked field and applies the name and description" do
          expect(result).to be_success
          expect(billable_metric.reload).to have_attributes(
            name: "New Metric",
            description: "New description",
            **stored_locked_attributes
          )
          expect(BillableMetrics::ExpressionCacheService).not_to have_received(:expire_cache)
        end

        described_class::LOCKED_FIELDS.each do |field|
          context "when only #{field} changes" do
            let(:params) { {name: "New Metric"}.merge(field => locked_params[field]) }

            it "keeps it and applies the name" do
              expect(result).to be_success
              expect(billable_metric.reload).to have_attributes(name: "New Metric", **stored_locked_attributes)
            end
          end
        end

        context "when the only product is discarded" do
          before { product.discard! }

          it "keeps every locked field" do
            expect(result).to be_success
            expect(billable_metric.reload).to have_attributes(name: "New Metric", **stored_locked_attributes)
          end
        end

        context "when filters are sent" do
          let(:params) { super().merge(filters: [{key: "region", values: %w[US]}]) }

          it "applies the filters" do
            expect(result).to be_success
            expect(billable_metric.reload.filters.map { [it.key, it.values] }).to eq([["region", %w[US]]])
          end
        end
      end
    end

    context "with two threads racing on the same invoice", transaction: false do
      let(:params) { {filters: [{key: "region", values: %w[US]}]} }

      before do
        allow(billable_metric).to receive(:save!).and_wrap_original do |original, *args|
          sleep(0.05)
          original.call(*args)
        end
      end

      it "serializes the requests and creates the filter exactly once" do
        results = Concurrent::Array.new

        threads = Array.new(2) do
          Thread.new do
            results << described_class.call(billable_metric:, params:)
          end
        end

        threads.each(&:join)

        expect(results.count(&:success?)).to eq(2)
        expect(billable_metric.filters.where(key: "region").count).to eq(1)
      end
    end
  end
end
