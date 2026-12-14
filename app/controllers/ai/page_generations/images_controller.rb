# frozen_string_literal: true

class AI::PageGenerations::ImagesController < ApplicationController
  include AI::PageGenerationScoping

  def show
    blob = @page_generation.rendered_image.blob
    raise ActiveRecord::RecordNotFound unless blob&.service_name == RenderedPageImage::SERVICE_NAME

    response.headers["Cache-Control"] = "private, no-store"
    send_data blob.download, type: blob.content_type, disposition: "inline", filename: blob.filename.to_s
  rescue ActiveStorage::FileNotFoundError
    head :not_found
  end
end
