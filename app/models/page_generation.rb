# frozen_string_literal: true

class PageGeneration < ApplicationRecord
  belongs_to :story_generation
  belongs_to :book
  has_one_attached :rendered_image, service: RenderedPageImage::SERVICE_NAME, dependent: false

  enum :status, {
    pending: 0,
    generating: 1,
    completed: 2,
    failed: 3
  }, prefix: true

  validates :story_generation, presence: true
  validates :book, presence: true
  validates :page_number, presence: true, uniqueness: { scope: :story_generation_id }
  validates :retry_count, numericality: { greater_than_or_equal_to: 0 }
  validate :validate_source_ownership
  validate :validate_page_content, if: -> { status_completed? || validation_context == :editing }
  validate :validate_rendered_image, if: :status_completed?

  scope :ordered, -> { order(:page_number) }
  scope :with_rendered_output, -> { status_completed.joins(:rendered_image_attachment) }

  def can_retry?
    status_failed? && retry_count < Rails.application.config.ai.max_retries
  end

  def claim_generation!
    with_lock do
      status_pending? && update_columns(status: :generating, updated_at: Time.current)
    end
  end

  def retry_generation!(expected_retry_count: nil)
    scheduled = with_lock do
      next false unless can_retry? && (expected_retry_count.nil? || expected_retry_count == retry_count)

      update_columns(status: :pending, retry_count: retry_count + 1, updated_at: Time.current)
      story_generation.resume_page_generation!
      true
    end
    AI::GeneratePageJob.perform_later(id) if scheduled
  end

  def mark_as_completed!(content:, image_blob:, generation_time:, cost_cents:)
    update!(
      narration_text: content.narration,
      dialogue_data: content.dialogue,
      panel_layout: (panel_layout.is_a?(Hash) ? panel_layout : {}).merge(content.layout),
      prompt: content.illustration_prompt,
      rendered_image: image_blob,
      status: :completed,
      generation_time_seconds: generation_time,
      cost_cents: cost_cents,
      error_message: nil
    )
  end

  def mark_as_failed!(error_message)
    # An invalid source association may itself be the reason generation failed.
    update_columns(
      status: :failed,
      error_message: error_message,
      updated_at: Time.current
    )
  end

  def complete_output?
    status_completed? && valid?
  end

  def matching_story_book?
    book_id.present? && story_generation&.book_id == book_id
  end

  def reference_drawings
    return Drawing.none unless book

    book.drawings.where(id: reference_drawing_ids)
  end

  def layout_type
    panel_layout["type"] if panel_layout.is_a?(Hash)
  end

  def layout_type=(value)
    self.panel_layout = (panel_layout.is_a?(Hash) ? panel_layout : {}).merge("type" => value)
  end

  def update_page_content(attributes)
    assign_attributes(attributes)
    if dialogue_data.is_a?(Array)
      self.dialogue_data = dialogue_data.reject do |row|
        row.is_a?(Hash) && row["character"].blank? && row["text"].blank?
      end
    end
    save(context: :editing)
  end

  private

  def validate_source_ownership
    errors.add(:book, :invalid) unless matching_story_book?
    if reference_drawing_ids.present? && (reference_drawing_ids - reference_drawings.ids).any?
      errors.add(:reference_drawing_ids, :invalid)
    end
  end

  def validate_page_content
    errors.add(:narration_text, :invalid) unless PageContent.valid_narration?(narration_text)
    errors.add(:dialogue_data, :invalid) unless PageContent.valid_dialogue?(dialogue_data)
    errors.add(:panel_layout, :invalid) unless PageContent.valid_layout?(panel_layout)
    errors.add(:prompt, :blank) if status_completed? && !PageContent.text?(prompt)
  end

  def validate_rendered_image
    errors.add(:rendered_image, :invalid) unless RenderedPageImage.valid_blob?(rendered_image.blob)
  end
end
