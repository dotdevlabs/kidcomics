# frozen_string_literal: true

require "libpng"

class RenderedPageImage
  class InvalidImage < StandardError; end

  CONTENT_TYPE = "image/png"
  MAX_BYTES = 10.megabytes
  MAX_PIXELS = 4_194_304
  SERVICE_NAME = "rendered_pages"

  def initialize(bytes)
    @bytes = bytes
    unless @bytes&.bytesize&.between?(1, MAX_BYTES)
      raise InvalidImage, "The illustration must be nonempty and at most 10 MB."
    end

    walker = Libpng::ChunkWalker.new(@bytes)
    @width, @height = walker.ihdr_fields.values_at(:width, :height)
    unless @width.positive? && @height.positive? && @width * @height <= MAX_PIXELS
      raise InvalidImage, "The illustration dimensions are invalid."
    end

    Libpng.decode(pixel_chunks(walker))
  rescue Libpng::Error
    raise InvalidImage, "The illustration could not be decoded as a PNG."
  end

  def upload!
    ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(@bytes),
      filename: "illustration.png",
      content_type: CONTENT_TYPE,
      service_name: SERVICE_NAME,
      metadata: { analyzed: true, width: @width, height: @height },
      identify: false
    )
  end

  def self.valid_blob?(blob)
    return false unless blob&.persisted? && blob.service_name == SERVICE_NAME &&
      blob.content_type == CONTENT_TYPE && blob.byte_size.between?(1, MAX_BYTES)

    blob.open do |file|
      new(file.read(MAX_BYTES + 1))
    end
    true
  rescue InvalidImage, ActiveStorage::Error, SystemCallError, IOError
    false
  end

  private

  def pixel_chunks(walker)
    # Decode the pixel stream without inflating optional metadata such as text or ICC profiles.
    png = @bytes.byteslice(0, 8)
    ended = false
    walker.each_chunk do |type, data, offset|
      png << @bytes.byteslice(offset, data.bytesize + 12) if type.in?(%w[IHDR PLTE tRNS IDAT IEND])
      ended = offset + 12 == @bytes.bytesize if type == "IEND" && data.empty?
    end
    raise InvalidImage, "The illustration PNG is incomplete or has trailing data." unless ended

    png
  end
end
