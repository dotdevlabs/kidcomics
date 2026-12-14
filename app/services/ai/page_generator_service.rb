# frozen_string_literal: true

module AI
  class PageGeneratorService
    class ReferenceError < StandardError; end
    class StorageError < StandardError; end

    REFERENCE_CONTENT_TYPES = %w[image/png image/jpeg image/webp].freeze

    def initialize(page_generation:)
      @page_generation = page_generation
    end

    def call
      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      references = original_artwork
      renderer = ImageRenderClientService.new
      response = generate_page_content
      content = PageContent.parse!(response[:text])
      bytes = renderer.render(prompt: content.illustration_prompt, reference_images: references)
      image = RenderedPageImage.new(bytes)
      store_page!(content, image, response, start_time)
    end

    private

    def original_artwork
      unless @page_generation.matching_story_book?
        raise ReferenceError, "The page and story must belong to the same book."
      end

      ids = @page_generation.reference_drawing_ids
      drawings = if ids.present?
        @page_generation.reference_drawings.with_attached_image.to_a
      else
        @page_generation.book.drawings.joins(:image_attachment).with_attached_image
          .limit(Rails.application.config.ai.max_reference_images).to_a
      end

      if ids.present? && (ids - drawings.map(&:id)).any?
        raise ReferenceError, "Every reference drawing must belong to this book."
      end
      raise ReferenceError, "Add an original drawing to this book before rendering a page." if drawings.empty?

      drawings.map do |drawing|
        blob = drawing.image.blob
        unless blob&.byte_size&.positive? && REFERENCE_CONTENT_TYPES.include?(blob.content_type)
          raise ReferenceError, "Reference artwork must be uploaded as an original JPEG, PNG or WebP."
        end

        blob.open do |file|
          { io: StringIO.new(file.read), filename: blob.filename.sanitized, content_type: blob.content_type }
        end
      end
    rescue ActiveStorage::Error, SystemCallError, IOError
      raise StorageError, "The original artwork could not be read from storage."
    end

    def generate_page_content
      builder = PromptBuilderService.new(story_generation: @page_generation.story_generation)
      prompt = builder.build_page_prompt(
        page_number: @page_generation.page_number, scene_description: @page_generation.prompt
      )
      AnthropicClientService.new.generate_text(prompt: prompt, max_tokens: 2000, temperature: 0.7)
    end

    def store_page!(content, image, response, start_time)
      # Upload first. An attachment assigned from an IO uploads after the record commits.
      blob = image.upload!
      cost = CostTrackerService.calculate_cost(input_tokens: response[:input_tokens], output_tokens: response[:output_tokens])
      @page_generation.mark_as_completed!(
        content: content,
        image_blob: blob,
        generation_time: Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time,
        cost_cents: @page_generation.cost_cents.to_i + cost
      )
    rescue ActiveRecord::RecordInvalid, ActiveStorage::Error, SystemCallError, IOError
      raise StorageError, "The rendered page could not be saved. Check illustration storage and try again."
    end
  end
end
