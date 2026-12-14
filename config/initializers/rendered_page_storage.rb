# frozen_string_literal: true

# Rendered illustrations are available only from the authenticated family route.
# Keep the built-in signed routes for existing drawing and cover attachments.
module RenderedPageBlobAccess
  private

  def set_blob
    super
    head :not_found if @blob&.service_name == RenderedPageImage::SERVICE_NAME
  end
end

module RenderedPageDiskAccess
  private

  def decode_verified_key
    key = super
    key unless key&.fetch(:service_name, nil) == RenderedPageImage::SERVICE_NAME
  end
end

Rails.application.config.to_prepare do
  ActiveStorage::SetBlob.prepend(RenderedPageBlobAccess)
  ActiveStorage::DiskController.prepend(RenderedPageDiskAccess)
end
