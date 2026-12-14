# frozen_string_literal: true

require "net/http"

module AI
  class ImageRenderClientService
    class APIError < StandardError; end
    class ConfigurationError < APIError; end
    class InvalidResponseError < APIError; end
    class RateLimitError < APIError; end
    class TimeoutError < APIError; end

    MAX_RESPONSE_BYTES = 15.megabytes

    def initialize
      @config = Rails.application.config.ai
      raise ConfigurationError, "Set IMAGE_PROVIDER_API_KEY to render illustrations." if @config.image_provider_api_key.blank?
      unless @config.image_provider_timeout.positive?
        raise ConfigurationError, "Set IMAGE_PROVIDER_TIMEOUT_SECONDS to a positive number."
      end

      @endpoint = URI.parse(@config.image_provider_base_url)
      unless @endpoint.is_a?(URI::HTTPS) && @endpoint.host.present? && !@endpoint.userinfo &&
          @endpoint.path.in?([ "", "/" ]) && !@endpoint.query && !@endpoint.fragment
        raise ConfigurationError, "Set IMAGE_PROVIDER_BASE_URL to an HTTPS provider origin."
      end

      @endpoint.path = "/v1/images/edits"
    rescue URI::InvalidURIError
      raise ConfigurationError, "Set IMAGE_PROVIDER_BASE_URL to an HTTPS provider origin."
    end

    def render(prompt:, reference_images:)
      request = Net::HTTP::Post.new(@endpoint)
      request["Authorization"] = "Bearer #{@config.image_provider_api_key}"
      parts = [ [ "model", @config.image_provider_model ], [ "prompt", prompt ], [ "output_format", "png" ] ]
      reference_images.each do |image|
        parts << [ "image[]", image.fetch(:io), { filename: image.fetch(:filename), content_type: image.fetch(:content_type) } ]
      end
      request.set_form(parts, "multipart/form-data")

      http = Net::HTTP.new(@endpoint.host, @endpoint.port)
      http.use_ssl = true
      http.open_timeout = http.read_timeout = http.write_timeout = @config.image_provider_timeout
      http.max_retries = 0
      decode_image(read_response(http, request))
    rescue Timeout::Error
      raise TimeoutError, "The image provider timed out."
    rescue IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
      raise APIError, "Could not connect to the image provider."
    end

    private

    def read_response(http, request)
      body = +""
      http.request(request) do |response|
        raise RateLimitError, "The image provider rate limit was reached." if response.code == "429"
        raise APIError, "The image provider returned HTTP #{response.code}." unless response.is_a?(Net::HTTPSuccess)

        response.read_body do |chunk|
          if body.bytesize + chunk.bytesize > MAX_RESPONSE_BYTES
            raise InvalidResponseError, "The image provider response is too large."
          end
          body << chunk
        end
      end
      body
    end

    def decode_image(body)
      image = JSON.parse(body).dig("data", 0, "b64_json")
      unless image.is_a?(String) && image.present?
        raise InvalidResponseError, "The image provider returned no image."
      end

      Base64.strict_decode64(image)
    rescue JSON::ParserError, TypeError, NoMethodError, ArgumentError
      raise InvalidResponseError, "The image provider returned an invalid image response."
    end
  end
end
