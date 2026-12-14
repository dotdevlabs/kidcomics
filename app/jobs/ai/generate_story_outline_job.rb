# frozen_string_literal: true

module AI
  class GenerateStoryOutlineJob < ApplicationJob
    queue_as :default

    def perform(story_generation_id)
      story_generation = StoryGeneration.find(story_generation_id)

      # Generate the story outline
      page = StoryOutlineGeneratorService.new(story_generation: story_generation).call
      GeneratePageJob.perform_later(page.id)
    rescue StoryOutlineGeneratorService::InvalidOutline, AnthropicClientService::APIError => e
      story_generation.mark_as_failed!("Story outline generation failed: #{e.message}")
    rescue StandardError => e
      story_generation&.mark_as_failed!("Story outline generation failed: #{e.message}")
      raise
    end
  end
end
