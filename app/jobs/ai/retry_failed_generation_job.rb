# frozen_string_literal: true

module AI
  class RetryFailedGenerationJob < ApplicationJob
    queue_as :default

    def perform(page_generation_id, expected_retry_count = nil)
      PageGeneration.find(page_generation_id).retry_generation!(expected_retry_count: expected_retry_count)
    end
  end
end
