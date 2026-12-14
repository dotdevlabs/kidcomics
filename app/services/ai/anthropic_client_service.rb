# frozen_string_literal: true

module AI
  class AnthropicClientService
    class APIError < StandardError; end
    class RateLimitError < APIError; end
    class TimeoutError < APIError; end

    class Client < Anthropic::Client
      # Keep prompts and images at the configured API origin, including on 307/308 responses.
      MAX_REDIRECTS = 0
    end
    private_constant :Client

    def initialize(api_key: nil)
      api_key ||= Rails.application.config.ai.anthropic_api_key
      raise APIError, "Anthropic API key is missing" if api_key.blank?

      @client = Client.new(
        api_key: api_key,
        base_url: "https://api.anthropic.com",
        timeout: 120,
        max_retries: 0,
        open_telemetry: { traces: false, propagation: false }
      )
    end

    def generate_text(prompt:, max_tokens: nil, temperature: nil, system: nil)
      max_tokens ||= Rails.application.config.ai.default_max_tokens
      temperature ||= Rails.application.config.ai.default_temperature

      messages = [ { role: "user", content: prompt } ]

      parameters = {
        model: Rails.application.config.ai.default_model,
        max_tokens: max_tokens,
        messages: messages
      }

      parameters[:system] = system if system.present?

      create_message(parameters, extra_body: { temperature: temperature })
    end

    def analyze_image(image_data:, prompt:, max_tokens: nil, media_type: "image/jpeg")
      max_tokens ||= Rails.application.config.ai.default_max_tokens

      # Convert image to base64 if needed
      image_base64 = if image_data.is_a?(String)
        image_data
      else
        Base64.strict_encode64(image_data.read)
      end

      messages = [
        {
          role: "user",
          content: [
            {
              type: "image",
              source: {
                type: "base64",
                media_type: media_type,
                data: image_base64
              }
            },
            {
              type: "text",
              text: prompt
            }
          ]
        }
      ]

      parameters = {
        model: Rails.application.config.ai.default_model,
        max_tokens: max_tokens,
        messages: messages
      }

      create_message(parameters)
    end

    private

    def create_message(parameters, **options)
      # The earlier API version still accepts the sampling settings used by comic generation.
      options[:extra_headers] = { "anthropic-version" => "2023-06-01" }
      response = @client.messages.create(**parameters, request_options: options)
      first_block = response.content.first
      {
        text: (first_block.text if first_block.is_a?(Anthropic::Models::TextBlock)),
        input_tokens: response.usage&.input_tokens,
        output_tokens: response.usage&.output_tokens,
        stop_reason: response.stop_reason&.to_s
      }
    rescue Anthropic::Errors::RateLimitError => e
      raise RateLimitError, "Rate limit exceeded: #{e.message}"
    rescue Anthropic::Errors::APITimeoutError => e
      raise TimeoutError, "Request timed out: #{e.message}"
    rescue StandardError => e
      raise APIError, "API request failed: #{e.message}"
    end
  end
end
