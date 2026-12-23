require_relative "test_helper"
require_relative "../lib/okuripetti/status_message"

class StatusMessageTest < Minitest::Test
  # Fails as often as there are errors, then works.
  def api(*errors)
    @calls = calls = []
    Object.new.tap do |api|
      api.define_singleton_method(:send_message) { |**| Struct.new(:message_id).new(50) }
      api.define_singleton_method(:delete_message) do |message_id:, **|
        calls << message_id
        error = errors.shift
        raise error if error
      end
    end
  end

  def finish(api) = OkuriPetti::StatusMessage.new(api: api, chat_id: 1, reply_to: 7, settings: NoWaiting, logger: SILENT, pause: 0).finish("done").join

  def refusal(code)
    body = JSON.generate(ok: false, error_code: code, description: "x")
    Telegram::Bot::Exceptions::ResponseError.new(response: Struct.new(:body, :status).new(body, code))
  end

  def test_tries_again_until_the_message_is_gone
    finish(api(Faraday::ConnectionFailed.new("x"), refusal(429)))
    assert_equal [7, 7, 7, 50], @calls
  end

  def test_too_many_edits
    calls = []
    body = JSON.generate(ok: false, error_code: 429, description: "x", parameters: { retry_after: 0.3 })
    error = Telegram::Bot::Exceptions::ResponseError.new(response: Struct.new(:body, :status).new(body, 429))
    api = Object.new
    api.define_singleton_method(:edit_message_text) do |text:, **|
      calls << text
      raise error if text == "1"
    end
    api.define_singleton_method(:delete_message) { |**| nil }
    status = OkuriPetti::StatusMessage.new(api: api, chat_id: 1, message_id: 5, settings: NoWaiting, logger: SILENT, pause: 0)
    %w[1 2].each { |text| status.show(text) }
    status.finish("done")
    assert_equal %w[1 done], calls
  end

  def test_starting_over_sends_a_new_message
    sent = []
    api = api()
    api.define_singleton_method(:send_message) { |**options| Struct.new(:message_id).new(50 + (sent << options).size) }
    status = OkuriPetti::StatusMessage.new(api: api, chat_id: 1, settings: NoWaiting, logger: SILENT, silent: true)
    status.show("a")
    status.start_over
    assert_equal [51], @calls
    status.show("a")
    assert_equal ["a", "a"], sent.map { |options| options[:text] }
    assert_equal 52, status.message_id
    assert(sent.all? { |options| options[:disable_notification] })
  end

  def test_a_message_that_is_too_old_is_tried_once
    finish(api(refusal(400)))
    assert_equal [7, 50], @calls
  end

  def test_the_result_goes_after_the_users_message
    OkuriPetti::StatusMessage.new(api: api, chat_id: 1, reply_to: 7, settings: NoWaiting, logger: SILENT).finish("done").join
    assert_equal [7, 50], @calls
  end
end
