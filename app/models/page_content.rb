# frozen_string_literal: true

class PageContent
  class ContentError < StandardError; end

  LAYOUT_TYPES = %w[full_page split_horizontal split_vertical].freeze
  MAX_NARRATION_LENGTH = 5_000

  attr_reader :narration, :dialogue, :layout, :illustration_prompt

  def self.parse!(text)
    json = text.to_s.strip
    json = json.delete_prefix("```json").delete_suffix("```").strip if json.start_with?("```json") && json.end_with?("```")
    new(JSON.parse(json))
  rescue JSON::ParserError
    raise ContentError, "The text provider did not return valid page JSON."
  end

  def self.valid_narration?(value)
    text?(value) && value.length <= MAX_NARRATION_LENGTH
  end

  def self.valid_dialogue?(value)
    value.is_a?(Array) && value.all? do |line|
      line.is_a?(Hash) && text?(line["character"]) && text?(line["text"])
    end
  end

  def self.valid_layout?(value)
    value.is_a?(Hash) && LAYOUT_TYPES.include?(value["type"])
  end

  def self.text?(value)
    value.is_a?(String) && value.present?
  end

  def initialize(data)
    raise ContentError, "The text provider did not return a page object." unless data.is_a?(Hash)

    @narration = data["narration"]
    @dialogue = data["dialogue"]
    @layout = data["panel_layout"]
    @illustration_prompt = data["illustration_prompt"]
    unless self.class.valid_narration?(@narration) && self.class.valid_dialogue?(@dialogue) &&
        self.class.valid_layout?(@layout) && self.class.text?(@illustration_prompt)
      raise ContentError, "The text provider returned invalid narration, dialogue, layout or illustration instructions."
    end
  end
end
