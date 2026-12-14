# frozen_string_literal: true

module AI
  module PageGenerationScoping
    extend ActiveSupport::Concern

    included do
      before_action :set_page_generation
    end

    private

    def set_page_generation
      family = current_user.family_account
      raise ActiveRecord::RecordNotFound unless family

      @child_profile = family.child_profiles.find(params[:child_profile_id])
      @book = @child_profile.books.find(params[:book_id])
      @story_generation = @book.story_generations.find(params[:story_generation_id])
      @page_generation = @story_generation.page_generations.find_by!(
        id: params[:page_generation_id] || params[:id], book: @book
      )
    end

    def page_preview_path
      ai_child_profile_book_story_generation_page_generation_path(@child_profile, @book, @story_generation, @page_generation)
    end
  end
end
