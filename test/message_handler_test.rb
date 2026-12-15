require_relative "test_helper"
require_relative "../lib/teletail/message_handler"

class MessageHandlerTest < Minitest::Test
  # Writes down every call to Telegram.
  class FakeApi
    attr_reader :calls

    def initialize = @calls = []

    def method_missing(name, **options)
      @calls << [name, options]
      Struct.new(:message_id).new(50)
    end

    def respond_to_missing?(*) = true
  end

  DOCUMENT = { file_id: "a", file_unique_id: "u", file_name: "a.zip", file_size: 5 }.freeze

  def setup
    @api = FakeApi.new
    @jobs = []
    jobs = @jobs
    worker = Object.new
    worker.define_singleton_method(:add) { |file, device, _status| jobs << [file.name, device.id] }
    @yaml = Tempfile.new("devices")
    @yaml.write("devices:\n  - {id: laptop, label: Laptop, tailscale_name: my-laptop}\n  - {id: tv, tailscale_name: tv}\n")
    @yaml.flush
    @handler = TeleTail::MessageHandler.new(api: @api, worker: worker, devices: TeleTail::Devices.new(@yaml.path),
                                            taildrop: nil, allowed_ids: [1], logger: SILENT)
  end

  def fields(user, **more)
    { message_id: 7, date: 1, chat: { id: user, type: "private" }, from: { id: user, is_bot: false, first_name: "A" } }.merge(more)
  end

  def send_document(user) = @handler.handle(Telegram::Bot::Types::Message.new(fields(user, document: DOCUMENT)))

  def tap(data, user: 1, file: true)
    question = fields(1, message_id: 50)
    question[:reply_to_message] = fields(1, document: DOCUMENT) if file
    @handler.handle(Telegram::Bot::Types::CallbackQuery.new(
                      id: "q", chat_instance: "c", data: data, message: question, from: { id: user, is_bot: false, first_name: "A" }
                    ))
  end

  def test_a_file_shows_every_device
    send_document(1)
    name, options = @api.calls.fetch(0)
    assert_equal :send_message, name
    assert_equal 7, options[:reply_parameters][:message_id]
    assert_equal %w[to:laptop to:tv cancel], options[:reply_markup][:inline_keyboard].flatten.map { |button| button[:callback_data] }
    assert_empty @jobs
  end

  def test_a_tap_starts_one_job_also_when_tapped_twice
    2.times { tap("to:tv") }
    assert_equal [["a.zip", "tv"]], @jobs
  end

  def test_cancel
    tap("cancel")
    assert_empty @jobs
    assert_equal [:edit_message_text, "✖️ Cancelled: a.zip"], [@api.calls.last[0], @api.calls.last[1][:text]]
  end

  def test_old_buttons
    tap("to:gone")
    tap("to:tv", file: false)
    assert_empty @jobs
    assert_equal [TeleTail::MessageHandler::OLD_BUTTON] * 2, @api.calls.map { |_name, options| options[:text] }
  end

  def test_strangers_get_no_answer
    send_document(2)
    tap("to:tv", user: 2)
    assert_empty @api.calls
    assert_empty @jobs
  end

  def test_broken_devices_file
    File.write(@yaml.path, "devices: [")
    send_document(1)
    assert_match "devices.yaml", @api.calls.last[1][:text]
  end
end
