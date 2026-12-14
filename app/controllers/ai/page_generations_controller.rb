# frozen_string_literal: true

module AI
  class PageGenerationsController < ApplicationController
    include PageGenerationScoping

    def show
    end

    def update
      if @page_generation.update_page_content(page_generation_params)
        redirect_to page_preview_path, notice: t("flash.ai.page_generations.updated"), status: :see_other
      else
        render :show, status: :unprocessable_content
      end
    end

    private

    def page_generation_params
      content = params.require(:page_generation)
      permitted = content.permit(:narration_text, :layout_type, dialogue_data: [ :character, :text ])
      %i[narration_text layout_type].each do |field|
        permitted[field] = nil if content.key?(field) && !content[field].is_a?(String)
      end
      if content.key?(:dialogue_data) && !(content[:dialogue_data].is_a?(Array) &&
          content[:dialogue_data].all? { |row| row.is_a?(ActionController::Parameters) })
        permitted[:dialogue_data] = nil
      end
      permitted
    end
  end
end
