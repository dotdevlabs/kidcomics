# frozen_string_literal: true

require "test_helper"

module AI
  class AnthropicClientServiceTest < ActiveSupport::TestCase
    test "should initialize with custom API key" do
      service = AI::AnthropicClientService.new(api_key: "custom_key")
      assert_equal "custom_key", service.instance_variable_get(:@client).api_key
    end

    test "should initialize with default API key from config" do
      # Temporarily set a test API key
      original_key = Rails.application.config.ai.anthropic_api_key
      Rails.application.config.ai.anthropic_api_key = "test_default_key"

      service = AI::AnthropicClientService.new
      assert_equal "test_default_key", service.instance_variable_get(:@client).api_key
    ensure
      Rails.application.config.ai.anthropic_api_key = original_key
    end

    test "text requests retain sampling settings and extract text and token usage" do
      service = service_with_middleware do |request, _next|
        assert_equal "/v1/messages", request.url.path
        assert_equal "2023-06-01", request.headers.fetch("anthropic-version")
        assert_equal "Bearer test_key", request.headers.fetch("authorization")
        assert_equal 120, request.timeout
        assert_equal Rails.application.config.ai.default_model, request.body.fetch(:model).to_s
        assert_equal 2000, request.body.fetch(:max_tokens)
        assert_equal 0.7, request.body.fetch(:temperature)
        assert_equal "Be concise", request.body.fetch(:system)
        assert_equal [ { role: "user", content: "Tell a story" } ], request.body.fetch(:messages)
        message_response
      end

      result = service.generate_text(prompt: "Tell a story", system: "Be concise", max_tokens: 2000, temperature: 0.7)

      assert_equal "Generated text", result[:text]
      assert_equal 10, result[:input_tokens]
      assert_equal 20, result[:output_tokens]
      assert_equal "end_turn", result[:stop_reason]
    end

    test "drawing requests send the encoded image and prompt" do
      service = service_with_middleware do |request, _next|
        assert_equal Rails.application.config.ai.default_max_tokens, request.body.fetch(:max_tokens)
        assert_not request.body.key?(:temperature)
        assert_equal [
          {
            role: "user",
            content: [
              { type: "image", source: { type: "base64", media_type: "image/jpeg", data: "anBlZw==" } },
              { type: "text", text: "Describe this drawing" }
            ]
          }
        ], request.body.fetch(:messages)
        message_response
      end

      assert_equal "Generated text", service.analyze_image(image_data: StringIO.new("jpeg"), prompt: "Describe this drawing")[:text]
    end

    test "rate limits surface to the application after one request" do
      attempts = 0
      service = service_with_middleware do |_request, _next|
        attempts += 1
        Anthropic::APIResponse.new(status: 429, headers: { "content-type" => "application/json" }, body: "{}")
      end

      error = assert_raises(AnthropicClientService::RateLimitError) { service.generate_text(prompt: "Tell a story") }
      assert_kind_of Anthropic::Errors::RateLimitError, error.cause
      assert_equal 1, attempts
    end

    test "drawing requests translate SDK timeouts" do
      service = service_with_middleware do |request, _next|
        raise Anthropic::Errors::APITimeoutError.new(url: request.url)
      end

      error = assert_raises(AnthropicClientService::TimeoutError) do
        service.analyze_image(image_data: "anBlZw==", prompt: "Describe this drawing")
      end
      assert_kind_of Anthropic::Errors::APITimeoutError, error.cause
    end

    test "redirects do not forward message content" do
      attempts = 0
      service = service_with_middleware do |_request, _next|
        attempts += 1
        Anthropic::APIResponse.new(status: 307, headers: { "location" => "https://other.example/v1/messages" })
      end

      assert_raises(AnthropicClientService::APIError) { service.generate_text(prompt: "Tell a story") }
      assert_equal 1, attempts
    end

    private

    def service_with_middleware(&middleware)
      service = AnthropicClientService.new(api_key: "test_key")
      service.instance_variable_get(:@client).instance_variable_set(:@middleware, [ middleware ])
      service
    end

    def message_response
      body = {
        content: [ { type: "text", text: "Generated text" } ],
        usage: { input_tokens: 10, output_tokens: 20 },
        stop_reason: "end_turn"
      }
      Anthropic::APIResponse.new(status: 200, headers: { "content-type" => "application/json" }, body: body.to_json)
    end
  end
end
