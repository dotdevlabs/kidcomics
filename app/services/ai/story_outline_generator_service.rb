# frozen_string_literal: true

module AI
  class StoryOutlineGeneratorService
    class InvalidOutline < StandardError; end

    def initialize(story_generation:)
      @story_generation = story_generation
      @client = AnthropicClientService.new
      @prompt_builder = PromptBuilderService.new(story_generation: story_generation)
    end

    def call
      @story_generation.update!(status: :generating_story)

      character_summaries = gather_character_summaries
      outline_data = generate_story_outline(character_summaries)
      save_outline(outline_data)
    end

    private

    def gather_character_summaries
      @story_generation.character_extractions.status_completed.map do |extraction|
        <<~SUMMARY
          Character: #{extraction.character_name || 'Unnamed'}
          Description: #{extraction.description}
          Visual Style: #{extraction.color_palette&.dig('primary')&.join(', ') || 'Not specified'}
        SUMMARY
      end
    end

    def generate_story_outline(character_summaries)
      user_prompt = @story_generation.prompt_template

      prompt = @prompt_builder.build_story_outline_prompt(
        user_prompt: user_prompt,
        character_summaries: character_summaries
      )

      response = @client.generate_text(
        prompt: prompt,
        max_tokens: 3000,
        temperature: 0.7
      )

      # Track cost
      CostTrackerService.track_api_call(
        generation: @story_generation,
        input_tokens: response[:input_tokens],
        output_tokens: response[:output_tokens]
      )

      parse_outline_response(response[:text])
    end

    def parse_outline_response(text)
      json = text.to_s.strip
      json = json.delete_prefix("```json").delete_suffix("```").strip if json.start_with?("```json") && json.end_with?("```")
      outline = JSON.parse(json)
      pages = outline["pages"] if outline.is_a?(Hash)
      page = pages.first if pages.is_a?(Array) && pages.length == 1
      unless page.is_a?(Hash) && page["page_number"] == 1 && PageContent.text?(page["scene_description"]) &&
          PageContent.text?(outline["outline"])
        raise InvalidOutline, "The text provider did not return a valid one-page story outline."
      end
      outline
    rescue JSON::ParserError
      raise InvalidOutline, "The text provider did not return valid story outline JSON."
    end

    def save_outline(outline_data)
      page_data = outline_data.fetch("pages").first
      @story_generation.transaction do
        @story_generation.update!(
          story_outline: outline_data["outline"],
          character_data: { title: outline_data["title"], total_pages: 1 },
          status: :generating_illustrations
        )
        @story_generation.page_generations.create!(
          book: @story_generation.book,
          page_number: 1,
          prompt: page_data["scene_description"],
          panel_layout: {
            characters: page_data["characters"] || [],
            setting: page_data["setting"]
          }
        )
      end
    end
  end
end
