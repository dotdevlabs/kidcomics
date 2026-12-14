# frozen_string_literal: true

class AI::PageGenerations::RetriesController < ApplicationController
  include AI::PageGenerationScoping

  def create
    @page_generation.retry_generation!
    redirect_to page_preview_path, status: :see_other
  end
end
