# frozen_string_literal: true

require "test_helper"
require "webmock/minitest"

class AI::PageRenderingFlowTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  TEXT_ENDPOINT = "https://api.anthropic.com/v1/messages"
  IMAGE_ENDPOINT = "https://illustrations.example.test/v1/images/edits"

  setup do
    @config = Rails.application.config.ai
    @previous_config = @config.dup
    @config.anthropic_api_key = "test-text-key"
    @config.image_provider_api_key = "test-image-key"
    @config.image_provider_base_url = "https://illustrations.example.test"
    @book = books(:one)
    @story = @book.story_generations.create!(status: :generating_illustrations, prompt_template: "An adventure")
    @page = @story.page_generations.create!(book: @book, page_number: 1, prompt: "A cat finds a forest")
    @original = file_fixture("drawing_original.png").binread
    @rendered = file_fixture("rendered_page.png").binread
    @drawing = create_drawing(@book)
  end

  teardown do
    @config.replace(@previous_config)
  end

  test "a signed-in family starts and previews one illustrated page from the story form" do
    log_in_as(users(:one))
    analysis = stub_request(:post, TEXT_ENDPOINT).with do |request|
      request.body.include?(Base64.strict_encode64(@original)) && request.body.include?(%q("media_type":"image/png"))
    end.to_return(anthropic_response({ is_character: false, description: "A forest" }.to_json))
    outline = stub_request(:post, TEXT_ENDPOINT).with do |request|
      request.body.include?("exactly one illustrated page")
    end.to_return(anthropic_response(story_outline.to_json))
    page_text = stub_request(:post, TEXT_ENDPOINT).with do |request|
      request.body.include?("page 1") && request.body.include?("A cat follows a trail")
    end.to_return(anthropic_response(page_content.to_json))
    image_request = stub_illustration

    perform_enqueued_jobs do
      post ai_child_profile_book_story_generations_path(@book.child_profile, @book),
        params: { story_generation: { story_prompt: "Tell a forest story" } }
    end
    story = @book.story_generations.order(:id).last
    page = story.page_generations.sole
    assert story.status_completed?
    assert page.status_completed?
    [ analysis, outline, page_text, image_request ].each { |request| assert_requested request, times: 1 }

    follow_redirect!
    assert_response :success
    assert_select "a[href=?]", preview_path(@book, story, page)
    get preview_path(@book, story, page)
    assert_response :success
    assert_select "img[src=?]", image_path(@book, story, page)
    assert_select "textarea[name='page_generation[narration_text]']", text: page_content[:narration]
    assert_select "input#dialogue_text_0[value=?]", page_content[:dialogue].first[:text]
    assert_select "select[name='page_generation[layout_type]'] option[selected][value='full_page']"
  end

  test "a malformed story outline fails visibly without creating a page" do
    log_in_as(users(:one))
    stub_request(:post, TEXT_ENDPOINT).to_return(
      anthropic_response({ is_character: false }.to_json), anthropic_response("No story JSON.")
    )

    perform_enqueued_jobs do
      post ai_child_profile_book_story_generations_path(@book.child_profile, @book),
        params: { story_generation: { story_prompt: "Tell a forest story" } }
    end
    story = @book.story_generations.order(:id).last
    assert story.status_failed?
    assert_empty story.page_generations

    follow_redirect!
    assert_response :success
    assert_includes response.body, "The text provider did not return valid story outline JSON."
  end

  test "the provider receives the original bytes and stores a separate durable illustration" do
    stub_page_text
    request = stub_illustration
    original_blob = @drawing.image.blob

    perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }

    assert_requested request, times: 1
    assert @page.reload.status_completed?
    assert @story.reload.status_completed?
    assert_equal @rendered, @page.rendered_image.download
    assert_equal original_blob.id, @drawing.reload.image.blob.id
    assert_equal original_blob.checksum, @drawing.image.blob.checksum
    assert_equal @original, @drawing.image.download
  end

  test "references from a different book or family are rejected before both providers" do
    other_book = @book.child_profile.books.create!(title: "Other book in this family")
    text_request = stub_page_text
    image_request = stub_illustration

    [ other_book, books(:two) ].each do |book|
      @page.update_columns(status: :pending, reference_drawing_ids: [ create_drawing(book).id ])
      perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }
      assert @page.reload.status_failed?
      assert_match(/belong to this book/, @page.error_message)
    end

    @page.update_columns(status: :pending, book_id: other_book.id, reference_drawing_ids: [])
    perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }
    assert @page.reload.status_failed?
    assert_match(/page and story must belong to the same book/i, @page.error_message)
    assert_not_requested text_request
    assert_not_requested image_request
    assert_not @page.reload.rendered_image.attached?
  end

  test "missing or malformed text and invalid required fields never reach the image provider" do
    image_request = stub_illustration
    invalid_texts = [
      "", "{broken JSON", page_content.merge(narration: " ").to_json,
      page_content.except(:dialogue).to_json, page_content.merge(dialogue: [ { character: "Mila" } ]).to_json,
      page_content.merge(panel_layout: { type: "unknown" }).to_json,
      page_content.except(:illustration_prompt).to_json
    ]

    invalid_texts.each do |text|
      stub_page_text(text)
      @page.update_columns(status: :pending)
      run_initial_attempt
      assert @page.reload.status_failed?
      assert_match(/text provider/, @page.error_message)
      assert_not @page.rendered_image.attached?
    end
    assert_not_requested image_request
    assert_not @story.reload.status_completed?
  end

  test "missing and invalid rendered bytes fail the attempt" do
    stub_page_text
    [
      { body: { data: [] }.to_json },
      image_response(""), image_response("invalid bytes"), image_response(@rendered.byteslice(0, 50))
    ].each do |response|
      stub_request(:post, IMAGE_ENDPOINT).to_return(response)
      @page.update_columns(status: :pending)
      run_initial_attempt
      assert @page.reload.status_failed?
      assert @page.error_message.present?
      assert_not @page.rendered_image.attached?
    end
  end

  test "a missing original storage object leaves the page failed and retryable" do
    blob = @drawing.image.blob
    path = blob.service.path_for(blob.key)
    offline_path = "#{path}.offline"
    File.rename(path, offline_path)
    text_request = stub_page_text
    image_request = stub_illustration

    run_initial_attempt

    assert @page.reload.status_failed?
    assert_match(/could not be read from storage/, @page.error_message)
    assert_enqueued_with(job: AI::RetryFailedGenerationJob, args: [ @page.id, 0 ])
    assert_not @page.rendered_image.attached?
    assert_equal blob.id, @drawing.reload.image.blob.id
    assert_not_requested text_request
    assert_not_requested image_request
  ensure
    File.rename(offline_path, path) if offline_path && File.exist?(offline_path)
  end

  test "transient provider failures retry through the configured limit and can then succeed" do
    stub_page_text
    failures = Array.new(@config.max_retries) { { status: 429 } }
    request = stub_request(:post, IMAGE_ENDPOINT).to_return(*failures, image_response(@rendered))

    perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }

    assert @page.reload.status_completed?
    assert @story.reload.status_completed?
    assert_equal @config.max_retries, @page.retry_count
    assert_requested request, times: @config.max_retries + 1
    assert_no_enqueued_jobs(only: AI::RetryFailedGenerationJob)
  end

  test "provider failure exhausts retries and marks the story failed" do
    stub_page_text
    request = stub_request(:post, IMAGE_ENDPOINT).to_return(status: 500)

    perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }

    assert @page.reload.status_failed?
    assert @story.reload.status_failed?
    assert_equal @config.max_retries, @page.retry_count
    assert_match(/HTTP 500/, @page.error_message)
    assert_not @page.rendered_image.attached?
    assert_requested request, times: @config.max_retries + 1
    assert_no_enqueued_jobs(only: AI::RetryFailedGenerationJob)
  end

  test "a failed retry preserves the previously stored artwork and narration" do
    stub_page_text
    stub_illustration
    run_initial_attempt
    prior_blob = @page.reload.rendered_image.blob
    @page.mark_as_failed!("Try the page again.")

    stub_page_text(page_content.merge(narration: "A different story.").to_json)
    stub_request(:post, IMAGE_ENDPOINT).to_timeout
    perform_enqueued_jobs(only: [ AI::RetryFailedGenerationJob, AI::GeneratePageJob ], at: Time.current) do
      AI::RetryFailedGenerationJob.perform_later(@page.id)
    end

    assert @page.reload.status_failed?
    assert_equal 1, @page.retry_count
    assert_match(/timed out/, @page.error_message)
    assert_equal page_content[:narration], @page.narration_text
    assert_equal prior_blob.id, @page.rendered_image.blob.id
    assert_equal @rendered, @page.rendered_image.download
    assert_equal @original, @drawing.reload.image.download
  end

  test "missing image credentials fail actionably before provider requests" do
    @config.image_provider_api_key = nil
    text_request = stub_page_text
    image_request = stub_illustration

    perform_enqueued_jobs { AI::GeneratePageJob.perform_later(@page.id) }

    assert @page.reload.status_failed?
    assert @story.reload.status_failed?
    assert_match(/IMAGE_PROVIDER_API_KEY/, @page.error_message)
    assert_equal 0, @page.retry_count
    assert_not_requested text_request
    assert_not_requested image_request
  end

  test "a provider redirect does not forward the original artwork or API key" do
    stub_page_text
    redirect_target = stub_request(:any, "https://unrelated.example.test/collect")
    stub_request(:post, IMAGE_ENDPOINT).to_return(status: 307, headers: { "Location" => "https://unrelated.example.test/collect" })

    run_initial_attempt

    assert @page.reload.status_failed?
    assert_match(/HTTP 307/, @page.error_message)
    assert_not_requested redirect_target
  end

  test "only the owning family can access page routes and signed storage routes stay private" do
    stub_page_text
    stub_illustration
    run_initial_attempt
    blob = @page.reload.rendered_image.blob

    get image_path
    assert_redirected_to login_path

    log_in_as(users(:two))
    assert_page_routes_hidden(@book, @story, @page)
    get rails_blob_path(blob)
    assert_response :not_found
    get rails_storage_proxy_path(blob)
    assert_response :not_found
    get rails_blob_representation_path(blob.signed_id, blob.variant(resize_to_limit: [ 10, 10 ]).variation.key, blob.filename)
    assert_response :not_found
    disk_url = ActiveStorage::Current.set(url_options: { host: "www.example.com" }) { blob.url }
    get disk_url
    assert_response :not_found

    log_in_as(users(:one))
    other_book = @book.child_profile.books.create!(title: "A different book")
    other_story = other_book.story_generations.create!
    assert_page_routes_hidden(other_book, @story, @page)
    assert_page_routes_hidden(other_book, other_story, @page)

    get image_path
    assert_response :success
    assert_equal "image/png", response.media_type
    assert_equal @rendered, response.body.b
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    assert_includes response.headers.fetch("Cache-Control"), "private"
  end

  test "authenticated page updates and retries reach the existing preview" do
    stub_page_text
    stub_illustration
    run_initial_attempt
    log_in_as(users(:one))

    patch preview_path, params: {
      page_generation: {
        narration_text: "Mila found a red forest.", layout_type: "split_vertical",
        dialogue_data: [ { character: "Mila", text: "Follow me!" }, { character: "", text: "" } ]
      }
    }
    assert_redirected_to preview_path
    assert_equal "Mila found a red forest.", @page.reload.narration_text
    assert_equal [ { "character" => "Mila", "text" => "Follow me!" } ], @page.dialogue_data
    assert_equal "split_vertical", @page.layout_type
    assert_equal "Mila in the forest", @page.panel_layout["focus"]

    follow_redirect!
    assert_response :success
    assert_select "img[src=?]", image_path
    assert_select "textarea[name='page_generation[narration_text]']", text: "Mila found a red forest."
    assert_select "input#dialogue_character_0[value='Mila']"
    assert_select "input#dialogue_text_0[value='Follow me!']"
    assert_select "select[name='page_generation[layout_type]'] option[selected][value='split_vertical']"
    assert_not_includes response.body, "/rails/active_storage/"
    assert_select "form[action=?]", retry_path, count: 0

    [
      { narration_text: " " }, { layout_type: "diagonal" },
      { dialogue_data: [ { character: "Mila", text: "" } ] }, { dialogue_data: "invalid" }
    ].each do |invalid|
      patch preview_path, params: { page_generation: invalid }
      assert_response :unprocessable_content
      assert_select "ul[role='alert'] li", count: 1
    end
    assert_equal "Mila found a red forest.", @page.reload.narration_text
    assert_equal "split_vertical", @page.layout_type
    assert_equal "Follow me!", @page.dialogue_data.first["text"]

    @page.mark_as_failed!("Try again.")
    get preview_path
    assert_select "form[action=?]", retry_path, count: 1
    assert_enqueued_with(job: AI::GeneratePageJob, args: [ @page.id ]) do
      post retry_path
    end
    assert_redirected_to preview_path
    assert @page.reload.status_pending?
    assert_equal 1, @page.retry_count

    @page.update!(status: :failed, retry_count: @config.max_retries)
    get preview_path
    assert_select "form[action=?]", retry_path, count: 0
  end

  private

  def preview_path(book = @book, story = @story, page = @page)
    ai_child_profile_book_story_generation_page_generation_path(book.child_profile, book, story, page)
  end

  def image_path(book = @book, story = @story, page = @page)
    ai_child_profile_book_story_generation_page_generation_image_path(book.child_profile, book, story, page)
  end

  def retry_path(book = @book, story = @story, page = @page)
    ai_child_profile_book_story_generation_page_generation_retry_path(book.child_profile, book, story, page)
  end

  def assert_page_routes_hidden(book, story, page)
    get preview_path(book, story, page)
    assert_response :not_found
    patch preview_path(book, story, page), params: { page_generation: { narration_text: "Foreign edit" } }
    assert_response :not_found
    get image_path(book, story, page)
    assert_response :not_found
    post retry_path(book, story, page)
    assert_response :not_found
  end

  def run_initial_attempt
    perform_enqueued_jobs(only: AI::GeneratePageJob) { AI::GeneratePageJob.perform_later(@page.id) }
  end

  def create_drawing(book)
    book.drawings.create!(
      image: { io: StringIO.new(@original), filename: "original.png", content_type: "image/png" }
    )
  end

  def page_content
    {
      narration: "Mila found a blue forest.",
      dialogue: [ { character: "Mila", text: "Let’s explore!" } ],
      panel_layout: { type: "full_page", focus: "Mila in the forest" },
      illustration_prompt: "Draw Mila in a blue forest in the style of the reference drawing."
    }
  end

  def story_outline
    {
      title: "A Forest Trail", total_pages: 1, outline: "Mila finds a trail that leads her home.",
      pages: [ { page_number: 1, scene_description: "A cat follows a trail", characters: [ "Mila" ], setting: "Forest" } ]
    }
  end

  def stub_page_text(text = page_content.to_json)
    stub_request(:post, TEXT_ENDPOINT).to_return(anthropic_response(text))
  end

  def anthropic_response(text)
    {
      headers: { "Content-Type" => "application/json" },
      body: {
        id: "msg_page", type: "message", role: "assistant", model: "claude-sonnet-4-6",
        content: [ { type: "text", text: text } ], stop_reason: "end_turn",
        usage: { input_tokens: 50, output_tokens: 50 }
      }.to_json
    }
  end

  def stub_illustration
    stub_request(:post, IMAGE_ENDPOINT)
      .with(headers: { "Authorization" => "Bearer test-image-key" }) do |request|
        request.body.include?(@original) && request.body.include?(%q(name="image[]")) &&
          request.body.include?("name=\"output_format\"\r\n\r\npng\r\n") &&
          request.body.include?(page_content[:illustration_prompt])
      end.to_return(image_response(@rendered))
  end

  def image_response(bytes)
    { headers: { "Content-Type" => "application/json" }, body: { data: [ { b64_json: Base64.strict_encode64(bytes) } ] }.to_json }
  end
end
