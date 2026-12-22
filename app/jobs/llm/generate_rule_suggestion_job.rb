# frozen_string_literal: true

class LLM::GenerateRuleSuggestionJob < ApplicationJob
  queue_as :default

  rescue_from(StandardError) do |exception|
    Sentry.capture_exception(exception)
  end

  def perform(suggestion, action:, user_id: nil)
    suggestion.update!(state: :running)
    items, token_usage = service(suggestion).generate_for(suggestion, action:, user_id:)
    # the version describes the items in place: written only once a run's items replace them, or there are none
    version = service(suggestion).prompt.version if items.any? || suggestion.llm_rule_suggestion_items.none?
    if items.any?
      LLMRuleSuggestionItem.transaction do
        suggestion.llm_rule_suggestion_items.delete_all
        LLMRuleSuggestionItem.insert_all!(items.map { it.merge(llm_rule_suggestion_id: suggestion.id) })
      end
    end
    suggestion.prompt_version = version if version
    suggestion.update!(state: :completed, error: nil, token_usage: enhance_token_usage_with_cost(token_usage:))
  rescue StandardError => e
    error_details = "#{e.class}: #{e.message}\n#{e.backtrace.first(10).join("\n")}"
    suggestion.update!(state: :failed, error: error_details)
    raise e
  end

  private

  def enhance_token_usage_with_cost(token_usage:)
    token_usage.merge(
      estimated_cost_eur: LLM::CostCalculator.calculate(
        model: @runner.model,
        prompt_tokens: token_usage[:prompt_tokens],
        completion_tokens: token_usage[:completion_tokens]
      )
    )
  end

  def service(suggestion)
    @runner ||= LLM::Runner.new
    @service ||= begin
      service_class = LLM::Rule.new(suggestion.rule).service_class
      service_class.new(runner: @runner).tap { it.prompt = LLM::Prompt.for(suggestion.rule, suggestion.procedure_revision.procedure) }
    end
  end
end
