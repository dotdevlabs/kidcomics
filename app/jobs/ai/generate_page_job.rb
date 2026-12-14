# frozen_string_literal: true

module AI
  class GeneratePageJob < ApplicationJob
    queue_as :default

    def perform(page_generation_id)
      page = PageGeneration.find(page_generation_id)
      return unless page.claim_generation!
      return unless generate(page)

      story = page.story_generation
      story.with_lock do
        story.mark_as_completed! if !story.status_completed? && story.all_pages_completed?
      end
    end

    private

    def generate(page)
      PageGeneratorService.new(page_generation: page).call
    rescue ImageRenderClientService::ConfigurationError, PageGeneratorService::ReferenceError => e
      handle_failure(page, e.message, auto_retry: false)
    rescue ImageRenderClientService::APIError, AnthropicClientService::APIError, PageContent::ContentError,
        RenderedPageImage::InvalidImage, PageGeneratorService::StorageError => e
      handle_failure(page, e.message)
    rescue StandardError => e
      Rails.error.report(e)
      handle_failure(page, "The page could not be generated. Please try again.")
    end

    def handle_failure(page, error_message, auto_retry: true)
      page.reload
      should_retry = page.with_lock do
        next false unless page.status_generating?

        page.mark_as_failed!(error_message)
        if auto_retry && page.can_retry?
          true
        else
          page.story_generation.mark_as_failed!(error_message)
          false
        end
      end
      if should_retry
        RetryFailedGenerationJob.set(wait: 30.seconds).perform_later(page.id, page.retry_count)
      end
      false
    end
  end
end
